class_name GSCloudSettingsResolver
extends RefCounted

## Stacks the six content-setting layers and says what is in force for a game on a server. First layer that sets a field wins; an unset field inherits.
## Order: player per server, player per game, player global, server operator hint, game developer default, platform default.
## A server hint can only ask for less client traffic than the layers below it; hints on quota or keep-after-restart are ignored.

const _Settings := preload("gs_cloud_content_settings.gd")
const _RANKS: Dictionary = {
	"policy": ["lazy", "on_join", "background"],
	"background_while_playing": ["pause", "throttle", "full"],
	"metered": ["never", "ask", "always"],
}

var _platform: Dictionary = _Settings.defaults()
var _developer: Dictionary = {}
var _hint: Dictionary = {}
var _global: Dictionary = {}
var _games: Dictionary = {}
var _servers: Dictionary = {}
var _cache: Dictionary = {}


## Replaces the platform layer (layer 6): the defaults with [param layer] over them. [method GSCloudConfig.platform_settings] builds it.
func set_platform(layer: Dictionary) -> GSResult:
	var clean := _Settings.sanitize(layer, "platform")
	if not clean.ok:
		return clean
	_platform = _Settings.defaults()
	_platform.merge(clean.value as Dictionary, true)
	_cache.clear()
	return clean


## Replaces the game developer's defaults (layer 5), e.g. from the pack manifest's metadata.
func set_developer(layer: Dictionary) -> GSResult:
	var clean := _Settings.sanitize(layer, "developer defaults")
	if clean.ok:
		_developer = clean.value
		_cache.clear()
	return clean


## Replaces the server operator's hint (layer 4). Succeeds with the field names ignored for not being traffic settings.
func set_hint(layer: Dictionary) -> GSResult:
	var clean := _Settings.sanitize(layer, "server hint")
	if not clean.ok:
		return clean
	var ignored := PackedStringArray()
	_hint = {}
	for f: String in clean.value:
		if _Settings.HINT_FIELDS.has(f):
			_hint[f] = clean.value[f]
		else:
			ignored.append(f)
	_cache.clear()
	return GSResult.success(ignored)


## Sets the player's layer for [param scope] (`global`, `game:<slug>`, `server:<id>`); an empty layer clears it.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func set_player(scope: String, layer: Dictionary) -> GSResult:
	if not _Settings.valid_scope(scope):
		return GSResult.fail(GSError.CODE_INVALID, "'%s' is not a settings scope (global, game:<slug> or server:<id>)." % scope.left(64))
	var clean := _Settings.sanitize(layer, scope)
	if not clean.ok:
		return clean
	var table := _table_for(scope)
	var id := scope.substr(scope.find(":") + 1)
	if scope == "global":
		_global = clean.value
	elif (clean.value as Dictionary).is_empty():
		table.erase(id)
	else:
		table[id] = clean.value
	_cache.clear()
	return clean


## Drops the player's layer for [param scope]; the next layer down applies again.
func clear_player(scope: String) -> void:
	set_player(scope, {})


## The player's own layer for [param scope], only the fields they set (what a settings screen edits).
func player_layer(scope: String) -> Dictionary:
	if scope == "global":
		return _global.duplicate()
	var id := scope.substr(scope.find(":") + 1)
	return (_table_for(scope).get(id, {}) as Dictionary).duplicate()


## `{values, sources, hint_refused}` for [param game] on [param server] (either may be empty): every field's value, the layer that set it
## ([code]player_server[/code], [code]player_game[/code], [code]player_global[/code], [code]hint[/code], [code]developer[/code], [code]platform[/code]),
## and the hinted fields refused for asking for more traffic. [code]quota_bytes[/code] is this scope's own limit: the global layer sets the store's ceiling ([method global_quota_bytes]), not each game's.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func effective(game: String = "", server: String = "") -> Dictionary:
	var key := game + "|" + server
	if not _cache.has(key):
		_cache[key] = _resolve(game, server)
	return (_cache[key] as Dictionary).duplicate(true)


## One field of [method effective].
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func value(field: String, game: String = "", server: String = "") -> Variant:
	return (effective(game, server)["values"] as Dictionary).get(field)


## The ceiling for the whole store: the player's global quota if set, else the platform's. 0 is unlimited.
func global_quota_bytes() -> int:
	return int(_global.get("quota_bytes", _platform.get("quota_bytes", 0)))


## Whether to fetch now. Required content (what the server's join needs) always is. [param moment]: `need` (the next scene needs it, always),
## `join` (before connecting: on_join and background) or `idle` (once the session is up: background only).
func should_fetch(required: bool, moment: String, game: String = "", server: String = "") -> bool:
	if required or moment == "need":
		return true
	var policy := str(value("policy", game, server))
	return policy == "background" or (moment == "join" and policy == "on_join")


## The player layers as one dictionary, for saving; [method load_dict] reads it back.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func to_dict() -> Dictionary:
	return {"schema": _Settings.SCHEMA, "global": _global.duplicate(), "games": _games.duplicate(true), "servers": _servers.duplicate(true)}


## Replaces the player layers from [method to_dict]'s form. A bad layer refuses the whole document and changes nothing.
func load_dict(doc: Variant) -> GSResult:
	if not (doc is Dictionary) or str((doc as Dictionary).get("schema", "")) != _Settings.SCHEMA:
		return GSResult.fail(GSError.CODE_VERSION, "Not a %s document." % _Settings.SCHEMA)
	var fresh := GSCloudSettingsResolver.new()
	var d := doc as Dictionary
	var layers := {"global": d.get("global", {})}
	for kind: String in ["game", "server"]:
		var table: Variant = d.get(kind + "s", {})
		if not (table is Dictionary):
			return GSResult.fail(GSError.CODE_INVALID, "%ss must be a dictionary." % kind)
		for id: String in table:
			layers["%s:%s" % [kind, id]] = table[id]
	for scope: String in layers:
		var put := fresh.set_player(scope, layers[scope] if layers[scope] is Dictionary else {})
		if not put.ok:
			return put
	_global = fresh._global
	_games = fresh._games
	_servers = fresh._servers
	_cache.clear()
	return GSResult.success(null)


## Writes [method to_dict] to [param path] atomically.
func save(path: String) -> GSResult:
	return GSPaths.write_json(path, to_dict(), false)


## Reads [param path] into the player layers. A missing file is not an error (nothing set yet).
func load_file(path: String) -> GSResult:
	if not FileAccess.file_exists(path):
		return GSResult.success(null)
	var read := GSPaths.read_json(path)
	if not read.ok:
		return read
	return load_dict(read.value)


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _table_for(scope: String) -> Dictionary:
	return _servers if scope.begins_with("server:") else _games


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _resolve(game: String, server: String) -> Dictionary:
	var values := {}
	var sources := {}
	for f: String in _Settings.FIELDS:
		if _developer.has(f):
			values[f] = _developer[f]
			sources[f] = "developer"
		else:
			values[f] = _platform[f] if f != "quota_bytes" else 0
			sources[f] = "platform"
	var refused := PackedStringArray()
	for f: String in _hint:
		if _lowers(f, _hint[f], values[f]):
			values[f] = _hint[f]
			sources[f] = "hint"
		else:
			refused.append(f)
	var layers: Array[Array] = [["player_server", _servers.get(server, {})], ["player_game", _games.get(game, {})], ["player_global", _global]]
	for f: String in _Settings.FIELDS:
		for entry in layers:
			var layer: Dictionary = entry[1]
			if layer.has(f) and not (f == "quota_bytes" and entry[0] == "player_global"):
				values[f] = layer[f]
				sources[f] = entry[0]
				break
	return {"values": values, "sources": sources, "hint_refused": refused}


## Whether [param asked] is no more client traffic than [param base] for [param field].
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func _lowers(field: String, asked: Variant, base: Variant) -> bool:
	if field == "background_bytes_per_sec":
		return int(asked) > 0 and (int(base) == 0 or int(asked) <= int(base))
	var order: Array = _RANKS[field]
	return order.find(asked) <= order.find(base)
