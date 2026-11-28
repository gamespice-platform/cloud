extends RefCounted

## Content downloaded with "keep after restart" off: deleted when the store next opens, before anything loads, through the same
## delete path as every other removal (so native and web behave alike). Static and takes the store as [RefCounted], like the other store halves.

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
