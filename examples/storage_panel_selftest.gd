extends Node

## The storage panel on a real store: a block per scope with usage and a quota bar, the policy picker and limit entry writing settings, Clear
## freeing a pack, a refused size changing nothing, a server hint the player turned down shown as a note, a quota refusal showing its actions,
## and text coming from gs-locale when one is registered. Run: res://examples/storage_panel_selftest.tscn

const WORK := "user://gs_cloud_storage_panel_test"
const CHECKS := 14

var _passed := 0
var _failed := 0


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	print("gs-cloud storage panel self-test")
	GSPaths.remove_tree(WORK)
	var cfg := GSCloudConfig.new()
	cfg.cache_dir = WORK.path_join("store")
	cfg.cache_bytes = 0
	var store := GSCloudStore.new(cfg)
	await store.open()
	var c := GSCloudContentStorage.new(store, cfg)
	c.sync.cache_path = WORK.path_join("settings.json")
	c.set_context("arena", "", "")
	var m := GSCloudManifest.new()
	m.content_id = "arena_core"
	m.version = "1"
	m.metadata = {"kind": "game", "game": "arena"}
	var b := PackedByteArray()
	b.resize(4096)
	for i in 4096:
		b[i] = (i * 3) % 251
	var h := GSHash.sha256_bytes(b)
	store.put_bytes(b, h)
	var f := GSCloudFile.new()
	f.path = "a.bin"
	f.sha256 = h
	f.size = 4096
	m.files.append(f)
	store.record_pack(m, c.scopes_for(m), true)

	var panel := GSCloudStoragePanel.new()
	add_child(panel)
	panel.bind(c)
	var names := panel.scope_names()
	_check("global" in names and "game:arena" in names, "a block for all content and for the game")
	_check(panel.find_child("Policy", true, false) != null and panel.find_child("Clear", true, false) != null, "each block has its controls")
	_check(panel.quota_bar("game:arena").value == 0.0, "no limit shows an empty bar")

	_check(panel.pick_policy("game:arena", "on_join").ok and c.effective_of("game:arena")["values"]["policy"] == "on_join", "the policy picker writes the player's layer")
	_check(panel.enter_quota("game:arena", "8KB").ok and c.quota_of("game:arena") == 8192, "a size typed in sets the limit")
	panel.refresh()
	_check(is_equal_approx(panel.quota_bar("game:arena").value, 0.5), "and the bar shows half full")
	_check(not panel.enter_quota("game:arena", "lots").ok and c.quota_of("game:arena") == 8192 and panel.status_text().contains("lots"), "a bad size is shown and changes nothing")
	_check(panel.enter_quota("game:arena", "").ok and c.quota_of("game:arena") == 0, "an empty entry removes the limit")

	GSCloudServerHint.apply(c.resolver, {"client_content": {"policy": "background"}})
	panel.refresh()
	_check(panel.find_child("Refused", true, false) != null, "a refused server hint is noted")

	var err := GSError.make(GSError.CODE_QUOTA, "Full")
	err.context = {"actions": GSCloudScopeQuota.ACTIONS}
	var fired: Array = []
	panel.action_requested.connect(func(a: String, _s: String) -> void: fired.append(a))
	panel.show_refusal(err)
	var btn := panel.find_child("Scopes", true, false).get_children().filter(func(n: Node) -> bool: return n is Button)
	_check(btn.size() == 3 and panel.status_text() == "Full", "a quota refusal offers its three actions")
	(btn[0] as Button).pressed.emit()
	_check(fired == ["raise_limit"], "pressing one reports it")

	_check(GSCloudStorageText.t("clear") == "Clear" and GSCloudStorageText.scope_label("server:addr:h:1") == "Server: h:1", "text falls back to English without gs-locale")

	var cleared := await panel.clear("game:arena")
	_check(cleared.ok and int(cleared.value["freed"]) == 4096 and store.inventory().is_empty(), "Clear frees the pack")
	_check(panel.status_text().begins_with("Freed"), "and says so")
	store.close()
	print("storage panel: %d passed, %d failed" % [_passed, _failed])
	get_tree().quit(1 if _failed > 0 or _passed != CHECKS else 0)


func _check(cond: bool, label: String, detail: String = "") -> void:
	if cond:
		_passed += 1
	else:
		_failed += 1
		print("  FAIL: ", label, " ", detail)
