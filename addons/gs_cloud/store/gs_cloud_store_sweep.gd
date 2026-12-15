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


## Fills [param on_disk] with the objects in [param dir] as `hash -> size` and returns how many lost ones it deleted. An empty
## file whose name is not the hash of nothing is a lost object, not content: on web a value the browser could no longer read
## comes back as an empty file (gs_web.js). Kept, it would pass has() and fail the mount's verification; removed, the index
## drops it and it is fetched again.
static func scan_objects(dir: String, on_disk: Dictionary[String, int]) -> int:
	var emptied := 0
	for rel in GSPaths.list_files_recursive(dir):
		var name := rel.get_file()
		if name.length() != 64:
			continue
		var path := dir.path_join(rel)
		var size := GSPaths.file_size(path)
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
