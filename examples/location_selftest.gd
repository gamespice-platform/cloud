extends Node
## gs_cloud_location.gd: precedence, a change that moves the downloads, a missing folder.
## godot --headless --path . res://examples/location_selftest.tscn

var _passed := 0
var _failed := 0


func _ready() -> void:
	get_tree().create_timer(30.0).timeout.connect(func() -> void: get_tree().quit(2))
	var location: GDScript = load("res://addons/gs_cloud/gs_cloud_location.gd")
	var row: GDScript = load("res://addons/gs_cloud/ui/gs_cloud_location_row.gd")
	if location == null or row == null or not location.can_instantiate() or not row.can_instantiate():
		print("location_selftest: FAIL (scripts do not load)")
		get_tree().quit(1)
		return
	var root := ProjectSettings.globalize_path("user://location_selftest")
	_wipe(root)
	DirAccess.make_dir_recursive_absolute(root)
	location.prefs_path = root.path_join("prefs.cfg")
	location.default_path = root.path_join("appdata")
	var launcher := root.path_join("launcher")

	_check(await _folder(location, location.DEFAULT) == location.default_path, "local launch uses app data")
	_check(await _folder(location, "user://gs_cloud_session") == "user://gs_cloud_session", "a session cache is left alone")
	_check(await _folder(location, launcher) == launcher, "the launcher's folder is the default")

	_put(root.path_join("launcher/objects/ab/abcd"), "map")
	_put(root.path_join("launcher/index.json"), "{}")
	_put(root.path_join("launcher/partial/x.part"), "half")
	var mine := root.path_join("mine")
	_put(mine.path_join("holiday.jpg"), "not ours")
	var set_result: GSResult = location.set_chosen(mine)
	var moved_to := mine.path_join(location.SUBDIR)
	_check(set_result.ok and str(set_result.value) == moved_to, "a folder with other files gets a subfolder")
	_check(FileAccess.file_exists(root.path_join("launcher/objects/ab/abcd")), "nothing moves before the next start")
	location.reset()
	_check(await _folder(location, launcher) == moved_to, "the player's folder wins over the launcher's")
	var told := FileAccess.get_file_as_string(launcher.path_join(location.ELSEWHERE))
	_check(told.strip_edges() == ProjectSettings.globalize_path(moved_to).simplify_path(), "the launcher is told the folder")
	_check(FileAccess.get_file_as_string(moved_to.path_join("objects/ab/abcd")) == "map", "downloads moved")
	_check(FileAccess.file_exists(moved_to.path_join("partial/x.part")), "partial downloads moved")
	_check(not FileAccess.file_exists(root.path_join("launcher/index.json")), "old copy gone")

	_check(not location.set_chosen(moved_to.path_join("objects/inner")).ok, "a folder inside the current one is refused")
	_put(root.path_join("file"), "x")
	_check(not location.set_chosen(root.path_join("file/sub")).ok, "an unwritable folder is refused")

	_wipe(moved_to)
	_check(await _folder(location, launcher) == launcher and location.notice != "", "a missing folder falls back and says so")
	_check(not DirAccess.dir_exists_absolute(moved_to), "a missing folder is not recreated")
	var control: Control = row.build(null)
	_check(control != null and control.get_child_count() == 3, "the settings row builds")
	control.free()

	_wipe(root)
	print("location_selftest: %d passed, %d failed" % [_passed, _failed])
	get_tree().quit(1 if _failed > 0 else 0)


## The cache_dir a desktop client would open when started with [param named].
func _folder(location: GDScript, named: String) -> String:
	location.reset()
	var config := GSCloudConfig.new()
	config.side = "client"
	config.cache_dir = named
	await location.apply(config)
	return config.cache_dir


func _check(ok: bool, what: String) -> void:
	if ok:
		_passed += 1
	else:
		_failed += 1
		print("FAIL: ", what)


func _put(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(text)
	file.close()


func _wipe(path: String) -> void:
	var access := DirAccess.open(path)
	if access == null:
		return
	access.include_hidden = true
	for name in access.get_directories():
		_wipe(path.path_join(name))
	for name in access.get_files():
		DirAccess.remove_absolute(path.path_join(name))
	DirAccess.remove_absolute(path)
