extends Node

## Exercises per-scope storage limits and "keep after restart": oldest-first eviction inside a scope with objects shared across scopes, pinned and in-use content kept,
## the player-facing refusal, the background no-evict rule, and the ephemeral sweep across a simulated close and reopen. No network. Run: res://examples/content_quota_selftest.tscn

const WORK := "user://gs_cloud_content_quota_test"
const OBJ := 1024
const CHECKS := 42

var _passed := 0
var _failed := 0
var _seed := 100


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	print("gs-cloud content quota self-test")
	GSPaths.remove_tree(WORK)
	await _lru()
	await _protected()
	await _refusal()
	await _shared()
	await _ephemeral()
	await _pin_wins()
	await _caps()
	print("content quota: %d passed, %d failed" % [_passed, _failed])
	get_tree().quit(1 if _failed > 0 or _passed != CHECKS else 0)


func _lru() -> void:
	var s := await _open("lru")
	var now := int(Time.get_unix_time_from_system())
	var ha := _put(s)
	var hb := _put(s)
	var hc := _put(s)
	s.packs.record(_manifest("a", [ha]), now - 300, PackedStringArray(["game:g"]))
	s.packs.record(_manifest("b", [hb]), now - 200, PackedStringArray(["game:g"]))
	s.packs.record(_manifest("c", [hc]), now - 100, PackedStringArray(["game:g"]))
	_check(GSCloudScopeQuota.usage(s, "game:g") == 3 * OBJ, "usage sums the scope's packs")
	_check(GSCloudScopeQuota.usage(s, "game:none") == 0, "an unknown scope holds nothing")
	var free := GSCloudScopeQuota.make_room(s, "game:g", 0, 99 * OBJ)
	_check(free.ok and (free.value["evicted"] as Array).is_empty(), "0 is unlimited, nothing is evicted")
	var fits := GSCloudScopeQuota.make_room(s, "game:g", 4 * OBJ, OBJ)
	_check(fits.ok and (fits.value["evicted"] as Array).is_empty(), "under the quota nothing goes")
	var r := GSCloudScopeQuota.make_room(s, "game:g", 3 * OBJ, OBJ)
	_check(r.ok and r.value["evicted"] == ["a@1"], "the least recently used pack goes first", str(r))
	_check(not s.has(ha) and s.has(hb) and s.has(hc), "only its object was deleted")
	s.packs.touch_scope("b@1", "game:g", now)
	var r2 := GSCloudScopeQuota.make_room(s, "game:g", 2 * OBJ, OBJ)
	_check(r2.ok and r2.value["evicted"] == ["c@1"], "using a pack moves it to the back")
	var r3 := GSCloudScopeQuota.make_room(s, "game:g", 3 * OBJ, 3 * OBJ)
	_check(r3.ok and (r3.value["evicted"] as Array).size() == 1, "evicts only as many as the need")
	s.close()


func _protected() -> void:
	var s := await _open("prot")
	var now := int(Time.get_unix_time_from_system())
	var hp := _put(s)
	var hu := _put(s)
	var hs := _put(s)
	var hj := _put(s)
	var hx := _put(s)
	var sc := PackedStringArray(["game:g"])
	s.packs.record(_manifest("pinned", [hp]), now - 500, sc)
	s.packs.record(_manifest("inuse", [hu]), now - 400, sc)
	s.packs.record(_manifest("session", [hs]), now - 300, sc)
	s.packs.record(_manifest("join", [hj]), now - 200, sc)
	s.packs.record(_manifest("plain", [hx]), now - 100, sc)
	s.set_pinned("pinned", true)
	s.in_use_fn = func(key: String) -> bool: return key == "inuse@1"
	s._session_keys["session@1"] = true
	var r := GSCloudScopeQuota.make_room(s, "game:g", 5 * OBJ, OBJ, PackedStringArray(["join@1"]))
	_check(r.ok and r.value["evicted"] == ["plain@1"], "pinned, in-use, in-session and joining packs are skipped", str(r))
	_check(s.has(hp) and s.has(hu) and s.has(hs) and s.has(hj) and not s.has(hx), "only the free pack's object was deleted")
	var again := GSCloudScopeQuota.make_room(s, "game:g", 4 * OBJ, OBJ, PackedStringArray(["join@1"]))
	_check(not again.ok and again.code() == GSError.CODE_QUOTA, "nothing droppable left is a quota failure")
	s.close()


func _refusal() -> void:
	var s := await _open("refuse")
	var now := int(Time.get_unix_time_from_system())
	var hp := _put(s)
	var hu := _put(s)
	var hf := _put(s)
	var sc := PackedStringArray(["server:s1"])
	s.packs.record(_manifest("pinned", [hp]), now - 30, sc)
	s.packs.record(_manifest("busy", [hu]), now - 20, sc)
	s.packs.record(_manifest("free", [hf]), now - 10, sc)
	s.set_pinned("pinned", true)
	s.in_use_fn = func(key: String) -> bool: return key == "busy@1"
	var r := GSCloudScopeQuota.make_room(s, "server:s1", 3 * OBJ, 2 * OBJ)
	_check(not r.ok and r.code() == GSError.CODE_QUOTA, "too little droppable is refused with CODE_QUOTA")
	_check(s.has(hf) and s.packs.records.has("free@1"), "a refusal drops nothing")
	var m: String = r.error.message
	_check(m.contains("server:s1") and m.contains("pinned") and m.contains("in use"), "the message names the scope, pinned and in use")
	_check(m.contains(GSPaths.format_bytes(2 * OBJ)), "the message says how much more is needed")
	var d: String = r.error.detail
	_check(d.contains(GSPaths.format_bytes(3 * OBJ)) and d.contains("Settings"), "the detail names the limit and where to change it")
	var ctx: Dictionary = r.error.context
	_check(int(ctx["pinned_bytes"]) == OBJ and int(ctx["in_use_bytes"]) == OBJ and int(ctx["needed"]) == 2 * OBJ and int(ctx["limit"]) == 3 * OBJ, "the context carries the counts")
	var ids: Array = []
	for a: Dictionary in ctx["actions"]:
		ids.append(a["id"])
	_check(ids == ["raise_limit", "manage_storage", "clear_downloaded"], "the three actions are offered")
	var bg := GSCloudScopeQuota.make_room(s, "server:s1", 3 * OBJ, OBJ, PackedStringArray(), false)
	_check(not bg.ok and s.has(hf), "allow_evict false never evicts (background policy)")
	s.close()


func _shared() -> void:
	var s := await _open("shared")
	var now := int(Time.get_unix_time_from_system())
	var common := _put(s)
	var ga := _put(s)
	var gb := _put(s)
	s.packs.record(_manifest("a", [common, ga]), now - 100, PackedStringArray(["game:one"]))
	s.packs.record(_manifest("b", [common, gb]), now - 50, PackedStringArray(["game:two"]))
	s.packs.record(_manifest("a", [common, ga]), now - 10, PackedStringArray(["game:two"]))
	var r := GSCloudScopeQuota.make_room(s, "game:one", OBJ, OBJ)
	_check(r.ok and r.value["evicted"] == ["a@1"], "game one drops its pack")
	_check(s.has(ga) and s.has(common) and s.packs.records.has("a@1"), "the pack stays: game two still claims it")
	_check(not (s.packs.records["a@1"]["scopes"] as Dictionary).has("game:one"), "game one's claim is gone")
	_check(int(r.value["freed"]) == 0, "nothing was freed on disk")
	var r2 := GSCloudScopeQuota.make_room(s, "game:two", 2 * OBJ, 2 * OBJ)
	_check(r2.ok and (r2.value["evicted"] as Array).size() >= 1, "game two evicting its oldest")
	_check(s.has(common) or not s.packs.records.has("b@1"), "a shared object goes only with its last pack")
	_check(not s.packs.records.has("a@1") or s.has(ga), "no record points at a deleted object")
	s.close()


func _ephemeral() -> void:
	var s := await _open("eph")
	var now := int(Time.get_unix_time_from_system())
	var shared := _put(s)
	var own := _put(s)
	var kept := _put(s)
	var sc := PackedStringArray(["game:g"])
	s.packs.record(_manifest("temp", [shared, own]), now, sc, false)
	s.packs.record(_manifest("perm", [shared, kept]), now, sc, true)
	_check(bool(s.packs.records["temp@1"]["ephemeral"]) and not bool(s.packs.records["perm@1"]["ephemeral"]), "a keep-off download is ephemeral")
	s.packs.record(_manifest("perm", [shared, kept]), now, sc, false)
	_check(not bool(s.packs.records["perm@1"]["ephemeral"]), "a kept pack is not made ephemeral later")
	s.packs.record(_manifest("temp", [shared, own]), now, sc, true)
	_check(not bool(s.packs.records["temp@1"]["ephemeral"]), "keeping clears the flag")
	s.packs.record(_manifest("temp", [shared, own]), now, sc, false)
	_check(not bool(s.packs.records["temp@1"]["ephemeral"]), "keep off does not re-flag an existing pack")
	var gone := _put(s)
	var gone2 := _put(s)
	s.packs.record(_manifest("gone", [shared, gone]), now, sc, false)
	s.packs.record(_manifest("gone2", [gone2]), now, sc, false)
	s.flush_index()
	s.close()
	var again := await _open("eph")
	_check(not again.packs.records.has("gone@1") and not again.packs.records.has("gone2@1"), "the next start sweeps ephemeral packs")
	_check(not again.has(gone) and not again.has(gone2), "their objects are deleted")
	_check(again.has(shared) and again.has(own) and again.has(kept), "objects kept packs need stay")
	_check(again.packs.records.has("temp@1") and again.packs.records.has("perm@1"), "kept packs stay")
	var h := _put(again)
	again.record_pack(_manifest("late", [h]), PackedStringArray(["game:g"]), false)
	_check(bool(again.packs.records["late@1"]["ephemeral"]) and again.keep_ephemeral() == 1, "keep_ephemeral rescues what is held")
	again.close()
	var third := await _open("eph")
	_check(third.packs.records.has("late@1") and third.has(h), "a rescued pack survives the next start")
	var off := _put(third)
	third.record_pack(_manifest("off", [off]), PackedStringArray(), false)
	third.close()
	var cfg := GSCloudConfig.new()
	cfg.cache_dir = WORK.path_join("eph")
	cfg.cache_bytes = 0
	cfg.sweep_ephemeral_on_open = false
	var kept_open := GSCloudStore.new(cfg)
	await kept_open.open()
	_check(kept_open.packs.records.has("off@1"), "the sweep can be turned off")
	kept_open.close()


func _pin_wins() -> void:
	var s := await _open("pin")
	var now := int(Time.get_unix_time_from_system())
	var h := _put(s)
	var sh := _put(s)
	s.packs.record(_manifest("pinned", [h, sh]), now, PackedStringArray(["game:g"]), false)
	s.packs.record(_manifest("other", [sh]), now, PackedStringArray(["game:g"]), true)
	s.set_pinned("pinned", true)
	s.close()
	var again := await _open("pin")
	_check(again.packs.records.has("pinned@1") and again.has(h), "a pinned pack is not swept")
	_check(not bool(again.packs.records["pinned@1"]["ephemeral"]), "pinning it clears the flag for good")
	again.close()


func _caps() -> void:
	var cfg := GSCloudConfig.new()
	cfg.cache_dir = WORK.path_join("caps")
	cfg.cache_bytes = 0
	cfg.max_pinned_games = 2
	var s := GSCloudStore.new(cfg)
	await s.open()
	var now := int(Time.get_unix_time_from_system())
	for g: String in ["a", "b", "c"]:
		s.packs.record(_manifest(g, [_put(s)]), now)
	_check(s.set_game_pinned("a", true).ok and s.set_game_pinned("b", true).ok, "pins up to the cap")
	_check(not s.set_game_pinned("c", true).ok, "one past the cap is refused")
	s.close()
	cfg.max_pinned_games = 0
	var open_cap := GSCloudStore.new(cfg)
	await open_cap.open()
	_check(open_cap.set_game_pinned("c", true).ok, "0 lifts the cap")
	open_cap.close()


func _open(sub: String) -> GSCloudStore:
	var cfg := GSCloudConfig.new()
	cfg.cache_dir = WORK.path_join(sub)
	cfg.cache_bytes = 0
	var store := GSCloudStore.new(cfg)
	var opened: GSResult = await store.open()
	if not opened.ok:
		print("FAILED opening store %s: %s" % [sub, str(opened.error)])
		get_tree().quit(1)
	return store


func _put(store: GSCloudStore) -> String:
	_seed += 1
	var b := PackedByteArray()
	b.resize(OBJ)
	for i in range(OBJ):
		b[i] = (_seed * 7 + i) % 251
	var h := GSHash.sha256_bytes(b)
	store.put_bytes(b, h)
	return h


func _manifest(id: String, hashes: Array) -> GSCloudManifest:
	var m := GSCloudManifest.new()
	m.content_id = id
	m.version = "1"
	m.metadata = {"kind": "game"}
	for h in hashes:
		var f := GSCloudFile.new()
		f.path = "f_%s" % str(h).substr(0, 8)
		f.sha256 = h
		f.size = OBJ
		m.files.append(f)
	return m


func _check(cond: bool, label: String, detail: String = "") -> void:
	if cond:
		_passed += 1
	else:
		_failed += 1
		print("  FAIL: ", label, " ", detail)
