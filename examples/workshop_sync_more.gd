extends RefCounted

## Sections of workshop_sync_demo that need its fake site but no helper of their own; [param t] is the demo.


## What is mounted for solo already must pass the data-only rule again on a join, and one player's
## unsent choices never go to the next account on this device.
static func join_and_accounts(t: Node) -> void:
	t._line("")
	t._line("[b]a join after solo, and a second account[/b]")
	var mislabelled: Dictionary = t._item("ws_code", true)
	mislabelled["pack"]["runsCode"] = false
	t._world["items"] = [mislabelled, t._item("ws_e")]
	t._world["revision"] = "w1:seven-join"
	t._check(t._cloud.is_mounted(&"ws_code", "1.0.0"), "armed: the code pack is mounted from solo")
	var game := GSCloudItemSettings.game_key(t.GAME)
	GSItemSettingsStore.claim("acct-bob")
	GSItemSettingsStore.save(game, "ws_bob", {"speed": 2}, false)
	var s: Dictionary = (await t._ws.sync_server(t.GAME, "key:1", "One", PackedStringArray())).value
	t._check(t._reasons(s["skipped"]).contains("ws_code:online_code"), "a mounted code pack does not come along to a server", t._reasons(s["skipped"]))
	t._check(t._ids(s["mounted"]) == PackedStringArray(["ws_e"]), "the data pack does", str(s["mounted"]))
	t._check(not GSItemSettingsStore.entries(game).has("ws_bob"), "the last player's choices are not this account's")
	GSItemSettingsStore.claim("backbone:acct-bob")
	t._check(GSItemSettingsStore.entry(game, "ws_bob")["values"] == {"speed": 2.0} or GSItemSettingsStore.entry(game, "ws_bob")["values"] == {"speed": 2}, "and are back when they are")
	GSItemSettingsStore.save(game, "ws_bob", {}, null)
	GSItemSettingsStore.claim("acct-alice")


static func reporting(t: Node) -> void:
	t._line("")
	t._line("[b]reporting and layered config[/b]")
	var lines: PackedStringArray = t._ws.describe_lines()
	t._check(lines.size() >= 2 and "\n".join(lines).contains("workshop: on"), "describe_lines says what the Workshop holds", "\n".join(lines).substr(0, 200))
	t._check(t._ws.describe().has("last"), "describe carries the last sync")
	t._check(GSRegistry.get_service(GSCloudWorkshop.SERVICE) == t._ws, "registered as gs_workshop")
	var cfg := GSCloudWorkshopConfig.new()
	var applied := cfg.apply_dictionary({"workshop_metered": "never", "workshop_key_ids": ["tmc", "x"]})
	t._check(cfg.workshop_metered == "never" and cfg.workshop_key_ids.size() == 2 and cfg.validate().ok, "config layers read workshop_* keys")
	cfg.workshop_script_packs = "bogus"
	t._check(not cfg.validate().ok, "armed: a bad script policy fails validation", str(applied))
