class_name GSCloudContentStorage
extends RefCounted

## The player's content-storage state in one place: the settings layers and their account sync, which scopes a downloaded pack
## counts against, the quota check before a download, and the usage rows a Downloads and storage screen shows. [GSCloudClient] owns one
## ([member GSCloudClient.content]); a game sets the context with [method set_context] and a screen reads [method rows].

const CHANNEL := "cloud.storage"
const MAX_SCOPES := 32

## Rows, settings or the sync state changed.
signal changed

var resolver := GSCloudSettingsResolver.new()
var sync: GSCloudSettingsSync = null
var store: GSCloudStore = null
var config: GSCloudConfig = null

## The slug of the game being played and the server being joined (`server:<id>` or `server:addr:<host:port>` as a scope id); either may be empty.
var game := ""
var server := ""


func _init(p_store: GSCloudStore = null, p_config: GSCloudConfig = null) -> void:
	store = p_store
	config = p_config
	sync = GSCloudSettingsSync.new(resolver)
	sync.platform = "web" if GSPlatform.is_web() else ("mobile" if GSPlatform.is_mobile() else "desktop")


## Gives the storage its [param p_store] and [param p_config], then reads the saved settings. Used by the client's start().
func attach(p_store: GSCloudStore, p_config: GSCloudConfig) -> void:
	store = p_store
	config = p_config
	open()


## Notes [param manifest] as held for the current game and server, and as one to sweep when the player does not keep downloads.
func record(manifest: GSCloudManifest) -> void:
	if store != null:
		store.record_pack(manifest, scopes_for(manifest), keep())


## Sets the platform layer from the config and reads the saved player layers. Never fails the start: a damaged file is logged and the defaults apply.
func open() -> GSResult:
	if config != null:
		resolver.set_platform(config.platform_settings())
	var loaded := sync.load_cache()
	if not loaded.ok:
		GSLog.warn(CHANNEL, "saved settings not read", {"error": loaded.error.message})
	return loaded


## Names the game and server the player is in, so downloads count against them and their settings apply. [param server_id] is the TMC server id,
## [param server_addr] the `host:port` of one the account does not know (it stays on the device).
func set_context(game_slug: String, server_id: String = "", server_addr: String = "") -> void:
	game = slug_of(game_slug)
	server = ""
	if server_id != "":
		server = server_id
	elif server_addr != "":
		server = "addr:" + server_addr
	changed.emit()


## A settings slug from free text: lowercase, anything but a-z, 0-9 and "-" turned into "-". "" stays "".
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func slug_of(text: String) -> String:
	var out := ""
	for c in text.to_lower():
		out += c if (c >= "a" and c <= "z") or (c >= "0" and c <= "9") else "-"
	return out.left(64).trim_prefix("-").trim_suffix("-")


## The scopes a pack counts against: the game it belongs to (the context's, else the manifest's) and the server joined.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func scopes_for(manifest: GSCloudManifest) -> PackedStringArray:
	var out := PackedStringArray()
	var g := game if game != "" else slug_of(str(manifest.metadata.get("game", manifest.content_id)))
	if g != "":
		out.append("game:" + g)
	if server != "":
		out.append("server:" + server)
	return out


## "Keep after restart" for what is downloading now.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func keep() -> bool:
	return bool(resolver.value("keep_after_restart", game, server))


## Makes room under every scope's limit for [param incoming] bytes of [param manifest], evicting each scope's oldest packs first (never one in
## [param protect]). [param foreground] false is a background download, which stops at the limit instead. Fails [constant GSError.CODE_QUOTA]
## with `context.actions` and the scope named.
func make_room(manifest: GSCloudManifest, incoming: int, protect: PackedStringArray = PackedStringArray(), foreground: bool = true) -> GSResult:
	if store == null or incoming <= 0:
		return GSResult.success(null)
	for scope in scopes_for(manifest):
		var quota := quota_of(scope)
		var made := GSCloudScopeQuota.make_room(store, scope, quota, incoming, protect, foreground)
		if not made.ok:
			return made
	# The resolver's answer, so a limit nobody set falls back to the platform default (0 is unlimited). The build's own ceiling
	# is the store's to enforce (it evicts, and refuses only on measured free space), so it is not refused here unless the player set it.
	var cap := resolver.global_quota_bytes()
	if config != null and cap == config.effective_cache_bytes() and int(resolver.player_layer("global").get("quota_bytes", 0)) != cap:
		cap = 0
	if cap > 0 and store.total_bytes() + incoming > cap:
		var err := GSError.make(GSError.CODE_QUOTA, "Not enough room under your overall storage limit of %s." % GSPaths.format_bytes(cap), "held %s, incoming %s" % [GSPaths.format_bytes(store.total_bytes()), GSPaths.format_bytes(incoming)])
		err.context = {"scope": "global", "needed": store.total_bytes() + incoming - cap, "limit": cap, "actions": GSCloudScopeQuota.ACTIONS}
		return GSResult.failure(err)
	return GSResult.success(null)


## The limit for [param scope]: the global one is the player's overall ceiling, a game or server scope its own `quota_bytes`. 0 is unlimited.
func quota_of(scope: String) -> int:
	if scope == "global":
		return resolver.global_quota_bytes()
	return int(effective_of(scope)["values"]["quota_bytes"])


## `{values, sources, hint_refused}` as it applies when playing in [param scope].
func effective_of(scope: String) -> Dictionary:
	if scope.begins_with("game:"):
		return resolver.effective(scope.substr(5), "")
	if scope.begins_with("server:"):
		return resolver.effective(game, scope.substr(7))
	return resolver.effective("", "")


## One row per scope worth showing, global first then the context's game and server, then the rest by size:
## `{scope, kind, id, bytes, quota, ratio, packs, policy, keep, hint_refused, current}`. `ratio` is -1 when there is no limit.
func rows() -> Array[Dictionary]:
	var inv := store.inventory() if store != null else []
	var bytes := {}
	var counts := {}
	for p in inv:
		for sc: String in (p.get("scopes", {}) as Dictionary):
			bytes[sc] = int(bytes.get(sc, 0)) + int(p["bytes"])
			counts[sc] = int(counts.get(sc, 0)) + 1
	var names := {"global": true}
	for sc: String in bytes:
		names[sc] = true
	var held := resolver.to_dict()
	for id: String in (held["games"] as Dictionary):
		names["game:" + id] = true
	for id: String in (held["servers"] as Dictionary):
		names["server:" + id] = true
	if game != "":
		names["game:" + game] = true
	if server != "":
		names["server:" + server] = true
	bytes["global"] = store.total_bytes() if store != null else 0
	counts["global"] = inv.size()
	var out: Array[Dictionary] = []
	for sc: String in names:
		var eff := effective_of(sc)
		var quota := quota_of(sc)
		var colon := sc.find(":")
		var used := int(bytes.get(sc, 0))
		out.append({
			"scope": sc, "kind": sc if colon < 0 else sc.left(colon), "id": "" if colon < 0 else sc.substr(colon + 1),
			"bytes": used, "quota": quota, "ratio": (float(used) / float(quota)) if quota > 0 else -1.0,
			"packs": int(counts.get(sc, 0)), "policy": str(eff["values"]["policy"]), "keep": bool(eff["values"]["keep_after_restart"]),
			"hint_refused": eff["hint_refused"], "current": sc == "game:" + game or sc == "server:" + server,
		})
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		var ra := _rank(a)
		var rb := _rank(b)
		return ra < rb if ra != rb else int(a["bytes"]) > int(b["bytes"]))
	return out


func _rank(row: Dictionary) -> int:
	if row["scope"] == "global":
		return 0
	return 1 if bool(row["current"]) else 2


## The packs [param scope] holds, newest first (the entries of [method GSCloudStore.inventory]).
func packs_in(scope: String) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	if store == null:
		return out
	for p in store.inventory():
		if scope == "global" or (p.get("scopes", {}) as Dictionary).has(scope):
			out.append(p)
	return out


## Sets one field of the player's layer for [param scope] (null returns it to inheriting) and starts the push. The layer changes at once.
func set_field(scope: String, field: String, value: Variant) -> GSResult:
	var done := sync.edit(scope, {field: value})
	if done.ok:
		if field == "keep_after_restart" and value == true and store != null:
			store.keep_ephemeral()
		changed.emit()
	return done


## Returns [param scope] to inheriting every field.
func reset_scope(scope: String) -> GSResult:
	var done := sync.reset(scope)
	if done.ok:
		changed.emit()
	return done


## Sends queued edits and pulls the account's. Offline succeeds with the edits kept.
func sync_now() -> GSResult:
	var res := await sync.sync()
	changed.emit()
	return res


## Drops what [param scope] holds: its packs go unless pinned, in use or held by another scope. Succeeds with `{freed, evicted, kept}`.
## `global` clears every pack that is not pinned or in use ([method GSCloudStore.clear_unpinned]).
func clear_scope(scope: String, protect: PackedStringArray = PackedStringArray()) -> GSResult:
	if store == null:
		return GSResult.fail(GSError.CODE_STATE, "No cache open.")
	var res: GSResult
	if scope == "global":
		var cleared := store.clear_unpinned()
		res = cleared if not cleared.ok else GSResult.success({"freed": int(cleared.value), "evicted": [], "kept": 0})
	else:
		res = GSCloudScopeQuota.release(store, scope, protect)
	if res.ok:
		changed.emit()
	return res


## Removes one pack. Refused ([constant GSError.CODE_STATE]) while it is mounted in this process.
func delete_pack(id: String, version: String) -> GSResult:
	var res := store.delete(id, version)
	if res.ok:
		changed.emit()
	return res
