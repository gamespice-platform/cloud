class_name GSCloudServerItems
extends RefCounted

## Items and servers: the key a server is stored under, what a join records, and which items the
## player wants beyond the subscriptions (a built-in turned on, a server chosen for an item).
## Entry format and the `servers` rules: gs-core docs/item-settings.md.


## The key the player's server lists use: the challenge's `join_audience`, else its `server_id`,
## else the address as `host:port`, lowercased and without a scheme or path.
static func server_key(join_audience: String, server_id: String, address: String) -> String:
	var keys := server_keys(join_audience, server_id, address)
	return "" if keys.is_empty() else keys[0]


## Every key this server can be listed under, the one to record first. A list entry matches any.
static func server_keys(join_audience: String, server_id: String, address: String) -> PackedStringArray:
	var at := address.strip_edges().to_lower()
	if at.contains("://"):
		at = at.get_slice("://", 1)
	var out := PackedStringArray()
	for named: String in [join_audience.strip_edges(), server_id.strip_edges(), at.get_slice("/", 0)]:
		if named != "" and not out.has(named):
			out.append(named)
	return GSItemSettingsStore.server_aliases(out)


## Records the packs a join required ([param required] is `<id>@<version>` each; never the game's own
## pack, nor one the game ships with). [param listed] is the account's Workshop list, or null.
static func record(game: String, key: Variant, server_name: String, required: PackedStringArray,
		listed: GSCloudWorkshopList, path: String = GSItemSettingsStore.PATH) -> void:
	var of_game := GSCloudItemSettings.game_key(game)
	var skip := {}
	for builtin: Dictionary in GSItemSettings.game_items():
		skip[builtin["content_id"]] = true
	var subscribed := {}
	for item: Variant in (listed.items() if listed != null else []):
		subscribed[str(GSCloudWorkshopList.pack_of(item).get("contentId", ""))] = true
	for pack in required:
		var id := pack.get_slice("@", 0)
		if id == "" or skip.has(id):
			continue
		GSItemSettingsStore.record_server(of_game, id, key, server_name, subscribed.has(id), path)


## Content ids the player wants on server [param key] ("" is solo) whether subscribed or not:
## turned on by hand, or given a server choice that covers it.
static func wanted(game: String, key: Variant, path: String = GSItemSettingsStore.PATH) -> PackedStringArray:
	var out := PackedStringArray()
	var all := GSItemSettingsStore.entries(GSCloudItemSettings.game_key(game), path)
	for id: String in all:
		var e: Dictionary = all[id]
		if e["enabled"] == false or not GSItemSettingsStore.on_for_server(e["servers"], key):
			continue
		if e["enabled"] == true or e["servers"] != null:
			out.append(id)
	return out


## The item's `servers`: this device's, else what the Workshop list says when the device never had one.
static func servers_of(game: String, content_id: String, listed: Variant = null) -> Variant:
	var mine := GSItemSettingsStore.entry(GSCloudItemSettings.game_key(game), content_id)
	if mine["has_servers"] or mine["dirty"] or not listed is Dictionary:
		return mine["servers"]
	return GSItemSettingsStore.clean_servers((listed as Dictionary).get("servers"))
