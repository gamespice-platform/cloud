extends Node

## A CDN connection that goes silent mid-body: the 2026-12-14 map change that froze at 2.0 of 4.3 MiB with the log stopped after
## "sync starting". GSHttp's stall watchdog ([member GSCloudConfig.stall_timeout_sec]) cancels it, the request is retried or the
## bundle falls back to one file at a time, and sync always ends with "sync finished" or "sync failed" plus a reason, slots freed.
## Run: godot --headless --path . res://examples/http_stall_selftest.tscn

const TestServer := preload("res://examples/http_test_server.gd")
const WORK := "user://gs_cloud_http_stall"
const CHECKS := 20
const STALL_SEC := 0.5

var _failures := 0
var _checks := 0
var _cdn: Node = null
var _engine_wrote := true
var _records: Array[Dictionary] = []
var _printed := true


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	GSLog.set_channel_level("cloud.dl", GSLog.Level.INFO)
	GSLog.set_channel_level("http", GSLog.Level.WARN)
	_printed = GSLog.print_to_stdout
	GSLog.print_to_stdout = false
	GSLog.add_sink(_record)
	_engine_wrote = GSHttp._engine_writes_downloads
	GSHttp._engine_writes_downloads = false
	GSPaths.remove_tree(WORK)
	var objects := _publish("objects", 3, false)
	var bundled := _publish("bundled", 10, true)
	_cdn = _serve(WORK.path_join("objects"))
	if objects != null and bundled != null and _cdn != null:
		await _test_stall_once(objects)
		await _test_stall_forever(objects)
		_cdn.root = WORK.path_join("bundled")
		await _test_bundle_stalled(bundled)
	_check("every check ran", _checks + 1 == CHECKS, "%d of %d" % [_checks + 1, CHECKS])
	GSHttp._engine_writes_downloads = _engine_wrote
	GSLog.remove_sink(_record)
	GSLog.print_to_stdout = _printed
	GSLog.clear_channel_level("cloud.dl")
	GSLog.clear_channel_level("http")
	if _cdn != null:
		_cdn.stop()
	print("\n%d checks, %d failed" % [_checks, _failures])
	get_tree().quit(1 if _failures > 0 else 0)


## Every object stalls once: each stall is cancelled within the window and the retry is served.
func _test_stall_once(manifest: GSCloudManifest) -> void:
	_cdn.stall_paths = _object_paths(manifest, 1)
	_cdn.stalled.clear()
	_records.clear()
	var client := await _client("once")
	var t0 := Time.get_ticks_msec()
	var got: GSResult = await client.acquire_manifest(manifest)
	var secs := float(Time.get_ticks_msec() - t0) / 1000.0
	_check("objects that stall once are acquired", got.ok, str(got.error))
	_check("every object stalled", _cdn.stalled.size() == manifest.files.size(), str(_cdn.stalled))
	_check("each stall was cancelled by the watchdog", _count("request stalled; cancelled") == manifest.files.size(), str(_messages()))
	_check("in about one stall window, not the file timeout", secs < 10.0, "%.1f s" % secs)
	_check("the sync says it finished", _count("sync finished") == 1 and _count("sync failed") == 0, str(_messages()))
	_drop(client)


## A host that stalls every time: the sync gives up in bounded time, says why, and frees every slot.
func _test_stall_forever(manifest: GSCloudManifest) -> void:
	_cdn.stall_paths = _object_paths(manifest, 1000)
	_cdn.stalled.clear()
	_records.clear()
	var client := await _client("forever")
	client.config.max_attempts_per_file = 2
	var src := _source(client)
	src.backoff_base_sec = 0.05
	src.http.retry_base_sec = 0.05
	var t0 := Time.get_ticks_msec()
	var got: GSResult = await client.acquire_manifest(manifest)
	var secs := float(Time.get_ticks_msec() - t0) / 1000.0
	_check("an endless stall gives up", not got.ok)
	_check("as a timeout", not got.ok and _rooted_in(got, GSError.CODE_TIMEOUT), str(got.error))
	_check("in bounded time", secs < 30.0, "%.1f s" % secs)
	var failed := _find("sync failed")
	_check("the sync says it failed, with a reason", not failed.is_empty() and str(failed.get("why", "")) != "", str(failed))
	_check("and never also finished", _count("sync finished") == 0, str(_messages()))
	var waiting := _find("sync waiting")
	_check("while stuck it logged what it waits on", _waiting_names_a_request(), str(waiting))
	var pending: Dictionary = src.describe_pending()
	_check("no slot is left taken", int(pending["slots"]) == 0 and (pending["requests"] as Array).is_empty(), str(pending))
	_cdn.stall_paths = {}
	_drop(client)


## The owner's case: the bundle stops mid-body. It is cancelled, and the files come one by one.
func _test_bundle_stalled(manifest: GSCloudManifest) -> void:
	var path := "/" + str(manifest.usable_bundle()["url_path"]).trim_prefix("/")
	_cdn.stall_paths = {path: 1000}
	_cdn.stalled.clear()
	_cdn.log.clear()
	_records.clear()
	var client := await _client("bundle")
	var t0 := Time.get_ticks_msec()
	var got: GSResult = await client.acquire_manifest(manifest)
	var secs := float(Time.get_ticks_msec() - t0) / 1000.0
	_check("content behind a stalled bundle is acquired", got.ok, str(got.error))
	_check("the bundle stalled", Array(_cdn.stalled).has(path), str(_cdn.stalled))
	_check("and the files came one by one", _cdn_count("/objects/") == manifest.files.size(), str(_cdn.log))
	_check("the sync says it finished", _count("sync finished") == 1 and _count("sync failed") == 0, str(_messages()))
	_check("in bounded time", secs < 20.0, "%.1f s" % secs)
	_cdn.stall_paths = {}
	_drop(client)


func _waiting_names_a_request() -> bool:
	for r in _records:
		if str(r["message"]) != "sync waiting":
			continue
		for p in (r["fields"] as Dictionary).get("pending", []):
			if not ((p as Dictionary).get("requests", []) as Array).is_empty():
				return true
	return false


func _record(record: Dictionary) -> void:
	_records.append(record)


func _count(message: String) -> int:
	var n := 0
	for r in _records:
		if str(r["message"]) == message:
			n += 1
	return n


func _find(message: String) -> Dictionary:
	for r in _records:
		if str(r["message"]) == message:
			return r["fields"]
	return {}


func _messages() -> PackedStringArray:
	var out := PackedStringArray()
	for r in _records:
		out.append(str(r["message"]))
	return out


func _cdn_count(needle: String) -> int:
	var n := 0
	for l in _cdn.log:
		if l.contains(needle):
			n += 1
	return n


func _publish(tag: String, files: int, bundle: bool) -> GSCloudManifest:
	var src := WORK.path_join("src_" + tag)
	GSPaths.ensure_dir(src)
	for i in files:
		GSPaths.write_text(src.path_join("f%02d.txt" % i), ("%s file %d\n" % [tag, i]).repeat(64))
	var pub := GSCloudPublisher.new()
	pub.content_id = "stall_" + tag
	pub.version = "1.0.0"
	pub.entry_scene = "f00.txt"
	pub.write_bundle = bundle
	var out := pub.publish(src, WORK.path_join(tag))
	if not out.ok:
		_check("publish %s" % tag, false, str(out.error))
		return null
	var parsed := GSCloudManifest.from_json_bytes(GSPaths.read_bytes(str(out.value["manifest_path"])).value)
	_check("published %s" % tag, parsed.ok and (not bundle or not parsed.value.usable_bundle().is_empty()), str(parsed.error))
	return parsed.value if parsed.ok else null


func _serve(root: String) -> Node:
	var s: Node = TestServer.new()
	s.root = root
	add_child(s)
	var started: GSResult = s.start(0)
	if not started.ok:
		_check("server for %s" % root, false, str(started.error))
		return null
	return s


func _client(tag: String) -> GSCloudClient:
	var config := GSCloudConfig.new()
	config.cache_dir = WORK.path_join("cache_" + tag)
	config.require_signed_manifests = false
	config.file_timeout_sec = 60.0
	config.stall_timeout_sec = STALL_SEC
	var client := GSCloudClient.new()
	client.config = config
	client.config_file = ""
	client.http_base_urls = PackedStringArray([_cdn.base_url()])
	client.allow_netchan_fallback = false
	add_child(client)
	await client.start()
	return client


func _drop(client: GSCloudClient) -> void:
	remove_child(client)
	client.queue_free()


func _source(client: GSCloudClient) -> GSCloudSourceHttp:
	for s in client.sources:
		if s is GSCloudSourceHttp:
			return s
	return null


func _object_paths(manifest: GSCloudManifest, times: int) -> Dictionary:
	var out := {}
	for f in manifest.files:
		out["/objects/%s" % f.object_path()] = times
	return out


func _rooted_in(res: GSResult, code: String) -> bool:
	return res.code() == code or str(res.error).contains("[%s]" % code)


func _check(label: String, passed: bool, detail: String = "") -> void:
	_checks += 1
	print("  %s  %s%s" % ["ok  " if passed else "FAIL", label, "" if passed or detail == "" else " (" + detail + ")"])
	if not passed:
		_failures += 1
