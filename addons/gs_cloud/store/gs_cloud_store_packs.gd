extends RefCounted

## The built packs ([GSCloudMounter] writes one `.pck` per mounted set under [method GSCloudConfig.packs_dir]) and their
## markers under [method GSCloudConfig.built_dir]: removing those no installed content owns, and keeping the rest within
## the cache size. A pack that is the only copy of its objects (gs_cloud_store_packed.gd) counts as the objects do and leaves with them.
## Static and takes the store as [RefCounted], like the other store halves.

const CHANNEL := "cloud.store"


## The name prefix [method GSCloudMounter._pack_path] gives every pack of one content id and version.
static func prefix_of(id: String, version: String) -> String:  # hot-script: menu pack ownership, at open or delete
	return "%s-%s-" % [GSPaths.slugify(id), GSPaths.slugify(version)]


## Removes built packs and markers that no inventory record owns (the content was uninstalled or evicted), then, when the
## store has a size limit, the least recently written packs of content not in use until the packs fit under it. A pack
## the engine still holds open may refuse to go (Windows); it stays and is counted. Returns `{orphans, evicted, freed, kept}`.
static func prune(store: RefCounted) -> Dictionary[String, int]:
	var config: GSCloudConfig = store.config
	var out: Dictionary[String, int] = {"orphans": 0, "evicted": 0, "freed": 0, "kept": 0}
	var owners := owners_of(store)
	var dir := config.packs_dir()
	var live: Array[Dictionary] = []
	var total := 0
	for rel in GSPaths.list_files_recursive(dir):
		var name := rel.get_file()
		var path := dir.path_join(rel)
		if not name.ends_with(".pck"):
			_sweep_leftover(path)
			continue
		var size := maxi(0, GSPaths.file_size(path))
		var key := _owner(owners, name)
		if key == "":
			# No record at all is a lost inventory, not an uninstall: then the only copy of something stays.
			if (not owners.is_empty() or not store._packed.has_sole(path)) \
					and store._packed.drop_pack(store, path, store.packs.hashes_used_outside(PackedStringArray())):
				out["orphans"] += 1
				out["freed"] += size
			else:
				out["kept"] += 1
			continue
		if store._packed.has_sole(path):
			continue
		total += size
		live.append({"path": path, "size": size, "key": key, "time": FileAccess.get_modified_time(path)})
	for rel in GSPaths.list_files_recursive(config.built_dir()):
		if _owner(owners, rel.get_file()) == "":
			DirAccess.remove_absolute(config.built_dir().path_join(rel))
	var limit: int = store._limit_bytes
	if limit > 0 and total > limit:
		live.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a["time"]) < int(b["time"]))
		for p in live:
			if total <= limit:
				break
			var key := str(p["key"])
			if store.packs.records.get(key, {}).get("pinned", false) \
					or (store.in_use_fn.is_valid() and bool(store.in_use_fn.call(key))):
				continue
			if store._packed.drop_pack(store, str(p["path"]), store._index):
				total -= int(p["size"])
				out["evicted"] += 1
				out["freed"] += int(p["size"])
				var marker := config.built_dir().path_join(str(p["path"]).get_file())
				if FileAccess.file_exists(marker):
					DirAccess.remove_absolute(marker)
			else:
				out["kept"] += 1
	if int(out["orphans"]) + int(out["evicted"]) > 0:
		GSLog.info(CHANNEL, "removed built packs", {"orphans": out["orphans"], "evicted": out["evicted"], "freed": GSPaths.format_bytes(int(out["freed"]))})
	return out


## Name prefix -> key of every inventory record.
static func owners_of(store: RefCounted) -> Dictionary:  # hot-script: menu pack ownership, at open or delete
	var owners: Dictionary = {}
	for key: String in store.packs.records:
		var r: Dictionary = store.packs.records[key]
		owners[prefix_of(str(r["id"]), str(r["version"]))] = key
	return owners


## The record that owns the pack file [param file_name], or "".
static func owner_of(store: RefCounted, file_name: String) -> String:  # hot-script: menu pack ownership, at open or delete
	return _owner(owners_of(store), file_name)


## Removes a sidecar whose pack is gone, and a build that a crash left unfinished an hour ago.
static func _sweep_leftover(path: String) -> void:
	var gone := path.ends_with(".pck.objects") and not FileAccess.file_exists(path.trim_suffix(".objects"))
	var made := int(FileAccess.get_modified_time(path))
	if gone or (path.ends_with(".part") and made > 0 and int(Time.get_unix_time_from_system()) - made > 3600):
		DirAccess.remove_absolute(path)


static func _owner(owners: Dictionary, file_name: String) -> String:  # hot-script: menu pack ownership, at open or delete
	for p: String in owners:
		if file_name.begins_with(p):
			return str(owners[p])
	return ""
