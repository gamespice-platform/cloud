extends Node

## Exercises the background download engine without a network: the token bucket and gate tables, queue order, the cap, pause and throttle while playing,
## metered, stopping at the quota (background never evicts, on_join evicts but not its own fetch, pinned stays), yielding to an on-demand download,
## resume after a cancel, a failing pack, and that nothing is mounted. Run: res://examples/background_job_selftest.tscn

const WORK := "user://gs_cloud_background_job_test"
const OBJ := 1024
const CHECKS := 74


## Stands in for GSCloudClient with the four members the job reads.
class FakeClient extends Node:
	var store: GSCloudStore
	var mounter := FakeMounter.new()
	var pool = null
	func plan_for(m: GSCloudManifest, _g: PackedStringArray = PackedStringArray()) -> Dictionary:
		var bytes := 0
		var files := 0
		for f in m.files:
			if not store.has(f.sha256):
				bytes += f.size
				files += 1
		return {"missing_bytes": bytes, "missing_files": files}


class FakeMounter extends RefCounted:
	var mounts := 0
	func is_mounted(_key: String) -> bool:
		return false


var _passed := 0
var _failed := 0
var _seed := 500
var _bytes := {}
var _fetches: Array = []
var _done_signals: Array = []
var _snapshots := 0
var _quota_notice := ""
var _quota_actions := 0
var _quota_code := ""
var _asked := 0
var _failing := ""
var _finished_count := 0


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	print("gs-cloud background job self-test")
	GSPaths.remove_tree(WORK)
	_tables()
	await _basic()
	await _policy()
	await _rates()
	await _playing()
	await _metered()
	await _quota()
	await _on_join()
	await _yielding()
	await _resume()
	await _failure()
	print("background job: %d passed, %d failed" % [_passed, _failed])
	get_tree().quit(1 if _failed > 0 or _passed != CHECKS else 0)


func _tables() -> void:
	var b := GSCloudTokenBucket.new()
	b.rate = 1000
	_check(b.reserve(1000, 0) == 0.0, "the first reservation does not wait")
	_check(is_equal_approx(b.reserve(1000, 0), 1.0), "the second waits for the first")
	_check(is_equal_approx(b.reserve(500, 0), 2.0), "a third waits for both")
	_check(b.reserve(1000, 20000) == 0.0, "an idle bucket starts clean")
	b.rate = 0
	_check(b.reserve(10 * 1000 * 1000, 0) == 0.0, "rate 0 is unlimited")
	var G := GSCloudBackgroundGate
	_check(G.play_action("pause", false) == "run" and G.play_action("pause", true) == "pause", "pause mode pauses only while playing")
	_check(G.play_action("throttle", true) == "throttle" and G.play_action("throttle", false) == "run", "throttle mode throttles while playing")
	_check(G.play_action("full", true) == "run", "full mode ignores play")
	_check(G.metered_action("never", true, -1) == "stop" and G.metered_action("never", false, -1) == "run", "never stops only on metered")
	_check(G.metered_action("always", true, -1) == "run", "always runs on metered")
	_check(G.metered_action("ask", true, -1) == "ask" and G.metered_action("ask", true, 1) == "run" and G.metered_action("ask", true, 0) == "stop", "ask follows the answer")
	_check(G.metered_action("ask", false, -1) == "run", "ask is silent off metered")
	_check(G.throttled_rate(0, 100) == 100 and G.throttled_rate(50, 100) == 50 and G.throttled_rate(500, 0) == 500, "throttled rate never exceeds the cap")
	var q := GSCloudBackgroundQueue.order([{"n": "a", "rank": 2}, {"n": "b", "rank": 0}, {"n": "c", "rank": 2}, {"n": "d", "rank": 1}])
	var names := []
	for e: Dictionary in q:
		names.append(e["n"])
	_check(names == ["b", "d", "a", "c"], "server, then game, then others, input order kept", str(names))


func _basic() -> void:
	var rig := await _rig("basic", {"policy": "background"})
	var job: GSCloudBackgroundJob = rig["job"]
	_done_signals.clear()
	_snapshots = 0
	job.pack_done.connect(func(k: String) -> void: _done_signals.append(k))
	job.progress.connect(func(_s: Dictionary) -> void: _snapshots += 1)
	var packs := _packs(rig, 3)
	var r: GSResult = await job.run([_entry("game:g", packs)])
	_check(r.ok and r.value["packs_fetched"] == 3 and r.value["bytes"] == 3 * OBJ, "a background policy fetches every pack", str(r))
	_check(_done_signals.size() == 3 and _snapshots >= 6, "progress and pack signals fire", "%d %d" % [_done_signals.size(), _snapshots])
	var store: GSCloudStore = rig["store"]
	_check(GSCloudScopeQuota.usage(store, "game:g") == 3 * OBJ, "the packs are recorded under the scope")
	_check(job.snapshot()["state"] == "done" and job.snapshot()["packs_total"] == 3, "the snapshot ends done")
	_check((rig["client"] as FakeClient).mounter.mounts == 0, "nothing is mounted")
	var again: GSResult = await job.run([_entry("game:g", packs)])
	_check(again.ok and again.value["packs_fetched"] == 3 and _fetches.size() == 3, "a second run finds everything held and fetches nothing", str(_fetches.size()))
	_check(rig["job"].snapshot()["rate"] == 0, "no cap leaves the bucket unlimited")
	_close(rig)


func _policy() -> void:
	var rig := await _rig("policy", {"policy": "lazy"})
	var job: GSCloudBackgroundJob = rig["job"]
	var packs := _packs(rig, 2)
	packs.append(_pack(rig, "req", true))
	var r: GSResult = await job.run([_entry("game:g", packs)])
	_check(r.ok and r.value["packs_fetched"] == 1 and (r.value["skipped"] as Array).size() == 2, "lazy fetches only required content", str(r))
	_close(rig)
	var rig2 := await _rig("policy2", {"policy": "on_join"})
	var job2: GSCloudBackgroundJob = rig2["job"]
	var idle: GSResult = await job2.run([_entry("game:g", _packs(rig2, 2))])
	_check(idle.ok and idle.value["packs_fetched"] == 0, "on_join does nothing at idle")
	job2.moment = "join"
	var join: GSResult = await job2.run([_entry("game:g", _packs(rig2, 2))])
	_check(join.ok and join.value["packs_fetched"] == 2, "on_join fetches at the join")
	_close(rig2)


func _rates() -> void:
	var rig := await _rig("rate", {"policy": "background", "background_bytes_per_sec": 2048})
	var t0 := Time.get_ticks_msec()
	var r: GSResult = await rig["job"].run([_entry("game:g", _packs(rig, 3))])
	var capped := (Time.get_ticks_msec() - t0) / 1000.0
	_check(r.ok and capped >= 0.9, "the cap spaces the packs (3 KiB at 2 KiB/s)", str(capped))
	_check(rig["job"].snapshot()["rate"] == 2048, "the snapshot reports the rate")
	_close(rig)
	var rig2 := await _rig("rate0", {"policy": "background", "background_bytes_per_sec": 0})
	var t1 := Time.get_ticks_msec()
	await rig2["job"].run([_entry("game:g", _packs(rig2, 3))])
	_check((Time.get_ticks_msec() - t1) < 600, "0 is unlimited")
	_close(rig2)


func _playing() -> void:
	var rig := await _rig("play", {"policy": "background"})
	var job: GSCloudBackgroundJob = rig["job"]
	job.set_playing(true)
	_finished_count = 0
	job.finished.connect(func(_s: Dictionary) -> void: _finished_count += 1)
	job.run([_entry("game:g", _packs(rig, 2))])
	await get_tree().create_timer(0.4).timeout
	_check(_finished_count == 0 and job.snapshot()["state"] == "paused" and job.snapshot()["reason"] == "playing", "pause holds while a match is live")
	_check(_fetches.size() <= 1, "at most the file in flight finishes", str(_fetches.size()))
	job.set_playing(false)
	await job.finished
	_check(job.snapshot()["packs_done"] == 2, "it resumes when the match ends")
	_close(rig)
	var full := await _rig("playfull", {"policy": "background", "background_while_playing": "full"})
	full["job"].set_playing(true)
	var rf: GSResult = await full["job"].run([_entry("game:g", _packs(full, 2))])
	_check(rf.ok and rf.value["packs_fetched"] == 2, "full ignores the match")
	_close(full)
	var thr := await _rig("playthr", {"policy": "background", "background_while_playing": "throttle", "background_bytes_per_sec": 0})
	thr["job"].play_rate = 2048
	thr["job"].set_playing(true)
	var t0 := Time.get_ticks_msec()
	var rt: GSResult = await thr["job"].run([_entry("game:g", _packs(thr, 3))])
	_check(rt.ok and (Time.get_ticks_msec() - t0) / 1000.0 >= 0.9, "throttle slows to the play rate")
	_check(thr["job"].snapshot()["rate"] == 2048, "the throttled rate shows in the snapshot")
	_close(thr)


func _metered() -> void:
	var rig := await _rig("met", {"policy": "background", "metered": "never"})
	var job: GSCloudBackgroundJob = rig["job"]
	job.is_metered_fn = func() -> bool: return true
	var r: GSResult = await job.run([_entry("game:g", _packs(rig, 2))])
	_check(r.ok and r.value["packs_fetched"] == 0 and r.value["stopped"][0]["reason"] == "metered", "never stops on a metered connection", str(r))
	job.is_metered_fn = func() -> bool: return false
	var off: GSResult = await job.run([_entry("game:g", _packs(rig, 2))])
	_check(off.ok and off.value["packs_fetched"] == 2, "never runs off metered")
	_close(rig)
	var ask := await _rig("metask", {"policy": "background", "metered": "ask"})
	var aj: GSCloudBackgroundJob = ask["job"]
	aj.is_metered_fn = func() -> bool: return true
	_asked = 0
	aj.metered_question.connect(func(_b: int) -> void: _asked += 1)
	var q: GSResult = await aj.run([_entry("game:g", _packs(ask, 2))])
	_check(q.ok and _asked == 1 and q.value["stopped"][0]["reason"] == "metered_ask" and q.value["packs_fetched"] == 0, "ask raises the question and waits")
	aj.answer_metered(true)
	var yes: GSResult = await aj.run([_entry("game:g", _packs(ask, 2))])
	_check(yes.ok and yes.value["packs_fetched"] == 2, "a yes lets the next run through")
	_close(ask)
	var viaf := await _rig("metfn", {"policy": "background", "metered": "ask"})
	viaf["job"].is_metered_fn = func() -> bool: return true
	viaf["job"].ask_fn = func(_d: Dictionary) -> bool: return false
	var no: GSResult = await viaf["job"].run([_entry("game:g", _packs(viaf, 2))])
	_check(no.ok and no.value["packs_fetched"] == 0 and no.value["stopped"][0]["reason"] == "metered", "a no through ask_fn stops")
	_close(viaf)
	var alw := await _rig("metalw", {"policy": "background", "metered": "always"})
	alw["job"].is_metered_fn = func() -> bool: return true
	var ra: GSResult = await alw["job"].run([_entry("game:g", _packs(alw, 2))])
	_check(ra.ok and ra.value["packs_fetched"] == 2, "always ignores the metered flag")
	_close(alw)


func _quota() -> void:
	var rig := await _rig("quota", {"policy": "background", "quota_bytes": 2 * OBJ})
	var store: GSCloudStore = rig["store"]
	var old := _pack(rig, "old", false)
	store.put_bytes(_bytes[(old["manifest"] as GSCloudManifest).files[0].sha256], (old["manifest"] as GSCloudManifest).files[0].sha256)
	store.record_pack(old["manifest"], PackedStringArray(["game:g"]), true)
	var job: GSCloudBackgroundJob = rig["job"]
	_quota_notice = ""
	_quota_actions = 0
	_quota_code = ""
	job.quota_stopped.connect(func(_s: String, n: String, e: GSError, _l: int) -> void:
		_quota_notice = n
		_quota_actions = (e.context["actions"] as Array).size()
		_quota_code = e.code)
	var r: GSResult = await job.run([_entry("game:g", _packs(rig, 3))])
	_check(r.ok and r.value["packs_fetched"] == 1 and r.value["stopped"][0]["reason"] == "quota", "background stops at the quota", str(r))
	_check(store.packs.records.has("old@1"), "background never evicts")
	_check(_quota_code == GSError.CODE_QUOTA and _quota_actions == 3, "the stop is CODE_QUOTA with the menu actions")
	_check(_quota_notice.contains("2 packs not downloaded") and _quota_notice.contains("Raise the limit"), "the notice says how many are left", _quota_notice)
	_check(job.snapshot()["state"] == "stopped", "the snapshot says stopped")
	_close(rig)


func _on_join() -> void:
	var rig := await _rig("onjoin", {"policy": "on_join", "quota_bytes": 2 * OBJ})
	rig["job"].moment = "join"
	var store: GSCloudStore = rig["store"]
	var old := _pack(rig, "old", false)
	var f: GSCloudFile = (old["manifest"] as GSCloudManifest).files[0]
	store.put_bytes(_bytes[f.sha256], f.sha256)
	store.record_pack(old["manifest"], PackedStringArray(["game:g"]), true)
	var packs := _packs(rig, 3)
	var r: GSResult = await rig["job"].run([_entry("game:g", packs)])
	_check(r.ok and r.value["packs_fetched"] == 2 and not store.packs.records.has("old@1"), "on_join evicts the old pack", str(r))
	_check(store.packs.records.size() == 2 and r.value["stopped"][0]["reason"] == "quota", "it does not evict what its own join fetched")
	_close(rig)
	var rig2 := await _rig("pinned", {"policy": "on_join", "quota_bytes": 2 * OBJ})
	rig2["job"].moment = "join"
	var st: GSCloudStore = rig2["store"]
	var pinned := _pack(rig2, "pin", false)
	var pf: GSCloudFile = (pinned["manifest"] as GSCloudManifest).files[0]
	st.put_bytes(_bytes[pf.sha256], pf.sha256)
	st.record_pack(pinned["manifest"], PackedStringArray(["game:g"]), true)
	st.set_pinned("pin", true)
	var r2: GSResult = await rig2["job"].run([_entry("game:g", _packs(rig2, 2))])
	_check(r2.ok and r2.value["packs_fetched"] == 1 and st.packs.records.has("pin@1"), "a pinned pack is never evicted")
	_check(r2.value["stopped"][0]["reason"] == "quota", "and the run fails loudly instead")
	_close(rig2)
	var rig3 := await _rig("protect", {"policy": "on_join", "quota_bytes": 2 * OBJ})
	rig3["job"].moment = "join"
	var s3: GSCloudStore = rig3["store"]
	var cur := _pack(rig3, "cur", false)
	var cf: GSCloudFile = (cur["manifest"] as GSCloudManifest).files[0]
	s3.put_bytes(_bytes[cf.sha256], cf.sha256)
	s3.record_pack(cur["manifest"], PackedStringArray(["game:g"]), true)
	rig3["job"].protect = PackedStringArray(["cur@1"])
	var r3: GSResult = await rig3["job"].run([_entry("game:g", _packs(rig3, 2))])
	_check(r3.ok and s3.packs.records.has("cur@1") and r3.value["packs_fetched"] == 1, "the caller's protected key survives")
	_close(rig3)


func _yielding() -> void:
	var rig := await _rig("yield", {"policy": "background"})
	var job: GSCloudBackgroundJob = rig["job"]
	var busy := [true]
	job.busy_fn = func() -> bool: return busy[0]
	_finished_count = 0
	job.finished.connect(func(_s: Dictionary) -> void: _finished_count += 1)
	job.run([_entry("game:g", _packs(rig, 2))])
	await get_tree().create_timer(0.4).timeout
	_check(_finished_count == 0 and job.snapshot()["reason"] == "on_demand" and job.snapshot()["state"] == "paused", "it yields while an on-demand download runs")
	var other: GSResult = await GSCloudBackgroundJob.new().run([])
	_check(not other.ok, "a second job cannot start while one runs")
	busy[0] = false
	await job.finished
	_check(job.snapshot()["packs_done"] == 2, "it carries on when the pool is free")
	_close(rig)


func _resume() -> void:
	var rig := await _rig("resume", {"policy": "background"})
	var job: GSCloudBackgroundJob = rig["job"]
	var packs := _packs(rig, 4)
	_fetches.clear()
	job.pack_done.connect(func(_k: String) -> void: job.cancel())
	var first: GSResult = await job.run([_entry("game:g", packs)])
	_check(first.ok and first.value["cancelled"] and first.value["packs_fetched"] == 1, "cancel stops after the pack in hand", str(first))
	var job2: GSCloudBackgroundJob = rig["make_job"].call()
	var second: GSResult = await job2.run([_entry("game:g", packs)])
	_check(second.ok and second.value["packs_fetched"] == 4 and _fetches.size() == 4, "a new run downloads only what is missing (the held pack counts done, is not fetched twice)", str(_fetches.size()))
	_close(rig)


func _failure() -> void:
	var rig := await _rig("fail", {"policy": "background"})
	var packs := _packs(rig, 3)
	_failing = str((packs[1]["manifest"] as GSCloudManifest).key())
	var r: GSResult = await rig["job"].run([_entry("game:g", packs)])
	_check(r.ok and r.value["packs_fetched"] == 2 and (r.value["failed"] as Array).size() == 1, "one failing pack does not stop the rest", str(r))
	_failing = ""
	_close(rig)


## A store, a fake client, a resolver with the developer layer [param layer], and a job wired to a fake fetch.
func _rig(sub: String, layer: Dictionary) -> Dictionary:
	var cfg := GSCloudConfig.new()
	cfg.cache_dir = WORK.path_join(sub)
	cfg.cache_bytes = 0
	var store := GSCloudStore.new(cfg)
	var opened: GSResult = await store.open()
	if not opened.ok:
		print("FAILED opening store %s: %s" % [sub, str(opened.error)])
		get_tree().quit(1)
	var client := FakeClient.new()
	client.store = store
	add_child(client)
	var resolver := GSCloudSettingsResolver.new()
	var set := resolver.set_developer(layer)
	_check(set.ok, "settings layer %s accepted" % sub, str(set))
	_fetches.clear()
	var rig := {"store": store, "client": client}
	rig["make_job"] = func() -> GSCloudBackgroundJob:
		var j := GSCloudBackgroundJob.new()
		add_child(j)
		j.setup(client, resolver)
		j.is_metered_fn = func() -> bool: return false
		j.busy_fn = func() -> bool: return false
		j.poll_sec = 0.05
		j.resolve_fn = func(p: Dictionary) -> GSResult: return GSResult.success(p["manifest"])
		j.fetch_fn = _fake_fetch.bind(store)
		return j
	rig["job"] = rig["make_job"].call()
	return rig


func _fake_fetch(m: GSCloudManifest, key: String, rate_fn: Callable, on_bytes: Callable, store: GSCloudStore) -> GSResult:
	_fetches.append(key)
	var done := 0
	for f in m.files:
		if store.has(f.sha256):
			continue
		await rate_fn.call(f.size)
		if key == _failing:
			return GSResult.fail(GSError.CODE_IO, "boom", key)
		store.put_bytes(_bytes[f.sha256], f.sha256)
		done += f.size
		on_bytes.call(done)
	return GSResult.success(true)


func _close(rig: Dictionary) -> void:
	(rig["store"] as GSCloudStore).close()
	(rig["client"] as Node).queue_free()


func _entry(scope: String, packs: Array) -> Dictionary:
	return {"scope": scope, "game": scope.substr(scope.find(":") + 1), "rank": 1, "packs": packs}


func _packs(_rig: Dictionary, n: int) -> Array:
	var out: Array = []
	for i in n:
		out.append(_pack(_rig, "p%d" % i, false))
	return out


func _pack(_rig: Dictionary, id: String, required: bool) -> Dictionary:
	_seed += 1
	var b := PackedByteArray()
	b.resize(OBJ)
	for i in range(OBJ):
		b[i] = (_seed * 7 + i) % 251
	var h := GSHash.sha256_bytes(b)
	_bytes[h] = b
	var m := GSCloudManifest.new()
	m.content_id = id
	m.version = "1"
	m.metadata = {"kind": "map"}
	var f := GSCloudFile.new()
	f.path = "f_%s" % h.substr(0, 8)
	f.sha256 = h
	f.size = OBJ
	m.files.append(f)
	return {"id": id, "version": "1", "required": required, "manifest": m}


func _check(cond: bool, label: String, detail: String = "") -> void:
	if cond:
		_passed += 1
	else:
		_failed += 1
		print("  FAIL: ", label, " ", detail)
