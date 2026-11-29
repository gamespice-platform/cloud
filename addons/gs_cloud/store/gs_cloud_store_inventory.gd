extends RefCounted

## The inventory half of [GSCloudStore] (what packs it holds, pinning, deleting, the quota report), in a file of its own so the store stays
## inside the size budget. Nothing here is used on its own.

const CHANNEL := "cloud.store"


static func inventory(s: RefCounted) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var gone: Array = []
	for k in s.packs.records:
		var r: Dictionary = s.packs.records[k]
		var bytes := 0
		var present := 0
		for h in (r["hashes"] as Array):
			if s._index.has(h):
				bytes += int(s._index[h]["size"])
				present += 1
		if present == 0 and not (r["hashes"] as Array).is_empty():
			gone.append(k)
			continue
		out.append({
			"id": r["id"], "version": r["version"], "kind": r["kind"], "game": r["game"], "name": r["name"],
			"bytes": bytes, "last_used": int(r["last_used"]), "pinned": bool(r["pinned"]),
			"platform": "web" if GSPlatform.is_web() else "app",
			"scopes": (r.get("scopes", {}) as Dictionary).duplicate(),
		})
	for k in gone:
		s.packs.records.erase(k)
		s.packs.dirty = true
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return int(a["last_used"]) > int(b["last_used"]))
	return out


static func set_pinned(s: RefCounted, id: String, pinned: bool) -> GSResult:
	var keys: PackedStringArray = s.packs.keys_for_id(id)
	if keys.is_empty():
		return GSResult.fail(GSError.CODE_INVALID, "No downloaded content with that id.", id)
	for k in keys:
		s.packs.records[k]["pinned"] = pinned
	s.packs.dirty = true
	s.flush_index()
	if pinned:
		s._request_persist()
	GSLog.info(CHANNEL, "pin changed", {"id": id, "pinned": pinned})
	return GSResult.success(keys.size())


static func set_game_pinned(s: RefCounted, game: String, pinned: bool) -> GSResult:
	if pinned and game.length() > GSCloudPackBook.MAX_GAME_ID:
		return GSResult.fail(GSError.CODE_INVALID, "Game id too long.")
	if pinned and s.packs.max_pinned_games > 0 and s.packs.pinned_games.size() >= s.packs.max_pinned_games and not s.packs.pinned_games.has(game):
		return GSResult.fail(GSError.CODE_INVALID, "Too many pinned games.")
	var n := 0
	for k in s.packs.records:
		if s.packs.records[k]["game"] == game:
			s.packs.records[k]["pinned"] = pinned
			n += 1
	var at: int = s.packs.pinned_games.find(game)
	if pinned and at < 0:
		s.packs.pinned_games.append(game)
	elif not pinned and at >= 0:
		s.packs.pinned_games.remove_at(at)
	s.packs.dirty = true
	s.flush_index()
	if pinned:
		s._request_persist()
	return GSResult.success(n)


static func delete(s: RefCounted, id: String, version: String = "", force: bool = false) -> GSResult:
	var keys: PackedStringArray = s.packs.keys_for_id(id, version)
	if keys.is_empty():
		return GSResult.fail(GSError.CODE_INVALID, "No downloaded content with that id.", id)
	for k in keys:
		if not force and bool(s.packs.records[k].get("pinned", false)):
			return GSResult.fail(GSError.CODE_STATE, "That content is pinned; unpin it or force the delete.", k)
		if s.in_use_fn.is_valid() and bool(s.in_use_fn.call(k)):
			return GSResult.fail(GSError.CODE_STATE, "That content is in use; restart to delete it.", k)

	var shared: Dictionary = s.packs.hashes_used_outside(keys)
	var freed := 0
	for k in keys:
		for h in (s.packs.records[k]["hashes"] as Array):
			if shared.has(h) or not s._index.has(h):
				continue
			var size := int(s._index[h]["size"])
			if DirAccess.remove_absolute(s.path_for(h)) != OK and FileAccess.file_exists(s.path_for(h)):
				GSLog.warn(CHANNEL, "could not delete object", {"hash": str(h).substr(0, 12)})
				continue
			s._forget(h)
			freed += size
		s.release_refs(k)
		s.packs.records.erase(k)
	s.packs.dirty = true
	GSWeb.sync_filesystem()
	s.flush_index()
	GSLog.info(CHANNEL, "deleted content", {"id": id, "freed": GSPaths.format_bytes(freed)})
	return GSResult.success(freed)


static func quota_report(s: RefCounted) -> Dictionary:
	var free: int = await s.free_bytes()
	var quota := -1
	var usage := -1
	if GSPlatform.is_web():
		var est := await GSWeb.estimate_storage()
		if est.ok:
			quota = int((est.value as Dictionary).get("quota", -1))
			usage = int((est.value as Dictionary).get("usage", -1))
	var cause := ""
	if free < 0:
		cause = "unreadable"
	elif quota > 0 and (free < quota / 20 or free < 100 * 1024 * 1024):
		cause = "partitioned" if s._is_embedded() else "near-full"
	elif quota <= 0 and free < 100 * 1024 * 1024:
		cause = "partitioned" if s._is_embedded() else "near-full"
	return {"free": free, "quota": quota, "usage": usage, "quota_cause": cause}


static func clear_unpinned(s: RefCounted) -> GSResult:
	var freed := 0
	var ids := {}
	for k in s.packs.records.keys():
		var r: Dictionary = s.packs.records[k]
		if not bool(r["pinned"]) and not (s.in_use_fn.is_valid() and bool(s.in_use_fn.call(k))):
			ids[k] = r
	for k in ids:
		var done: GSResult = s.delete(ids[k]["id"], ids[k]["version"])
		if done.ok:
			freed += int(done.value)
	return GSResult.success(freed)
