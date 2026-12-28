extends RefCounted

## Content downloaded with "keep after restart" off: deleted when the store next opens, before anything loads, through the same
## delete path as every other removal (so native and web behave alike). Static and takes the store as [RefCounted], like the other store halves. Also the lost-object scan the store runs at open.

const CHANNEL := "cloud.store"


## Deletes every ephemeral pack that is not pinned. An object a kept or pinned pack also needs stays. Returns `{packs, freed}`.
static func sweep(store: RefCounted) -> Dictionary:
	var gone := 0
	var freed := 0
	for key: String in store.packs.records.keys():
		var r: Dictionary = store.packs.records.get(key, {})
		if not bool(r.get("ephemeral", false)):
			continue
		if bool(r.get("pinned", false)):
			r["ephemeral"] = false
			store.packs.dirty = true
			continue
		var done: GSResult = store.delete(str(r["id"]), str(r["version"]))
		if done.ok:
			gone += 1
			freed += int(done.value)
		else:
			GSLog.warn(CHANNEL, "could not sweep ephemeral content", {"key": key, "detail": done.error.message})
	if gone > 0:
		GSLog.info(CHANNEL, "swept ephemeral content", {"packs": gone, "freed": GSPaths.format_bytes(freed)})
	return {"packs": gone, "freed": freed}


## The player turned "keep after restart" back on: what is held now stays. Returns how many packs it rescued.
static func keep_all(store: RefCounted) -> int:
	var n := 0
	for key: String in store.packs.records:
		if bool(store.packs.records[key].get("ephemeral", false)):
			store.packs.records[key]["ephemeral"] = false
			n += 1
	if n > 0:
		store.packs.dirty = true
		store.flush_index()
	return n


## SHA-256 of zero bytes: the one object name an empty file may legitimately have.
const EMPTY_SHA256 := "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"


## The [GSLoadProgress] stage of a scan running off the main thread.
const SCAN_STAGE := &"content_cache"


## Counters the scanning thread writes and the main thread reads.
class Progress:
	extends RefCounted
	var done := 0
	var total := 0
	var emptied := 0


## [method scan_objects] on a worker thread, awaiting frames until it is done: a cold cache of thousands of objects took 30 s,
## and on the main thread the window froze for all of it. Inline on web (its user:// calls are proxied to the main thread) and
## with no [SceneTree] to wait on.
static func scan_off_thread(dir: String, on_disk: Dictionary[String, int]) -> int:  # hot-script: menu cache scan at open
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or GSPlatform.is_web():
		return scan_objects(dir, on_disk)
	var progress := Progress.new()
	var task := WorkerThreadPool.add_task(
		func() -> void: progress.emptied = scan_objects(dir, on_disk, progress), false, "gs-cloud cache scan"
	)
	GSLoadProgress.set_label(SCAN_STAGE, "Checking downloaded content")
	while not WorkerThreadPool.is_task_completed(task):
		if progress.total > 0:
			GSLoadProgress.report(SCAN_STAGE, progress.done, progress.total)
		await tree.process_frame
	WorkerThreadPool.wait_for_task_completion(task)
	GSLoadProgress.finish(SCAN_STAGE)
	return progress.emptied


## Fills [param on_disk] with the objects in [param dir] as `hash -> size` and returns how many lost ones it deleted. An empty
## file whose name is not the hash of nothing is a lost object, not content: on web a value the browser could no longer read
## comes back as an empty file (gs_web.js). Kept, it would pass has() and fail the mount's verification; removed, the index
## drops it and it is fetched again.
static func scan_objects(dir: String, on_disk: Dictionary[String, int], progress: Progress = null) -> int:  # hot-script: menu cache scan at open
	var emptied := 0
	var rels := GSPaths.list_files_recursive(dir)
	if progress != null:
		progress.total = rels.size()
	for rel in rels:
		if progress != null:
			progress.done += 1
		var name := rel.get_file()
		if name.length() != 64:
			continue
		var path := dir.path_join(rel)
		# A stat, not an open: a virus scanner reads every file a program opens.
		var size := FileAccess.get_size(path)
		if size < 0:
			continue # gone since the listing: another process's built pack holds it now
		if size == 0 and name != EMPTY_SHA256:
			DirAccess.remove_absolute(path)
			emptied += 1
			continue
		on_disk[name] = size
	return emptied


## What an older build left in the persisted cache on web, removed at open: partials nothing resumes, and packs (API 46),
## a second copy of every object played that each page load read into memory; they are rebuilt in memory when mounted.
static func drop_web_leftovers(config: GSCloudConfig) -> void:
	if not config.partials_persisted():
		GSPaths.remove_tree(config.persisted_partials_dir())
	if not config.packs_persisted() and DirAccess.dir_exists_absolute(config.persisted_packs_dir()):
		GSPaths.remove_tree(config.persisted_packs_dir())
		GSWeb.sync_filesystem()
		GSLog.info(CHANNEL, "removed the packs an older build persisted")


## [method GSCloudStore.sweep_partials].
static func sweep_partials(store: RefCounted, max_age_sec: float) -> int:  # hot-script: menu partial sweep at open
	var config: GSCloudConfig = store.config
	var now := int(Time.get_unix_time_from_system())
	var removed := 0

	for name in GSPaths.list_files_recursive(config.partials_dir()):
		var path := config.partials_dir().path_join(name)
		var hash_of := String(name).get_file().get_basename()
		if hash_of.length() == 64 and (FileAccess.file_exists(store.path_for(hash_of)) or store._packed.holds(hash_of)):
			DirAccess.remove_absolute(path)
			removed += 1
			continue

		var modified := FileAccess.get_modified_time(path)
		if modified > 0 and (now - modified) < int(max_age_sec):
			continue
		DirAccess.remove_absolute(path)
		removed += 1

	if removed > 0:
		if config.partials_persisted():
			GSWeb.sync_filesystem()
		GSLog.debug(CHANNEL, "swept stale partials", {"count": removed})  # perf-lint: allow alloc once per sweep

	return removed
