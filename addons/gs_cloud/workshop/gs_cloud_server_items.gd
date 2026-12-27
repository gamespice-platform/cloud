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


## A join as a guest cannot know what is subscribed, so it narrows a required pack to its server. Once
## the account's list shows it subscribed, that is undone: a subscription is on everywhere until the
## player says otherwise. Only what joins alone wrote and no account has taken is dropped.
static func widen_subscribed(game: String, listed: GSCloudWorkshopList,
		path: String = GSItemSettingsStore.PATH) -> void:
	var of_game := GSCloudItemSettings.game_key(game)
	var all := GSItemSettingsStore.entries(of_game, path)
	for item: Variant in listed.items():
		var id := str(GSCloudWorkshopList.pack_of(item).get("contentId", ""))
		var e: Dictionary = all.get(id, {})
		if e.is_empty() or e["version"] != 0 or "servers" not in e["touched"] or e["servers"] == null:
			continue
		var list: Array = e["servers"]["list"]
		if e["servers"]["mode"] == GSItemSettingsStore.MODE_ONLY and not list.is_empty() \
				and list.all(func(s: Dictionary) -> bool: return s["from_server"]):
			GSItemSettingsStore.forget_servers(of_game, id, path)


## A pack mounted for solo earlier in this process may come along to a server only when it is data.
static func mounted_is_data(cloud: GSCloudClient, id: String, version: String) -> bool:
	var have := cloud.manifest_for(GSCloudClient.content_key_for(StringName(id), version))
	if have == null or bool(have.provides.get("runs_code", false)):
		return false
	var paths := PackedStringArray(have.files.map(func(f: GSCloudFile) -> String: return f.path))
	return not GSCloudProvides.is_root_overlay(have.provides, paths)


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


## The content ids of [param required] (`<id>@<version>` each).
static func required_ids(required: PackedStringArray) -> PackedStringArray:
	var out := PackedStringArray()
	for pack in required:
		out.append(pack.get_slice("@", 0))
	return out


## Whether a join's sync knew the account's list, or that there is none: only then is what the server
## required recorded.
static func knows_list(synced: GSResult) -> bool:
	return synced.ok and str((synced.value as Dictionary).get("reason", "")) != "offline_no_cache"


## The skip reason the settings give a listed item on server [param key], else "".
static func held_back(game: String, content_id: String, item: Dictionary, key: Variant) -> String:
	var listed: Variant = item.get("settings")
	if GSCloudItemSettings.is_off(game, content_id, listed):
		return GSCloudWorkshop.REASON_TURNED_OFF
	if not GSItemSettingsStore.on_for_server(servers_of(game, content_id, listed), key):
		return GSCloudWorkshop.REASON_OTHER_SERVER
	return ""


## [method wanted] minus what the sync already has or may not take: a listed subscription (judged
## already, whatever the verdict), a candidate, a pack the server requires, an addon the build ships,
## and what is off on this device or in its settings.
static func unsubscribed(game: String, key: Variant, required: PackedStringArray,
		listed: GSCloudWorkshopList, candidates: Array[Dictionary],
		device: GSCloudWorkshopDevice) -> PackedStringArray:
	var have := {}
	for c in candidates:
		have[c["id"]] = true
	for item: Variant in (listed.items() if listed != null else []):
		have[str(GSCloudWorkshopList.pack_of(item).get("contentId", ""))] = true
	var built: Dictionary = GSCloudAddonSet.built_versions()
	var out := PackedStringArray()
	for id in wanted(game, key):
		if have.has(id) or required.has(id) or built.has(id.get_file()) or device.is_off(id) \
				or GSCloudItemSettings.is_off(game, id):
			continue
		out.append(id)
	return out


## The candidate a sync plans for an id the player wants without a subscription.
static func candidate(content_id: String, version: String) -> Dictionary:
	return {
		"id": content_id, "version": version, "item": {}, "pack": {"manifestUrl": ""},
		"title": content_id.get_slice("/", 1), "wanted": true,
	}
