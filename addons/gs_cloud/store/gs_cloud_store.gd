class_name GSCloudStore
extends RefCounted

## The content-addressed cache: objects on disk, keyed by SHA-256.
## Content addressing makes hot-swapping affordable: games sharing a texture pack download it once, a
## republish fetches only what changed, a partial cannot be confused with another file at the same path
## (which makes resume safe), and verification is checked once when an object is written.
## Objects live in [code]<cache>/objects/<aa>/<full-hash>[/code], sharded by two hex characters because a
## flat directory of 50,000 entries is slow everywhere. Partials live elsewhere, so nothing in `objects/` is unverified.
## [code]<cache>/index.json[/code] tracks size, last use and referencing content sets, for LRU eviction.

const CHANNEL := "cloud.store"
const _Inventory := preload("gs_cloud_store_inventory.gd")
const _Report := preload("gs_cloud_store_report.gd")
const _Eviction := preload("gs_cloud_store_eviction.gd")
const _Sweep := preload("gs_cloud_store_sweep.gd")
const _Packs := preload("gs_cloud_store_packs.gd")
const _Verify := preload("gs_cloud_store_verify.gd")
const _Packed := preload("gs_cloud_store_packed.gd")
const _Deferred := preload("gs_cloud_store_deferred.gd")

## Index schema version.
const INDEX_VERSION := 1

var config: GSCloudConfig

## hash -> {size:int, used:int (unix secs), refs:Array[String]}
var _index: Dictionary = {}

var _index_dirty: bool = false
var _total_bytes: int = 0

## Cache ceiling actually in force, resolved at [method open] time because on web
## it depends on a quota the browser only reports asynchronously.
var _limit_bytes: int = 0

## Returns the bytes the browser would still let us write, or -1 when unknown; empty means ask
## [method GSWeb.estimate_storage]. A test sets it to stand in for a browser.
var free_bytes_provider: Callable = Callable()

## Object-store hooks, empty on every platform but a web page whose gs_objects store is open (then [GSWeb] answers). A test
## sets them to stand in for one: `held_fn(sha) -> bool`, `drop_fn(sha)`, `clear_fn()`.
var held_fn: Callable = Callable()
var drop_fn: Callable = Callable()
var clear_fn: Callable = Callable()

## The objects kept only inside a built pack (see gs_cloud_store_packed.gd).
var _packed: _Packed

## What packs the cache holds, for [method inventory].
var packs: GSCloudPackBook

## Content keys that claimed objects in this process (see [method add_refs]). A ref left on disk by an earlier session
## names content nothing has mounted, so [method prune] evicts it after the unreferenced objects instead of never.
var _session_keys: Dictionary = {}

## Takes a content key, true while it is mounted (set by [GSCloudClient]); [method delete] refuses those.
var in_use_fn: Callable = Callable()

## -1 ask the page, 0 top-level, 1 embedded in another site; a test or the shell may set it. Decides [code]partitioned[/code] in [method quota_report].
var embedded: int = -1


func _init(p_config: GSCloudConfig) -> void:
	config = p_config
	_packed = _Packed.new(config)
	packs = GSCloudPackBook.new(config.cache_dir.path_join("inventory.json"))
	packs.max_pinned_games = config.max_pinned_games


## Creates the cache directories, loads the index, and resolves the size limit.
## Must be awaited: on web the limit comes from the promise [method GSWeb.estimate_storage].
func open() -> GSResult:
	for dir in [config.cache_dir, config.objects_dir(), config.partials_dir()]:
		var made := GSPaths.ensure_dir(dir)
		if not made.ok:
			return made.wrap("Could not create the content cache.")
	_Sweep.drop_web_leftovers(config)

	if config.request_persistent_storage and GSPlatform.is_web():
		GSWeb.request_persistent_storage()

	var on_disk: Dictionary[String, int] = {}
	var emptied: int = await _Sweep.scan_off_thread(config.objects_dir(), on_disk)
	_packed.add_to(on_disk)
	_load_index(on_disk, emptied)
	packs.load_file()
	_Deferred.run(self)
	if config.sweep_ephemeral_on_open:
		_Sweep.sweep(self)
	await _resolve_limit()
	_Packs.prune(self)
	_packed.reclaim(self, true) # not awaited: an older install gets its second copy back while the game starts
	if packs.any_pinned():
		_request_persist()

	GSLog.info(
		CHANNEL,
		"cache open",
		{
			"objects": _index.size(),
			"size": GSPaths.format_bytes(_total_bytes),
			"limit": GSPaths.format_bytes(_limit_bytes) if _limit_bytes > 0 else "unlimited",
		}
	)

	return GSResult.success(self)


## Works out how much space we may use.
## On web an unavailable estimate falls back to the configured ceiling, not unlimited, which would
## surface as a failed write halfway through a download.
func _resolve_limit() -> void:
	if not GSPlatform.is_web():
		_limit_bytes = config.effective_cache_bytes()
		return

	var est := await GSWeb.estimate_storage()
	if not est.ok:
		_limit_bytes = config.effective_cache_bytes()
		GSLog.debug(
			CHANNEL,
			"no browser quota estimate; using the configured ceiling",
			{"reason": est.error.message}
		)
		return

	var d: Dictionary = est.value
	var quota := int(d.get("quota", 0))
	if quota <= 0:
		_limit_bytes = config.effective_cache_bytes()
		return

	_limit_bytes = web_limit(quota, config.web_quota_fraction, config.cache_bytes)

	GSLog.info(
		CHANNEL,
		"browser storage",
		{
			"quota": GSPaths.format_bytes(quota),
			"our_limit": GSPaths.format_bytes(_limit_bytes),
		}
	)


## The eviction ceiling on web: [param fraction] of the browser's [param quota] (0 or less: no share of it, so only [param cache_bytes] applies, and 0 there is unlimited), never above [param cache_bytes] when that is set. The measured free space still refuses a download that cannot fit.
static func web_limit(quota: int, fraction: float, cache_bytes: int) -> int:
	var limit := int(float(quota) * fraction) if fraction > 0.0 else 0
	if cache_bytes > 0:
		limit = cache_bytes if limit <= 0 else mini(limit, cache_bytes)
	return limit


func close() -> void:
	flush_index()


## Absolute path of an object, whether or not it exists. [method file_for] is the one that opens.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func path_for(sha256: String) -> String:
	var h := sha256.to_lower()
	return config.objects_dir().path_join("%s/%s" % [h.substr(0, 2), h])


## [method path_for] with the file in place: an object kept only inside a built pack is written out first.
func file_for(sha256: String) -> String:  # hot-script: menu object lookup while content mounts
	var path := path_for(sha256)
	if not FileAccess.file_exists(path):
		_packed.extract(sha256.to_lower(), path)
	return path


## Whether an object lives in the page's gs_objects store (not in the heap, so no file under user://) and a download of its
## URL is answered from there. Such an object is complete and verified by its hash, but [method has] is false for it.
func is_held(sha256: String) -> bool:
	if held_fn.is_valid():
		return bool(held_fn.call(sha256))  # perf-lint: allow dynamic_call
	return GSWeb.object_held(sha256)


## Removes the file of [param sha256] and its copy in gs_objects; false when that failed. With [param keep] (a set of hashes)
## also the built packs holding it: the ones in [param keep] are written out first, the others only they held are forgotten.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func remove_object(sha256: String, keep: Variant = null) -> bool:
	var path := path_for(sha256)
	var err := DirAccess.remove_absolute(path)
	if err != OK and FileAccess.file_exists(path):
		return false
	if drop_fn.is_valid():
		drop_fn.call(sha256)  # perf-lint: allow dynamic_call
	else:
		GSWeb.drop_object(sha256)
	return not (keep is Dictionary) or _packed.remove(self, sha256, keep)


## Whether an object is present and complete; also refreshes its last-used stamp.
## A cheap check, valid because nothing unverified is written into the object directory.
## An object held by gs_objects has no file and reports false, yet keeps its index entry: it loads without a download.
func has(sha256: String) -> bool:
	var path := path_for(sha256)
	if not FileAccess.file_exists(path) and not _packed.holds(sha256.to_lower(), _index.has(sha256)):
		# An index entry with no file means the browser evicted our storage or a
		# user cleared it; drop the entry so it is re-downloaded rather than
		# reported present forever.
		if _index.has(sha256) and not is_held(sha256):
			_forget(sha256)
		return false

	touch(sha256)
	return true


## Updates an object's last-used time, for LRU eviction ordering.
func touch(sha256: String) -> void:
	if not _index.has(sha256):
		return
	_index[sha256]["used"] = int(Time.get_unix_time_from_system())
	_index_dirty = true


func size_of(sha256: String) -> int:
	if _index.has(sha256):
		return int(_index[sha256]["size"])
	return GSPaths.file_size(path_for(sha256))


func read(sha256: String) -> GSResult:
	if not has(sha256):
		return GSResult.fail(
			GSError.CODE_IO, "Object is not cached.", sha256.substr(0, 16)
		)
	return GSPaths.read_bytes(path_for(sha256)) if FileAccess.file_exists(path_for(sha256)) else _packed.read(sha256.to_lower())


## Path of the in-progress download for an object.
## Keyed by content hash, so appending to an existing partial cannot splice unrelated bytes.
func partial_path(sha256: String) -> String:
	return config.partials_dir().path_join("%s.part" % sha256.to_lower())


## Bytes already downloaded for an object. 0 when there is no partial.
func partial_size(sha256: String) -> int:
	var path := partial_path(sha256)
	if not FileAccess.file_exists(path):
		return 0
	return maxi(0, GSPaths.file_size(path))


func discard_partial(sha256: String) -> void:
	var path := partial_path(sha256)
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
		if config.partials_persisted():
			GSWeb.sync_filesystem()


## Promotes a verified partial into the object store; the hash is checked here and nowhere else,
## and a mismatch is discarded, not retried. [param scheduler] slices the hashing (null: synchronous).
# hot-script: rules runs while content is resolved, downloaded, verified or mounted. Per-tick work here: WRITE IT IN RUST.
func commit_partial(
	sha256: String,
	scheduler: GSScheduler = null
) -> GSResult:
	var src := partial_path(sha256)
	if not FileAccess.file_exists(src):
		return GSResult.fail(
			GSError.CODE_IO, "There is no partial download to commit.", sha256
		)

	var verified: GSResult
	if scheduler != null:
		verified = await scheduler.run(GSHashJob.new(src, sha256))
	else:
		var hashed := GSHash.sha256_file(src)
		if not hashed.ok:
			verified = hashed
		elif not GSHash.constant_time_equal_hex(hashed.value, sha256):
			verified = GSResult.fail(
				GSError.CODE_INTEGRITY,
				"Downloaded content does not match its expected hash.",
				"expected %s, got %s"
					% [sha256.substr(0, 16), str(hashed.value).substr(0, 16)]
			)
		else:
			verified = GSResult.success(sha256)

	if not verified.ok:
		# Corrupt bytes are useless and actively harmful to keep: a resume would
		# append to them and fail identically forever.
		discard_partial(sha256)
		return verified

	var dest := path_for(sha256)
	var parent := GSPaths.ensure_parent_dir(dest)
	if not parent.ok:
		return parent

	var size := GSPaths.file_size(src)

	# A concurrent download of the same hash may have already committed it. Both
	# copies are byte-identical by construction, so the loser just drops its own.
	if FileAccess.file_exists(dest):
		discard_partial(sha256)
		_record(sha256, size)
		return GSResult.success(dest)

	var moved := _move_file(src, dest)
	if not moved.ok:
		return moved

	# Sync per object, not once per sync: on web an unflushed write is lost with the tab, and a player
	# closing it mid-download should keep the finished objects.
	GSWeb.sync_filesystem()

	_record(sha256, size)

	GSLog.debug(
		CHANNEL,
		"object committed",
		{"hash": sha256.substr(0, 12), "size": GSPaths.format_bytes(size)}
	)

	return GSResult.success(dest)


## Renames [param src] to [param dest], or copies and removes it when they are on different
## filesystems (web partials are in memory, objects in the IndexedDB mirror) and the rename refuses.
func _move_file(src: String, dest: String) -> GSResult:
	if DirAccess.rename_absolute(src, dest) == OK:
		return GSResult.success(dest)
	var err := DirAccess.copy_absolute(src, dest)
	if err != OK:
		DirAccess.remove_absolute(dest)
		return GSResult.failure(
			GSError.from_engine(err, "moving '%s' into the cache" % src)
		)
	DirAccess.remove_absolute(src)
	return GSResult.success(dest)


## Writes bytes directly as an object, verifying them first.
## For content that arrived by another route: the in-band netchan source, or a local import.
func put_bytes(bytes: PackedByteArray, expected_sha256: String) -> GSResult:
	var actual := GSHash.sha256_bytes(bytes)
	if not GSHash.constant_time_equal_hex(actual, expected_sha256):
		return GSResult.fail(
			GSError.CODE_INTEGRITY,
			"Content does not match its expected hash.",
			"expected %s, got %s"
				% [expected_sha256.substr(0, 16), actual.substr(0, 16)]
		)

	var dest := path_for(expected_sha256)
	if FileAccess.file_exists(dest):
		discard_partial(expected_sha256)
		_record(expected_sha256, bytes.size())
		return GSResult.success(dest)

	var written := GSPaths.write_bytes(dest, bytes)
	if not written.ok:
		return written

	# Drop any partial an interrupted HTTP download left: nothing resumes a partial for committed content,
	# and a netchan fallback after a part-way HTTP failure is exactly when the disk is under pressure.
	discard_partial(expected_sha256)

	_record(expected_sha256, bytes.size())
	return GSResult.success(dest)


## Records that [param content_key] needs these objects, so they survive eviction.
## Otherwise playing game B could evict game A's content and turn a map change into a re-download.
func add_refs(content_key: String, hashes: PackedStringArray) -> void:
	_session_keys[content_key] = true
	for h in hashes:
		if not _index.has(h):
			continue
		var refs: Array = _index[h]["refs"]
		if not refs.has(content_key):
			refs.append(content_key)
	_index_dirty = true


## Drops a content set's claim on its objects; they become eviction candidates, not deleted,
## so unmounting is free and a quick reconnect finds the content still there.
func release_refs(content_key: String) -> void:
	for h in _index:
		var refs: Array = _index[h]["refs"]
		refs.erase(content_key)
	_index_dirty = true

	GSLog.debug(CHANNEL, "refs released", {"content": content_key})


func ref_count(sha256: String) -> int:
	if not _index.has(sha256):
		return 0
	return (_index[sha256]["refs"] as Array).size()


## Whether the cache is over its ceiling.
func is_over_limit() -> bool:
	return _limit_bytes > 0 and _total_bytes > _limit_bytes


## Bytes that would need to be freed to fit [param incoming] more.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func shortfall(incoming: int = 0) -> int:
	if _limit_bytes <= 0:
		return 0
	return maxi(0, (_total_bytes + incoming) - _limit_bytes)


## Evicts unreferenced objects, least recently used first; returns the bytes freed.
## Referenced objects are never evicted, so a cache full of them cannot shrink: [method prune] reports
## the shortfall and the caller decides whether to proceed or refuse the download. [param protect] hashes are never evicted.
func prune(need_bytes: int = 0, protect: PackedStringArray = PackedStringArray()) -> GSResult:
	var target := shortfall(need_bytes)
	if target <= 0:
		return GSResult.success(0)

	var ev := _Eviction.evict(self, target, protect)
	var freed: int = ev["freed"]
	var candidates: Array = ev["candidates"]

	GSLog.info(
		CHANNEL,
		"pruned cache",
		{
			"freed": GSPaths.format_bytes(freed),
			"wanted": GSPaths.format_bytes(target),
			"objects": candidates.size(),
		}
	)

	if freed < target:
		return GSResult.fail(
			GSError.CODE_QUOTA,
			"The content cache is full (its %s limit) and everything in it is in use." % GSPaths.format_bytes(_limit_bytes),
			_Report.quota_detail(self, freed, target, _index.size() - candidates.size())
		)

	return GSResult.success(freed)


## Makes the browser's measured free space cover [param incoming] bytes by evicting what nothing in this process holds (other maps'
## content), whatever the ceiling says. `{fits, free, freed}`: `free` is -1 when the space cannot be measured, which counts as fitting. Await it.
func make_room(incoming: int, protect: PackedStringArray = PackedStringArray()) -> Dictionary:
	var free := await free_bytes()
	if free < 0 or free >= incoming:
		return {"fits": true, "free": free, "freed": 0}
	var freed: int = _Eviction.evict(self, incoming - free, protect)["freed"]
	var after := await free_bytes()
	if after < 0:
		return {"fits": true, "free": after, "freed": freed}
	# The browser's estimate can lag a delete; a test's provider is exact.
	var credited := after if free_bytes_provider.is_valid() else maxi(after, free + freed)
	return {"fits": credited >= incoming, "free": credited, "freed": freed}


## Bytes the origin can still write now (quota minus usage), or -1 when unmeasurable. Only this
## figure may refuse a download; the ceiling from [method open] only decides eviction. Await it.
func free_bytes() -> int:
	if free_bytes_provider.is_valid():
		return int(await free_bytes_provider.call())
	if not GSPlatform.is_web():
		return -1

	var est := await GSWeb.estimate_storage()
	if not est.ok:
		return -1
	var quota := int((est.value as Dictionary).get("quota", 0))
	if quota <= 0:
		return -1
	return maxi(0, quota - int((est.value as Dictionary).get("usage", 0)))


## Whether [method free_bytes] is meaningful here, so a full ceiling can be second-guessed.
func has_measured_free() -> bool:
	return free_bytes_provider.is_valid() or GSPlatform.is_web()


## Deletes everything, including referenced objects, for a "clear downloaded content" button.
## Unsafe while content is mounted: mounted paths keep resolving to deleted files and look like corruption.
## Restart after calling it.
func clear_all() -> GSResult:
	var removed := GSPaths.remove_tree(config.objects_dir())
	if clear_fn.is_valid():
		clear_fn.call()
	else:
		GSWeb.clear_objects()
	GSPaths.remove_tree(config.partials_dir())
	# And the packs: [GSCloudMounter] keeps a `.pck` per mounted set under [method GSCloudConfig.packs_dir].
	GSPaths.remove_tree(config.packs_dir())
	GSPaths.remove_tree(config.persisted_packs_dir())
	GSPaths.remove_tree(config.built_dir())
	_packed.clear()

	_index.clear()
	_total_bytes = 0
	_index_dirty = true
	packs.records.clear()
	packs.dirty = true
	flush_index()

	GSPaths.ensure_dir(config.objects_dir())
	GSPaths.ensure_dir(config.partials_dir())

	# Synced like every commit: on web the filesystem is an IndexedDB mirror and an unsynced clear comes back on reload.
	GSWeb.sync_filesystem()

	GSLog.info(CHANNEL, "cache cleared")
	return removed


## Removes partials that can never be resumed; cheap, worth doing at startup. A partial is dead when
## older than [param max_age_sec] or when its object is already stored (a transfer that fell back to
## another source), since keeping it would hold the largest files twice under disk pressure.
func sweep_partials(max_age_sec: float = 86400.0) -> int:
	return _Sweep.sweep_partials(self, max_age_sec)


## Re-hashes every cached object and drops any that no longer match.
## Slow, so opt-in via [member GSCloudConfig.verify_cache_on_start]; catches storage that changed
## underneath us (evicted IndexedDB, trimmed mobile sandbox, failing disk).
func verify_all(scheduler: GSScheduler) -> GSResult:
	return await _Verify.run(self, scheduler)


func _record(sha256: String, size: int) -> void:
	if _index.has(sha256):
		_index[sha256]["used"] = int(Time.get_unix_time_from_system())
	else:
		_index[sha256] = {
			"size": size,
			"used": int(Time.get_unix_time_from_system()),
			"refs": [],
		}
		_total_bytes += size

	_index_dirty = true


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _forget(sha256: String) -> void:
	if not _index.has(sha256):
		return
	_total_bytes -= int(_index[sha256]["size"])
	_total_bytes = maxi(0, _total_bytes)
	_index.erase(sha256)
	_index_dirty = true


func _load_index(on_disk: Dictionary[String, int], emptied: int) -> void:
	_index.clear()
	_total_bytes = 0

	var res := GSPaths.read_json(config.index_path())
	if not res.ok:
		# No index, or an unreadable one. Rebuilding from the directory is always
		# possible because the filenames *are* the hashes — the index is a cache
		# of metadata, never the source of truth.
		_rebuild_index(on_disk, emptied)
		return

	var data: Variant = res.value
	if not (data is Dictionary):
		_rebuild_index(on_disk, emptied)
		return

	var d := data as Dictionary
	if int(d.get("version", 0)) != INDEX_VERSION:
		GSLog.info(
			CHANNEL, "index format changed; rebuilding", {"had": d.get("version")}
		)
		_rebuild_index(on_disk, emptied)
		return

	var objects: Variant = d.get("objects", {})
	if not (objects is Dictionary):
		_rebuild_index(on_disk, emptied)
		return

	for h in (objects as Dictionary):
		var entry: Variant = objects[h]
		if not (entry is Dictionary):
			continue
		var e := entry as Dictionary
		var refs: Array = []
		if e.get("refs") is Array:
			refs = (e["refs"] as Array).duplicate()

		_index[str(h)] = {
			"size": int(e.get("size", 0)),
			"used": int(e.get("used", 0)),
			"refs": refs,
		}
		_total_bytes += int(e.get("size", 0))

	_reconcile_with_disk(on_disk, emptied)


## Makes the loaded index agree with what is actually in [code]objects/[/code].
## The index is always behind the directory by design: objects are flushed at commit but the index only
## at sync end, mount and prune, so an unclean shutdown leaves valid objects a parseable index never
## heard of, and [method _rebuild_index] never runs. An untracked object is never re-downloaded or
## evicted and is missing from [member _total_bytes], so the cache grows past its ceiling permanently.
## [param on_disk] and [param emptied] come from the one directory walk at open, which a missing index costs anyway.
func _reconcile_with_disk(on_disk: Dictionary[String, int], emptied: int) -> void:
	var now := int(Time.get_unix_time_from_system())
	var adopted := 0
	var adopted_bytes := 0

	for h: String in on_disk:
		var size := int(on_disk[h])
		if size < 0:
			continue
		if _index.has(h):
			# Trust the file over the index for size: the index entry may predate
			# a truncated write, and every byte accounting downstream is derived
			# from this number.
			var recorded := int(_index[h]["size"])
			if recorded != size:
				_total_bytes += size - recorded
				_index[h]["size"] = size
				_index_dirty = true
			continue
		# Last use is unknown, so it starts from now. That is the conservative
		# direction: a newly adopted object is evicted last rather than first,
		# and one sync makes it accurate.
		_index[h] = {"size": size, "used": now, "refs": []}
		_total_bytes += size
		adopted += 1
		adopted_bytes += size

	var dropped := 0
	for h: String in _index.keys():
		if on_disk.has(h) or is_held(h):
			continue
		# Storage was evicted or cleared: dropping these now makes _total_bytes true before the first
		# shortfall() is reported to a player.
		_forget(h)
		dropped += 1

	if adopted > 0 or dropped > 0 or emptied > 0:
		_index_dirty = true
		GSLog.info(
			CHANNEL,
			"reconciled the cache index with the object directory",
			{
				"adopted": adopted,
				"adopted_bytes": GSPaths.format_bytes(adopted_bytes),
				"dropped": dropped,
				"emptied_removed": emptied,
			}
		)


## Rebuilds the index from the object directory's walk.
## Possible because a filename is a hash; only last-use times and references are lost, and they are
## re-added on the next mount and restarted from now.
func _rebuild_index(on_disk: Dictionary[String, int], emptied: int) -> void:
	_index.clear()
	_total_bytes = 0

	# The same walk [method _reconcile_with_disk] does, against an empty index —
	# every object on disk is adopted. Keeping one implementation means a rebuilt
	# index and a reconciled one cannot disagree about what the directory says.
	_reconcile_with_disk(on_disk, emptied)
	_index_dirty = true

	GSLog.info(
		CHANNEL,
		"rebuilt cache index",
		{"objects": _index.size(), "size": GSPaths.format_bytes(_total_bytes)}
	)


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func flush_index() -> void:
	packs.save()
	if not _index_dirty:
		return

	var objects := {}
	for h in _index:
		objects[h] = _index[h]

	var written := GSPaths.write_json(
		config.index_path(),
		{"version": INDEX_VERSION, "objects": objects},
		false
	)

	if written.ok:
		_index_dirty = false
	else:
		GSLog.warn(
			CHANNEL,
			"could not write the cache index",
			{"detail": written.error.detail}
		)


func total_bytes() -> int:
	return _total_bytes


func limit_bytes() -> int:
	return _limit_bytes


func object_count() -> int:
	return _index.size()


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func referenced_bytes() -> int:
	var n := 0
	for h in _index:
		if not (_index[h]["refs"] as Array).is_empty():
			n += int(_index[h]["size"])
	return n


func describe() -> Dictionary:
	return _Report.describe(self)


func describe_lines() -> PackedStringArray:
	return _Report.describe_lines(self)


## Notes a pack as held (and just used). Called by [GSCloudClient] once its objects are in.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func record_pack(manifest: GSCloudManifest, scopes: PackedStringArray = PackedStringArray(), keep: bool = true) -> void:
	packs.record(manifest, int(Time.get_unix_time_from_system()), scopes, keep)
	flush_index()


## "Keep after restart" turned back on: what is held now is no longer swept. Returns how many packs it kept.
func keep_ephemeral() -> int:
	return _Sweep.keep_all(self)


## One entry per pack: id, version, kind (game|map|weapon|workshop), game, name, bytes, last_used (unix s), pinned, platform (web|app).
## A record whose objects are all gone (browser eviction) is dropped. Bytes count shared objects in every pack that uses them.
func inventory() -> Array[Dictionary]:
	return _Inventory.inventory(self)


## Pins every version of [param id]: eviction skips its objects. Pinning on web also asks the browser for persistent storage.
func set_pinned(id: String, pinned: bool) -> GSResult:
	return _Inventory.set_pinned(self, id, pinned)


## "Keep content downloaded" for a game: pins its packs now and those it downloads later.
func set_game_pinned(game: String, pinned: bool) -> GSResult:
	return _Inventory.set_game_pinned(self, game, pinned)


## Deletes a pack's objects, except those another pack still needs. Refuses a pack mounted in this process (its files cannot be unmounted): [code]CODE_STATE[/code].
func delete(id: String, version: String = "", force: bool = false) -> GSResult:
	var done: GSResult = _Inventory.delete(self, id, version, force)
	if done.ok:
		_Packs.prune(self)
	return done


## Deletes the object files a built pack of installed content already holds, off the main thread; returns the bytes freed. [GSCloudMounter] calls it after a mount.
func reclaim_packed() -> int:  # hot-script: menu cache upkeep after a mount
	return await _packed.reclaim(self)


## Removes the built packs no installed content owns, then the least recently written until they fit [member GSCloudConfig.cache_bytes] (0 is unlimited). Runs at open and after [method delete]. Returns `{orphans, evicted, freed, kept}`.
func prune_built_packs() -> Dictionary[String, int]:
	return _Packs.prune(self)


## Deletes every pack that is not pinned and not in use; returns the bytes freed. [method clear_all] is the one that takes pinned packs too.
func clear_unpinned() -> GSResult:
	return _Inventory.clear_unpinned(self)


## Free space: [code]{free, quota, usage, quota_cause}[/code], numbers -1 when unknown.
## [code]quota_cause[/code] is "", "unreadable", "near-full" (under a twentieth or 100 MiB left) or
## "partitioned" (embedded in another site). A hint for wording an error only. Await it.
func quota_report() -> Dictionary:
	return await _Inventory.quota_report(self)


func _is_embedded() -> bool:
	if embedded >= 0:
		return embedded == 1
	if not GSPlatform.is_web():
		return false
	var loc: Variant = GSWeb.get_global("location")
	if loc == null:
		return false
	var ancestors: Variant = loc.ancestorOrigins
	return ancestors != null and int(ancestors.length) > 0


func _request_persist() -> void:
	if GSPlatform.is_web():
		GSWeb.request_persistent_storage()
