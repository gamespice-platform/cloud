extends RefCounted

## The objects whose only copy is inside a built pack. [GSCloudMounter] copies every object into one `.pck` per mounted set, and
## keeping both stored each map twice (876 MiB of objects beside 872 MiB of packs after one map). So once a pack is complete its files
## are hashed where they lie, `<pack>.pck.objects` records what it holds (hash, offset, size), and the matching object files go.
## Nothing is deleted that was not just read back from the pack with the same SHA-256, and [method extract] writes an object out again
## when something needs it as a file. The sidecar is written before the first delete, so a stop at any point loses nothing.
## Not on web: there packs are built in memory and the objects are the only stored copy ([method GSCloudConfig.packs_persisted]).
##
## A hosted solo game is two processes on one cache. A process building a pack holds a `.part` in the packs directory, one deleting
## objects holds [constant DELETING]; each makes its own mark before looking for the other's, so no source vanishes mid build.

const CHANNEL := "cloud.store"
const _Packs := preload("gs_cloud_store_packs.gd")

const SIDECAR := ".objects"
const CLAIM := ".claim"
const DELETING := "deleting"
const HEADER := "gs-packed 1"

## A claim or `.part` older than this was left by a process that died.
const STALE_SEC := 600
## One delete pass stops here and the next goes on, so a builder never waits long.
const DELETE_MSEC := 5000
const BUILD_WAIT_MSEC := 15000
const CHUNK := 1 << 20


## One pack on its way through the worker thread.
class Job:
	extends RefCounted
	var pack := ""
	var sidecar := ""
	var objects_dir := ""
	var size := 0
	## hash -> [offset, size]
	var objects: Dictionary[String, PackedInt64Array] = {}
	var lent: Dictionary[String, bool] = {}
	## Only object files at least this old go (unix s); 0 is any age.
	var before := 0
	var deleted := 0
	var freed := 0
	var ready := false
	var finished := false
	var stop := false


var config: GSCloudConfig

## pack path -> {size: int, objects: Dictionary[String, PackedInt64Array]}
var _books: Dictionary[String, Dictionary] = {}
## Objects written out as files for a caller in this process; not deleted again while it runs.
var _lent: Dictionary[String, bool] = {}
var _refreshed_ms := -100000
var _running := false
var _job: Job = null


func _init(p_config: GSCloudConfig) -> void:
	config = p_config


## Loads the sidecars, at most once a second unless [param force]: the other process may have moved objects into a pack since.
func refresh(force: bool = false) -> void:  # hot-script: menu content cache lookup while a download, mount or delete runs
	if not config.packs_persisted():
		return
	var now := Time.get_ticks_msec()
	if not force and now - _refreshed_ms < 1000:
		return
	_refreshed_ms = now
	var dir := config.packs_dir()
	var seen: Dictionary[String, bool] = {}
	if DirAccess.dir_exists_absolute(dir):
		for name in DirAccess.get_files_at(dir):
			if name.ends_with(".pck" + SIDECAR):
				var pack := dir.path_join(name.trim_suffix(SIDECAR))
				seen[pack] = true
				if not _books.has(pack):
					_load_book(pack)
	for pack: String in _books.keys():
		if not seen.has(pack):
			_books.erase(pack)


func _load_book(pack: String) -> void:
	var lines := FileAccess.get_file_as_string(pack + SIDECAR).split("\n", false)
	if lines.is_empty():
		return
	var head := lines[0].split("|")
	if head.size() != 3 or head[0] != HEADER or int(head[2]) != lines.size() - 1 or FileAccess.get_size(pack) != int(head[1]):
		return
	var objects: Dictionary[String, PackedInt64Array] = {}
	for i in range(1, lines.size()):
		var row := lines[i].split(" ")
		if row.size() != 3 or row[0].length() != 64:
			return
		objects[row[0]] = PackedInt64Array([int(row[1]), int(row[2])])
	_books[pack] = {"size": int(head[1]), "objects": objects}


## The pack holding [param sha], or "". A pack deleted or cut short since its sidecar was read does not count.
func _find(sha: String, except: String = "") -> String:  # hot-script: menu content cache lookup while a download, mount or delete runs
	for pack in _books:
		if pack != except and (_books[pack]["objects"] as Dictionary).has(sha) and FileAccess.get_size(pack) == int(_books[pack]["size"]):
			return pack
	return ""


## With [param known] (the index lists the object, so its file just went) the sidecars are read again at once: the other process of a
## hosted game may have packed it this very second, and a "no" would download it a second time.
func holds(sha: String, known: bool = false) -> bool:  # hot-script: menu content cache lookup while a download, mount or delete runs
	if not config.packs_persisted():
		return false
	if _find(sha) != "":
		return true
	refresh(known)
	return _find(sha) != ""


## Adds what the packs hold to the object walk at open as `hash -> size`, so the index keeps those objects.
func add_to(on_disk: Dictionary[String, int]) -> void:
	refresh(true)
	for pack in _books:
		var objects: Dictionary[String, PackedInt64Array] = _books[pack]["objects"]
		for sha in objects:
			if not on_disk.has(sha):
				on_disk[sha] = objects[sha][1]


func read(sha: String) -> GSResult:
	var pack := _find(sha)
	var f := FileAccess.open(pack, FileAccess.READ) if pack != "" else null
	if f == null:
		return GSResult.fail(GSError.CODE_IO, "Object is not cached.", sha.substr(0, 16))
	var at: PackedInt64Array = _books[pack]["objects"][sha]
	f.seek(at[0])
	return GSResult.success(f.get_buffer(at[1]))


## Writes the packed object [param sha] out to [param dest]; false when no pack holds it or the bytes do not match.
func extract(sha: String, dest: String) -> bool:  # hot-script: menu content cache lookup while a download, mount or delete runs
	var pack := _find(sha)
	if pack == "":
		return false
	_lent[sha] = true
	var at: PackedInt64Array = _books[pack]["objects"][sha]
	return _copy_out(pack, at, sha, dest, config.partials_dir())


## [method extract] for every packed one of [param sources] (hash -> object path) with no file, off the main thread.
func extract_missing(sources: Dictionary[String, String]) -> void:
	var rows: Array[Array] = []
	for sha in sources:
		if not FileAccess.file_exists(sources[sha]):
			var pack := _find(sha)
			if pack != "":
				_lent[sha] = true
				rows.append([pack, _books[pack]["objects"][sha], sha, sources[sha]])
	if rows.is_empty():
		return
	var tmp := config.partials_dir()
	await _off_main(func() -> void:
		for r in rows:
			_copy_out(r[0], r[1], r[2], r[3], tmp))


static func _copy_out(pack: String, at: PackedInt64Array, sha: String, dest: String, tmp_dir: String) -> bool:  # hot-script: menu cache upkeep on a worker, after a mount or at open
	var f := FileAccess.open(pack, FileAccess.READ)
	if f == null or not GSPaths.ensure_parent_dir(dest).ok or not GSPaths.ensure_dir(tmp_dir).ok:
		return false
	var tmp := tmp_dir.path_join("%s.%d.out" % [sha, OS.get_process_id()])
	var out := FileAccess.open(tmp, FileAccess.WRITE)
	if out == null:
		return false
	var good := _hash_slice(f, at, out) == sha
	good = good and out.get_error() == OK
	out.close()
	if good and DirAccess.rename_absolute(tmp, dest) == OK:
		return true
	DirAccess.remove_absolute(tmp)
	return FileAccess.file_exists(dest)


## SHA-256 of a slice of [param f], copied to [param out] on the way when given.
static func _hash_slice(f: FileAccess, at: PackedInt64Array, out: FileAccess = null) -> String:  # hot-script: menu cache upkeep on a worker, after a mount or at open
	var hasher := HashingContext.new()
	hasher.start(HashingContext.HASH_SHA256)
	f.seek(at[0])
	var left := at[1]
	while left > 0:
		var chunk := f.get_buffer(mini(left, CHUNK))
		if chunk.is_empty():
			return ""
		hasher.update(chunk)
		if out != null:
			out.store_buffer(chunk)
		left -= chunk.size()
	return hasher.finish().hex_encode()


## Whether [param pack] is the only place some object is.
func has_sole(pack: String) -> bool:
	if _books.has(pack):
		for sha: String in _books[pack]["objects"]:
			if _is_sole(sha, pack):
				return true
	return false


func _is_sole(sha: String, pack: String) -> bool:  # hot-script: menu content cache lookup while a download, mount or delete runs
	return not FileAccess.file_exists(_object_path(config.objects_dir(), sha)) and _find(sha, pack) == ""


static func _object_path(dir: String, sha: String) -> String:  # hot-script: menu content cache lookup while a download, mount or delete runs
	return dir.path_join("%s/%s" % [sha.substr(0, 2), sha])


## Removes [param pack] with its sidecar and forgets what only it held, after writing out the objects in [param keep].
## False, with everything left in place, when one could not be written or the engine has the pack open (Windows).
func drop_pack(store: RefCounted, pack: String, keep: Dictionary) -> bool:  # hot-script: menu content cache lookup while a download, mount or delete runs
	var lost: Array[String] = []
	if _books.has(pack):
		for sha: String in _books[pack]["objects"]:
			if not _is_sole(sha, pack):
				continue
			if not keep.has(sha):
				lost.append(sha)
			elif not extract(sha, _object_path(config.objects_dir(), sha)):
				return false
	if DirAccess.remove_absolute(pack) != OK and FileAccess.file_exists(pack):
		return false
	DirAccess.remove_absolute(pack + SIDECAR)
	_books.erase(pack)
	for sha in lost:
		store._forget(sha)
	return true


## Removes every pack holding [param sha]; false when one is mounted or could not go.
func remove(store: RefCounted, sha: String, keep: Dictionary) -> bool:  # hot-script: menu content cache lookup while a download, mount or delete runs
	for pack: String in _books.keys():
		if not (_books[pack]["objects"] as Dictionary).has(sha):
			continue
		var owner := _Packs.owner_of(store, pack.get_file())
		if owner != "" and store.in_use_fn.is_valid() and bool(store.in_use_fn.call(owner)):
			return false
		if not drop_pack(store, pack, keep):
			return false
	return true


func clear() -> void:
	_books.clear()
	_lent.clear()


## Deletes the object files that built packs of installed content already hold. [param resume] (at open) also finishes a pass
## that was cut short: it takes only files older than the sidecar, never one written out since. Returns the bytes freed.
func reclaim(store: RefCounted, resume: bool = false) -> int:  # hot-script: menu cache upkeep on a worker, after a mount or at open
	if not config.packs_persisted():
		return 0
	var tree := Engine.get_main_loop() as SceneTree
	while _running and tree != null:
		await tree.process_frame
	_running = true
	refresh(true)
	var freed := 0
	var dir := config.packs_dir()
	var names := DirAccess.get_files_at(dir) if DirAccess.dir_exists_absolute(dir) else PackedStringArray()
	for name in names:
		var pack := dir.path_join(name)
		if not name.ends_with(".pck") or _Packs.owner_of(store, name) == "" or (_books.has(pack) and not resume):
			continue
		freed += await _reclaim_pack(pack)
	_running = false
	return freed


func _reclaim_pack(pack: String) -> int:  # hot-script: menu cache upkeep on a worker, after a mount or at open
	var job := Job.new()
	job.pack = pack
	job.sidecar = pack + SIDECAR
	job.objects_dir = config.objects_dir()
	job.size = FileAccess.get_size(pack)
	if _books.has(pack):
		job.objects = _books[pack]["objects"]
		job.before = int(FileAccess.get_modified_time(job.sidecar))
		job.ready = true
	_job = job
	var tree := Engine.get_main_loop() as SceneTree
	var stop := func() -> void: job.stop = true
	if tree != null:
		tree.root.tree_exiting.connect(stop)
	if not job.ready:
		await _off_main(_index_pack.bind(job))
		if job.ready:
			_books[pack] = {"size": job.size, "objects": job.objects}
	# Another process may be building a pack from these files: look again each second, and leave it to the next open after that.
	var tries := 0
	while job.ready and not job.finished and not job.stop and tries < 120:
		tries += 1
		job.lent = _lent.duplicate()
		await _off_main(_delete_pass.bind(job))
		if not job.finished and tree != null:
			await tree.create_timer(1.0, true, false, true).timeout
	if tree != null and tree.root.tree_exiting.is_connected(stop):
		tree.root.tree_exiting.disconnect(stop)
	_job = null
	if job.deleted > 0:
		GSLog.info(CHANNEL, "dropped objects a built pack already holds", {
			"pack": pack.get_file(), "objects": job.deleted, "freed": GSPaths.format_bytes(job.freed)})
	return job.freed


## Worker: hashes every file in the pack and writes the sidecar.
static func _index_pack(job: Job) -> void:  # hot-script: menu cache upkeep on a worker, after a mount or at open
	var claim := job.pack + CLAIM
	if DirAccess.make_dir_absolute(claim) != OK and _fresh(claim):
		return # the other process is at it
	var f := FileAccess.open(job.pack, FileAccess.READ)
	var slices := directory_of(f) if f != null else ([] as Array[PackedInt64Array])
	var lines := PackedStringArray()
	for at in slices:
		var sha := "" if job.stop else _hash_slice(f, at)
		if sha == "":
			DirAccess.remove_absolute(claim)
			return
		if not job.objects.has(sha):
			job.objects[sha] = at
			lines.append("%s %d %d" % [sha, at[0], at[1]])
	if not lines.is_empty():
		var text := "%s|%d|%d\n%s\n" % [HEADER, job.size, lines.size(), "\n".join(lines)]
		var aside := "%s.%d" % [job.sidecar, OS.get_process_id()]
		job.ready = GSPaths.write_bytes(aside, text.to_utf8_buffer()).ok and DirAccess.rename_absolute(aside, job.sidecar) == OK
	DirAccess.remove_absolute(claim)


## Worker: deletes the object files the sidecar covers, for [constant DELETE_MSEC] at most and not while a pack is being built.
static func _delete_pass(job: Job) -> void:  # hot-script: menu cache upkeep on a worker, after a mount or at open
	var dir := job.pack.get_base_dir()
	var mark := dir.path_join(DELETING)
	if DirAccess.make_dir_absolute(mark) != OK and _fresh(mark):
		return
	var until := Time.get_ticks_msec() + DELETE_MSEC
	var done := not _building(dir) and FileAccess.get_size(job.pack) == job.size and FileAccess.file_exists(job.sidecar)
	if done:
		for sha in job.objects:
			if job.stop or Time.get_ticks_msec() > until:
				done = false
				break
			var path := _object_path(job.objects_dir, sha)
			if job.lent.has(sha) or not FileAccess.file_exists(path):
				continue
			if job.before > 0 and int(FileAccess.get_modified_time(path)) >= job.before:
				continue
			var size := job.objects[sha][1]
			if FileAccess.get_size(path) == size and DirAccess.remove_absolute(path) == OK:
				job.deleted += 1
				job.freed += size
	job.finished = done
	DirAccess.remove_absolute(mark)


static func _fresh(path: String) -> bool:  # hot-script: menu content cache lookup while a download, mount or delete runs
	var made := int(FileAccess.get_modified_time(path))
	return made > 0 and int(Time.get_unix_time_from_system()) - made < STALE_SEC


static func _building(dir: String) -> bool:
	for name in DirAccess.get_files_at(dir):
		if name.ends_with(".part") and _fresh(dir.path_join(name)):
			return true
	return false


## Called by a builder after it made its `.part`: waits out a delete pass that started first.
func wait_for_deletes() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	var mark := config.packs_dir().path_join(DELETING)
	var until := Time.get_ticks_msec() + BUILD_WAIT_MSEC
	while tree != null and Time.get_ticks_msec() < until and DirAccess.dir_exists_absolute(mark) and _fresh(mark):
		await tree.process_frame


## Offset and size of every file in a format 3 or 4 pack (Godot 4.5 to 4.7), as [PCKPacker] writes it; empty for anything else.
static func directory_of(f: FileAccess) -> Array[PackedInt64Array]:  # hot-script: menu cache upkeep on a worker, after a mount or at open
	var none: Array[PackedInt64Array] = []
	var length := f.get_length()
	if length < 40 or f.get_32() != 0x43504447 or not (f.get_32() in [3, 4]):
		return none
	f.seek(20)
	var flags := f.get_32()
	var base := f.get_64()
	var directory := f.get_64()
	# Bit 0 is an encrypted directory, bit 1 offsets relative to the base, bit 2 files kept outside the pack.
	if flags & ~2 != 0 or directory < 40 or directory + 4 > length:
		return none
	f.seek(directory)
	var count := f.get_32()
	var out: Array[PackedInt64Array] = []
	for i in count:
		var name_length := f.get_32()
		if f.get_position() + name_length + 36 > length:
			return none
		f.seek(f.get_position() + name_length)
		var offset := f.get_64() + (base if flags & 2 else 0)
		var size := f.get_64()
		f.seek(f.get_position() + 16)
		if f.get_32() != 0 or offset < 0 or size < 0 or offset + size > length:
			return none
		out.append(PackedInt64Array([offset, size]))
	return out


## Re-hashes what only a pack holds and drops a pack that no longer matches. Returns how many objects that lost.
func verify(store: RefCounted) -> int:
	var lost := 0
	for pack: String in _books.keys():
		var objects: Dictionary[String, PackedInt64Array] = _books[pack]["objects"]
		var good: bool = await _off_main(func() -> bool:
			var f := FileAccess.open(pack, FileAccess.READ)
			for sha in objects:
				if f == null or _hash_slice(f, objects[sha]) != sha:
					return false
			return true)
		if not good:
			var had: int = store._index.size()
			GSLog.warn(CHANNEL, "a built pack failed verification; dropping it", {"pack": pack.get_file()})
			drop_pack(store, pack, {})
			lost += had - int(store._index.size())
	return lost


## [param work] on a worker thread, awaited frame by frame; inline with no tree to wait on.
static func _off_main(work: Callable) -> Variant:  # hot-script: menu cache upkeep on a worker, after a mount or at open
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or OS.has_feature("web"):
		return work.call()  # perf-lint: allow dynamic_call once per pack
	var result: Array = [null]
	var task := WorkerThreadPool.add_task(func() -> void: result[0] = work.call(), false, "gs-cloud packed objects")
	while not WorkerThreadPool.is_task_completed(task):
		await tree.process_frame
	WorkerThreadPool.wait_for_task_completion(task)
	return result[0]
