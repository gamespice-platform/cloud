extends Node

## Records a game's warm list (gs-cloud `gs_cloud/warm/list_file`, default warm.txt): the scripts loading its client
## scene compiles, which a web client's cover compiles before it drops; the rest compile at first use (API 41, unlisted
## = "lazy"). Moved out of Fatal Contact's tools/script_warm_cost so every game records its list the same way.
## Run in a fresh process from the game's root (a box hv offloads to keeps no files, so print and redirect):
## `hv . scene res://addons/gs_cloud/warm/gs_cloud_warm_record.tscn -- [--scene res://game/x.tscn] [--out warm.txt]`
## With no `--out`, it prints `WARM_LIST <path>` lines; [method lines_from_log] turns a captured log back
## into the file. The client scene is `--scene`, else game.yml `client_scene`, else the project's main scene.

const PREFIX := "WARM_LIST "
## This recorder, loaded only to record, never in play.
const OWN_PATH := "addons/gs_cloud/warm/gs_cloud_warm_record.gd"


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	var scene_path := _arg(args, "--scene")
	if scene_path == "":
		scene_path = client_scene()
	var out := _arg(args, "--out")
	var t0 := Time.get_ticks_msec()
	var scene: Resource = load(scene_path) if scene_path != "" and ResourceLoader.exists(scene_path) else null
	var took := Time.get_ticks_msec() - t0
	if scene == null:
		push_error("gs_cloud_warm_record: the client scene %s did not load" % scene_path)
		get_tree().quit(1)
		return
	var paths := listed(GSCloudSliceLoader.cached_scripts("res://", GSCloudClient.WARM_SKIP_DIRS))
	var text := header(scene_path) + "\n".join(paths) + "\n"
	if out != "":
		var f := FileAccess.open(out if out.contains("://") or out.is_absolute_path() else "res://" + out, FileAccess.WRITE)
		if f == null:
			push_error("gs_cloud_warm_record: cannot write %s" % out)
			get_tree().quit(1)
			return
		f.store_string(text)
		f.close()
	else:
		for path in paths:
			print(PREFIX, path)
	print("WARM_RECORD scene=%s scene_ms=%d scripts=%d" % [scene_path, took, paths.size()])
	get_tree().quit(0)


## The game's client scene: game.yml `client_scene` (res-relative), else the project's main scene; "" when neither.
static func client_scene() -> String:
	var yml := FileAccess.get_file_as_string("res://game.yml")
	for line in yml.split("\n"):
		if line.begins_with("client_scene:"):
			var value := line.trim_prefix("client_scene:").split("#", true, 1)[0].strip_edges().trim_prefix("\"").trim_suffix("\"")
			if value != "":
				return value if value.begins_with("res://") else "res://" + value
	return str(ProjectSettings.get_setting("application/run/main_scene", ""))


## [param cached] as warm.txt lines: res-relative and sorted, so a re-record only shows what really changed.
static func listed(cached: PackedStringArray) -> PackedStringArray:
	var out := PackedStringArray()
	for path in cached:
		var rel := path.trim_prefix("res://")
		if rel != OWN_PATH:
			out.append(rel)
	out.sort()
	return out


static func header(scene_path: String) -> String:
	return ("# Scripts the web cover compiles before it drops (gs-cloud gs_cloud/warm/list_file): what loading\n"
		+ "# %s compiled, recorded by res://addons/gs_cloud/warm/gs_cloud_warm_record.tscn.\n" % scene_path.trim_prefix("res://")
		+ "# The rest compile at first use (gs-cloud API 41, unlisted = \"lazy\").\n")


## The `WARM_LIST` lines of a captured run as warm.txt lines.
static func lines_from_log(captured: String) -> PackedStringArray:
	var out := PackedStringArray()
	for line in captured.split("\n"):
		var at := line.find(PREFIX)
		if at >= 0:
			out.append(line.substr(at + PREFIX.length()).strip_edges().trim_prefix("res://"))
	return out


static func _arg(args: PackedStringArray, name: String) -> String:
	var at := args.find(name)
	return args[at + 1] if at >= 0 and at + 1 < args.size() else ""
