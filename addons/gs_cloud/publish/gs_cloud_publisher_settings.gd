extends RefCounted

## Merges every shipped `item_settings.json` into `provides.settings` (gs-core docs/item-settings.md),
## in a file of its own so the publisher stays inside the size budget.

const CHANNEL := "cloud.pub"
const MAX_FILES := 64


## Value: Array of field dictionaries for [param content_id]. [param own] is what `provides.json`
## already lists. Strict: a broken file, a bad field or a repeated name fails the publish. A file
## naming another item is left out: a game build links other packs' addons, and their settings are theirs.
# hot-script: rules publish tool, run by hand. Per-tick work here: WRITE IT IN RUST.
static func merged(
	content_id: String, source_dir: String, relatives: PackedStringArray, extra: Dictionary, own: Array
) -> GSResult:
	var fields: Array = []
	var seen := {}
	var added := _add(fields, seen, own, "provides.json")
	if not added.ok:
		return added

	var paths: Array[String] = []
	for rel in relatives:
		if _is_fragment(rel):
			paths.append(rel)
	paths.sort()
	if paths.size() > MAX_FILES:
		return GSResult.fail(GSError.CODE_INVALID, "Too many %s files." % GSItemSettings.FRAGMENT_FILE)

	for rel in paths:
		var read := GSPaths.read_json(str(extra.get(rel, source_dir.path_join(rel))))
		if not read.ok:
			return read.wrap("Could not read %s." % rel)
		if not read.value is Dictionary:
			return GSResult.fail(GSError.CODE_PARSE, "%s must be a JSON object." % rel)
		var doc: Dictionary = read.value
		var item := str(doc.get("item", ""))
		if item == "" or not doc.get("settings") is Array:
			return GSResult.fail(GSError.CODE_INVALID, "%s needs 'item' and 'settings'." % rel)
		if item.to_lower() != content_id.to_lower():
			GSLog.warn(CHANNEL, "settings file is for another item, left out", {
				"file": rel, "item": item, "publishing": content_id,
			})
			continue
		added = _add(fields, seen, doc["settings"] as Array, rel)
		if not added.ok:
			return added
	return GSResult.success(fields)


# hot-script: rules publish tool, run by hand. Per-tick work here: WRITE IT IN RUST.
static func _add(fields: Array, seen: Dictionary, raw: Array, where: String) -> GSResult:
	for f: Variant in raw:
		if not f is Dictionary:
			return GSResult.fail(GSError.CODE_INVALID, "%s: each setting must be an object." % where)
		var field: Dictionary = f
		var why := GSItemSettings.field_error(field)
		if why != "":
			return GSResult.fail(GSError.CODE_INVALID, "%s: %s" % [where, why])
		var name := str(field["name"])
		if seen.has(name):
			return GSResult.fail(
				GSError.CODE_INVALID, "Two settings share a name.", "%s: '%s' is also in %s" % [where, name, seen[name]]
			)
		seen[name] = where
		fields.append(field.duplicate(true))
	return GSResult.success(true)


## `item_settings.json` at the root, `<addon>/item_settings.json` or `addons/<addon>/item_settings.json`.
# hot-script: rules publish tool, run by hand. Per-tick work here: WRITE IT IN RUST.
static func _is_fragment(rel: String) -> bool:
	if rel.get_file() != GSItemSettings.FRAGMENT_FILE:
		return false
	var parts := rel.split("/")
	return parts.size() <= 2 or (parts.size() == 3 and parts[0] == "addons")
