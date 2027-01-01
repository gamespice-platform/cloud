extends RefCounted
## Where a desktop player's downloads live (docs/client.md, "Where downloads are kept").
##
## The player's choice wins, else the folder the launcher named (the GameSpice app passes
## --cloud-cache-dir), else user://gs_cloud. A user:// folder a game picked itself (the shell's
## session cache) is left alone. Web and mobile never.

const PREFS := "user://gs_storage.cfg"
const DEFAULT := "user://gs_cloud"
## Created inside a chosen folder that holds other files, so clearing the cache cannot touch them.
const SUBDIR := "gamespice-downloads"
## What the store writes under its cache_dir. Anything else there (workshop, settings) stays put.
const ENTRIES: PackedStringArray = [
	"objects", "packs", "built", "partial", "manifests",
	"index.json", "inventory.json", "mirrors_seen.json", "inventory_deferred.json",
]
## In the launcher's folder: one line per folder outside it that players chose, so the launcher's
## "clear downloads" reaches them too.
const ELSEWHERE := "elsewhere.txt"
## In every folder used: one line per game (its user:// on disk) with downloads there. Two games may
## pick one folder, so a move deletes the originals only when the mover is the only one listed.
const USERS := ".gs_users"
## The lists two stores are merged by, instead of one overwriting the other.
const MERGED: PackedStringArray = ["index.json", "inventory.json", "inventory_deferred.json"]
const DEFAULT_CACHE_BYTES := 4 * 1024 * 1024 * 1024

## Test seams.
static var prefs_path: String = PREFS
static var default_path: String = DEFAULT

## What to tell the player when their folder could not be used; empty when all is well.
static var notice: String = ""
static var _active: String = ""
static var _launcher: String = ""
static var _busy: bool = false


static func supported() -> bool:
	return not GSPlatform.is_web() and not GSPlatform.is_mobile()


## The location with no choice made: the launcher's folder, else app data.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func default_dir() -> String:
	return _launcher if _launcher != "" else default_path


## The player's folder, or empty for the default.
static func chosen() -> String:
	var cfg := ConfigFile.new()
	if cfg.load(prefs_path) != OK:
		return ""
	return str(cfg.get_value("storage", "dir", ""))


## The folder in use now (before the first client starts: the one it would use).
static func current() -> String:
	if _active != "":
		return _active
	var dir := chosen()
	return dir if dir != "" and DirAccess.dir_exists_absolute(dir) else default_dir()


## Player folders left while out of reach (an unplugged drive) and not there now. Their downloads are
## brought over at the first start that finds them again.
static func away() -> PackedStringArray:
	var out := PackedStringArray()
	var cfg := ConfigFile.new()
	if cfg.load(prefs_path) == OK:
		for dir: String in cfg.get_value("storage", "behind", PackedStringArray()):
			if not DirAccess.dir_exists_absolute(dir):
				out.append(dir)
	return out


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func writable(dir: String) -> bool:
	if DirAccess.make_dir_recursive_absolute(dir) != OK and not DirAccess.dir_exists_absolute(dir):
		return false
	var probe := dir.path_join(".gs_write_test")
	var file := FileAccess.open(probe, FileAccess.WRITE)
	if file == null:
		return false
	file.close()
	DirAccess.remove_absolute(probe)
	return true


## Records the player's folder ("" for the default). Takes effect, and existing downloads are moved,
## at the next start: mounted packs cannot be moved under a running game.
static func set_chosen(dir: String) -> GSResult:
	var target := dir.strip_edges()
	if target != "":
		target = target.simplify_path()
		if not _same_folder(target, current()):
			target = _own_folder(target)
		if not target.is_absolute_path() or not writable(target):
			return GSResult.fail(GSError.CODE_IO, "That folder cannot be written to.", target)
	var cfg := ConfigFile.new()
	cfg.load(prefs_path)
	# Before the first start a pending move has not happened yet: the files are still at its source.
	var pending := str(cfg.get_value("storage", "move_from", ""))
	var from := pending if _active == "" and pending != "" else current()
	var to := target if target != "" else default_dir()
	var same := _same_folder(from, to)
	if not same and (_under(to, from) or _under(from, to)):
		return GSResult.fail(GSError.CODE_INVALID, "Pick a folder outside the current one.", to)
	var behind: PackedStringArray = cfg.get_value("storage", "behind", PackedStringArray())
	# Leaving a folder that is out of reach: remember it, or its downloads are never seen again.
	var was := str(cfg.get_value("storage", "dir", ""))
	if was != "" and was != target and not DirAccess.dir_exists_absolute(was) and not behind.has(was):
		behind.append(was)
	var at := behind.find(target)
	if at >= 0:
		behind.remove_at(at)
	cfg.set_value("storage", "behind", behind)
	cfg.set_value("storage", "dir", target)
	cfg.set_value("storage", "move_from", "" if same else from)
	var err := cfg.save(prefs_path)
	if err != OK:
		return GSResult.fail(GSError.CODE_IO, "The setting could not be saved.", error_string(err))
	return GSResult.success(to)


## Points [param config] at the player's folder, moving earlier downloads after a change. Called by
## [method GSCloudClient.start] before the store opens.
static func apply(config: GSCloudConfig) -> void:
	if not supported() or config.resolved_side() == GSCloudFile.SIDE_SERVER:
		return
	var named := config.cache_dir
	# A user://, res:// or relative folder is the game's own business; a disk path is a launcher's.
	if named != DEFAULT and (named.contains("://") or not named.is_absolute_path()):
		return
	_launcher = "" if named == DEFAULT else named.simplify_path()
	var tree := Engine.get_main_loop() as SceneTree
	while _busy and tree != null:
		await tree.process_frame
	_busy = true
	config.cache_dir = await resolve()
	_busy = false
	# A downloaded map stays until the player clears it; a limit somebody set is kept.
	if config.cache_bytes == DEFAULT_CACHE_BYTES:
		config.cache_bytes = 0


## The folder to use now, after any pending move.
# hot-script: rules runs while content is resolved, downloaded, verified or mounted. Per-tick work here: WRITE IT IN RUST.
static func resolve() -> String:
	notice = ""
	var cfg := ConfigFile.new()
	cfg.load(prefs_path)
	var picked := str(cfg.get_value("storage", "dir", ""))
	var from := str(cfg.get_value("storage", "move_from", ""))
	var target := picked if picked != "" else default_dir()
	# A chosen folder that is gone (an unplugged drive) is not recreated empty.
	var usable := (picked == "" or DirAccess.dir_exists_absolute(picked)) and writable(target)
	if not usable:
		var fallback := from if from != "" and writable(from) else default_dir()
		if not writable(fallback):
			fallback = default_path
		notice = "Cannot use the download folder %s. Using %s for now." % [_shown(target), _shown(fallback)]
		GSLog.warn("cloud", notice)
		_active = fallback
		_join(_active)
		return _active
	var behind: PackedStringArray = cfg.get_value("storage", "behind", PackedStringArray())
	# The source of a pending move is out of reach: moving nothing must not count as moved.
	if from != "" and not DirAccess.dir_exists_absolute(from) and not _same(from, default_dir()) and not _same(from, default_path):
		if not behind.has(from):
			behind.append(from)
		from = ""
		cfg.set_value("storage", "move_from", "")
		cfg.set_value("storage", "behind", behind)
		cfg.save(prefs_path)
	if from != "" and not _same_folder(from, target):
		if not await _take(from, target):
			notice = "Downloads could not be moved to %s. Still using %s." % [_shown(target), _shown(from)]
			GSLog.warn("cloud", notice)
			_active = from
			_join(_active)
			return _active
	if from != "":
		cfg.set_value("storage", "move_from", "")
		cfg.save(prefs_path)
	_active = target
	_join(_active)
	_tell_launcher()
	if not behind.is_empty():
		cfg.set_value("storage", "behind", await _collect(behind))
		cfg.save(prefs_path)
	return _active


## Brings over the folders left behind that are reachable again; returns those still to come, and says so.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _collect(behind: PackedStringArray) -> PackedStringArray:
	var left := PackedStringArray()
	for dir in behind:
		if _same_folder(dir, _active):
			continue
		var there := DirAccess.dir_exists_absolute(dir)
		if there and not _under(dir, _active) and not _under(_active, dir) and await _take(dir, _active):
			continue
		left.append(dir)
		notice = "Downloads in %s %s. They are tried again at the next start." % [_shown(dir), "could not be moved" if there else "cannot be reached"]
		GSLog.warn("cloud", notice)
	return left


## [method _move], keeping the originals unless this game is the folder's only user.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _take(from: String, to: String) -> bool:
	var users := _users(from)
	var me := _me()
	# The launcher's folder holds every game's downloads. App data that no run has listed yet is this game's.
	var mine := (users.size() == 1 and users[0] == me) or (users.is_empty() and _same(from, default_path))
	if _launcher != "" and _same_folder(from, _launcher):
		mine = false
	if not await _move(from, to, not mine):
		return false
	var at := users.find(me)
	if at >= 0:
		users.remove_at(at)
		_write_users(from, users)
	return true


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _me() -> String:
	return ProjectSettings.globalize_path("user://").simplify_path()


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _users(dir: String) -> PackedStringArray:
	var path := dir.path_join(USERS)
	return FileAccess.get_file_as_string(path).split("\n", false) if FileAccess.file_exists(path) else PackedStringArray()


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _write_users(dir: String, users: PackedStringArray) -> void:
	var file := FileAccess.open(dir.path_join(USERS), FileAccess.WRITE)
	if file == null:
		GSLog.warn("cloud", "cannot record who keeps downloads in %s" % _shown(dir))
		return
	file.store_string("\n".join(users) + "\n")


# hot-script: rules runs while content is resolved, downloaded, verified or mounted. Per-tick work here: WRITE IT IN RUST.
static func _join(dir: String) -> void:
	var users := _users(dir)
	if users.has(_me()):
		return
	DirAccess.make_dir_recursive_absolute(dir)
	users.append(_me())
	_write_users(dir, users)


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _tell_launcher() -> void:
	if _launcher == "" or _same(_launcher, _active):
		return
	var path := _launcher.path_join(ELSEWHERE)
	var dir := _shown(_active).simplify_path()
	var known := FileAccess.get_file_as_string(path) if FileAccess.file_exists(path) else ""
	if dir in known.split("\n", false):
		return
	DirAccess.make_dir_recursive_absolute(_launcher)
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		GSLog.warn("cloud", "cannot tell the launcher where downloads are kept: %s" % path)
		return
	file.store_string(known + dir + "\n")


## Test seam: forgets what this process resolved.
static func reset() -> void:
	_active = ""
	_launcher = ""
	notice = ""
	_busy = false


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _shown(dir: String) -> String:
	return ProjectSettings.globalize_path(dir)


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _same(a: String, b: String) -> bool:
	return _shown(a).simplify_path() == _shown(b).simplify_path()


## Whether two spellings reach one folder (another letter case, a link). Strings cannot tell, and a
## "move" between them would copy each file onto itself and then delete it: write and look.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _same_folder(a: String, b: String) -> bool:
	if _same(a, b):
		return true
	if not DirAccess.dir_exists_absolute(a) or not DirAccess.dir_exists_absolute(b):
		return false
	var probe := ".gs_same_%d" % Time.get_ticks_usec()
	var file := FileAccess.open(a.path_join(probe), FileAccess.WRITE)
	if file == null:
		return false
	file.close()
	var seen := FileAccess.file_exists(b.path_join(probe))
	DirAccess.remove_absolute(a.path_join(probe))
	return seen


## Whether [param dir] is somewhere below [param parent], by any spelling.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _under(dir: String, parent: String) -> bool:
	var at := _shown(dir).simplify_path()
	while at != at.get_base_dir():
		at = at.get_base_dir()
		if _same_folder(at, parent):
			return true
	return false


## [param dir] when it is empty or already holds nothing but a store; else a subfolder of it, since
## clearing the downloads removes whatever carries a store's names.
static func _own_folder(dir: String) -> String:
	if dir.get_file() == SUBDIR:
		return dir
	var access := DirAccess.open(dir)
	if access == null:
		return dir
	access.include_hidden = true
	var names := access.get_files()
	names.append_array(access.get_directories())
	if names.is_empty():
		return dir
	# A store that was cleared leaves only its list of users behind.
	if names == PackedStringArray([USERS]):
		return dir
	var index: Dictionary = _json(dir.path_join("index.json"))
	if not (index.has("version") and index.get("objects") is Dictionary):
		return dir.path_join(SUBDIR)
	for name in names:
		if name != ELSEWHERE and name != USERS and not ENTRIES.has(name):
			return dir.path_join(SUBDIR)
	return dir


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _json(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return parsed if parsed is Dictionary else {}


## Renames where it can, else copies; originals are deleted only once everything arrived, and never
## with [param keep]. A store already at [param to] keeps its records: the two lists are merged.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _move(from: String, to: String, keep: bool) -> bool:
	var renamed: PackedStringArray = []
	var copied: PackedStringArray = []
	for entry in ENTRIES:
		var src := from.path_join(entry)
		var dst := to.path_join(entry)
		var is_dir := DirAccess.dir_exists_absolute(src)
		if not is_dir and not FileAccess.file_exists(src):
			continue
		var taken := FileAccess.file_exists(dst) or DirAccess.dir_exists_absolute(dst)
		if taken and not is_dir and MERGED.has(entry):
			if not _merge(src, dst):
				for back in renamed:
					DirAccess.rename_absolute(to.path_join(back), from.path_join(back))
				return false
			copied.append(entry)
			continue
		if not keep and not taken and DirAccess.rename_absolute(src, dst) == OK:
			renamed.append(entry)
			continue
		var ok: bool = await _copy(src, dst, is_dir)
		if not ok:
			for back in renamed:
				DirAccess.rename_absolute(to.path_join(back), from.path_join(back))
			return false
		copied.append(entry)
	if not keep:
		for entry in copied:
			_remove(from.path_join(entry))
	return true


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _merge(src: String, dst: String) -> bool:
	var into := _json(dst)
	var add := _json(src)
	# An unreadable list on either side is rebuilt from the objects or replaced by the readable one.
	if add.is_empty():
		return true
	if into.is_empty():
		return DirAccess.copy_absolute(src, dst) == OK
	_union(into, add)
	var file := FileAccess.open(dst, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(JSON.stringify(into))
	file.close()
	return true


## Both stores' records: keys and list items are added, the later time and a set pin win.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _union(into: Dictionary, add: Dictionary) -> void:
	for key: Variant in add:
		var mine: Variant = into.get(key)
		var theirs: Variant = add[key]
		if not into.has(key):
			into[key] = theirs
		elif mine is Dictionary and theirs is Dictionary:
			_union(mine as Dictionary, theirs as Dictionary)
		elif mine is Array and theirs is Array:
			for item: Variant in (theirs as Array):
				if not (mine as Array).has(item):
					(mine as Array).append(item)
		elif key == "used" or key == "last_used":
			into[key] = maxf(float(mine), float(theirs))
		elif key == "pinned":
			into[key] = bool(mine) or bool(theirs)


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _copy(src: String, dst: String, is_dir: bool) -> bool:
	if not is_dir:
		var tree := Engine.get_main_loop() as SceneTree
		if tree != null:
			await tree.process_frame
		return DirAccess.copy_absolute(src, dst) == OK
	if DirAccess.make_dir_recursive_absolute(dst) != OK and not DirAccess.dir_exists_absolute(dst):
		return false
	var access := DirAccess.open(src)
	if access == null:
		return false
	for name in access.get_directories():
		if not await _copy(src.path_join(name), dst.path_join(name), true):
			return false
	for name in access.get_files():
		if not await _copy(src.path_join(name), dst.path_join(name), false):
			return false
	return true


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _remove(path: String) -> void:
	var access := DirAccess.open(path)
	if access != null:
		for name in access.get_directories():
			_remove(path.path_join(name))
		for name in access.get_files():
			DirAccess.remove_absolute(path.path_join(name))
	DirAccess.remove_absolute(path)
