extends Control

## Runs [GSCloudBackgroundJob] against a real HTTP server, over a real socket.
##
## The selftest injects the fetch step; this demo does not. The job takes a worker
## from the real [GSCloudClient] pool, so the downloader's chunked writes, its
## [code]rate_fn[/code] pacing hook and the store commit all run for real.
##
## 1. Publishes three packs and serves them.
## 2. Runs the job under a bytes-per-second cap and checks the packs land, the
##    cap held the run to at least the time the bytes need, and progress fired.
## 3. Runs again and checks nothing is fetched twice.
## 4. Runs with the player in a match (pause) and checks nothing moves until play ends.
##
## [codeblock]
## godot --headless --path . res://examples/background_demo.tscn
## [/codeblock]

const TestServer := preload("res://examples/http_test_server.gd")
const WORK := "user://gs_cloud_background_demo"
const PACKS := 3
const PACK_BYTES := 96 * 1024
const CAP := 192 * 1024
const CHECKS := 11

@onready var _output: RichTextLabel = $Output

var _failures := 0
var _checks := 0
var _server: Node = null


func _ready() -> void:
	GSLog.set_level(GSLog.Level.INFO)
	await _run()


var _client: Node
var _job: GSCloudBackgroundJob
var _manifests: Array = []
var _entry: Dictionary = {}


func _run() -> void:
	_line("[b]gs-cloud background job over HTTP[/b]")
	if not await _setup():
		await _finish(1)
		return
	await _capped_run()
	await _repeat_run()
	await _paused_run()
	_job.queue_free()
	_client.queue_free()
	_check("every check ran", _checks + 1 == CHECKS, "%d of %d" % [_checks + 1, CHECKS])
	_line("")
	_line("[b]%s[/b]" % ("%d check(s) FAILED" % _failures if _failures > 0 else "done"))
	await _finish(1 if _failures > 0 else 0)


func _setup() -> bool:
	GSPaths.remove_tree(WORK)
	var keys := GSCloudSignature.generate_keypair(2048)
	if not keys.ok:
		await _fail("keygen", keys)
		return false
	var key_pair: Dictionary = keys.value
	var publish_dir := WORK.path_join("published")
	for i in PACKS + 1:
		var made := _publish(i, key_pair, publish_dir)
		if not made.ok:
			await _fail("publishing pack %d" % i, made)
			return false
		_manifests.append(made.value)
	_server = TestServer.new()
	_server.name = "TestHttpServer"
	_server.root = publish_dir
	add_child(_server)
	var listening: GSResult = _server.start(0)
	if not listening.ok:
		await _fail("starting the test server", listening)
		return false
	_client = await _make_client(key_pair)
	if _client == null:
		return false
	_make_job()
	var packs: Array = []
	for i in PACKS:
		packs.append({"id": "bg_%d" % i, "version": "1.0.0", "required": false, "manifest": _manifests[i]})
	_entry = {"scope": "game:demo", "game": "demo", "server": "", "rank": 1, "packs": packs}
	return true


func _make_job() -> void:
	var resolver := GSCloudSettingsResolver.new()
	resolver.set_developer({
		"policy": "background",
		"background_bytes_per_sec": CAP,
		"background_while_playing": "pause",
		"metered": "always",
	})
	_job = GSCloudBackgroundJob.new()
	add_child(_job)
	_job.setup(_client, resolver)
	_job.poll_sec = 0.05
	_job.is_metered_fn = func() -> bool: return false
	_job.busy_fn = func() -> bool: return false
	_job.resolve_fn = func(p: Dictionary) -> GSResult: return GSResult.success(p["manifest"])


func _capped_run() -> void:
	var seen := [0, 0]
	_job.progress.connect(func(_s: Dictionary) -> void: seen[0] += 1)
	_job.pack_done.connect(func(_k: String) -> void: seen[1] += 1)
	var t0 := Time.get_ticks_msec()
	var r: GSResult = await _job.run([_entry])
	var took := (Time.get_ticks_msec() - t0) / 1000.0
	var total := PACKS * PACK_BYTES
	_check("the run succeeded", r.ok, "" if r.ok else str(r.error))
	_check("every pack was fetched", r.ok and int(r.value["packs_fetched"]) == PACKS)
	_check("every pack is held", _all_held(_client, _manifests))
	_check("progress and pack signals fired", seen[0] >= PACKS * 2 and seen[1] == PACKS, "%d %d" % [seen[0], seen[1]])
	# The last pack is not waited for, so the floor is the bytes before it over the cap.
	var floor_sec := float(total - PACK_BYTES) / float(CAP) * 0.8
	_check("the cap paced the run", took >= floor_sec, "%.2fs, floor %.2fs" % [took, floor_sec])
	_check("the server saw the object requests", _object_requests() >= PACKS)


func _repeat_run() -> void:
	_server.log.clear()
	var again: GSResult = await _job.run([_entry])
	_check("a second run fetches no objects", again.ok and _object_requests() == 0)


func _paused_run() -> void:
	var extra := {"scope": "game:demo", "game": "demo", "server": "", "rank": 1, "packs": [
		{"id": "bg_extra", "version": "1.0.0", "required": false, "manifest": _manifests[PACKS]}]}
	_job.set_playing(true)
	var paused_run := [null]
	var runner := func() -> void: paused_run[0] = await _job.run([extra])
	runner.call()
	await get_tree().create_timer(0.6).timeout
	_check("a pack waits while the player is in a match", _job.is_running() and not _client.store.has(_first_sha(_manifests[PACKS])), str(_job.snapshot()["state"]))
	_job.set_playing(false)
	var waited := 0.0
	while paused_run[0] == null and waited < 20.0:
		await get_tree().create_timer(0.1).timeout
		waited += 0.1
	var done_after: GSResult = paused_run[0]
	_check("it finishes once play ends", done_after != null and done_after.ok and int(done_after.value["packs_fetched"]) == 1)
	_check("the held pack is on disk", _client.store.has(_first_sha(_manifests[PACKS])))


func _publish(i: int, key_pair: Dictionary, publish_dir: String) -> GSResult:
	var src := WORK.path_join("source_%d" % i)
	var made := GSPaths.ensure_dir(src)
	if not made.ok:
		return made
	var big := PackedByteArray()
	big.resize(PACK_BYTES)
	for n in big.size():
		big[n] = (n * 31 + (n >> 8) + i * 7) & 0xFF
	var wrote := GSPaths.write_bytes(src.path_join("payload.bin"), big)
	if not wrote.ok:
		return wrote
	var pub := GSCloudPublisher.new()
	pub.content_id = "bg_%d" % i if i < PACKS else "bg_extra"
	pub.version = "1.0.0"
	pub.display_name = pub.content_id
	pub.entry_scene = "payload.bin"
	pub.signing_key_pem = str(key_pair["private"])
	var published := pub.publish(src, publish_dir)
	if not published.ok:
		return published
	var bytes := GSPaths.read_bytes(str((published.value as Dictionary)["manifest_path"]))
	if not bytes.ok:
		return bytes
	return GSCloudManifest.from_json_bytes(bytes.value)


func _first_sha(manifest: GSCloudManifest) -> String:
	for f in manifest.files:
		if f.size == PACK_BYTES:
			return f.sha256
	return ""


func _all_held(client: GSCloudClient, manifests: Array) -> bool:
	for i in PACKS:
		if not client.store.has(_first_sha(manifests[i])):
			return false
	return true


func _object_requests() -> int:
	var n := 0
	for l in _server.log:
		if str(l).contains("/objects/"):
			n += 1
	return n


func _make_client(key_pair: Dictionary) -> GSCloudClient:
	var config := GSCloudConfig.new()
	config.cache_dir = WORK.path_join("cache")
	config.require_signed_manifests = true
	config.trusted_keys = {"demo": str(key_pair["public"])}
	config.verify_before_mount = true
	config.resume_downloads = true
	config.parallel_downloads = 1
	config.file_timeout_sec = 10.0
	var client := GSCloudClient.new()
	client.name = "CloudClient"
	client.config = config
	client.config_file = ""
	client.http_base_urls = PackedStringArray([_server.base_url()])
	client.allow_netchan_fallback = false
	add_child(client)
	var started := await client.start()
	if not started.ok:
		_check("client started", false, str(started.error))
		client.queue_free()
		return null
	return client


func _fail(what: String, res: GSResult) -> void:
	_line("[b]FAILED at %s[/b]: %s" % [what, str(res.error)])
	_failures += 1
	await _finish(1)


func _finish(code: int = 0) -> void:
	if _server != null:
		_server.stop()
	if GSPlatform.is_headless():
		await get_tree().process_frame
		get_tree().quit(code)


func _check(label: String, passed: bool, detail: String = "") -> void:
	_checks += 1
	if not passed:
		_failures += 1
	var suffix := ""
	if detail != "":
		suffix = " (%s)" % detail
	_line("  %s %s%s" % [label.rpad(46), "ok" if passed else "FAILED", suffix])


func _line(text: String) -> void:
	print(text.replace("[b]", "").replace("[/b]", ""))
	if _output != null:
		_output.append_text(text + "\n")
