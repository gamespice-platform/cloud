extends RefCounted

## The pure checks and the plan summary of [GSCloudAddonSet], in a file of their own so the addon set stays inside the
## size budget. Nothing here is used on its own.

const _Overlay := preload("gs_cloud_addon_set_overlay.gd")


## Whether an IDBFS record (`{timestamp, mode, contents}`) holds what [param expected] says.
static func record_matches(bridge: Object, record: Variant, expected: Dictionary) -> bool:
	if record == null:
		return false

	var contents: Variant = record.contents

	if contents == null or int(contents.byteLength) != int(expected["size"]):
		return false

	if str(expected["sha"]) == "":
		return true

	var bytes: PackedByteArray = bridge.call("js_buffer_to_packed_byte_array", contents)
	return GSHash.sha256_bytes(bytes) == str(expected["sha"])


## Whether [param manifest] is the addon this build keeps under `res://addons/<dir>/`: a directory
## the build already has must hold the plugin script the pack's `plugin.cfg` names (the server
## names directory and pack separately). A new directory replaces nothing.
static func is_that_addon(cloud: GSCloudClient, dir: String, manifest: GSCloudManifest) -> GSResult:
	var cfg_sha := ""
	var cfg_path := _Overlay.base(manifest, dir) + "plugin.cfg"

	for f in manifest.files:
		if f.path == cfg_path:
			cfg_sha = f.sha256

	var cfg := ConfigFile.new()

	if cfg_sha == "" or cfg.load(cloud.store.path_for(cfg_sha)) != OK:
		return GSResult.fail(GSError.CODE_INVALID, "%s has no readable plugin.cfg." % manifest.key())

	var script := str(cfg.get_value("plugin", "script", "")).get_file()
	var root := "res://addons/%s" % dir

	if not DirAccess.dir_exists_absolute(root):
		return GSResult.success(true)

	if script != "" and ResourceLoader.exists(root.path_join(script)):
		return GSResult.success(true)

	return GSResult.fail(
		GSError.CODE_INVALID,
		"%s is not the addon at %s." % [manifest.key(), root],
		"its plugin script %s is not there" % script
	)


## Adds to [param wanted] what the running overlay ([param held]) must not lose. [b]Never backwards from what is running:[/b]
## an addon of this build ([param built]) that the overlay raised stays raised when the server does not mention it. One the
## build has no copy of (another game's weapons) goes: nothing falls back to an older one, and carrying it made every game a
## tab had visited part of the next one's download and memory.
static func keep_raised(wanted: Dictionary, held: Dictionary, built: Dictionary) -> void:  # perf-lint: allow untyped_array plans come from JSON
	for dir: String in held:
		var entry: Dictionary = held[dir]  # perf-lint: allow untyped_array from JSON

		if wanted.has(dir):
			var asked: Dictionary = wanted[dir]  # perf-lint: allow untyped_array from JSON
			var running: String = entry.get("version", "")
			if GSCloudAddonSet.compare_versions(running, asked.get("version", "") as String) > 0:
				wanted[dir] = entry
		else:
			var names: Array[String] = [entry.get("repo", ""), entry.get("id", "")]  # perf-lint: allow alloc once per join
			if version_key(built, names) != "":
				wanted[dir] = entry


static func same_set(a: Variant, b: Variant) -> bool:
	if not (a is Dictionary and b is Dictionary):
		return false

	var x := a as Dictionary
	var y := b as Dictionary

	if x.size() != y.size():
		return false

	for dir in x:
		if not y.has(dir) or str((x[dir] as Dictionary).get("version", "")) != str((y[dir] as Dictionary).get("version", "")):
			return false

	return true


static func is_component(name: String) -> bool:
	if name == "":
		return false

	for i in range(name.length()):
		var c := name.unicode_at(i)
		var ok := (c >= 48 and c <= 57) or (c >= 97 and c <= 122) or c == 95

		if not ok:
			return false

	return true


static func summary(wanted: Dictionary) -> Dictionary:
	var out := {}
	for dir: String in wanted:
		out[dir] = str((wanted[dir] as Dictionary).get("version", ""))
	return out


## The name a pack goes by in [method built_versions] whichever id spells it: the last path
## part without the old `gs-` prefix, so `gamespice-platform/combat`, `modcommunity/gs-combat`
## and a lock's `gs-combat` or `combat` are all `combat`.
static func pack_key(name: String) -> String:
	return name.strip_edges().get_file().trim_prefix("gs-")


## The key of [param versions] (repo -> version) that [param names] (a repo, an id, or both)
## stand for, in the spelling the dictionary already uses; "" when none does. Exact matches win,
## so a lock that spells both ids apart keeps its own entries.
static func version_key(versions: Dictionary, names: Array) -> String:
	for name: String in names:
		if name != "" and versions.has(name):
			return name

	for name: String in names:
		var want := pack_key(name)

		if want == "":
			continue

		for key: String in versions:
			if pack_key(key) == want:
				return key

	return ""
