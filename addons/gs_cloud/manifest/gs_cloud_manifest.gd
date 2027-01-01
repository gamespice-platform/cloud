@tool
class_name GSCloudManifest
extends Resource

## The description of one downloadable content set.
## A client fetches it, works out what it is missing, downloads, verifies and mounts. It is the whole trust
## boundary, since everything downstream trusts its hashes (see [GSCloudSignature]).
## [b]The mount prefix is load-bearing[/b]: content mounts at [code]res://<mount_root>/<content_id>/<version>/[/code],
## which is what makes hot-swapping possible (see [GSCloudMounter], and [GSCloudPacker] for the packing side).

# No log channel: the trust boundary is a document, and a document returns GSResult.
# GSCloudClient, which fetched it, fails the acquisition with it and logs that at ERROR.

## Manifest schema version. Bumped when the wire format changes incompatibly.
const _Owners := preload("gs_cloud_manifest_owners.gd")
const FORMAT_VERSION := 1

## Stable identifier for this content set, e.g. [code]"dm_arena"[/code].
##
## Slug-safe: it becomes a path component. Validated on parse.
@export var content_id: String = ""

## Version of this content; any string, semver sorts usefully.
## Part of the mount path, so a new version mounts alongside the old one.
@export var version: String = "0.0.0"

## Human-readable name for progress UI and server listings.
@export var display_name: String = ""

## Where content mounts under [code]res://[/code], away from the host's own tree so downloaded content
## cannot shadow shipped scripts.
@export var mount_root: String = "gs_cloud"

## Base URLs content is fetched from, tried in order; the first that responds is preferred afterwards.
@export var mirrors: PackedStringArray = PackedStringArray()

## Files in this content set.
@export var files: Array[GSCloudFile] = []

## Entry scene, relative to the mount prefix; what GameSpice Server tells clients to load. Empty for pure assets.
@export var entry_scene: String = ""

## Minimum Godot version this content needs, checked before mounting: a newer-engine pack can fail
## in ways that look like corruption.
@export var min_engine_version: String = ""

## Free-form metadata passed through untouched, for a host project's own use.
@export var metadata: Dictionary = {}

## What the pack offers a game: the author's `provides.json` plus the computed `runs_code` (see
## [GSCloudProvides]). Empty for packs older than the Workshop. Signed, as the manifest is the only
## document verified before anything is downloaded.
@export var provides: Dictionary = {}

## Who made what, and under which licence: `[{paths, licence, author, url}]`, the publisher's `licence.json`.
## The site refuses a pack whose files are not all covered by an allowed licence. Empty for older packs.
@export var licences: Array = []

## One archive holding every small object, so a first load is one request: `{sha256, size, count,
## max_object_bytes, url_path}`. Empty when none. Entries are named by hash and verified after the
## archive, so it adds no trust. Signed.
@export var bundle: Dictionary = {}

## Content this one needs mounted first, each `{id, version}`; empty for most packs.
## A shared store is its own content, so a client that has it skips it. The version is exact because a
## mounted pack never unmounts. Signed.
@export var dependencies: Array[Dictionary] = []

## Most dependencies a manifest may name (a typo or a hostile list must not start a hundred downloads).
const MAX_DEPENDENCIES := 8
## A collection (no files of its own, only dependencies) may list a whole map set.
const MAX_COLLECTION := 128

## Format version the document declared.
var format_version: int = FORMAT_VERSION

## The side this process fetches and mounts the manifest as ([constant GSCloudFile.SIDE_BOTH],
## `SIDE_CLIENT` or `SIDE_SERVER`); [method wanted_files] leaves out the other side's entries.
## [b]Not part of the document[/b]: set by [GSCloudClient] from its own [member GSCloudConfig.side], never
## by a server. Filtering in [method wanted_files] keeps the downloader, the mounter's checks and the code
## rescan agreeing on what is wanted.
var fetch_side: String = GSCloudFile.SIDE_BOTH

## Signature from the enclosing [GSCloudEnvelope]; empty for unsigned content.
## Outside the document it signs, so verification never re-serialises.
var signature: String = ""

## Key id from the enclosing envelope. A hint, not a trusted claim.
var signature_key_id: String = ""

## The exact bytes the signature covers: the envelope's payload.
## Verification runs over these, never a re-serialisation, where key order or number formatting would break a valid signature.
var raw_bytes: PackedByteArray = PackedByteArray()

## The whole envelope as received (payload, key id and signature), so a copy kept on disk can be verified again; empty for a manifest built in memory.
var envelope_bytes: PackedByteArray = PackedByteArray()


## [method from_json_bytes] on a worker thread, awaiting frames until it is done: a pack of thousands of files takes about a
## second to parse, and on the main thread the window froze for it. Inline with no [SceneTree] to wait on.
static func from_json_bytes_off_thread(bytes: PackedByteArray) -> GSResult:
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		return from_json_bytes(bytes)
	var out: Array[GSResult] = [null]
	var task := WorkerThreadPool.add_task(func() -> void: out[0] = from_json_bytes(bytes), false, "gs-cloud manifest parse")
	while not WorkerThreadPool.is_task_completed(task):
		await tree.process_frame
	WorkerThreadPool.wait_for_task_completion(task)
	return out[0]


## Parses a published manifest, signed or not; the only entry point, so no caller verifies against the envelope.
## [member raw_bytes] is set to the [b]payload[/b] bytes, exactly what was signed.
static func from_json_bytes(bytes: PackedByteArray) -> GSResult:
	var unwrapped := GSCloudEnvelope.unwrap(bytes)
	if not unwrapped.ok:
		return unwrapped

	var env: Dictionary = unwrapped.value
	var payload: PackedByteArray = env["payload"]

	var json := JSON.new()
	var err := json.parse(payload.get_string_from_utf8())
	if err != OK:
		return GSResult.fail(
			GSError.CODE_PARSE,
			"The manifest is not valid JSON.",
			"line %d: %s" % [json.get_error_line(), json.get_error_message()]
		)

	if not (json.data is Dictionary):
		return GSResult.fail(
			GSError.CODE_PARSE, "The manifest must be a JSON object."
		)

	var res := from_dict(json.data as Dictionary)
	if not res.ok:
		return res

	var m := res.value as GSCloudManifest
	m.raw_bytes = payload
	m.envelope_bytes = bytes
	m.signature = str(env["signature"])
	m.signature_key_id = str(env["key_id"])

	return res


static func from_dict(d: Dictionary) -> GSResult:
	var m := GSCloudManifest.new()

	m.format_version = int(d.get("format_version", 1))
	if m.format_version > FORMAT_VERSION:
		return GSResult.fail(
			GSError.CODE_VERSION,
			"This manifest needs a newer version of gs-cloud.",
			"manifest format %d, supported up to %d"
				% [m.format_version, FORMAT_VERSION]
		)

	m.content_id = str(d.get("content_id", ""))
	m.version = str(d.get("version", "0.0.0"))
	m.display_name = str(d.get("display_name", ""))
	m.mount_root = str(d.get("mount_root", "gs_cloud"))
	m.entry_scene = str(d.get("entry_scene", ""))
	m.min_engine_version = str(d.get("min_engine_version", ""))
	if d.get("metadata") is Dictionary:
		m.metadata = d["metadata"]
	if d.get("provides") is Dictionary:
		m.provides = d["provides"]
	if d.get("licences") is Array:
		m.licences = d["licences"]
	if d.get("bundle") is Dictionary:
		m.bundle = d["bundle"]
	if d.get("dependencies") is Array:
		for dep: Variant in d["dependencies"]:
			if not (dep is Dictionary):
				return GSResult.fail(GSError.CODE_PARSE, "Each dependency must be an object with an id and a version.")
			m.dependencies.append({"id": str((dep as Dictionary).get("id", "")), "version": str((dep as Dictionary).get("version", ""))})

	for u in d.get("mirrors", []):
		m.mirrors.append(str(u))

	var raw_files: Variant = d.get("files", [])
	if not (raw_files is Array):
		return GSResult.fail(
			GSError.CODE_PARSE, "The manifest's 'files' must be an array."
		)

	var seen_paths := {}
	for entry in (raw_files as Array):
		if not (entry is Dictionary):
			return GSResult.fail(
				GSError.CODE_PARSE, "Each manifest file entry must be an object."
			)

		var parsed := GSCloudFile.from_dict(entry as Dictionary)
		if not parsed.ok:
			return parsed

		var f := parsed.value as GSCloudFile

		# Two entries for one path is unresolvable: whichever mounted last would
		# win, and which that is depends on download order. Refuse rather than
		# make the outcome depend on the network.
		if seen_paths.has(f.path):
			return GSResult.fail(
				GSError.CODE_INVALID,
				"The manifest lists '%s' twice." % f.path
			)
		seen_paths[f.path] = true

		m.files.append(f)
	_Owners.inherit(m.files)

	var checked := m.validate()
	if not checked.ok:
		return checked

	return GSResult.success(m)


func validate_shape() -> GSResult:
	if content_id == "":
		return GSResult.fail(
			GSError.CODE_INVALID, "The manifest has no content_id."
		)

	# One segment, or `<owner>/<name>`. A real "/" separator, not a flattened `owner_name`: `_` is legal in
	# both halves, so `alice_bob`+`x` and `alice`+`bob_x` would collide and a key scoped to `alice/*`
	# could sign for `alice_bob`. Each segment must be a slug, which keeps ".." out.
	var id_safe := GSPaths.safe_relative(content_id)
	if not id_safe.ok:
		return id_safe.wrap("The manifest's content_id is unsafe.")

	var id_parts := content_id.split("/", false)

	if id_parts.size() != content_id.count("/") + 1:
		return GSResult.fail(
			GSError.CODE_INVALID,
			"content_id must not have an empty segment.",
			"got '%s'" % content_id
		)

	if id_parts.size() > 2:
		return GSResult.fail(
			GSError.CODE_INVALID,
			"content_id is at most <owner>/<name>.",
			"got '%s', which has %d segments" % [content_id, id_parts.size()]
		)

	for part in id_parts:
		if GSPaths.slugify(part) != part:
			return GSResult.fail(
				GSError.CODE_INVALID,
				"Each part of a content_id must be lowercase alphanumeric with - or _.",
				"'%s' in '%s' should look like '%s'"
					% [part, content_id, GSPaths.slugify(part)]
			)

	# Not slug-checked like content_id (the slug of "1.0.0" is "1_0_0"), but it lands in the mount prefix,
	# so it must be one safe path component: version "../.." once made mount_prefix() come out as "res://".
	var ver_slug := GSPaths.slugify(version)
	if ver_slug == "":
		return GSResult.fail(
			GSError.CODE_INVALID, "The manifest has no usable version."
		)

	var ver_safe := GSPaths.safe_relative(version)
	if not ver_safe.ok:
		return ver_safe.wrap("The manifest's version is unsafe.")

	if "/" in version or "\\" in version:
		return GSResult.fail(
			GSError.CODE_INVALID,
			"The manifest's version must be a single path component.",
			"got '%s'" % version
		)

	var root_safe := GSPaths.safe_relative(mount_root)
	if not root_safe.ok:
		return root_safe.wrap("The manifest's mount_root is unsafe.")

	var deps := _check_dependencies()
	if not deps.ok:
		return deps

	if entry_scene != "":
		var entry_safe := GSPaths.safe_relative(entry_scene)
		if not entry_safe.ok:
			return entry_safe.wrap("The manifest's entry_scene is unsafe.")

	return GSResult.success(true)


## Every dependency names a safe id and one exact version, and none is this content itself.
func _check_dependencies() -> GSResult:
	var cap := MAX_COLLECTION if files.is_empty() else MAX_DEPENDENCIES
	if dependencies.size() > cap:
		return GSResult.fail(GSError.CODE_INVALID, "A manifest names at most %d dependencies." % cap)
	for dep in dependencies:
		var id := str(dep.get("id", ""))
		var ver := str(dep.get("version", ""))
		var safe := GSPaths.safe_relative(id)
		if id == "" or not safe.ok or id.split("/", false).size() > 2 or GSPaths.slugify(id.replace("/", "-")) != id.replace("/", "-"):
			return GSResult.fail(GSError.CODE_INVALID, "A dependency's id is unsafe or empty.", "got '%s'" % id)
		if ver == "" or "/" in ver or "\\" in ver or not GSPaths.safe_relative(ver).ok:
			return GSResult.fail(GSError.CODE_INVALID, "A dependency needs one exact version.", "'%s' of '%s'" % [ver, id])
		if id == content_id and ver == version:
			return GSResult.fail(GSError.CODE_INVALID, "Content cannot depend on itself.", id)
	return GSResult.success(true)


## [method validate_shape], then: can THIS engine run it?
## The shape is intrinsic; [member min_engine_version] is a mount-time question a publisher building for a newer Godot must not ask.
func validate() -> GSResult:
	var shape := validate_shape()
	if not shape.ok:
		return shape

	if min_engine_version != "":
		var need := GSSemVer.parse(min_engine_version)
		if need.valid and GSSemVer.engine().is_older_than(need):
			return GSResult.fail(
				GSError.CODE_VERSION,
				"This content needs Godot %s or newer." % min_engine_version,
				"running %s" % GSSemVer.engine()
			)

	return GSResult.success(true)


## The manifest as a plain dictionary, without the signature (that belongs to the [GSCloudEnvelope]).
func to_dict() -> Dictionary:
	var d := {
		"format_version": FORMAT_VERSION,
		"content_id": content_id,
		"version": version,
		"mount_root": mount_root,
		"files": [],
	}

	if display_name != "":
		d["display_name"] = display_name
	if entry_scene != "":
		d["entry_scene"] = entry_scene
	if min_engine_version != "":
		d["min_engine_version"] = min_engine_version
	if not mirrors.is_empty():
		d["mirrors"] = Array(mirrors)
	if not metadata.is_empty():
		d["metadata"] = metadata
	if not provides.is_empty():
		d["provides"] = provides
	if not licences.is_empty():
		d["licences"] = licences
	if not bundle.is_empty():
		d["bundle"] = bundle
	if not dependencies.is_empty():
		d["dependencies"] = dependencies

	# Sorted by hash so identical content serialises to identical bytes, whatever order the walk found it;
	# otherwise signatures differ per publish and nothing can cache on the manifest.
	var sorted := files.duplicate()
	sorted.sort_custom(func(a: GSCloudFile, b: GSCloudFile) -> bool:
		return a.sha256 < b.sha256
	)
	for f in sorted:
		d["files"].append(f.to_dict())

	return d


## The bundle's declaration, validated, or an empty dictionary when there is none or it is
## malformed (a bad bundle is ignored, never fatal: every object is still fetchable alone).
func usable_bundle() -> Dictionary:
	if bundle.is_empty():
		return {}
	var sha := str(bundle.get("sha256", ""))
	var url := str(bundle.get("url_path", ""))
	if sha.length() != 64 or not sha.is_valid_hex_number(false):
		return {}
	if url == "" or url.begins_with("/") or ".." in url or "\\" in url or "://" in url:
		return {}
	if int(bundle.get("size", 0)) <= 0 or int(bundle.get("max_object_bytes", 0)) <= 0:
		return {}
	return bundle


func to_json(pretty: bool = true) -> String:
	return JSON.stringify(to_dict(), "\t" if pretty else "", true, true)


## The bytes to sign and write as the envelope payload; the client verifies exactly what it received,
## so no canonicalisation is involved (see [GSCloudEnvelope]).
func payload_bytes() -> PackedByteArray:
	return to_json(true).to_utf8_buffer()


## Path under [code]res://[/code] where this content mounts.
##
## The version is in the path deliberately. See [GSCloudMounter].
func mount_prefix() -> String:
	return "res://%s/%s/%s" % [mount_root, content_id, version]


## Absolute path of a manifest entry once mounted.
func resource_path(file: GSCloudFile) -> String:
	return mount_prefix().path_join(file.path)


## Absolute path of the entry scene, or [code]""[/code] when there is none.
func entry_scene_path() -> String:
	if entry_scene == "":
		return ""
	return mount_prefix().path_join(entry_scene)


## A stable key for this exact content set, for cache indexes and log lines.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func key() -> String:
	return "%s@%s" % [content_id, version]


## Files this platform wants, filtered by group; the list the downloader works from.
## Filtered here so the progress total is right from the start.
func wanted_files(groups: PackedStringArray = PackedStringArray()) -> Array[GSCloudFile]:
	var out: Array[GSCloudFile] = []
	for f in files:
		if not f.wanted_on_this_platform():
			continue
		if not f.wanted_on_side(fetch_side):
			continue
		if not f.in_groups(groups):
			continue
		out.append(f)
	return out


## Bytes [member fetch_side] fetches: everything until a client stamps its side (API 8), so
## a manifest read before acquisition counts both sides. [method describe] says which, and
## [method bytes_for_side] asks for a given one.
func total_bytes(groups: PackedStringArray = PackedStringArray()) -> int:
	var n := 0
	for f in wanted_files(groups):
		n += f.size
	return n


## Bytes a fetcher running as [param side] would fetch, whatever [member fetch_side] is.
func bytes_for_side(side: String, groups: PackedStringArray = PackedStringArray()) -> int:
	var held := fetch_side
	fetch_side = side
	var n := total_bytes(groups)
	fetch_side = held
	return n


## Distinct groups mentioned by any file.
func group_names() -> PackedStringArray:
	var seen := {}
	for f in files:
		for g in f.groups:
			seen[g] = true
	var out := PackedStringArray(seen.keys())
	out.sort()
	return out


## Entries tagged for one side only, as [code]{"client": n, "server": n}[/code].
func side_counts() -> Dictionary:
	var out := {GSCloudFile.SIDE_CLIENT: 0, GSCloudFile.SIDE_SERVER: 0}
	for f in files:
		if f.side != GSCloudFile.SIDE_BOTH:
			out[f.side] = int(out.get(f.side, 0)) + 1
	return out


## Unique content hashes. Shorter than [member files] when a file appears twice
## under different paths, which deduplication makes free.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func unique_hashes() -> PackedStringArray:
	var seen := {}
	for f in files:
		seen[f.sha256] = true
	return PackedStringArray(seen.keys())


func describe() -> Dictionary:
	return {
		"content_id": content_id,
		"version": version,
		"files": files.size(),
		"unique": unique_hashes().size(),
		"bytes": total_bytes(),
		"mount": mount_prefix(),
		"signed": signature != "",
		"mirrors": mirrors.size(),
		"groups": Array(group_names()),
		"sided": side_counts(),
		# Which side "bytes" counts: "both" until a client has stamped its own.
		"fetch_side": fetch_side if fetch_side != GSCloudFile.SIDE_BOTH else "both",
		"bytes_client": bytes_for_side(GSCloudFile.SIDE_CLIENT),
		"bytes_server": bytes_for_side(GSCloudFile.SIDE_SERVER),
	}


func _to_string() -> String:
	return "GSCloudManifest(%s, %d files, %s)" % [
		key(), files.size(), GSPaths.format_bytes(total_bytes())
	]
