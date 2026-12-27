class_name GSCloudItemSettings
extends RefCounted

## Workshop item settings on top of gs-core's [GSItemSettings] and [GSItemSettingsStore]: what a game
## gets (player choices with the server operator's override over them) and the account sync.
##
## Every call takes the game as [method game_key]'s form or anything it accepts. The device store is
## [code]user://[/code], so a listen or solo host's child process on the same machine reads it too.
## Depends on no menu, so a game may call it directly.

const CHANNEL := "gs.cloud.item_settings"
const API_PATH := "/api/app/v1/workshop/settings"
const CONFLICT_TRIES := 3

## game key -> content_id -> {enabled, values}, set by a server from its operator's config.
static var _overrides: Dictionary = {}


## The key the device store and the account use: the last segment of a game's content id
## (`owner/game-x` and `game-x` are both `game-x`).
static func game_key(game: String) -> String:
	var g := game.strip_edges().trim_suffix("/")
	return g.substr(g.rfind("/") + 1)


## Whether two spellings name one game, also without the `game-` / `mg-` prefix an operator may leave out.
static func same_game(a: String, b: String) -> bool:
	return _short(a) == _short(b)


## Operator overrides: {game: {content_id: {enabled?: bool, values?: {}}}}. Replaces what was set.
static func set_overrides(by_game: Dictionary) -> void:
	_overrides = by_game.duplicate(true)


static func override_for(game: String, content_id: String) -> Dictionary:
	for g: Variant in _overrides:
		if same_game(str(g), game) and _overrides[g] is Dictionary:
			var found: Variant = (_overrides[g] as Dictionary).get(content_id)
			if found is Dictionary:
				return found
	return {}


## [param raw] (a schema from anywhere) as the fields that apply to [param game].
static func fields(raw: Variant, game: String) -> Array[Dictionary]:
	var listed: Array = []
	if raw is Array:
		for f: Variant in (raw as Array):
			if f is Dictionary and (f as Dictionary).get("games") is Array:
				var copy: Dictionary = (f as Dictionary).duplicate()
				copy["games"] = (copy["games"] as Array).map(
					func(g: Variant) -> String: return game_key(str(g))
				)
				listed.append(copy)
			else:
				listed.append(f)
	return GSItemSettings.fields_for(listed, game_key(game))


## What applies: {enabled: bool, values: {name: value}, locked: {enabled: bool, values: [names]}}.
## Field defaults, then the player's device store, then the operator; [code]locked[/code] is what
## the operator decided, so a UI can say so.
static func effective(
	game: String, content_id: String, item_fields: Array[Dictionary], default_enabled: bool,
	path: String = GSItemSettingsStore.PATH
) -> Dictionary:
	var key := game_key(game)
	var mine := GSItemSettingsStore.entry(key, content_id, path)
	var forced := override_for(key, content_id)
	var forced_values: Dictionary = forced.get("values") if forced.get("values") is Dictionary else {}
	var enabled: bool = default_enabled
	if forced.get("enabled") is bool:
		enabled = forced["enabled"]
	elif mine["enabled"] is bool:
		enabled = mine["enabled"]
	var layers: Array[Dictionary] = [mine["values"], forced_values]
	return {
		"enabled": enabled,
		"values": GSItemSettings.resolve(item_fields, layers),
		"locked": {
			"enabled": forced.get("enabled") is bool,
			"values": GSItemSettings.clean(item_fields, forced_values).keys(),
		},
	}


## Whether a subscribed item must not be loaded. [param listed] is the list row's `settings` block,
## which decides only while this device has no choice of its own.
static func is_off(game: String, content_id: String, listed: Variant = null) -> bool:
	var key := game_key(game)
	var forced := override_for(key, content_id)
	if forced.get("enabled") is bool:
		return not forced["enabled"]
	var mine := GSItemSettingsStore.entry(key, content_id)
	if mine["enabled"] is bool:
		return not mine["enabled"]
	if mine["dirty"] or not listed is Dictionary:
		return false
	var theirs: Variant = (listed as Dictionary).get("enabled")
	return theirs is bool and not theirs


## Pulls the account's choices for [param game], then sends the unsent ones. [param send] is
## [code]func(method: int, path: String, body: Variant) -> GSResult[/code] (awaitable), its value the
## response's `data`. A local change is newer than the account's: on 409 it is resent with the
## server's version. What cannot be sent stays queued.
static func sync(game: String, send: Callable, path: String = GSItemSettingsStore.PATH) -> GSResult:
	var key := game_key(game)
	var got: GSResult = await send.call(HTTPClient.METHOD_GET, "%s?game=%s" % [API_PATH, key.uri_encode()], null)
	if not got.ok:
		return got
	var data: Dictionary = got.value if got.value is Dictionary else {}
	var rows: Variant = data.get("items", [])
	if rows is Array:
		for r: Variant in (rows as Array):
			if not r is Dictionary or str((r as Dictionary).get("content_id", "")) == "":
				continue
			var row: Dictionary = r
			var values: Dictionary = row.get("values") if row.get("values") is Dictionary else {}
			GSItemSettingsStore.apply_account(
				key, str(row["content_id"]), values, row.get("enabled"), int(row.get("version", 0)), path,
				row.get("servers", false)
			)
	return await push(key, send, path)


## Sends every unsent change for [param game]. Value: how many are still queued.
static func push(game: String, send: Callable, path: String = GSItemSettingsStore.PATH) -> GSResult:
	var key := game_key(game)
	var queued := 0
	var all := GSItemSettingsStore.entries(key, path)
	for content_id: String in all:
		if not all[content_id]["dirty"]:
			continue
		var sent := false
		for attempt in CONFLICT_TRIES:
			var mine := GSItemSettingsStore.entry(key, content_id, path)
			var body := {
				"game": key, "content_id": content_id, "values": mine["values"],
				"enabled": mine["enabled"], "version": mine["version"],
			}
			# Absent is "unchanged": a device that never had a server list does not reset it.
			if mine["has_servers"]:
				body["servers"] = mine["servers"]
			var res: GSResult = await send.call(HTTPClient.METHOD_POST, API_PATH, body)
			if res.ok:
				var saved: Dictionary = res.value if res.value is Dictionary else {}
				GSItemSettingsStore.mark_synced(
					key, content_id, mine, int(saved.get("version", mine["version"])), path
				)
				sent = true
				break
			var status := res.error.http_status
			if status == 409:
				var version: int = await _server_version(send, key, content_id)
				if version < 0:
					break
				GSItemSettingsStore.mark_synced(key, content_id, {}, version, path)
				continue
			if status == 401 or status == 429 or status == 0 or status >= 500:
				return GSResult.fail(res.error.code, res.error.message, content_id)
			if status == 404 and res.error.detail.contains("not_found"):
				# Not a Workshop item the account can see (a server's own pack): it never will be
				# taken, so the choice stays on this device and is not offered again.
				GSItemSettingsStore.mark_synced(key, content_id, mine, mine["version"], path)
				sent = true
				break
			# 404 and other refusals: the site does not take this item (yet); the choice stays here.
			GSLog.debug(CHANNEL, "setting not taken", {"content": content_id, "status": status})
			break
		if not sent:
			queued += 1
	return GSResult.success(queued)


## The row's version, read again: a 409 carries it, but the error keeps only the head of the body.
static func _server_version(send: Callable, key: String, content_id: String) -> int:
	var got: GSResult = await send.call(HTTPClient.METHOD_GET, "%s?game=%s" % [API_PATH, key.uri_encode()], null)
	if not got.ok or not got.value is Dictionary:
		return -1
	var rows: Variant = (got.value as Dictionary).get("items", [])
	if rows is Array:
		for r: Variant in (rows as Array):
			if r is Dictionary and str((r as Dictionary).get("content_id", "")) == content_id:
				return int((r as Dictionary).get("version", 0))
	return 0


## [method sync] for a caller with nothing to do on failure: what was not sent stays queued.
static func sync_queued(game: String, send: Callable) -> void:
	var done := await sync(game, send)
	if not done.ok:
		GSLog.debug(CHANNEL, "item settings stay queued", {"game": game, "why": done.error.code})


## [method push], the same way.
static func push_queued(game: String, send: Callable) -> void:
	var done := await push(game, send)
	if not done.ok:
		GSLog.debug(CHANNEL, "item settings stay queued", {"game": game, "why": done.error.code})


## The `send` the calls above make their requests with: [param http] against [param base_url] as
## [param token], answering the response's `data`.
static func sender(http: GSHttp, base_url: String, timeout_sec: float, token: String) -> Callable:
	http.base_url = base_url
	http.timeout_sec = timeout_sec
	var headers := {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
	var send := func(method: int, path: String, body: Variant) -> GSResult:
		var res: GSResult
		if method == HTTPClient.METHOD_GET:
			res = await http.get_json(path, headers)
		else:
			res = await http.post_json(path, body, headers)
		if not res.ok:
			return res
		var doc: Variant = res.value
		if doc is Dictionary and (doc as Dictionary).has("ok"):
			doc = (doc as Dictionary).get("data")
		return GSResult.success(doc)
	return send


static func _short(game: String) -> String:
	return game_key(game).trim_prefix("game-").trim_prefix("mg-")
