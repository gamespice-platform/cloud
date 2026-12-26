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
	_check(FileAccess.file_exists(root.path_join("launcher/index.json")), "the launcher's shared folder keeps its copy")

	var second := root.path_join("second")
	location.set_chosen(second)
	location.reset()
	await _folder(location, launcher)
	_check(FileAccess.get_file_as_string(second.path_join("objects/ab/abcd")) == "map", "downloads moved again")
	_check(not FileAccess.file_exists(moved_to.path_join("index.json")), "the player's old copy is gone")
	moved_to = second

	_check(not location.set_chosen(moved_to.path_join("objects/inner")).ok, "a folder inside the current one is refused")
	_put(root.path_join("file"), "x")
	_check(not location.set_chosen(root.path_join("file/sub")).ok, "an unwritable folder is refused")

	_wipe(moved_to)
	_check(await _folder(location, launcher) == launcher and location.notice != "", "a missing folder falls back and says so")
	_check(not DirAccess.dir_exists_absolute(moved_to), "a missing folder is not recreated")
	var control: Control = row.build(null)
	_check(control != null and control.get_child_count() == 3, "the settings row builds")
	control.free()

	await _no_loss(location, root.path_join("loss"))
	await _two_games(location, root.path_join("two"))
	await _unplugged(location, root.path_join("unplugged"))

	_wipe(root)
	print("location_selftest: %d passed, %d failed" % [_passed, _failed])
	get_tree().quit(1 if _failed > 0 else 0)


## Other spellings of one folder, a player's own index.json, another store already at the target.
func _no_loss(location: GDScript, root: String) -> void:
	location.prefs_path = root.path_join("prefs.cfg")
	location.default_path = root.path_join("appdata")
	var launcher := root.path_join("launcher")
	_put(launcher.path_join("objects/ab/one"), "one")
	_put(launcher.path_join("index.json"), '{"version":1,"objects":{"one":{"size":3,"used":1,"refs":["a"]}}}')
	_put(launcher.path_join("inventory.json"), '{"version":1,"packs":{"a@1":{"id":"a"}},"pinned_games":[]}')

	await _folder(location, launcher)
	var link := root.path_join("link")
	if OS.get_name() != "Windows":
		DirAccess.open(root).create_link(launcher, link)
		_check(location.set_chosen(link).ok, "a link to the current folder is accepted")
		location.reset()
		await _folder(location, launcher)
		_check(FileAccess.get_file_as_string(launcher.path_join("objects/ab/one")) == "one", "a link to the current folder loses nothing")
		_check(not location.set_chosen(link.path_join("objects")).ok, "a folder inside it through a link is refused")
		DirAccess.remove_absolute(link)
		location.set_chosen("")

	var theirs := root.path_join("theirs")
	_put(theirs.path_join("index.json"), "{}")
	_put(theirs.path_join("packs/keep.txt"), "mine")
	location.reset()
	await _folder(location, launcher)
	var own: GSResult = location.set_chosen(theirs)
	_check(own.ok and str(own.value) == theirs.path_join(location.SUBDIR), "someone's own index.json is not a store")

	var other := root.path_join("other")
	_put(other.path_join("objects/cd/two"), "two")
	_put(other.path_join("index.json"), '{"version":1,"objects":{"two":{"size":3,"used":2,"refs":["b"]}}}')
	_put(other.path_join("inventory.json"), '{"version":1,"packs":{"b@1":{"id":"b"}},"pinned_games":["g"]}')
	location.reset()
	await _folder(location, launcher)
	_check(location.set_chosen(other).ok, "another store can be chosen")
	location.reset()
	await _folder(location, launcher)
	var index: Variant = JSON.parse_string(FileAccess.get_file_as_string(other.path_join("index.json")))
	_check(index is Dictionary and (index["objects"] as Dictionary).size() == 2, "both stores' objects are listed")
	var book: Variant = JSON.parse_string(FileAccess.get_file_as_string(other.path_join("inventory.json")))
	_check(book is Dictionary and (book["packs"] as Dictionary).size() == 2 and book["pinned_games"] == ["g"], "both stores' packs are listed")
	_check(FileAccess.file_exists(other.path_join("objects/ab/one")), "the shared folder's files arrive")
	_check(FileAccess.file_exists(launcher.path_join("objects/ab/one")), "the launcher's shared folder keeps them for other games")


## Two games pick one folder; one of them moves on.
func _two_games(location: GDScript, root: String) -> void:
	var shared := root.path_join("shared")
	var games: PackedStringArray = [root.path_join("a"), root.path_join("b")]
	for game in games:
		location.prefs_path = game.path_join("prefs.cfg")
		location.default_path = game.path_join("appdata")
		DirAccess.make_dir_recursive_absolute(game)
		location.reset()
		location.set_chosen(shared)
		_check(await _folder(location, location.DEFAULT) == shared, "both games pick one folder")
	_put(shared.path_join("objects/ab/theirs"), "map")
	# The other game has its own user://, which one process cannot have: list it by hand.
	var users := FileAccess.get_file_as_string(shared.path_join(location.USERS))
	_put(shared.path_join(location.USERS), users + "/home/other-game\n")
	location.prefs_path = games[0].path_join("prefs.cfg")
	location.default_path = games[0].path_join("appdata")
	location.reset()
	await _folder(location, location.DEFAULT)
	var mine := root.path_join("mine")
	location.set_chosen(mine)
	location.reset()
	await _folder(location, location.DEFAULT)
	_check(FileAccess.file_exists(mine.path_join("objects/ab/theirs")), "a move out of a shared folder copies")
	_check(FileAccess.file_exists(shared.path_join("objects/ab/theirs")), "the other game keeps its downloads")
	_check(FileAccess.get_file_as_string(shared.path_join(location.USERS)).strip_edges() == "/home/other-game", "the mover leaves the folder's list")


## The chosen drive is unplugged, the player presses "Use default", the drive comes back.
func _unplugged(location: GDScript, root: String) -> void:
	location.prefs_path = root.path_join("prefs.cfg")
	location.default_path = root.path_join("appdata")
	var drive := root.path_join("drive")
	location.reset()
	location.set_chosen(drive)
	await _folder(location, location.DEFAULT)
	_put(drive.path_join("objects/ab/kept"), "map")
	DirAccess.rename_absolute(drive, root.path_join("pulled"))
	location.reset()
	await _folder(location, location.DEFAULT)
	_check(location.set_chosen("").ok and location.away() == PackedStringArray([drive]), "leaving a missing drive remembers it")
	location.reset()
	await _folder(location, location.DEFAULT)
	_check(location.notice.contains("cannot be reached"), "the player is told while it is gone")
	DirAccess.rename_absolute(root.path_join("pulled"), drive)
	location.reset()
	await _folder(location, location.DEFAULT)
	_check(FileAccess.get_file_as_string(root.path_join("appdata/objects/ab/kept")) == "map", "its downloads arrive when it is back")
	_check(location.notice == "" and location.away().is_empty() and not FileAccess.file_exists(drive.path_join("objects/ab/kept")), "and it is then forgotten")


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
