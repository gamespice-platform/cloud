extends Node

## The publisher's merge of item_settings.json and what a join records per server.

const Publisher := preload("res://addons/gs_cloud/publish/gs_cloud_publisher_settings.gd")
const DIR := "user://item_settings_publish_selftest"
const STORE := DIR + "/store.json"

var _failed := 0


func _ready() -> void:
	DirAccess.make_dir_recursive_absolute(DIR + "/addons/a")
	DirAccess.make_dir_recursive_absolute(DIR + "/addons/b")
	_merge()
	_servers()
	await _push_body()
	print("item_settings_publish_selftest: %s" % ("FAIL" if _failed else "PASS"))
	get_tree().quit(1 if _failed else 0)


func _merge() -> void:
	_fragment("addons/a/item_settings.json", "o/p", "mode")
	_fragment("addons/b/item_settings.json", "o/other", "theirs")
	var files := PackedStringArray(["addons/b/item_settings.json", "addons/a/item_settings.json", "x.gd"])
	var own: Array = [{"name": "count", "type": "int", "default": 1}]
	var got := Publisher.merged("O/P", DIR, files, {}, own)
	var names: Array = []
	for field: Dictionary in (got.value if got.ok else []):
		names.append(field["name"])
	_check("own fields first, then this item's, never another's", names == ["count", "mode"])
	_fragment("addons/a/item_settings.json", "o/p", "count")
	_check("a repeated name fails the publish", not Publisher.merged("o/p", DIR, files, {}, own).ok)
	_check("a broken field fails the publish",
		not Publisher.merged("o/p", DIR, PackedStringArray(), {}, [{"name": "n"}]).ok)


func _servers() -> void:
	if FileAccess.file_exists(STORE):
		DirAccess.remove_absolute(STORE)
	var key := GSCloudServerItems.server_key("", "", "wss://Play.Example:1/path")
	_check("the address is the last key", key == "play.example:1")
	_check("the audience is first", GSCloudServerItems.server_key("aud", "id", "h:1") == "aud")
	GSCloudServerItems.record("g", key, "One", PackedStringArray(["o/s@1.0.0"]), null, STORE)
	_check("wanted on the server that required it", GSCloudServerItems.wanted("g", key, STORE).has("o/s"))
	_check("not wanted elsewhere or in solo",
		GSCloudServerItems.wanted("g", "h:2", STORE).is_empty() and GSCloudServerItems.wanted("g", "", STORE).is_empty())
	GSCloudServerItems.record("g", "h:2", "Two", PackedStringArray(["o/s@1.0.0"]), null, STORE)
	_check("a second server is added", GSCloudServerItems.wanted("g", "h:2", STORE).has("o/s"))
	_widen(key)
	_check("another game is untouched", GSCloudServerItems.wanted("other", key, STORE).is_empty())


## A join as a guest narrowed a pack the account turns out to be subscribed to.
func _widen(key: String) -> void:
	var path := DIR + "/widen.json"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	GSCloudServerItems.record("g", key, "One", PackedStringArray(["o/sub@1.0.0", "o/not@1.0.0", "o/mine@1.0.0"]), null, path)
	GSItemSettingsStore.save("g", "o/sub", {"n": 1}, null, path)
	GSItemSettingsStore.set_servers("g", "o/mine",
		{"mode": "only", "list": [{"key": key, "name": "One", "from_server": false}]}, path)
	var listed := GSCloudWorkshopList.from_response({"items": [
		{"pack": {"contentId": "o/sub"}}, {"pack": {"contentId": "o/mine"}}]})
	GSCloudServerItems.widen_subscribed("g", listed, path)
	var sub := GSItemSettingsStore.entry("g", "o/sub", path)
	_check("a subscribed pack is on everywhere again, its values kept",
		sub["servers"] == null and "servers" not in sub["touched"] and int(sub["values"].get("n", 0)) == 1)
	_check("an unsubscribed one stays with its server", GSItemSettingsStore.entry("g", "o/not", path)["servers"] != null)
	_check("a list the player made is left alone", GSItemSettingsStore.entry("g", "o/mine", path)["servers"] != null)


## A device that joins before its first pull must not send empty settings over the account's.
func _push_body() -> void:
	var bodies: Array[Dictionary] = []
	var send := func(method: int, _path: String, body: Variant) -> GSResult:
		if method == HTTPClient.METHOD_GET:
			return GSResult.success({"items": [{"content_id": "o/s", "version": 4}]})
		bodies.append(body)
		if bodies.size() == 1:
			var refused := GSResult.fail("conflict", "conflict", "o/s")
			refused.error.http_status = 409
			return refused
		return GSResult.success({"version": 5})
	await GSCloudItemSettings.push("g", send, STORE)
	_check("a join alone sends the server list and nothing else, also after a 409",
		bodies.size() == 2 and bodies[1].has("servers") and bodies[1]["version"] == 4
		and not bodies[1].has("values") and not bodies[1].has("enabled"))
	bodies.clear()
	GSItemSettingsStore.save("g", "o/s", {}, false, STORE)
	await GSCloudItemSettings.push("g", send, STORE)
	_check("then only the switch the player turned",
		bodies.size() == 2 and bodies[1].has("enabled") and not bodies[1].has("values")
		and not bodies[1].has("servers"))


func _fragment(rel: String, item: String, field_name: String) -> void:
	var doc := {"item": item, "settings": [{"name": field_name, "type": "bool", "default": true}]}
	var file := FileAccess.open(DIR.path_join(rel), FileAccess.WRITE)
	file.store_string(JSON.stringify(doc))


func _check(what: String, ok: bool) -> void:
	if not ok:
		_failed += 1
		printerr("FAIL: ", what)
