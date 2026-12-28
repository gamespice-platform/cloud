extends Control

## Content is stored once: after a mount the built pack is the only copy of its objects (gs_cloud_store_packed.gd). Real packs
## through [GSCloudMounter], then everything that could lose one: a reopen, an older install, a cut-short pass, a pack another
## process is building, deletes and evictions with shared objects, a damaged pack.
##
## [codeblock]
## godot --headless --path . res://examples/packed_store_selftest.tscn
## [/codeblock]

const WORK := "user://gs_cloud_packed_store"
const OBJ := 5000
const CHECKS := 42

var _failures := 0
var _checks := 0
var _scheduler: GSScheduler


func _ready() -> void:
	GSPaths.remove_tree(WORK)
	_scheduler = GSScheduler.new()
	add_child(_scheduler)
	await _one_copy()
	await _older_install()
	await _other_process()
	await _shared_and_deleted()
	await _evicted()
	await _damaged()
	_check("every check ran", _checks + 1 == CHECKS, "%d of %d" % [_checks + 1, CHECKS])
	print("%d checks, %d failed" % [_checks, _failures])
	get_tree().quit(1 if _failures > 0 else 0)


func _one_copy() -> void:
	print("one copy after a mount")
	var store := await _open("one")
	var m := await _content(store, "one", [1, 2, 3])
	var mounted := await _mount(store, m)
	_check("mounted", mounted.ok, str(mounted.error))
	await store.reclaim_packed()
	_check("the object files are gone", _files(store) == 0, str(_files(store)))
	_check("one pack holds them", _packs(store).size() == 1)
	_check("disk use is about one copy", _disk(store) < 3 * OBJ * 3 / 2, "%d B for %d B" % [_disk(store), 3 * OBJ])
	_check("still counted once", store.object_count() == 3 and store.total_bytes() == 3 * OBJ)
	var sha := _sha(2)
	_check("has() says yes", store.has(sha))
	var got := store.read(sha)
	_check("read() returns the bytes", got.ok and got.value == _blob(2))
	var mounted_file := FileAccess.get_file_as_bytes(m.mount_prefix().path_join("f2.bin"))
	_check("the mounted pack still reads", mounted_file == _blob(2))
	_check("file_for() writes it out", FileAccess.get_file_as_bytes(store.file_for(sha)) == _blob(2))
	await store.reclaim_packed()
	_check("a file asked for stays while the game runs", _files(store) == 1)
	store.close()

	store = await _open("one")
	_check("a reopen keeps the index", store.object_count() == 3 and store.total_bytes() == 3 * OBJ,
		"%d, %d B" % [store.object_count(), store.total_bytes()])
	_check("and every object", store.has(_sha(1)) and store.has(_sha(2)) and store.has(_sha(3)))
	# A new version sharing two files needs a pack of its own, built from the first one.
	var next := await _content(store, "one", [1, 2, 4], "2")
	var second := await _mount(store, next)
	_check("a newer version builds from the packed objects", second.ok, str(second.error))
	_check("with the right bytes", FileAccess.get_file_as_bytes(next.mount_prefix().path_join("f1.bin")) == _blob(1))
	await store.reclaim_packed()
	_check("whose own objects are packed too", not FileAccess.file_exists(store.path_for(_sha(4))) and store.has(_sha(4)))
	store.close()


func _older_install() -> void:
	print("an install from before")
	var store := await _open("old")
	var m := await _content(store, "old", [11, 12])
	await _mount(store, m)
	await store.reclaim_packed()
	# What an older build left: the pack, no sidecar, every object as a file.
	DirAccess.remove_absolute(_packs(store)[0] + ".objects")
	for n: int in [11, 12]:
		GSPaths.write_bytes(store.path_for(_sha(n)), _blob(n))
	var stray := store.config.packs_dir().path_join("nobody-1-f0.pck")
	store.close()
	store = await _open("old")
	await store.reclaim_packed()
	_check("its second copy is reclaimed at open", _files(store) == 0 and store.has(_sha(11)) and store.has(_sha(12)))
	store.close()

	# Cut short after the sidecar: the files are older than it and go at the next open; a newer one stays.
	GSPaths.write_bytes(store.path_for(_sha(11)), _blob(11))
	await get_tree().create_timer(1.2).timeout
	var sidecar := _packs(store)[0] + ".objects"
	GSPaths.write_bytes(sidecar, FileAccess.get_file_as_bytes(sidecar))
	await get_tree().create_timer(1.2).timeout
	GSPaths.write_bytes(store.path_for(_sha(12)), _blob(12))
	store = await _open("old")
	await store.reclaim_packed()
	_check("a cut-short pass is finished", not FileAccess.file_exists(store.path_for(_sha(11))))
	_check("a file written out later stays", FileAccess.file_exists(store.path_for(_sha(12))))

	# A pack nothing owns, or that is not whole, gives no reason to delete anything.
	GSPaths.write_bytes(store.path_for(_sha(11)), _blob(11))
	GSPaths.write_bytes(stray, FileAccess.get_file_as_bytes(_packs(store)[0]))
	await store.reclaim_packed()
	_check("a pack no content owns is left out", not FileAccess.file_exists(stray + ".objects"))
	var cut := FileAccess.get_file_as_bytes(_packs(store)[0])
	GSPaths.write_bytes(store.config.packs_dir().path_join("old-1-cut.pck"), cut.slice(0, cut.size() - 60))
	await store.reclaim_packed()
	_check("a cut-off pack is not trusted",
		not FileAccess.file_exists(store.config.packs_dir().path_join("old-1-cut.pck.objects")))
	store.close()


func _other_process() -> void:
	print("the other process of a hosted game")
	var store := await _open("two")
	var m := await _content(store, "two", [21, 22])
	var part := store.config.packs_dir().path_join("x-1-f0.pck.999.part")
	GSPaths.write_bytes(part, PackedByteArray([1]))
	await _mount(store, m)
	await get_tree().create_timer(1.5).timeout
	_check("nothing is deleted while a pack is being built", _files(store) == 2, str(_files(store)))
	var follower := await _open("two")
	DirAccess.remove_absolute(part)
	await store.reclaim_packed()
	_check("the files go once it is done", _files(store) == 0)
	follower._packed._books.clear()
	follower._packed._refreshed_ms = Time.get_ticks_msec() # as if it had looked just before they went
	_check("a store that looked just before still finds them", follower.has(_sha(21)) and follower.object_count() == 2)
	_check("a store opened before that finds them in the pack", follower.has(_sha(21)) and follower.read(_sha(22)).ok)
	follower.close()
	store.close()


func _shared_and_deleted() -> void:
	print("delete with shared objects")
	var store := await _open("del")
	var a := await _content(store, "a", [31, 32])
	await _mount(store, a)
	await store.reclaim_packed()
	var b := await _content(store, "b", [32, 33])
	_check("both are held", store.object_count() == 3 and store.has(_sha(32)))
	var held := {"a@1": true}
	store.in_use_fn = func(key: String) -> bool: return held.has(key)
	_check("content in use is refused", not store.delete("a").ok and store.has(_sha(31)))
	held.clear()
	var gone := store.delete("a")
	_check("deleted", gone.ok, str(gone.error))
	_check("its pack and sidecar are gone", _packs(store).is_empty() and _disk(store) < 2 * OBJ + 500, str(_disk(store)))
	_check("its own object too", not store.has(_sha(31)) and store.total_bytes() == 2 * OBJ, str(store.total_bytes()))
	_check("the shared one was written out first", store.has(_sha(32)) and store.read(_sha(32)).value == _blob(32))
	var after := await _mount(store, b)
	_check("the other content still mounts", after.ok, str(after.error))
	await store.reclaim_packed()
	store.packs.records.clear()
	store.prune_built_packs()
	_check("a lost inventory deletes no only copy", _packs(store).size() == 1 and store.has(_sha(33)))
	store.close()


func _evicted() -> void:
	print("eviction")
	var store := await _open("evict")
	await _mount(store, await _content(store, "e1", [41, 42]))
	await _mount(store, await _content(store, "e2", [43, 44]))
	await store.reclaim_packed()
	_check("both packed", _files(store) == 0 and _packs(store).size() == 2)
	store.close()
	store = await _open("evict") # what this session mounted is never evicted
	store.set_pinned("e2", true)
	store._limit_bytes = 3 * OBJ
	store.prune_built_packs()
	_check("the only copies are not pruned as spare packs", _packs(store).size() == 2)
	var pruned := store.prune()
	_check("over the limit the unpinned pack goes", pruned.ok and _packs(store).size() == 1 and int(pruned.value) == 2 * OBJ,
		"%s, %d packs" % [pruned.value, _packs(store).size()])
	_check("the pinned content stays", store.has(_sha(43)) and store.has(_sha(44)) and not store.has(_sha(41)))
	_check("the count matches", store.object_count() == 2 and store.total_bytes() == 2 * OBJ)
	store.close()


func _damaged() -> void:
	print("a damaged pack")
	var store := await _open("bad")
	await _mount(store, await _content(store, "bad", [51, 52]))
	await store.reclaim_packed()
	_check("a good pack verifies", int((await store.verify_all(_scheduler)).value["dropped"]) == 0 and store.object_count() == 2)
	var pack := _packs(store)[0]
	var bytes := FileAccess.get_file_as_bytes(pack)
	var at := bytes.size() / 2
	for i in range(at - 2000, at + 2000):
		bytes[i] = bytes[i] ^ 0xff
	GSPaths.write_bytes(pack, bytes)
	_check("file_for() hands out no damaged object",
		not FileAccess.file_exists(store.file_for(_sha(51))) or not FileAccess.file_exists(store.file_for(_sha(52))))
	await store.verify_all(_scheduler)
	_check("a damaged one is dropped, to be downloaded again", _packs(store).is_empty() and store.object_count() < 2)
	_check("and nothing damaged is left", not store.has(_sha(51)) or store.read(_sha(51)).value == _blob(51))
	store.close()


func _open(dir: String) -> GSCloudStore:
	var config := GSCloudConfig.new()
	config.cache_dir = WORK.path_join(dir)
	config.cache_bytes = 0
	var store := GSCloudStore.new(config)
	var opened := await store.open()
	assert(opened.ok)
	return store


## Puts a content of `f<n>.bin` files into the store and records it, as [GSCloudClient] does before a mount.
func _content(store: GSCloudStore, id: String, seeds: Array[int], version: String = "1") -> GSCloudManifest:
	var m := GSCloudManifest.new()
	m.content_id = id
	m.version = version
	m.display_name = id
	m.mount_root = "gs_cloud"
	for n in seeds:
		var f := GSCloudFile.new()
		f.path = "f%d.bin" % n
		f.sha256 = _sha(n)
		f.size = OBJ
		f.required = true
		m.files.append(f)
		if not store.has(f.sha256):
			store.put_bytes(_blob(n), f.sha256)
	store.record_pack(m)
	return m


func _mount(store: GSCloudStore, m: GSCloudManifest) -> GSResult:
	return await GSCloudMounter.new(store.config).mount(m, store, _scheduler)


func _blob(n: int) -> PackedByteArray:
	var out := PackedByteArray()
	for i in OBJ:
		out.append((i * (n * 2 + 1) + n) & 0xff)
	return out


func _sha(n: int) -> String:
	return GSHash.sha256_bytes(_blob(n))


func _files(store: GSCloudStore) -> int:
	return GSPaths.list_files_recursive(store.config.objects_dir()).size()


func _packs(store: GSCloudStore) -> Array[String]:
	var out: Array[String] = []
	for name in DirAccess.get_files_at(store.config.packs_dir()):
		if name.ends_with(".pck"):
			out.append(store.config.packs_dir().path_join(name))
	return out


func _disk(store: GSCloudStore) -> int:
	var total := 0
	for dir: String in [store.config.objects_dir(), store.config.packs_dir()]:
		for rel in GSPaths.list_files_recursive(dir):
			total += FileAccess.get_size(dir.path_join(rel))
	return total


func _check(label: String, passed: bool, detail: String = "") -> void:
	_checks += 1
	if not passed:
		_failures += 1
	print("  %s %s%s" % [label.rpad(56), "ok" if passed else "FAILED", " (%s)" % detail if detail != "" and not passed else ""])
