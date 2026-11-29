class_name GSCloudScopeQuota
extends RefCounted

## A per-scope storage limit over the pack book: what a game or server holds, and making room under its quota by dropping the scope's
## oldest packs first. Never touches a pinned pack, one mounted or downloading in this process, or one the caller protects (the current join).
## Static, and takes the store as [RefCounted] like the other store halves, so [GSCloudStore] and this file never refer to each other.

const CHANNEL := "cloud.quota"
const ACTIONS: Array[Dictionary] = [
	{"id": "raise_limit", "label": "Raise limit"},
	{"id": "manage_storage", "label": "Manage storage"},
	{"id": "clear_downloaded", "label": "Clear downloaded content"},
]


## Bytes of the packs recorded under [param scope]; an object two of them share counts in both, as [method GSCloudStore.inventory] does.
static func usage(store: RefCounted, scope: String) -> int:
	var n := 0
	for key: String in store.packs.records:
		if (store.packs.records[key].get("scopes", {}) as Dictionary).has(scope):
			n += pack_bytes(store, key)
	return n


## Bytes of the objects pack [param key] needs that the store holds.
static func pack_bytes(store: RefCounted, key: String) -> int:
	var n := 0
	for h: String in (store.packs.records[key]["hashes"] as Array):
		if store._index.has(h):
			n += int(store._index[h]["size"])
	return n


## Makes room for [param incoming] bytes under [param quota] (0 is unlimited) for [param scope] by dropping its packs, least recently used
## in that scope first, skipping [param protect] (content keys). A dropped pack that no other scope holds is deleted, and only objects no
## other pack needs go with it. With [param allow_evict] false nothing is dropped (the background policy stops at its quota instead).
## Succeeds with `{usage, freed, evicted:[keys]}`; fails [code]CODE_QUOTA[/code] without dropping anything when every pack that could go still would not be enough:
## the message is for the player and `error.context` carries `actions`, `scope`, `needed`, `limit`, `pinned_bytes`, `in_use_bytes`.
static func make_room(store: RefCounted, scope: String, quota: int, incoming: int, protect: PackedStringArray = PackedStringArray(), allow_evict: bool = true) -> GSResult:
	var used := usage(store, scope)
	var need := used + incoming - quota
	if quota <= 0 or need <= 0:
		return GSResult.success({"usage": used, "freed": 0, "evicted": []})
	var candidates := _candidates(store, scope, protect)
	var droppable := 0
	for c: Dictionary in candidates:
		droppable += int(c["bytes"])
	if not allow_evict or droppable < need:
		return _refuse(store, scope, quota, incoming, used, protect)
	var evicted: Array = []
	var dropped := 0
	var freed := 0
	for c: Dictionary in candidates:
		if dropped >= need:
			break
		var gone := _drop(store, str(c["key"]), scope)
		if gone >= 0:
			dropped += int(c["bytes"])
			freed += gone
			evicted.append(c["key"])
	if dropped < need:
		return _refuse(store, scope, quota, incoming, used - dropped, protect)
	store.packs.dirty = true
	store.flush_index()
	GSLog.info(CHANNEL, "scope made room", {"scope": scope, "evicted": evicted.size(), "freed": GSPaths.format_bytes(freed)})
	return GSResult.success({"usage": used - dropped, "freed": freed, "evicted": evicted})


## Drops everything [param scope] holds that [method make_room] could: pinned, in-use and [param protect]ed packs stay, and a pack another
## scope holds loses only this scope's claim. Succeeds with `{freed, evicted:[keys], kept}`, `kept` the packs still held for the scope.
static func release(store: RefCounted, scope: String, protect: PackedStringArray = PackedStringArray()) -> GSResult:
	var freed := 0
	var evicted: Array = []
	for c: Dictionary in _candidates(store, scope, protect):
		var gone := _drop(store, str(c["key"]), scope)
		if gone >= 0:
			freed += gone
			evicted.append(c["key"])
	store.packs.dirty = true
	store.flush_index()
	GSLog.info(CHANNEL, "scope released", {"scope": scope, "dropped": evicted.size(), "freed": GSPaths.format_bytes(freed)})
	return GSResult.success({"freed": freed, "evicted": evicted, "kept": _held_count(store, scope)})


static func _held_count(store: RefCounted, scope: String) -> int:
	var n := 0
	for key: String in store.packs.records:
		if (store.packs.records[key].get("scopes", {}) as Dictionary).has(scope):
			n += 1
	return n


## Packs [method make_room] may drop for [param scope], oldest use in the scope first: `[{key, bytes, used}]`.
static func _candidates(store: RefCounted, scope: String, protect: PackedStringArray) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for key: String in store.packs.records:
		var r: Dictionary = store.packs.records[key]
		var scopes: Dictionary = r.get("scopes", {})
		if scopes.has(scope) and not bool(r["pinned"]) and not _held(store, key, protect):
			out.append({"key": key, "bytes": pack_bytes(store, key), "used": int(scopes[scope])})
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a["used"]) < int(b["used"]))
	return out


static func _held(store: RefCounted, key: String, protect: PackedStringArray) -> bool:
	return protect.has(key) or store._session_keys.has(key) or (store.in_use_fn.is_valid() and bool(store.in_use_fn.call(key)))


## Releases [param scope]'s claim on pack [param key]; the pack goes only if no other scope holds it. Returns the bytes freed on disk, or -1 when it could not be removed.
static func _drop(store: RefCounted, key: String, scope: String) -> int:
	var r: Dictionary = store.packs.records[key]
	var stamp := int((r["scopes"] as Dictionary)[scope])
	(r["scopes"] as Dictionary).erase(scope)
	if not (r["scopes"] as Dictionary).is_empty():
		return 0
	var done: GSResult = store.delete(str(r["id"]), str(r["version"]))
	if done.ok:
		return int(done.value)
	(r["scopes"] as Dictionary)[scope] = stamp
	return -1


static func _refuse(store: RefCounted, scope: String, quota: int, incoming: int, used: int, protect: PackedStringArray) -> GSResult:
	var pinned := 0
	var in_use := 0
	for key: String in store.packs.records:
		var r: Dictionary = store.packs.records[key]
		if not (r.get("scopes", {}) as Dictionary).has(scope):
			continue
		if bool(r["pinned"]):
			pinned += pack_bytes(store, key)
		elif _held(store, key, protect):
			in_use += pack_bytes(store, key)
	var needed := used + incoming - quota
	var err := GSError.make(
		GSError.CODE_QUOTA,
		"Not enough room under the %s storage limit: %s more is needed, and everything that could be removed is pinned or in use (%s pinned, %s in use)." % [
			scope, GSPaths.format_bytes(needed), GSPaths.format_bytes(pinned), GSPaths.format_bytes(in_use)],
		"limit %s, held %s, incoming %s. Raise the limit for %s in Settings, Downloads & storage (0 is unlimited), unpin something, or clear downloaded content." % [
			GSPaths.format_bytes(quota), GSPaths.format_bytes(used), GSPaths.format_bytes(incoming), scope],
	)
	err.context = {"scope": scope, "needed": needed, "limit": quota, "pinned_bytes": pinned, "in_use_bytes": in_use, "actions": ACTIONS}
	return GSResult.failure(err)
