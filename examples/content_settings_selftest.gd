extends Node

## Exercises the content settings: the six-layer resolver (first layer that sets a field wins, unset inherits), what a server hint may and may not change,
## size units and loud refusals, the fetch decision, persistence, and the config keys. No network. Run: res://examples/content_settings_selftest.tscn

const CHECKS := 59
const FILE := "user://gs_cloud_content_settings_test.json"

var _passed := 0
var _failed := 0


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	print("gs-cloud content settings self-test")
	_defaults_and_layers()
	_inheritance()
	_hints()
	_scopes_and_refusals()
	_fetch_decision()
	_persistence()
	_config_keys()
	print("content settings: %d passed, %d failed" % [_passed, _failed])
	get_tree().quit(1 if _failed > 0 or _passed != CHECKS else 0)


func _defaults_and_layers() -> void:
	var r := GSCloudSettingsResolver.new()
	var e := r.effective("fc", "s1")
	var v: Dictionary = e["values"]
	_check(v["policy"] == "lazy" and bool(v["keep_after_restart"]) and int(v["quota_bytes"]) == 0, "schema defaults apply with nothing set")
	_check(v["background_while_playing"] == "pause" and v["metered"] == "ask" and int(v["background_bytes_per_sec"]) == 0, "the other defaults")
	_check((e["sources"] as Dictionary)["policy"] == "platform", "the source is named: platform")
	r.set_platform({"policy": "on_join"})
	_check(r.value("policy") == "on_join", "platform layer sets a field")
	r.set_developer({"policy": "background"})
	_check(r.value("policy", "fc", "s1") == "background" and (r.effective("fc")["sources"] as Dictionary)["policy"] == "developer", "developer beats platform")
	r.set_hint({"policy": "lazy"})
	_check(r.value("policy", "fc", "s1") == "lazy" and (r.effective("fc")["sources"] as Dictionary)["policy"] == "hint", "a lowering hint beats the developer")
	r.set_player("global", {"policy": "on_join"})
	_check(r.value("policy", "fc", "s1") == "on_join" and (r.effective("fc")["sources"] as Dictionary)["policy"] == "player_global", "player global beats the hint")
	r.set_player("game:fc", {"policy": "background"})
	_check(r.value("policy", "fc", "s1") == "background" and r.value("policy", "other", "s1") == "on_join", "player game beats global, only for that game")
	r.set_player("server:s1", {"policy": "lazy"})
	_check(r.value("policy", "fc", "s1") == "lazy" and r.value("policy", "fc", "s2") == "background", "player server beats game, only for that server")
	_check((r.effective("fc", "s1")["sources"] as Dictionary)["policy"] == "player_server", "the top source is player_server")
	r.clear_player("server:s1")
	_check(r.value("policy", "fc", "s1") == "background", "clearing a layer lets the next apply")


func _inheritance() -> void:
	var r := GSCloudSettingsResolver.new()
	r.set_player("game:fc", {"metered": "never"})
	r.set_player("server:s1", {"keep_after_restart": false})
	var v: Dictionary = r.effective("fc", "s1")["values"]
	_check(v["metered"] == "never" and not bool(v["keep_after_restart"]) and v["policy"] == "lazy", "each field resolves on its own layer")
	_check(r.player_layer("game:fc") == {"metered": "never"}, "player_layer returns only what the player set")
	r.set_player("game:fc", {"quota_bytes": "2GiB"})
	_check(int(r.value("quota_bytes", "fc")) == 2 << 30, "a scope quota takes units")
	_check(int(r.value("quota_bytes", "zzz")) == 0, "another game has no quota of its own")
	r.set_player("global", {"quota_bytes": "10GB"})
	_check(r.global_quota_bytes() == 10 << 30 and int(r.value("quota_bytes", "zzz")) == 0, "the global quota is the store ceiling, not each game's")
	r.set_player("game:fc", {"quota_bytes": 0})
	_check(int(r.value("quota_bytes", "fc")) == 0, "0 is an explicit unlimited that overrides")
	var cached: Dictionary = r.effective("fc")
	(cached["values"] as Dictionary)["policy"] = "background"
	_check(r.value("policy", "fc") == "lazy", "a caller cannot edit the cache")


func _hints() -> void:
	var r := GSCloudSettingsResolver.new()
	r.set_developer({"policy": "on_join", "background_bytes_per_sec": 1000, "metered": "ask"})
	var ignored := r.set_hint({"policy": "background", "quota_bytes": "9GB", "keep_after_restart": false, "background_bytes_per_sec": 5000, "metered": "always"})
	_check(ignored.ok and (ignored.value as PackedStringArray).size() == 2, "quota and keep hints are ignored")
	var e := r.effective("g", "s")
	var v: Dictionary = e["values"]
	_check(v["policy"] == "on_join" and int(v["background_bytes_per_sec"]) == 1000 and v["metered"] == "ask", "a hint asking for more traffic is refused")
	_check((e["hint_refused"] as PackedStringArray).size() == 3, "the refusals are reported")
	_check(int(v["quota_bytes"]) == 0 and bool(v["keep_after_restart"]), "a hint never changes quota or keep")
	r.set_hint({"policy": "lazy", "background_bytes_per_sec": 500, "metered": "never"})
	v = r.effective("g", "s")["values"]
	_check(v["policy"] == "lazy" and int(v["background_bytes_per_sec"]) == 500 and v["metered"] == "never", "hints asking for less are taken")
	r.set_hint({"background_bytes_per_sec": 0})
	_check(int(r.value("background_bytes_per_sec", "g", "s")) == 1000, "a hint of 0 (unlimited) is not a lower rate")
	r.set_hint({"policy": "lazy"})
	r.set_player("global", {"policy": "background"})
	_check(r.value("policy", "g", "s") == "background", "the player can ask for more than a hint")


func _scopes_and_refusals() -> void:
	var r := GSCloudSettingsResolver.new()
	for good: String in ["global", "game:fc", "server:abc-1", "server:addr:192.168.1.5:27015"]:
		_check(GSCloudContentSettings.valid_scope(good), "scope '%s' is valid" % good)
	for bad: String in ["", "game:", "game:Bad Slug", "lan:x", "server:addr:nonsense", "game:" + "x".repeat(300)]:
		_check(not r.set_player(bad, {"policy": "lazy"}).ok, "scope '%s' is refused" % bad.left(20))
	var before := r.to_dict()
	for layer: Dictionary in [{"policy": "eager"}, {"quota_bytes": "4XB"}, {"quota_bytes": -1}, {"keep_after_restart": "yes"}, {"background_bytes_per_sec": "1.5"}]:
		var res := r.set_player("global", layer)
		_check(not res.ok and res.code() == GSError.CODE_INVALID, "refused: %s" % str(layer))
	_check(r.to_dict() == before, "a refused layer changes nothing")
	_check(r.set_player("global", {"bogus": 1, "policy": "lazy"}).ok and not r.player_layer("global").has("bogus"), "an unknown field is dropped, not stored")
	_check(r.set_player("global", {"quota_bytes": 5 << 30}).ok and r.global_quota_bytes() == 5 << 30, "a plain byte count is fine")


func _fetch_decision() -> void:
	var r := GSCloudSettingsResolver.new()
	_check(r.should_fetch(true, "idle", "g") and r.should_fetch(false, "need", "g"), "required content is always fetched")
	_check(not r.should_fetch(false, "join", "g") and not r.should_fetch(false, "idle", "g"), "lazy fetches nothing optional")
	r.set_player("game:g", {"policy": "on_join"})
	_check(r.should_fetch(false, "join", "g") and not r.should_fetch(false, "idle", "g"), "on_join fetches at join only")
	r.set_player("game:g", {"policy": "background"})
	_check(r.should_fetch(false, "idle", "g") and r.should_fetch(false, "join", "g"), "background fetches while idle too")


func _persistence() -> void:
	var r := GSCloudSettingsResolver.new()
	r.set_player("global", {"keep_after_restart": false})
	r.set_player("game:fc", {"quota_bytes": "3GB", "policy": "on_join"})
	r.set_player("server:addr:10.0.0.2:27015", {"metered": "never"})
	_check(r.save(FILE).ok, "saved")
	var back := GSCloudSettingsResolver.new()
	_check(back.load_file(FILE).ok and back.to_dict() == r.to_dict(), "a saved document loads back identical")
	_check(int(back.value("quota_bytes", "fc")) == 3 << 30, "bytes are stored, not the text")
	back.set_player("game:keep", {"policy": "background"})
	var bad := r.to_dict()
	(bad["games"] as Dictionary)["fc"] = {"policy": "nope"}
	_check(not back.load_dict(bad).ok and back.player_layer("game:keep") == {"policy": "background"}, "a bad document is refused whole")
	_check(not back.load_dict({"schema": "other/9"}).ok, "an unknown schema is refused")
	_check(GSCloudSettingsResolver.new().load_file("user://does_not_exist_cs.json").ok, "a missing file is not an error")
	DirAccess.remove_absolute(FILE)


func _config_keys() -> void:
	var c := GSCloudConfig.new()
	_check(c.max_pinned_games == 64 and c.inventory_max_packs == 2000 and c.sweep_ephemeral_on_open, "config defaults match the old constants")
	c.max_pinned_games = -1
	_check(not c.validate().ok, "a negative cap is refused")
	c.max_pinned_games = 0
	c.inventory_max_packs = 0
	_check(c.validate().code() != GSError.CODE_INVALID or c.validate().error.message.find("negative") == -1, "0 is accepted as unlimited")
	var s := GSCloudSettingsResolver.new()
	c.cache_bytes = 7 << 30
	s.set_platform(c.platform_settings())
	_check(s.global_quota_bytes() == c.effective_cache_bytes(), "the platform layer carries the build's ceiling")
	var inv: Array = []
	for i in 5:
		inv.append({"id": "p%d" % i, "version": "1"})
	_check((GSCloudInventoryReport.body(inv, [], 0)["packs"] as Array).size() == 5, "report cap 0 lists everything")
	_check((GSCloudInventoryReport.body(inv, [], 3)["packs"] as Array).size() == 3, "report cap is a setting")


func _check(cond: bool, label: String) -> void:
	if cond:
		_passed += 1
	else:
		_failed += 1
		print("  FAIL: ", label)
