extends RefCounted

## Which asset each relocated import output of a manifest belongs to, read from the names alone (API 50): Godot names an output
## `<asset file>-<md5 of the asset's res:// path>.<ext>`, so an `_imported/` entry's owner is a listed path, or a listed
## `.import` marker's asset, with that hash. A publisher older than API 25 grouped an asset and left its output ungrouped, and
## an ungrouped file goes to every client: one maps pack sent all its courses' meshes to each player that way.

const DIR := "_imported/"
const _MD5_LEN := 32


## Output path -> the asset's path, for each `_imported/` entry of [param paths] whose asset is listed beside it.
static func of(paths: PackedStringArray) -> Dictionary[String, String]:
	var out: Dictionary[String, String] = {}
	var by_hash: Dictionary[String, String] = {}
	for path in paths:
		if path.begins_with(DIR):
			var file := path.trim_prefix(DIR)
			var at := file.rfind("-")
			var digest := file.substr(at + 1, _MD5_LEN)
			if at > 0 and digest.length() == _MD5_LEN and digest.is_valid_hex_number():
				by_hash[path] = digest
	if by_hash.is_empty():
		return out
	var asset_of: Dictionary[String, String] = {}
	for path in paths:
		if not path.begins_with(DIR):
			var asset := path.trim_suffix(".import")
			asset_of[("res://" + asset).md5_text()] = asset
	for path in by_hash:
		if asset_of.has(by_hash[path]):
			out[path] = asset_of[by_hash[path]]
	return out


## Puts each ungrouped output among [param files] ([GSCloudFile]) into its asset's groups. A manifest that groups nothing, or whose publisher
## already grouped the outputs, is left as it is.
static func inherit(files: Array[GSCloudFile]) -> void:
	var paths := PackedStringArray()
	var grouped := false
	var open := false
	for f in files:
		paths.append(f.path)
		grouped = grouped or not f.groups.is_empty()
		open = open or (f.groups.is_empty() and f.path.begins_with(DIR))
	if not (grouped and open):
		return
	var groups_of: Dictionary[String, PackedStringArray] = {}
	for f in files:
		if not f.groups.is_empty() and not f.path.begins_with(DIR):
			groups_of[f.path.trim_suffix(".import")] = f.groups
	var owners := of(paths)
	for f in files:
		if f.groups.is_empty() and owners.has(f.path) and groups_of.has(owners[f.path]):
			f.groups = groups_of[owners[f.path]].duplicate()
