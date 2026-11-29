class_name GSCloudServerHint
extends RefCounted

## A game server's suggestion for how its content downloads, read from its join handshake or config (layer 4 of the settings).
## It carries only traffic fields; the player's layers outrank it and it can only lower what would otherwise download.
## [method apply] returns what was taken and what was ignored, and [method refused] names the hinted fields the player's limits turned down,
## so a screen can say the server asked for more traffic than the platform allows.

const KEY := "client_content"


## Sets the resolver's hint from [param config]: either the hint itself or a dictionary holding it under [constant KEY]. An empty or missing hint clears it.
## Succeeds with `{applied: [fields], ignored: [fields]}`; a malformed hint fails and leaves the old one.
static func apply(resolver: GSCloudSettingsResolver, config: Variant) -> GSResult:
	var raw: Variant = config
	if raw is Dictionary and (raw as Dictionary).has(KEY):
		raw = (raw as Dictionary)[KEY]
	if raw == null or (raw is Dictionary and (raw as Dictionary).is_empty()):
		resolver.set_hint({})
		return GSResult.success({"applied": [], "ignored": []})
	if not (raw is Dictionary):
		return GSResult.fail(GSError.CODE_INVALID, "A server's content hint must be a dictionary.")
	var put := resolver.set_hint(raw as Dictionary)
	if not put.ok:
		return put
	var ignored: Array = []
	for f: String in put.value:
		ignored.append(f)
	var applied: Array = []
	for f: String in (raw as Dictionary):
		if f in GSCloudContentSettings.HINT_FIELDS:
			applied.append(f)
	return GSResult.success({"applied": applied, "ignored": ignored})


## The hinted fields dropped for [param game] on [param server] for asking for more traffic than the layers below them.
static func refused(resolver: GSCloudSettingsResolver, game: String = "", server: String = "") -> PackedStringArray:
	var out := PackedStringArray()
	for f: Variant in (resolver.effective(game, server)["hint_refused"] as Array):
		out.append(str(f))
	return out
