extends RefCounted

## What [GSCloudStore] removes under pressure and in what order, in a file of its own so the store stays inside the
## size budget. Nothing here is used on its own.


## Whether [param h] is claimed by content mounted or downloaded in this process. A ref from an earlier session does not count.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func held_now(store: RefCounted, h: String) -> bool:
	for k: Variant in (store._index[h]["refs"] as Array):
		if store._session_keys.has(k) or (store.in_use_fn.is_valid() and bool(store.in_use_fn.call(k))):
			return true
	return false


## Removes objects, least recently used first, until [param target] bytes are freed: unreferenced ones, then those whose
## only refs are from an earlier session (other maps' art nobody has mounted since the page opened). Pinned and held ones stay,
## and so do the [param protect] hashes (the content a sync is making room for).
## Returns `{freed, candidates}`.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func evict(store: RefCounted, target: int, protect: PackedStringArray = PackedStringArray()) -> Dictionary:
	var index: Dictionary = store._index
	var pinned: Dictionary = store.packs.pinned_hashes()
	var fresh: Array = []
	var stale: Array = []
	for h in index:
		if pinned.has(h) or protect.has(h):
			continue
		if (index[h]["refs"] as Array).is_empty():
			fresh.append(h)
		elif not held_now(store, h):
			stale.append(h)
	var by_use := func(a: String, b: String) -> bool: return int(index[a]["used"]) < int(index[b]["used"])
	fresh.sort_custom(by_use)
	stale.sort_custom(by_use)
	var candidates := fresh + stale

	var keep := _staying(store, pinned, protect)
	var start: int = store._total_bytes
	for h in candidates:
		if start - int(store._total_bytes) >= target:
			break
		if index.has(h) and not store.remove_object(h, keep): # one may have gone with the pack of an earlier one
			GSLog.warn(store.CHANNEL, "could not evict object", {"hash": h.substr(0, 12)})
			continue
		store._forget(h)
	GSWeb.sync_filesystem()
	store.flush_index()
	return {"freed": start - int(store._total_bytes), "candidates": candidates}


## What a built pack must hand back before it goes: every hash not up for eviction.
static func _staying(store: RefCounted, pinned: Dictionary, protect: PackedStringArray) -> Dictionary:  # hot-script: menu cache eviction before a download # perf-lint: allow untyped_array sets of hashes
	var keep := pinned.duplicate()  # perf-lint: allow alloc once per eviction
	for h in protect:
		keep[h] = true
	for h: String in store._index:
		if held_now(store, h):
			keep[h] = true
	return keep
