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
	_check("another game is untouched", GSCloudServerItems.wanted("other", key, STORE).is_empty())


func _fragment(rel: String, item: String, field_name: String) -> void:
	var doc := {"item": item, "settings": [{"name": field_name, "type": "bool", "default": true}]}
	var file := FileAccess.open(DIR.path_join(rel), FileAccess.WRITE)
	file.store_string(JSON.stringify(doc))


func _check(what: String, ok: bool) -> void:
	if not ok:
		_failed += 1
		printerr("FAIL: ", what)
