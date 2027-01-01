class_name GSCloudContentSettings
extends RefCounted

## The `content-settings/1` document: which fields a layer may set, what each accepts, and the platform's own defaults.
## A layer holds only the fields it sets; [GSCloudSettingsResolver] stacks them. Nothing is clamped: a bad value refuses the whole layer.

const SCHEMA := "content-settings/1"
const MAX_SCOPE_ID := 128
const POLICIES: PackedStringArray = ["lazy", "on_join", "background"]
const WHILE_PLAYING: PackedStringArray = ["pause", "throttle", "full"]
const METERED: PackedStringArray = ["ask", "never", "always"]
## Fields a server operator may hint: the ones that only change how much the client downloads.
const HINT_FIELDS: PackedStringArray = ["policy", "background_bytes_per_sec", "background_while_playing", "metered"]
const FIELDS: PackedStringArray = ["policy", "keep_after_restart", "quota_bytes", "background_bytes_per_sec", "background_while_playing", "metered"]


## Every field with the value the platform uses when no layer says otherwise (quota 0 is unlimited).
static func defaults() -> Dictionary:
	return {
		"policy": "lazy", "keep_after_restart": true, "quota_bytes": 0,
		"background_bytes_per_sec": 0, "background_while_playing": "pause", "metered": "ask",
	}


## Whether [param scope] is `global`, `game:<slug>` or `server:<id>` (a numeric id, a slug or `addr:<host:port>`).
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func valid_scope(scope: String) -> bool:
	if scope == "global":
		return true
	var colon := scope.find(":")
	if colon < 0 or scope.length() > MAX_SCOPE_ID:
		return false
	var id := scope.substr(colon + 1)
	match scope.substr(0, colon):
		"game":
			return _slug(id)
		"server":
			if id.begins_with("addr:"):
				return _host_port(id.substr(5))
			return _slug(id)
	return false


## Checks one layer and returns it cleaned to the known fields, or a failure naming the first bad one. Sizes may be text ("4GB").
## Unknown fields are dropped (a newer document stays readable); a null field means "not set".
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func sanitize(raw: Variant, label: String = "settings") -> GSResult:
	if not (raw is Dictionary):
		return GSResult.fail(GSError.CODE_INVALID, "%s: expected a dictionary of settings." % label)
	var out := {}
	var src := raw as Dictionary
	for f: String in FIELDS:
		if not src.has(f) or src[f] == null:
			continue
		var checked := _field(f, src[f], label)
		if not checked.ok:
			return checked
		out[f] = checked.value
	return GSResult.success(out)


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _field(f: String, v: Variant, label: String) -> GSResult:
	var name := "%s.%s" % [label, f]
	match f:
		"policy":
			return _choice(v, POLICIES, name)
		"background_while_playing":
			return _choice(v, WHILE_PLAYING, name)
		"metered":
			return _choice(v, METERED, name)
		"keep_after_restart":
			if v is bool:
				return GSResult.success(v)
			return GSResult.fail(GSError.CODE_INVALID, "%s must be true or false." % name)
	return GSBytes.parse_variant(v, name)


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _choice(v: Variant, allowed: PackedStringArray, name: String) -> GSResult:
	if (v is String or v is StringName) and allowed.has(String(v)):
		return GSResult.success(String(v))
	return GSResult.fail(GSError.CODE_INVALID, "%s must be one of %s." % [name, ", ".join(allowed)])


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _slug(id: String) -> bool:
	if id.is_empty() or id.length() > 64:
		return false
	for i in id.length():
		var c := id[i]
		if not ((c >= "a" and c <= "z") or (c >= "0" and c <= "9") or c == "-"):
			return false
	return true


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
static func _host_port(text: String) -> bool:
	var colon := text.rfind(":")
	if colon <= 0 or not text.substr(colon + 1).is_valid_int():
		return false
	var port := text.substr(colon + 1).to_int()
	var host := text.substr(0, colon)
	if port < 1 or port > 65535 or host.length() > 100:
		return false
	for i in host.length():
		var c := host[i]
		if not ((c >= "a" and c <= "z") or (c >= "0" and c <= "9") or c == "-" or c == "." or c == "[" or c == "]" or c == ":"):
			return false
	return true
