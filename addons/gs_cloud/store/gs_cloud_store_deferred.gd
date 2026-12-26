extends RefCounted

## Deletes the account site asked for while their content was mounted (the current game's packs are, whenever the inventory
## syncs). They are kept in [code]<cache>/inventory_deferred.json[/code] and carried out at the next [method GSCloudStore.open],
## before anything is mounted. A delete done there is acknowledged with the next report: a pack downloaded again in the meantime
## would otherwise still carry the request and be deleted at every start.

const CHANNEL := "cloud.store"
const FILE := "inventory_deferred.json"


## Carries out the kept deletes. A refused one (pinned since, or already gone) is dropped: the site asks again if it still wants it.
static func run(s: RefCounted) -> void:
	var kept := _read(s)
	var waiting: Array = kept["delete"]
	if waiting.is_empty():
		return
	var acks: Array = kept["ack"]
	for e: Dictionary in waiting:
		var res: GSResult = s.delete(str(e.get("packId", "")), str(e.get("version", "")))
		if res.ok:
			acks.append({"packId": str(e.get("packId", "")), "version": str(e.get("version", "")), "action": "delete"})
		else:
			GSLog.info(CHANNEL, "deferred delete dropped", {"pack": e.get("packId", ""), "code": res.error.code})
	_write(s, [], acks)


## The acknowledgements still owed to the site, handed out once. The deletes waiting are forgotten: the caller's pending
## list is the whole of what the site still wants, and [method keep] records the ones that must wait again.
static func take_acks(s: RefCounted) -> Array:
	var kept := _read(s)
	if not (kept["delete"] as Array).is_empty() or not (kept["ack"] as Array).is_empty():
		_write(s, [], [])
	return kept["ack"]


## Records [param deletes] (`[{packId, version}]`) for the next open.
static func keep(s: RefCounted, deletes: Array) -> void:
	if deletes.is_empty():
		return
	var kept := _read(s)
	_write(s, deletes, kept["ack"])


static func _path(s: RefCounted) -> String:
	return (s.config.cache_dir as String).path_join(FILE)


static func _read(s: RefCounted) -> Dictionary:
	var out := {"delete": [], "ack": []}
	if not FileAccess.file_exists(_path(s)):
		return out
	var res := GSPaths.read_json(_path(s))
	if not res.ok or not (res.value is Dictionary):
		return out
	for field: String in out:
		var list: Variant = (res.value as Dictionary).get(field)
		if list is Array:
			out[field] = (list as Array).filter(func(e: Variant) -> bool: return e is Dictionary and str(e.get("packId", "")) != "")
	return out


static func _write(s: RefCounted, deletes: Array, acks: Array) -> void:
	var file := FileAccess.open(_path(s), FileAccess.WRITE)
	if file == null:
		GSLog.warn(CHANNEL, "could not keep a deferred delete", {"error": FileAccess.get_open_error()})
		return
	file.store_string(JSON.stringify({"delete": deletes, "ack": acks}))
	file.close()
	GSWeb.sync_filesystem()
