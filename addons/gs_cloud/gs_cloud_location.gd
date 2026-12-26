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
	"index.json", "inventory.json", "mirrors_seen.json",
]
## In the launcher's folder: one line per folder outside it that players chose, so the launcher's
## "clear downloads" reaches them too.
const ELSEWHERE := "elsewhere.txt"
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
		target = _own_folder(target.simplify_path())
		if not target.is_absolute_path() or not writable(target):
			return GSResult.fail(GSError.CODE_IO, "That folder cannot be written to.", target)
	var cfg := ConfigFile.new()
	cfg.load(prefs_path)
	# Before the first start a pending move has not happened yet: the files are still at its source.
	var pending := str(cfg.get_value("storage", "move_from", ""))
	var from := pending if _active == "" and pending != "" else current()
	var to := target if target != "" else default_dir()
	if _inside(to, from) or _inside(from, to):
		return GSResult.fail(GSError.CODE_INVALID, "Pick a folder outside the current one.", to)
	cfg.set_value("storage", "dir", target)
	cfg.set_value("storage", "move_from", "" if _same(from, to) else from)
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
		return _active
	if from != "" and not _same(from, target):
		if not await _move(from, target):
			notice = "Downloads could not be moved to %s. Still using %s." % [_shown(target), _shown(from)]
			GSLog.warn("cloud", notice)
			_active = from
			return _active
		cfg.set_value("storage", "move_from", "")
		cfg.save(prefs_path)
	_active = target
	_tell_launcher()
	return _active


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


static func _shown(dir: String) -> String:
	return ProjectSettings.globalize_path(dir)


static func _same(a: String, b: String) -> bool:
	return _shown(a).simplify_path() == _shown(b).simplify_path()


static func _inside(dir: String, parent: String) -> bool:
	return _shown(dir).simplify_path().begins_with(_shown(parent).simplify_path() + "/")


static func _own_folder(dir: String) -> String:
	if dir.get_file() == SUBDIR or FileAccess.file_exists(dir.path_join("index.json")):
		return dir
	var access := DirAccess.open(dir)
	if access == null:
		return dir
	access.include_hidden = true
	if access.get_files().is_empty() and access.get_directories().is_empty():
		return dir
	return dir.path_join(SUBDIR)


## Renames where it can, else copies; originals are deleted only once everything arrived.
static func _move(from: String, to: String) -> bool:
	var renamed: PackedStringArray = []
	var copied: PackedStringArray = []
	for entry in ENTRIES:
		var src := from.path_join(entry)
		var dst := to.path_join(entry)
		var is_dir := DirAccess.dir_exists_absolute(src)
		if not is_dir and not FileAccess.file_exists(src):
			continue
		var taken := FileAccess.file_exists(dst) or DirAccess.dir_exists_absolute(dst)
		if not taken and DirAccess.rename_absolute(src, dst) == OK:
			renamed.append(entry)
			continue
		var ok: bool = await _copy(src, dst, is_dir)
		if not ok:
			for back in renamed:
				DirAccess.rename_absolute(to.path_join(back), from.path_join(back))
			return false
		copied.append(entry)
	for entry in copied:
		_remove(from.path_join(entry))
	return true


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


static func _remove(path: String) -> void:
	var access := DirAccess.open(path)
	if access != null:
		for name in access.get_directories():
			_remove(path.path_join(name))
		for name in access.get_files():
			DirAccess.remove_absolute(path.path_join(name))
	DirAccess.remove_absolute(path)
