extends Node

## Exercises settings sync against a fake account: pull, push, a 409 re-merge that keeps the local edit, an offline queue surviving a restart,
## a 401, scopes that stay on the device, server hints, the scopes a download records and the report that carries them. No network.
## Run: res://examples/content_sync_selftest.tscn

const WORK := "user://gs_cloud_content_sync_test"
const CHECKS := 39

var _passed := 0
var _failed := 0

# The fake account: "scope|platform" -> {version, value}.
var _rows := {}
var _online := true
var _signed_in := true
var _calls: Array[String] = []
var _race := Callable()


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	print("gs-cloud content sync self-test")
	GSPaths.remove_tree(WORK)
	await _pull_push()
	await _conflict()
	await _offline()
	await _auth()
	await _local_scopes()
	_hints()
	await _wiring()
	print("content sync: %d passed, %d failed" % [_passed, _failed])
	get_tree().quit(1 if _failed > 0 or _passed != CHECKS else 0)


func _sync(sub: String) -> GSCloudSettingsSync:
	var s := GSCloudSettingsSync.new()
	s.cache_path = WORK.path_join(sub + ".json")
	s.platform = "desktop"
	s.transport = _transport
	return s


func _transport(method: int, body: Variant) -> GSResult:
	await get_tree().process_frame
	_calls.append("%d" % method)
	if not _online:
		return GSResult.failure(GSError.make(GSError.CODE_NETWORK, "down"))
	if not _signed_in:
		return GSResult.failure(GSError.from_http(401))
	if method == HTTPClient.METHOD_GET:
		var rows := []
		for k: String in _rows:
			var parts := k.split("|")
			rows.append({"scope": GSCloudSettingsSync.wire_scope(parts[0]), "platform": parts[1], "version": _rows[k]["version"], "updatedAt": "2026-11-28T00:00:00Z", "value": _rows[k]["value"]})
		return GSResult.success({"schema": "content-settings/1", "rows": rows})
	var d := body as Dictionary
	var key := "%s|%s" % [GSCloudSettingsSync.scope_of(d["scope"]), d["platform"]]
	if _race.is_valid():
		var r := _race
		_race = Callable()
		r.call()
	var held: Dictionary = _rows.get(key, {"version": 0, "value": {}})
	if int(d.get("version", 0)) != int(held["version"]):
		var cur: Variant = null if int(held["version"]) == 0 else {"scope": d["scope"], "platform": d["platform"], "version": held["version"], "value": held["value"]}
		return GSResult.failure(GSError.from_http(409, JSON.stringify({"error": {"code": "stale_version", "details": {"current": cur}}})))
	if method == HTTPClient.METHOD_DELETE:
		_rows.erase(key)
		return GSResult.success({"ok": true})
	_rows[key] = {"version": int(held["version"]) + 1, "value": d["value"]}
	return GSResult.success({"row": {"scope": d["scope"], "platform": d["platform"], "version": _rows[key]["version"], "value": d["value"]}})


func _pull_push() -> void:
	_rows = {"game:7|all": {"version": 3, "value": {"schema": "content-settings/1", "policy": "background"}}}
	var s := _sync("a")
	var pulled := await s.pull()
	_check(pulled.ok, "a pull succeeds", str(pulled))
	_check(s.resolver.value("policy", "7", "") == "background", "the account's row becomes the player's layer")
	var e := s.edit("game:7", {"quota_bytes": 2 * 1024 * 1024 * 1024})
	_check(e.ok and s.pending_count() == 1, "an edit is queued")
	_check(s.resolver.value("quota_bytes", "7", "") == 2 * 1024 * 1024 * 1024, "and applies at once")
	var sent := await s.flush()
	_check(sent.ok and s.pending_count() == 0, "a flush empties the queue", str(sent))
	var held: Dictionary = _rows["game:7|all"]
	_check(int(held["version"]) == 4 and held["value"]["policy"] == "background" and int(held["value"]["quota_bytes"]) == 2 * 1024 * 1024 * 1024, "the push keeps the fields it did not touch and bumps the version")
	await s.edit("game:7", {"quota_bytes": null})
	await s.flush()
	_check(not (_rows["game:7|all"]["value"] as Dictionary).has("quota_bytes"), "unsetting a field removes it on the account")
	await s.reset("game:7")
	await s.flush()
	_check(not _rows.has("game:7|all"), "a reset deletes the row")


func _conflict() -> void:
	_rows = {"global|all": {"version": 1, "value": {"schema": "content-settings/1", "metered": "never"}}}
	var s := _sync("b")
	await s.pull()
	_race = func() -> void: _rows["global|all"] = {"version": 2, "value": {"schema": "content-settings/1", "metered": "never", "keep_after_restart": false}}
	await s.edit("global", {"policy": "on_join"})
	var r := await s.flush()
	var v: Dictionary = _rows["global|all"]["value"]
	_check(r.ok and s.pending_count() == 0, "a 409 is re-merged and pushed", str(r))
	_check(v.get("policy") == "on_join" and v.get("metered") == "never" and v.get("keep_after_restart") == false, "the other device's change and ours both survive")
	_check(int(_rows["global|all"]["version"]) == 3, "the retry used the current version")
	_rows = {}
	var s2 := _sync("b2")
	_race = func() -> void: _rows["game:9|all"] = {"version": 1, "value": {"schema": "content-settings/1", "policy": "lazy"}}
	await s2.edit("game:9", {"quota_bytes": 1024 * 1024})
	var r2 := await s2.flush()
	_check(r2.ok and int(_rows["game:9|all"]["value"]["quota_bytes"]) == 1024 * 1024 and _rows["game:9|all"]["value"]["policy"] == "lazy", "a 409 whose row appeared from nothing is merged too")


func _offline() -> void:
	_rows = {}
	_online = false
	var s := _sync("c")
	await s.edit("game:5", {"policy": "background"})
	var r := await s.sync()
	_check(r.ok and s.pending_count() == 1, "offline is not an error and the edit stays queued", str(r))
	var again := _sync("c")
	_check(again.load_cache().ok and again.pending_count() == 1, "the queue survives a restart")
	_check(again.resolver.value("policy", "5", "") == "background", "and its edit applies on load")
	_online = true
	var r2 := await again.sync()
	_check(r2.ok and again.pending_count() == 0 and _rows.has("game:5|all"), "back online it is sent", str(r2))
	_check(again.resolver.value("policy", "5", "") == "background", "and a pull keeps it")


func _auth() -> void:
	_rows = {}
	_signed_in = false
	var s := _sync("d")
	await s.edit("game:6", {"policy": "on_join"})
	var r := await s.flush()
	_check(not r.ok and r.error.code == GSError.CODE_AUTH, "a missing sign-in is reported as such")
	_check(s.pending_count() == 1 and s.resolver.value("policy", "6", "") == "on_join", "and the edit is kept and applied locally")
	_signed_in = true
	var r2 := await s.flush()
	_check(r2.ok and _rows.has("game:6|all"), "it goes out after signing in")


func _local_scopes() -> void:
	_rows = {}
	_calls.clear()
	var s := _sync("e")
	_check(not GSCloudSettingsSync.is_synced_scope("server:addr:10.0.0.1:27015"), "a server by address is not synced")
	_check(GSCloudSettingsSync.is_synced_scope("server:42") and not GSCloudSettingsSync.is_synced_scope("server:abc"), "only numeric server ids are")
	await s.edit("server:addr:10.0.0.1:27015", {"policy": "lazy"})
	var r := await s.flush()
	_check(r.ok and _calls.is_empty() and s.pending_count() == 0, "a device-only scope sends nothing")
	var again := _sync("e")
	again.load_cache()
	_check(again.resolver.value("policy", "", "addr:10.0.0.1:27015") == "lazy", "but is remembered across a restart")
	_check(GSCloudSettingsSync.scope_of(GSCloudSettingsSync.wire_scope("server:42")) == "server:42", "a scope survives the wire form")


func _hints() -> void:
	var res := GSCloudSettingsResolver.new()
	var a := GSCloudServerHint.apply(res, {"client_content": {"policy": "background", "background_bytes_per_sec": 1000}})
	_check(a.ok and "policy" in a.value["applied"], "a hint is applied", str(a))
	_check(res.value("policy", "g", "s") == "lazy" and "policy" in res.effective("g", "s")["hint_refused"], "a hint asking for more traffic than the default is refused")
	res.set_player("global", {"policy": "lazy"})
	_check(res.value("policy", "g", "s") == "lazy", "the player's own choice outranks it")
	_check(GSCloudServerHint.apply(res, {"client_content": {}}).ok and res.effective("g", "s")["sources"]["policy"] != "hint", "an empty hint clears it")
	_check(not GSCloudServerHint.apply(res, {"client_content": 5}).ok, "a malformed hint is refused")


func _wiring() -> void:
	var cfg := GSCloudConfig.new()
	cfg.cache_dir = WORK.path_join("store")
	cfg.cache_bytes = 0
	var store := GSCloudStore.new(cfg)
	await store.open()
	var c := GSCloudContentStorage.new(store, cfg)
	c.sync.cache_path = WORK.path_join("wiring.json")
	c.set_context("arena", "42", "")
	var m := GSCloudManifest.new()
	m.content_id = "arena_core"
	m.version = "1"
	m.metadata = {"kind": "game", "game": "arena"}
	var b := PackedByteArray()
	b.resize(2048)
	for i in 2048:
		b[i] = i % 251
	var h := GSHash.sha256_bytes(b)
	store.put_bytes(b, h)
	var f := GSCloudFile.new()
	f.path = "a.bin"
	f.sha256 = h
	f.size = 2048
	m.files.append(f)
	_check(c.scopes_for(m) == PackedStringArray(["game:arena", "server:42"]), "a download counts against its game and the joined server")
	store.record_pack(m, c.scopes_for(m), c.keep())
	var rows := c.rows()
	var by := {}
	for r in rows:
		by[r["scope"]] = r
	_check(by.has("game:arena") and by["game:arena"]["bytes"] == 2048 and by.has("server:42") and by.has("global"), "the rows show each scope with its bytes")
	await c.set_field("game:arena", "quota_bytes", 1024)
	var m2 := GSCloudManifest.new()
	m2.content_id = "arena_extra"
	m2.version = "1"
	m2.metadata = {"kind": "game", "game": "arena"}
	var room := c.make_room(m2, 4096, PackedStringArray(), true)
	_check(room.ok or room.error.code == GSError.CODE_QUOTA, "making room answers")
	var big := c.make_room(m2, 99999, PackedStringArray(["arena_core@1"]), true)
	_check(not big.ok and big.error.code == GSError.CODE_QUOTA and (big.error.context["actions"] as Array).size() == 3, "a refusal carries the actions for a screen")
	c.resolver.set_player("game:arena", {})
	var open := c.make_room(m2, 99999, PackedStringArray(), true)
	_check(open.ok, "with no limit anywhere, nothing is refused (0 is unlimited)")
	c.resolver.set_platform({"quota_bytes": 4096})
	var floor_ := c.make_room(m2, 99999, PackedStringArray(["arena_core@1"]), true)
	_check(not floor_.ok and int(floor_.error.context["limit"]) == 4096 and c.resolver.global_quota_bytes() == 4096, "a platform default limit holds although the player set none")
	var rep := GSCloudInventoryReport.body(store.inventory())
	var scopes: Dictionary = (rep["packs"] as Array)[0].get("scopes", {})
	_check(scopes.has("game:arena") and scopes.has("server:42") and not scopes.has("global"), "the inventory report names the scopes, never global")
	var first := c.clear_scope("game:arena")
	_check(first.ok and int(first.value["freed"]) == 0 and store.inventory().size() == 1, "a pack the server scope also holds stays")
	var cleared := c.clear_scope("server:42")
	_check(cleared.ok and int(cleared.value["freed"]) > 0 and store.inventory().is_empty(), "the last scope's claim frees it")
	store.close()


func _check(cond: bool, label: String, detail: String = "") -> void:
	if cond:
		_passed += 1
	else:
		_failed += 1
		print("  FAIL: ", label, " ", detail)
