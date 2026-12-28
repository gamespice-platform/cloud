extends Node

## Objects held by the web page's gs_objects store (not in the JS heap, so no file under user://) stay in the cache: the index
## keeps them through open, has, verify_all and reconcile; a sync fetches them one by one, never in a bundle, and counts no
## room for them; eviction, delete and clear_all drop the held copy too. Held state is faked with `held_fn`/`drop_fn`/`clear_fn`.
## Run: godot --headless --path . res://examples/held_object_selftest.tscn

const TestServer := preload("res://examples/http_test_server.gd")
const WORK := "user://gs_cloud_held"
const ID := "held_test/game"
const VERSION := "1.0.0"
const OBJ := 1024
const CHECKS := 22

var _failures := 0
var _checks := 0
var _held := {}
var _dropped: Array = []
var _cleared := 0


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	GSPaths.remove_tree(WORK)
	await _store_section()
	await _sync_section()
	await _own_files_section()
	_check("every check ran", _checks + 1 == CHECKS, "%d of %d" % [_checks + 1, CHECKS])
	print("\n%d checks, %d failed" % [_checks, _failures])
	get_tree().quit(1 if _failures > 0 else 0)


func _hook(store: GSCloudStore) -> void:
	store.held_fn = func(h: String) -> bool: return _held.has(h)
	store.drop_fn = func(h: String) -> void:
		_dropped.append(h)
		_held.erase(h)
	store.clear_fn = func() -> void:
		_cleared += 1
		_held.clear()


func _open(dir: String, limit: int) -> GSCloudStore:
	var cfg := GSCloudConfig.new()
	cfg.cache_dir = dir
	cfg.cache_bytes = limit
	var store := GSCloudStore.new(cfg)
	_hook(store)
	await store.open()
	return store


func _blob(seed_byte: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(OBJ)
	for i in OBJ:
		b[i] = (seed_byte * 7 + i) % 251
	return b


func _commit(store: GSCloudStore, seed_byte: int) -> String:
	var bytes := _blob(seed_byte)
	var h := GSHash.sha256_bytes(bytes)
	GSPaths.write_bytes(store.partial_path(h), bytes)
	await store.commit_partial(h)
	return h


## Moves an object out of the heap the way the page does: no file, a copy in gs_objects.
func _hold(store: GSCloudStore, h: String) -> void:
	DirAccess.remove_absolute(ProjectSettings.globalize_path(store.path_for(h)))
	_held[h] = true


func _store_section() -> void:
	var dir := WORK.path_join("store")
	var store := await _open(dir, 0)
	var a := await _commit(store, 1)
	var b := await _commit(store, 2)
	var c := await _commit(store, 3)
	var plain := await _commit(store, 4)
	_hold(store, a)
	_hold(store, b)
	_hold(store, c)

	_check("a held object is not reported present", not store.has(a))
	_check("but keeps its index entry", store.size_of(a) == OBJ and store.object_count() == 4,
		"%d objects" % store.object_count())
	store.flush_index()
	store.close()

	var again := await _open(dir, 0)
	_check("a reopen (reconcile) keeps held entries", again.object_count() == 4 and again.total_bytes() == 4 * OBJ,
		"%d objects, %d B" % [again.object_count(), again.total_bytes()])
	var sched := GSScheduler.new()
	add_child(sched)
	var verified: GSResult = await again.verify_all(sched)
	_check("verify_all keeps held objects", verified.ok and again.object_count() == 4, str(verified.error))
	_check("and still sees the plain one", again.has(plain))

	# An object neither on disk nor held is forgotten, as before.
	var lost := await _commit(again, 9)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(again.path_for(lost)))
	_check("a lost, not-held object is forgotten", not again.has(lost) and again.object_count() == 4)
	again.flush_index()
	again.close()
	var third := await _open(dir, 0)
	_check("a reconcile drops a lost, not-held entry only", third.object_count() == 4)

	# Eviction drops the held copy and the plain one.
	_dropped.clear()
	var ev: Dictionary = GSCloudStore._Eviction.evict(third, 4 * OBJ)
	_check("eviction frees held and plain objects", int(ev["freed"]) == 4 * OBJ and third.object_count() == 0,
		str(ev["freed"]))
	_check("eviction dropped each held copy", _dropped.has(a) and _dropped.has(b) and _dropped.has(c) and _held.is_empty())

	# Delete and clear_all.
	var x := await _commit(third, 5)
	_hold(third, x)
	_dropped.clear()
	_check("remove_object drops a held copy", third.remove_object(x) and _dropped == [x])
	_cleared = 0
	var cleared: GSResult = await _clear(third)
	_check("clear_all clears gs_objects", cleared.ok and _cleared == 1)
	remove_child(sched)
	sched.queue_free()


func _clear(store: GSCloudStore) -> GSResult:
	return store.clear_all()


func _sync_section() -> void:
	var src := WORK.path_join("src")
	for i in 6:
		GSPaths.write_text(src.path_join("f%d.txt" % i), ("object %d\n" % i).repeat(64))
	var pub := GSCloudPublisher.new()
	pub.content_id = ID
	pub.version = VERSION
	pub.entry_scene = "f0.txt"
	var out := pub.publish(src, WORK.path_join("pub").path_join(ID).path_join(VERSION))
	_check("published", out.ok, str(out.error))
	if not out.ok:
		return
	var cdn: Node = TestServer.new()
	cdn.root = WORK.path_join("pub")
	add_child(cdn)
	if not cdn.start(0).ok:
		_check("server", false)
		return
	var cache := WORK.path_join("cache")

	_held.clear()
	var first := await _client(cache, cdn)
	var got: GSResult = await first.ensure(StringName(ID), VERSION)
	_check("first launch fetches the content", got.ok, str(got.error))
	var first_bundle := _count(cdn, "bundle")
	var hashes: Array = first.store._index.keys()
	_check("every object is stored", hashes.size() >= 6, str(hashes.size()))
	first.store.flush_index()
	# Move every object out of the heap into the (fake) gs_objects store.
	for h in hashes:
		_hold(first.store, h)
	_remove(first)

	cdn.log.clear()
	var second := await _client(cache, cdn)
	var again: GSResult = await second.ensure(StringName(ID), VERSION)
	_check("held content loads", again.ok, str(again.error))
	_check("each held object is asked for by itself", _objects(cdn) >= hashes.size(), "%d requests" % _objects(cdn))
	_check("and no bundle is requested for them", _count(cdn, "bundle") == 0,
		"first %d, second %d" % [first_bundle, _count(cdn, "bundle")])
	_remove(second)
	cdn.stop()


## A full cache makes room for the rest of a pack without evicting the files of that pack it already has.
func _own_files_section() -> void:
	_held.clear()
	var cdn: Node = TestServer.new()
	cdn.root = WORK.path_join("pub")
	add_child(cdn)
	if not cdn.start(0).ok:
		_check("server", false)
		return
	var cache := WORK.path_join("own")
	var first := await _client(cache, cdn)
	var got: GSResult = await first.ensure(StringName(ID), VERSION)
	_check("the pack is cached", got.ok, str(got.error))
	var hashes: Array = first.store._index.keys()
	var other := await _commit(first.store, 11)
	# As after a download cut short: nothing claims the files that arrived, so eviction takes them before another pack's.
	for h in hashes:
		first.store._index[h]["refs"] = []
	first.store._index[other]["refs"] = ["held_test/other@1.0.0"]
	first.store.remove_object(str(hashes[0]))
	first.store._forget(str(hashes[0]))
	var limit: int = first.store.total_bytes()
	first.store.flush_index()
	_remove(first)

	var second := await _client(cache, cdn, limit)
	var again: GSResult = await second.ensure(StringName(ID), VERSION)
	_check("a nearly full cache still completes the pack", again.ok, str(again.error))
	_check("every file of it is here", hashes.all(func(h: String) -> bool: return second.store.has(h)))
	_check("another pack's object made the room", not second.store.has(other))
	_remove(second)
	cdn.stop()


func _count(cdn: Node, what: String) -> int:
	var n := 0
	for line in cdn.log:
		if line.contains(what):
			n += 1
	return n


func _objects(cdn: Node) -> int:
	var n := 0
	for line in cdn.log:
		if line.contains("manifest.json") or line.contains("requires.json") or line.contains("latest.json"):
			continue
		n += 1
	return n


## Built packs outside the cache, as on web, the only platform with gs_objects: elsewhere the pack is the stored copy.
class WebConfig extends GSCloudConfig:
	func packs_dir() -> String:
		return cache_dir + "_memory"


func _client(cache: String, cdn: Node, limit := 0) -> GSCloudClient:
	var config := WebConfig.new()
	config.cache_dir = cache
	if limit > 0:
		config.cache_bytes = limit
	config.require_signed_manifests = false
	config.file_timeout_sec = 5.0
	var client := GSCloudClient.new()
	client.config = config
	client.config_file = ""
	client.http_base_urls = PackedStringArray([cdn.base_url()])
	client.allow_netchan_fallback = false
	add_child(client)
	await client.start()
	_hook(client.store)
	return client


func _remove(client: GSCloudClient) -> void:
	remove_child(client)
	client.queue_free()


func _check(label: String, passed: bool, detail: String = "") -> void:
	_checks += 1
	print("  %s  %s%s" % ["ok  " if passed else "FAIL", label, "" if passed or detail == "" else " (" + detail + ")"])
	if not passed:
		_failures += 1
