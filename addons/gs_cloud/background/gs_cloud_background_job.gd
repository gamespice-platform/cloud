class_name GSCloudBackgroundJob
extends Node

## The background-download engine (API 40). Downloads what a game's or server's resolved policy asks for, in the background: capped at
## `background_bytes_per_sec`, paused or throttled while a match is live, quiet on a metered connection, yielding to any on-demand download,
## and stopped at the scope quota with a notice (`background` never evicts; `on_join` may, but not what its own run fetched).
## One job per process. It never mounts, so on web it costs no main-thread mount time; mounting stays lazy.
##
## Resumable by construction: [method run] rebuilds the queue from the entries and a pack the store already holds costs nothing; a half-fetched
## file resumes from its partial. Nothing about the queue is saved.
##
## Storage is touched through awaited calls and the downloader's own chunked writes only, never a file probe, so an async storage backend drops in.
##
## [codeblock]
## var job := GSCloudBackgroundJob.new()
## add_child(job)
## job.setup(client, resolver)                       # client: GSCloudClient, resolver: GSCloudSettingsResolver
## job.progress.connect(downloads_panel.update)      # snapshot(), below
## job.set_playing(true)                             # the game's live-play signal
## var r := await job.run([{"scope": "game:fc", "game": "fc", "rank": 1, "packs": [{"id": "fc-maps", "version": "1.0.0"}]}])
## [/codeblock]

const CHANNEL := "cloud.background"
const _Gate := preload("res://addons/gs_cloud/background/gs_cloud_background_gate.gd")
const _Queue := preload("res://addons/gs_cloud/background/gs_cloud_background_queue.gd")

## Emitted with [method snapshot] on every change worth drawing (a pack starts, bytes arrive, a pack ends, paused, resumed, stopped).
signal progress(snapshot: Dictionary)
signal pack_done(key: String)
signal pack_failed(key: String, error: GSError)
## A scope hit its quota: the player-facing [param notice], the [GSError] (CODE_QUOTA, `context.actions` are the menu actions), how many packs were left.
signal quota_stopped(scope: String, notice: String, error: GSError, not_downloaded: int)
## The connection is metered and the setting is `ask` with no answer: p4 asks the player and calls [method answer_metered], then [method run] again.
signal metered_question(bytes: int)
signal finished(summary: Dictionary)

## Bytes per second while a match is live and the mode is `throttle`; 0 = the cap itself.
var play_rate: int = 262144
## Seconds between checks while held (paused, yielding). Configurable; 0.1 keeps resume prompt.
var poll_sec: float = 0.1
## Overrides: connection metered? / another download wants the pool? / resolve a pack ref to a manifest / fetch one manifest. Defaults use the client.
var is_metered_fn: Callable = Callable()
var busy_fn: Callable = Callable()
var resolve_fn: Callable = Callable()
## fetch_fn(manifest, key, rate_fn: Callable, on_bytes: Callable) -> GSResult. Default: a pooled downloader with [param rate_fn] hooked per file.
var fetch_fn: Callable = Callable()
## "ask" answered through a callable instead of the signal: returns true to allow. Optional.
var ask_fn: Callable = Callable()
## Content keys never evicted for this run (the current join).
var protect: PackedStringArray = PackedStringArray()
## Moment for the policy gate: "idle" (session up, background only) or "join" (on_join and background).
var moment: String = "idle"

static var _active: GSCloudBackgroundJob = null

var _client: Node = null
var _resolver: RefCounted = null
var _bucket := GSCloudTokenBucket.new()
var _playing := false
var _cancelled := false
var _running := false
var _answer := -1
var _state := "idle"
var _reason := ""
var _current := ""
var _cur_done := 0
var _done_bytes := 0
var _packs_done := 0
var _packs_total := 0
var _fetched: PackedStringArray = PackedStringArray()
var _held_emitted := false
var _values: Dictionary = {}
var _mine_running := 0
var _skipped: Array = []
var _failed: Array = []
var _stops: Array = []


func setup(client: Node, resolver: RefCounted) -> void:
	_client = client
	_resolver = resolver


## The game's live-play signal: true while a match is live.
func set_playing(playing: bool) -> void:
	_playing = playing
	if not playing:
		_bucket.reset()


## The player's answer to [signal metered_question] for this run: true allows, false declines.
func answer_metered(allow: bool) -> void:
	_answer = 1 if allow else 0


## Stops after the file in flight; [method run] returns with what was done.
func cancel() -> void:
	_cancelled = true


func is_running() -> bool:
	return _running


## What a Downloads panel draws: `{state: idle|running|paused|stopped|done, reason, current, current_done_bytes, done_bytes, packs_done, packs_total, rate}`.
func snapshot() -> Dictionary:
	return {
		"state": _state, "reason": _reason, "current": _current, "current_done_bytes": _cur_done,
		"done_bytes": _done_bytes + _cur_done, "packs_done": _packs_done, "packs_total": _packs_total, "rate": _bucket.rate,
	}


## Runs the queue to its end. Succeeds with `{packs_fetched, bytes, skipped:[], failed:[], stopped:[{scope, reason}], cancelled}`;
## fails only when it cannot start (another job runs, no client). Per-pack failures and quota stops are in the summary and signals, never silent.
func run(entries: Array) -> GSResult:
	if _running or (_active != null and is_instance_valid(_active) and _active._running):
		return GSResult.fail(GSError.CODE_STATE, "A background download is already running.", "one job per process")
	if _client == null or _resolver == null:
		return GSResult.fail(GSError.CODE_STATE, "The background job has no client.", "call setup first")
	_active = self
	_running = true
	_cancelled = false
	_skipped = []
	_failed = []
	_stops = []
	_fetched = PackedStringArray()
	_done_bytes = 0
	_packs_done = 0
	_packs_total = 0
	_set_state("running", "")
	var plan: Array = _Queue.order(entries)
	for entry: Dictionary in plan:
		if _cancelled:
			break
		if await _run_entry(entry) == "stop_all":
			break
	_running = false
	var summary := {
		"packs_fetched": _packs_done, "bytes": _done_bytes, "skipped": _skipped, "failed": _failed,
		"stopped": _stops, "cancelled": _cancelled,
	}
	_set_state("stopped" if (_cancelled or not _stops.is_empty()) else "done", "")
	finished.emit(summary)
	return GSResult.success(summary)


func _run_entry(entry: Dictionary) -> String:
	var scope := str(entry.get("scope", ""))
	var game := str(entry.get("game", ""))
	var server := str(entry.get("server", ""))
	var eff: Dictionary = _resolver.effective(game, server)
	_values = eff["values"]
	var policy := str(_values.get("policy", "lazy"))
	var quota := int(_values.get("quota_bytes", 0))
	var keep := bool(_values.get("keep_after_restart", true))
	var packs: Array = entry.get("packs", [])
	var wanted: Array = []
	for p: Dictionary in packs:
		if bool(p.get("required", false)) or _resolver.should_fetch(false, moment, game, server):
			wanted.append(p)
		else:
			_skipped.append({"id": p.get("id", ""), "why": "policy %s does not fetch at %s" % [policy, moment]})
	_packs_total += wanted.size()
	_emit()
	var left := wanted.size()
	for p: Dictionary in wanted:
		if _cancelled:
			return "stop_all"
		var gate := await _metered_gate(str(_values.get("metered", "ask")))
		if gate != "":
			_stops.append({"scope": scope, "reason": gate})
			_set_state("stopped", gate)
			return "stop_all"
		var done := await _one_pack(p, scope, policy, quota, keep, left)
		if done == "quota":
			return "next_entry"
		left -= 1
	return "next_entry"


## "" to go on, else why the whole run stops ("metered" or "metered_ask").
func _metered_gate(setting: String) -> String:
	var metered: bool = is_metered_fn.call() if is_metered_fn.is_valid() else _client_metered()
	var act := _Gate.metered_action(setting, metered, _answer)
	if act == _Gate.ASK:
		if ask_fn.is_valid():
			_answer = 1 if (await ask_fn.call({"metered": true})) == true else 0
			act = _Gate.metered_action(setting, metered, _answer)
		else:
			metered_question.emit(0)
			return "metered_ask"
	return "metered" if act == _Gate.STOP else ""


func _client_metered() -> bool:
	return GSWeb.is_metered()


func _one_pack(p: Dictionary, scope: String, policy: String, quota: int, keep: bool, left: int) -> String:
	var id := str(p.get("id", ""))
	var resolved: GSResult
	if resolve_fn.is_valid():
		resolved = await resolve_fn.call(p)
	else:
		resolved = await _client.resolve_manifest(StringName(id), str(p.get("version", "")))
	if not resolved.ok:
		_failed.append({"id": id, "why": resolved.error.message})
		pack_failed.emit(id, resolved.error)
		return "failed"
	var manifest: GSCloudManifest = resolved.value
	var key := manifest.key()
	var need: Dictionary = _client.plan_for(manifest)
	var missing := int(need["missing_bytes"])
	var required := bool(p.get("required", false))
	if missing > 0 and quota > 0:
		var room := GSCloudScopeQuota.make_room(
			_client.store, scope, quota, missing, protect + _fetched, policy != "background" or required)
		if not room.ok:
			var ctx: Dictionary = room.error.context
			var notice := _Queue.quota_notice(scope, GSCloudScopeQuota.usage(_client.store, scope), quota, left)
			GSLog.warn(CHANNEL, "stopped at the quota", {"scope": scope, "left": left})
			_stops.append({"scope": scope, "reason": "quota", "notice": notice, "actions": ctx.get("actions", [])})
			quota_stopped.emit(scope, notice, room.error, left)
			_set_state("stopped", "quota")
			return "quota"
	_current = key
	_cur_done = 0
	_emit()
	var fetched: GSResult = GSResult.success(true)
	if missing > 0:
		# The downloader paces after each file, so hold here too: a paused job must not start a pack.
		await _before_file(0)
		var on_bytes := func(b: int) -> void:
			_cur_done = b
			_emit()
		var rate_fn := Callable(self, "_before_file")
		if fetch_fn.is_valid():
			fetched = await fetch_fn.call(manifest, key, rate_fn, on_bytes)
		else:
			fetched = await _fetch(manifest, key, rate_fn, on_bytes)
	if not fetched.ok:
		_failed.append({"id": id, "why": fetched.error.message})
		pack_failed.emit(key, fetched.error)
		GSLog.warn(CHANNEL, "pack failed", {"content": key, "why": fetched.error.message})
	else:
		await _commit(manifest, PackedStringArray([scope]), keep)
		_fetched.append(key)
		_done_bytes += missing
		_packs_done += 1
		pack_done.emit(key)
	_current = ""
	_cur_done = 0
	_emit()
	return "ok" if fetched.ok else "failed"


## Awaited so a backend whose commit is asynchronous fits; the pack is recorded under its scope and not left claimed (nothing mounted it).
func _commit(manifest: GSCloudManifest, scopes: PackedStringArray, keep: bool) -> void:
	await _client.store.record_pack(manifest, scopes, keep)
	if not _client.mounter.is_mounted(manifest.key()):
		_client.store.release_refs(manifest.key())
		_client.store.flush_index()


func _fetch(manifest: GSCloudManifest, key: String, rate_fn: Callable, on_bytes: Callable) -> GSResult:
	var worker: GSCloudDownloader = await _client.pool.take(key)
	_mine_running += 1
	worker.rate_fn = rate_fn
	var on_p := func(p: Dictionary) -> void: on_bytes.call(int(p.get("done_bytes", 0)))
	worker.progress_changed.connect(on_p)
	var synced: GSResult = await worker.sync(manifest, PackedStringArray())
	worker.progress_changed.disconnect(on_p)
	worker.rate_fn = Callable()
	_mine_running -= 1
	_client.pool.give_back(worker)
	return synced


## The downloader calls this per file: hold while paused or while another download wants the pool, then pace to the byte budget.
func _before_file(bytes: int) -> void:
	while not _cancelled:
		var why := _hold_reason()
		if why == "":
			break
		if not _held_emitted:
			_held_emitted = true
			_set_state("paused", why)
		await get_tree().create_timer(poll_sec).timeout
	if _held_emitted:
		_held_emitted = false
		_set_state("running", "")
	var cap := int(_values.get("background_bytes_per_sec", 0))
	var rate := cap
	if _Gate.play_action(str(_values.get("background_while_playing", "pause")), _playing) == _Gate.THROTTLE:
		rate = _Gate.throttled_rate(cap, play_rate)
	_bucket.rate = rate
	var wait := _bucket.reserve(bytes, Time.get_ticks_msec())
	if wait > 0.0:
		await get_tree().create_timer(wait).timeout


func _hold_reason() -> String:
	if _Gate.play_action(str(_values.get("background_while_playing", "pause")), _playing) == _Gate.PAUSE:
		return "playing"
	var busy := false
	if busy_fn.is_valid():
		busy = busy_fn.call() == true
	elif _client.pool != null:
		busy = _client.pool.running() > _mine_running
	return "on_demand" if busy else ""


func _set_state(state: String, reason: String) -> void:
	_state = state
	_reason = reason
	_emit()


func _emit() -> void:
	progress.emit(snapshot())
