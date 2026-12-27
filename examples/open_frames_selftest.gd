extends Node

## The cache scan at open runs off the main thread (a cold cache of thousands of objects froze the start menu for 30 s):
## frames keep coming while it runs, and two callers of start() at once build one client.
## Run: godot --headless --path . res://examples/open_frames_selftest.tscn

const WORK := "user://gs_cloud_open_frames"
const OBJECTS := 3000
const CHECKS := 6

var _failures := 0
var _checks := 0
var _frames := 0
var _starts: Array[bool] = []


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	GSPaths.remove_tree(WORK)
	_fill()
	await _open_section()
	await _start_section()
	GSPaths.remove_tree(WORK)
	_check("every check ran", _checks + 1 == CHECKS, "%d of %d" % [_checks + 1, CHECKS])
	print("\n%d checks, %d failed" % [_checks, _failures])
	get_tree().quit(1 if _failures > 0 else 0)


func _process(_delta: float) -> void:
	_frames += 1


func _config() -> GSCloudConfig:
	var cfg := GSCloudConfig.new()
	cfg.cache_dir = WORK
	cfg.cache_bytes = 0
	cfg.require_signed_manifests = false
	return cfg


func _fill() -> void:
	var objects := _config().objects_dir()
	for i in OBJECTS:
		var h := ("%d" % i).sha256_text()
		GSPaths.write_bytes(objects.path_join(h.left(2)).path_join(h), PackedByteArray([1, 2, 3, 4]))


func _open_section() -> void:
	var store := GSCloudStore.new(_config())
	var before := _frames
	var began := Time.get_ticks_msec()
	var opened := await store.open()
	print("opened %d objects in %d ms over %d frames" % [OBJECTS, Time.get_ticks_msec() - began, _frames - before])
	_check("the store opens", opened.ok, "")
	_check("frames are drawn during the scan", _frames - before > 0, "%d frames" % (_frames - before))
	var held := store.describe()
	_check("every object is adopted", int(held.get("objects", 0)) == OBJECTS, str(held))


func _start_section() -> void:
	var client := GSCloudClient.new()
	client.config = _config()
	client.config_file = ""
	client.register_service = false
	add_child(client)
	_start(client)
	_start(client)
	while _starts.size() < 2:
		await get_tree().process_frame
	_check("both callers get a started client", _starts == [true, true], str(_starts))
	var made := client.get_children().filter(func(n: Node) -> bool: return String(n.name).contains("ObjectHttp"))
	_check("one set of nodes", made.size() == 1, str(client.get_children()))
	client.queue_free()


func _start(client: GSCloudClient) -> void:
	var res: GSResult = await client.start()
	_starts.append(res.ok)


func _check(what: String, ok: bool, detail: String) -> void:
	_checks += 1
	if not ok:
		_failures += 1
	print("  %s %s %s" % ["ok " if ok else "FAIL", what, detail])
