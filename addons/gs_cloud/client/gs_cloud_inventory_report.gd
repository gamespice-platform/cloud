class_name GSCloudInventoryReport
extends RefCounted

## The account site's downloaded-content inventory, from this client's side: turns [method GSCloudStore.inventory] into the body of the site's report (`PUT /api/app/v1/content-inventory`,
## tRPC `clientContent.report`) and carries out the actions the site answers with. Transport-free and network-free; the app and the web shell each add their own transport
## ([GSCloudInventoryBridge]'s `sync` op for the shell). Schema: website-city docs/api/content-inventory.md.

const CHANNEL := "cloud.inventory"
const _Deferred := preload("../store/gs_cloud_store_deferred.gd")
## The site's default limit on packs in one report; see [member GSCloudConfig.inventory_max_packs].
const MAX_PACKS := 2000
const MAX_SCOPES := 32
const MAX_ID := 160
const MAX_VERSION := 64
const MAX_NAME := 200
const MAX_KIND := 40
const MAX_GAME := 120
const ACTIONS: PackedStringArray = ["delete", "pin", "unpin"]
## Random bytes in [method client_id]; the site wants twice as many lowercase hex characters.
const CLIENT_ID_BYTES := 16


## This store's own id in the site's inventory, so two browsers (or two sites) of one account never overwrite each other's rows. Made once and kept beside
## [param cache_dir], not inside it: clearing the downloads must not turn this browser into a new one. "" when it cannot be kept, since an id that changes at
## every visit would leave one dead entry per visit on the account.
static func client_id(cache_dir: String) -> String:
	var path := cache_dir.trim_suffix("/") + ".client_id"  # perf-lint: allow string_build once a sync, on the bridge
	var id := FileAccess.get_file_as_string(path).strip_edges()
	if id.length() == CLIENT_ID_BYTES * 2 and id.is_valid_hex_number() and id == id.to_lower():
		return id
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		GSLog.warn(CHANNEL, "browser id not kept", {"error": FileAccess.get_open_error()})  # perf-lint: allow alloc only when the file cannot be written
		return ""
	id = Crypto.new().generate_random_bytes(CLIENT_ID_BYTES).hex_encode()  # perf-lint: allow alloc once per browser
	f.store_string(id)
	f.close()
	GSWeb.sync_filesystem()
	return id


## The report body for [param inventory] (a [method GSCloudStore.inventory] result) and [param ack]
## (`[{packId, version, action}]`, actions that could never take effect and so must be settled by acknowledgement).
## The list is cut at [param max_packs] (0 is unlimited), most recently used first (the order [method GSCloudStore.inventory] gives).
static func body(inventory: Array, ack: Array = [], max_packs: int = MAX_PACKS) -> Dictionary:
	var packs: Array = []
	for r in inventory:
		if max_packs > 0 and packs.size() >= max_packs:
			break
		if not (r is Dictionary):
			continue
		var id := str(r.get("id", ""))
		var version := str(r.get("version", ""))
		if id == "" or version == "" or id.length() > MAX_ID or version.length() > MAX_VERSION:
			continue
		var used := int(r.get("last_used", 0))
		var stamp: Variant = null
		if used > 0:
			stamp = Time.get_datetime_string_from_unix_time(used) + "Z"
		var entry := {
			"packId": id,
			"version": version,
			"name": str(r.get("name", "")).left(MAX_NAME),
			"kind": str(r.get("kind", "")).left(MAX_KIND),
			"game": str(r.get("game", "")).left(MAX_GAME),
			"bytes": maxi(0, int(r.get("bytes", 0))),
			"pinned": bool(r.get("pinned", false)),
			"lastUsed": stamp,
		}
		var held := _scopes(r.get("scopes"))
		if not held.is_empty():
			entry["scopes"] = held
		packs.append(entry)
	var acks: Array = []
	for a in ack:
		if max_packs > 0 and acks.size() >= max_packs:
			break
		if a is Dictionary and ACTIONS.has(str(a.get("action", ""))) and str(a.get("packId", "")) != "":
			acks.append({"packId": str(a["packId"]), "version": str(a.get("version", "")), "action": str(a["action"])})
	return {"packs": packs, "ack": acks}


## Carries out the site's [param pending] (`[{packId, version, action}]`) on [param store] and returns `{done, refused, ack}`: counts, plus the actions to acknowledge. A refusal a restart
## will not cure (the pack is unknown here) is acknowledged, or its row would stay pending for ever; one caused by the pack being mounted or pinned ([code]CODE_STATE[/code]) is not, so it runs
## again on the next report; a delete refused that way also runs at the store's next open. An unknown action is skipped. Delete never forces: a pinned pack is refused until the site unpins it. Pin and unpin cover every version of the id.
static func apply_pending(store: GSCloudStore, pending: Array) -> Dictionary:
	var done := 0
	var refused := 0
	var ack: Array = _Deferred.take_acks(store)
	var settled := {}  # perf-lint: allow alloc once an inventory sync
	for a: Dictionary in ack:
		settled["%s\n%s" % [a.get("packId", ""), a.get("version", "")]] = true  # perf-lint: allow string_build once an inventory sync
	var later: Array[Dictionary] = []  # perf-lint: allow alloc once an inventory sync
	for p in pending:
		if not (p is Dictionary):
			continue
		var action := str(p.get("action", ""))
		var id := str(p.get("packId", ""))
		var version := str(p.get("version", ""))
		if not ACTIONS.has(action) or id == "":
			continue
		# Already deleted at open: the request is older than the acknowledgement, and the pack may be downloaded again.
		if action == "delete" and settled.has("%s\n%s" % [id, version]):  # perf-lint: allow string_build once an inventory sync
			continue
		var res: GSResult
		match action:
			"delete":
				res = store.delete(id, version)
			"pin":
				res = store.set_pinned(id, true)
			_:
				res = store.set_pinned(id, false)
		if res.ok:
			done += 1
			continue
		refused += 1
		GSLog.warn(CHANNEL, "pending action refused", {"action": action, "pack": id, "code": res.error.code})
		if res.error.code != GSError.CODE_STATE:
			ack.append({"packId": id, "version": version, "action": action})
		elif action == "delete":
			later.append({"packId": id, "version": version})
	_Deferred.keep(store, later)
	return {"done": done, "refused": refused, "ack": ack}


## The scopes the site can hold, `{scope: ISO date}`, newest [constant MAX_SCOPES] only: a LAN server's address and any key the site would refuse stay home.
static func _scopes(raw: Variant) -> Dictionary:
	var out := {}
	if not (raw is Dictionary):
		return out
	var keys: Array = (raw as Dictionary).keys().filter(func(k: Variant) -> bool: return GSCloudSettingsSync.is_synced_scope(str(k)) and str(k) != "global")
	keys.sort_custom(func(a: Variant, b: Variant) -> bool: return int(raw[a]) > int(raw[b]))
	for k: Variant in keys.slice(0, MAX_SCOPES):
		out[str(k)] = Time.get_datetime_string_from_unix_time(int(raw[k])) + "Z"
	return out
