class_name GSCloudSettingsSync
extends RefCounted

## Keeps the player's content settings (`content-settings/1`) in step with the TMC account: pull on start or login, push on change, a 409 `stale_version` re-merged and retried, and an offline queue that survives a restart. It edits a [GSCloudSettingsResolver].
## A local edit is a patch (field to value, null to unset) held until pushed, so a re-merge replays it over whatever another device wrote. Scopes the account cannot hold (`server:addr:...`, a non-numeric server) stay on the device.
## [member transport] is [code]async (method: int, body: Variant) -> GSResult[/code] answering with the parsed JSON ([GSCloudSettingsHttp.request]).

const CHANNEL := "cloud.settings.sync"
const SCHEMA := "content-settings-sync/1"
const MAX_ATTEMPTS := 4
const _Settings := preload("gs_cloud_content_settings.gd")

## A pull replaced layers; [param scopes] names them.
signal pulled(scopes: PackedStringArray)
## A push finished: [param pending] edits are still queued.
signal pushed(pending: int)

var resolver: GSCloudSettingsResolver
var transport: Callable = Callable()
var cache_path: String = "user://gs_cloud/content-settings.json"
## The device class this build reads and writes beside the `all` row: desktop, web or mobile.
var platform: String = "desktop"

var _known: Dictionary = {}
var _pending: Dictionary = {}
var _local: Dictionary = {}
var _busy := false


func _init(p_resolver: GSCloudSettingsResolver = null) -> void:
	resolver = p_resolver if p_resolver != null else GSCloudSettingsResolver.new()


## Edits not yet on the server.
func pending_count() -> int:
	return _pending.size()


## Whether [param scope] is one the account holds.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func is_synced_scope(scope: String) -> bool:
	if scope == "global" or scope.begins_with("game:"):
		return _Settings.valid_scope(scope)
	return scope.begins_with("server:") and scope.substr(7).is_valid_int() and _Settings.valid_scope(scope)


## The wire form of a scope, `{kind, id}`; empty for one that stays on the device.
static func wire_scope(scope: String) -> Dictionary:
	if not is_synced_scope(scope):
		return {}
	if scope == "global":
		return {"kind": "global", "id": ""}
	var colon := scope.find(":")
	return {"kind": scope.left(colon), "id": scope.substr(colon + 1)}


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func scope_of(wire: Variant) -> String:
	if not (wire is Dictionary):
		return ""
	var kind := str((wire as Dictionary).get("kind", ""))
	return "global" if kind == "global" else "%s:%s" % [kind, str((wire as Dictionary).get("id", ""))]


## Changes the player's layer for [param scope] by [param patch] (field to value, null to unset) and queues the push. The layer is
## changed and saved at once; [method flush] sends it. A bad field refuses the whole patch.
func edit(scope: String, patch: Dictionary) -> GSResult:
	if not _Settings.valid_scope(scope):
		return GSResult.fail(GSError.CODE_INVALID, "'%s' is not a settings scope." % scope.left(64))
	var layer := resolver.player_layer(scope)
	var set_fields := {}
	for f: String in patch:
		if patch[f] == null:
			layer.erase(f)
		else:
			layer[f] = patch[f]
			set_fields[f] = patch[f]
	var clean := _Settings.sanitize(layer, scope)
	if not clean.ok:
		return clean
	var put := resolver.set_player(scope, clean.value)
	if not put.ok:
		return put
	if is_synced_scope(scope):
		for f: String in patch:
			var row := _row_for(scope, f)
			var entry: Dictionary = _pending.get(_key(scope, row), {"scope": scope, "platform": row, "patch": {}, "replace": false})
			(entry["patch"] as Dictionary)[f] = clean.value[f] if clean.value.has(f) else null
			_pending[_key(scope, row)] = entry
	else:
		_local[scope] = clean.value
	return _save()


## Drops the player's layer for [param scope] (it inherits again) and queues the delete.
func reset(scope: String) -> GSResult:
	if not _Settings.valid_scope(scope):
		return GSResult.fail(GSError.CODE_INVALID, "'%s' is not a settings scope." % scope.left(64))
	resolver.clear_player(scope)
	_local.erase(scope)
	if is_synced_scope(scope):
		for row: String in ["all", platform]:
			_pending[_key(scope, row)] = {"scope": scope, "platform": row, "patch": {}, "replace": true}
	return _save()


## Reads the cache, then puts the queued edits back over it. A missing file is a fresh install.
func load_cache() -> GSResult:
	if not FileAccess.file_exists(cache_path):
		return GSResult.success(null)
	var read := GSPaths.read_json(cache_path)
	if not read.ok:
		return read
	var doc: Variant = read.value
	if not (doc is Dictionary) or str((doc as Dictionary).get("schema", "")) != SCHEMA:
		return GSResult.fail(GSError.CODE_VERSION, "Not a %s document." % SCHEMA)
	var d := doc as Dictionary
	_known = _dict(d.get("known"))
	_pending = _dict(d.get("pending"))
	_local = _dict(d.get("local"))
	_rebuild_all()
	return GSResult.success(null)


## Sends every queued edit, then pulls. Offline is success with the edits kept (see [method pending_count]); a missing sign-in is [code]CODE_AUTH[/code], also kept.
func sync() -> GSResult:
	var sent := await flush()
	if not sent.ok:
		return sent
	return await pull()


## Reads the account's rows and makes them the player's layers, with queued edits laid back on top.
func pull() -> GSResult:
	if not transport.is_valid():
		return GSResult.fail(GSError.CODE_STATE, "No settings transport.")
	var got: GSResult = await transport.call(HTTPClient.METHOD_GET, null)
	if not got.ok:
		return _soften(got)
	var rows: Variant = (got.value as Dictionary).get("rows", []) if got.value is Dictionary else []
	if not (rows is Array):
		return GSResult.fail(GSError.CODE_PARSE, "Settings reply has no rows.")
	_known = {}
	for r: Variant in rows:
		if r is Dictionary:
			_take_row(r as Dictionary)
	var touched := _rebuild_all()
	_save()
	pulled.emit(touched)
	return GSResult.success(touched)


## Pushes the queued edits one layer at a time. Succeeds when the queue is empty or the network is down (it stays queued).
func flush() -> GSResult:
	if _busy:
		return GSResult.success(pending_count())
	if _pending.is_empty():
		return GSResult.success(0)
	if not transport.is_valid():
		return GSResult.fail(GSError.CODE_STATE, "No settings transport.")
	_busy = true
	var outcome := GSResult.success(0)
	for key: String in _pending.keys():
		var one := await _push_one(key)
		if not one.ok:
			outcome = _soften(one)
			var st: int = one.error.http_status
			if st == 0 or st >= 500 or st == 401 or st == 429:
				break
	_busy = false
	_rebuild_all()
	_save()
	pushed.emit(_pending.size())
	if outcome.ok:
		return GSResult.success(_pending.size())
	return outcome


func _push_one(key: String) -> GSResult:
	for _attempt in MAX_ATTEMPTS:
		var p: Dictionary = _pending[key]
		var known: Dictionary = _known.get(key, {"version": 0, "value": {}})
		var base: Dictionary = {} if bool(p["replace"]) else (known["value"] as Dictionary).duplicate()
		for f: String in (p["patch"] as Dictionary):
			if p["patch"][f] == null:
				base.erase(f)
			else:
				base[f] = p["patch"][f]
		var scope := {"scope": wire_scope(str(p["scope"])), "platform": str(p["platform"])}
		var res: GSResult
		if base.is_empty():
			if int(known["version"]) == 0:
				_pending.erase(key)
				return GSResult.success(null)
			scope["version"] = int(known["version"])
			res = await transport.call(HTTPClient.METHOD_DELETE, scope)
		else:
			scope["version"] = int(known["version"])
			base["schema"] = _Settings.SCHEMA
			scope["value"] = base
			res = await transport.call(HTTPClient.METHOD_PUT, scope)
		if res.ok:
			var row: Variant = (res.value as Dictionary).get("row") if res.value is Dictionary else null
			if row is Dictionary:
				_take_row(row as Dictionary)
			else:
				_known.erase(key)
			_pending.erase(key)
			return GSResult.success(null)
		if res.error.http_status == 409:
			var cur := _current(res.error)
			if cur.has("version"):
				_take_row(cur)
			else:
				_known.erase(key)
			GSLog.info(CHANNEL, "stale version, re-merging", {"layer": key})
			continue
		if res.error.http_status >= 400 and res.error.http_status < 500 and res.error.http_status != 401 and res.error.http_status != 429:
			GSLog.warn(CHANNEL, "edit refused, dropped", {"layer": key, "status": res.error.http_status, "detail": res.error.detail.left(120)})
			_pending.erase(key)
		return res
	return GSResult.fail(GSError.CODE_CONFLICT, "Settings kept changing on another device; they will be retried.")


## Offline or signed out is not a failure for the caller: the edits stay queued.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _soften(res: GSResult) -> GSResult:
	var s := res.error.http_status
	if res.error.code in [GSError.CODE_NETWORK, GSError.CODE_TIMEOUT] or s == 0 or s >= 500 or s == 429:
		GSLog.info(CHANNEL, "offline, edits stay queued", {"pending": _pending.size()})
		return GSResult.success(_pending.size())
	return res


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _take_row(r: Dictionary) -> void:
	var scope := scope_of(r.get("scope"))
	var row := str(r.get("platform", "all"))
	if scope == "" or not r.get("value") is Dictionary:
		return
	var clean := _Settings.sanitize(r["value"], scope)
	_known[_key(scope, row)] = {"scope": scope, "platform": row, "version": int(r.get("version", 0)), "value": clean.value if clean.ok else {}}


func _current(err: GSError) -> Dictionary:
	var parsed: Variant = JSON.parse_string(err.detail)
	if not (parsed is Dictionary):
		return {}
	var e: Variant = (parsed as Dictionary).get("error")
	var details: Variant = (e as Dictionary).get("details") if e is Dictionary else null
	var cur: Variant = (details as Dictionary).get("current") if details is Dictionary else null
	return cur if cur is Dictionary else {}


## The row an edit of [param field] goes to: the device-class row when it already sets the field, else `all`.
func _row_for(scope: String, field: String) -> String:
	var dev: Dictionary = _known.get(_key(scope, platform), {})
	if platform != "all" and (dev.get("value", {}) as Dictionary).has(field):
		return platform
	return "all"


## Known rows (all, then this device's class over it) with queued edits on top; scopes the account no longer holds are cleared.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _rebuild_all() -> PackedStringArray:
	var scopes := {}
	for k: String in _known:
		scopes[str(_known[k]["scope"])] = true
	for k: String in _pending:
		scopes[str(_pending[k]["scope"])] = true
	var held := resolver.to_dict()
	for scope: String in _held_scopes(held):
		if is_synced_scope(scope):
			scopes[scope] = true
	var out := PackedStringArray()
	for scope: String in scopes:
		var layer := {}
		for row: String in ["all", platform]:
			layer.merge((_known.get(_key(scope, row), {}) as Dictionary).get("value", {}), true)
		for row: String in ["all", platform]:
			var p: Dictionary = _pending.get(_key(scope, row), {})
			if p.is_empty():
				continue
			if bool(p["replace"]):
				layer = {}
			for f: String in (p["patch"] as Dictionary):
				if p["patch"][f] == null:
					layer.erase(f)
				else:
					layer[f] = p["patch"][f]
		var clean := _Settings.sanitize(layer, scope)
		if clean.ok and resolver.set_player(scope, clean.value).ok:
			out.append(scope)
	for scope: String in _local:
		resolver.set_player(scope, _local[scope])
	return out


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _held_scopes(doc: Dictionary) -> PackedStringArray:
	var out := PackedStringArray(["global"])
	for id: String in (doc.get("games", {}) as Dictionary):
		out.append("game:" + id)
	for id: String in (doc.get("servers", {}) as Dictionary):
		out.append("server:" + id)
	return out


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _key(scope: String, row: String) -> String:
	return "%s|%s" % [scope, row]


static func _dict(v: Variant) -> Dictionary:
	return (v as Dictionary).duplicate(true) if v is Dictionary else {}


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _save() -> GSResult:
	var doc := {"schema": SCHEMA, "known": _known, "pending": _pending, "local": _local}
	var wrote := GSPaths.write_json(cache_path, doc, false)
	if wrote.ok:
		GSWeb.sync_filesystem()
	else:
		GSLog.warn(CHANNEL, "settings cache not saved", {"error": wrote.error.message})
	return wrote
