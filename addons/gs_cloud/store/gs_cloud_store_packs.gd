extends RefCounted

## The built packs ([GSCloudMounter] writes one `.pck` per mounted set under [method GSCloudConfig.packs_dir]) and their
## markers under [method GSCloudConfig.built_dir]: removing those no installed content owns, and keeping the rest within
## the cache size. They are a second copy, rebuilt from the objects on the next mount, so removing one loses nothing.
## Static and takes the store as [RefCounted], like the other store halves.

const CHANNEL := "cloud.store"


## The name prefix [method GSCloudMounter._pack_path] gives every pack of one content id and version.
static func prefix_of(id: String, version: String) -> String:
	return "%s-%s-" % [GSPaths.slugify(id), GSPaths.slugify(version)]


## Removes built packs and markers that no inventory record owns (the content was uninstalled or evicted), then, when the
## store has a size limit, the least recently written packs of content not in use until the packs fit under it. A pack
## the engine still holds open may refuse to go (Windows); it stays and is counted. Returns `{orphans, evicted, freed, kept}`.
static func prune(store: RefCounted) -> Dictionary[String, int]:
	var config: GSCloudConfig = store.config
	var out: Dictionary[String, int] = {"orphans": 0, "evicted": 0, "freed": 0, "kept": 0}
	var owners: Dictionary = {} # name prefix -> record key
	for key: String in store.packs.records:
		var r: Dictionary = store.packs.records[key]
		owners[prefix_of(str(r["id"]), str(r["version"]))] = key
	var dir := config.packs_dir()
	var live: Array[Dictionary] = []
	var total := 0
	for rel in GSPaths.list_files_recursive(dir):
		var name := rel.get_file()
		if not name.ends_with(".pck"):
			continue
		var path := dir.path_join(rel)
		var size := maxi(0, GSPaths.file_size(path))
		var key := _owner(owners, name)
		if key == "":
			if DirAccess.remove_absolute(path) == OK:
				out["orphans"] += 1
				out["freed"] += size
			else:
				out["kept"] += 1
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
			if DirAccess.remove_absolute(str(p["path"])) == OK:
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


static func _owner(owners: Dictionary, file_name: String) -> String:
	for p: String in owners:
		if file_name.begins_with(p):
			return str(owners[p])
	return ""
