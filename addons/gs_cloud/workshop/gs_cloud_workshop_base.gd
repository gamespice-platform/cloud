## Base of [GSCloudWorkshop]: the vocabulary a sync reports in (channel, skip reasons, signals)
## and the stateless pack rules. Path-based, no class_name: the client's own surface stays on
## [GSCloudWorkshop], and this keeps each script under the size budget.
extends Node

const CHANNEL := "gs.cloud.workshop"
const SERVICE := &"gs_workshop"

## Why a pack was left out of a launch, as it appears in [code]summary.skipped[].reason[/code].
const REASON_DEVICE_OFF := "device_off"
## Off in the item's settings: by the player for this game, or by the server operator.
const REASON_TURNED_OFF := "turned_off"
## Limited to other servers than the one joined (or to servers at all, in solo).
const REASON_OTHER_SERVER := "other_server"
## Runs code or is an addon, so it is not taken into an online session.
const REASON_ONLINE_CODE := "online_code"
const REASON_METERED := "metered"
const REASON_SCRIPT_POLICY := "script_policy"
const REASON_QUOTA := "quota"
const REASON_TOO_MANY := "too_many"
const REASON_INCOMPATIBLE := "incompatible"
const REASON_SUGGESTED_DECLINED := "suggested_declined"
## An addon pack (kind [code]addon[/code]) whose version the site's reviewers have not approved:
## an addon is laid over the process root, so [code]workshop_script_packs = any[/code] does not admit it.
const REASON_ADDON_UNAPPROVED := "addon_unapproved"
## An addon pack this build already ships (its repository is in [code]res://addons.lock[/code]): the
## subscription is met by the build's copy and nothing is laid over it, even when the subscribed
## release is newer (a subscription never replaces a build's addon files).
const REASON_ADDON_BUILT := "addon_built"

## -1 asks the platform, 0 and 1 force the answer (tests, and a host that knows better).
var force_metered: int = -1

## The platform sent with the list request, [code]web[/code], [code]desktop[/code] or
## [code]mobile[/code]; empty asks [method client_platform]. The site holds its code-review
## policy per platform (a browser's sandbox apart from a native build's whole machine), so this
## decides which script packs it lists, and the [code]approved[/code] it reports is approval
## for that platform. Forcing it is for tests and for a host that knows better, and only ever
## toward the stricter side: [code]web[/code] is refused unless this build is a browser one
## (logged once, and [method client_platform] is sent instead), because a pack cleared for the
## browser's sandbox may still call [code]OS.execute[/code], which only a native build can run.
## [code]desktop[/code] and [code]mobile[/code] are both native and always accepted; anything
## else is refused the same way.
var force_platform: String = ""

var _platform_refusal_logged: bool = false

## [param done] of [param total] packs, and the bytes of what had to be downloaded. [param current]
## is the pack being worked on, for a loading bar.
signal progress(done: int, total: int, bytes_done: int, bytes_total: int, current: String)
signal pack_failed(content_id: String, version: String, error: GSError)
signal synced(summary: Dictionary)


## Whether [param count] already reaches [param limit]; a limit of 0 is none.
static func _over(count: int, limit: int) -> bool:
	return limit > 0 and count >= limit


static func _not_accepted_addon() -> GSError:
	return GSError.make(
		GSError.CODE_FORBIDDEN, "This pack would overlay the build's addons, and this game does not accept addon packs.",
		"a game opts in with \"addon\" in its provides.json accepts.kinds"
	)


static func _paths_of(manifest: GSCloudManifest) -> PackedStringArray:
	var out := PackedStringArray()
	for f in manifest.files:
		out.append(f.path)
	return out


## The addon directories (under [code]res://addons/[/code]) a manifest's `addon` entries name.
static func addon_dirs(manifest: GSCloudManifest) -> PackedStringArray:
	var out := PackedStringArray()
	for e: Variant in manifest.provides.get("entries", []):
		if not (e is Dictionary) or str((e as Dictionary).get("kind", "")) != "addon":
			continue
		var dir := str((e as Dictionary).get("dir", "")).trim_suffix("/").get_file()
		if dir == "" or dir == ".":
			dir = str((e as Dictionary).get("id", ""))
		if dir != "" and not out.has(dir):
			out.append(dir)
	return out


## Why [param id] may not lay its addon at [code]res://addons/<dir>[/code], or "" when it may.
## [param taken] is dir -> id of the subscribed addons already taken this sync.
static func addon_clash(dir: String, id: String, taken: Dictionary = {}) -> String:
	if taken.has(dir) and str(taken[dir]) != id:
		return "addons/%s is already taken by the subscribed %s" % [dir, taken[dir]]
	var repo := id.get_file()
	if GSCloudAddonSet.built_versions().has(repo):
		return "this build ships %s" % repo
	var plan := GSCloudAddonSet.read_plan()
	var held: Dictionary = plan.get("addons", {}) if GSCloudAddonSet.mounted_this_boot(plan) else {}
	if held.has(dir):
		var other := str((held[dir] as Dictionary).get("id", ""))
		return "" if other == id else "the running addon overlay has addons/%s from %s" % [dir, other]
	if DirAccess.dir_exists_absolute("res://addons/%s" % dir):
		return "this build has res://addons/%s" % dir
	return ""


## Whether the overlay this process booted on already holds [param id] at [param version] or newer.
static func addon_running(dir: String, id: String, version: String) -> bool:
	var plan := GSCloudAddonSet.read_plan()
	if not GSCloudAddonSet.mounted_this_boot(plan):
		return false
	var held: Variant = (plan.get("addons", {}) as Dictionary).get(dir)
	return held is Dictionary and str((held as Dictionary).get("id", "")) == id \
		and GSCloudAddonSet.compare_versions(str((held as Dictionary).get("version", "")), version) >= 0


static func _any_in(have: Array, want: Array) -> bool:
	for k in have:
		if want.has(k):
			return true
	return false


static func _skip(id: String, version: String, reason: String) -> Dictionary:
	return {"content_id": id, "version": version, "reason": reason}


func _fail_pack(failed: Array, id: String, version: String, error: GSError) -> void:
	failed.append({"content_id": id, "version": version, "code": error.code, "message": error.message})
	GSLog.warn(CHANNEL, "pack skipped", {
		"pack": "%s@%s" % [id, version], "code": error.code, "message": error.message, "detail": error.detail,
	})
	pack_failed.emit(id, version, error)


static func _new_summary() -> Dictionary:
	return {
		"guest": false, "offline": false, "from_cache": false, "revision": "", "reason": "",
		"takes_subscriptions": false, "mounted": [], "skipped": [], "failed": [], "addons": [],
	}


## The second lock behind the shell's own: a join in progress, or a session already online.
func _is_online_session() -> bool:
	if GSRegistry.get_service(&"gs_client_link") != null:
		return true
	return GSContentIndex.shared().session() == GSContentIndex.SESSION_ONLINE


## What this build is, as the site's workshop list wants it: [code]web[/code] in a browser,
## [code]mobile[/code] on a phone or tablet, otherwise [code]desktop[/code]. An old client that
## sends nothing is read as native by the site, the strict case.
static func client_platform() -> String:
	if GSPlatform.is_web():
		return "web"
	if GSPlatform.is_mobile():
		return "mobile"
	return "desktop"


## [code]workshop_script_packs[/code] as a rule: a pack that runs no code is always allowed;
## [code]any[/code] admits all code, [code]approved[/code] only what the site approved, anything else none.
static func _script_policy_allows(policy: String, runs_code: bool, approved: bool) -> bool:
	if not runs_code:
		return true
	match policy:
		"any":
			return true
		"approved":
			return approved
	return false


## The ids of [param keyring] (a [member GSCloudConfig.trusted_keys]) a subscription may be signed
## with: all of them, or only those [param narrow] names when it names any. Never wider than the keyring.
static func keyring_ids(keyring: Dictionary, narrow: PackedStringArray) -> PackedStringArray:
	var out := PackedStringArray()
	for k in keyring:
		var key_id := str(k)
		if narrow.is_empty() or narrow.has(key_id):
			out.append(key_id)
	return out


## The manifest's key id, once that key itself (not merely some key in the keyring) has verified
## it. The id in a manifest is the publisher's unsigned hint; checking it against the one keyring
## entry of that name is what makes a subscription's key id mean the key that signed it.
static func subscription_signer(manifest: GSCloudManifest, trusted: PackedStringArray, keyring: Dictionary) -> GSResult:
	var key_id := manifest.signature_key_id
	if not trusted.has(key_id) or not keyring.has(key_id):
		return GSResult.fail(
			GSError.CODE_FORBIDDEN, "The manifest is signed with a key a subscription does not trust.", key_id
		)
	var one := {key_id: keyring[key_id]}
	var verified := GSCloudSignature.verify_for(manifest.raw_bytes, manifest.signature, one, manifest.content_id, key_id)
	if not verified.ok:
		return GSResult.fail(GSError.CODE_FORBIDDEN, "The manifest is not signed by the key it names.", key_id)
	return GSResult.success(key_id)


## Metered when the browser reports Save-Data or a cellular connection, or on a phone with nothing
## saying otherwise. One method on purpose: a platform that later exposes a real answer replaces it.
func is_metered() -> bool:
	if force_metered >= 0:
		return force_metered == 1
	if GSWeb.available():
		return GSWeb.is_metered()
	return GSPlatform.is_mobile()


## The platform this instance sends: [member force_platform] when set and allowed, else
## [method client_platform]. The site trusts this claim only for the client's own safety (it
## decides what is listed as approved), so a native build never claims [code]web[/code].
func request_platform() -> String:
	var forced := force_platform.strip_edges().to_lower()
	if forced == "":
		return client_platform()
	var own := client_platform()
	var native_ok := forced == "desktop" or forced == "mobile"
	if forced == own or native_ok:
		return forced
	if not _platform_refusal_logged:
		_platform_refusal_logged = true
		GSLog.warn(CHANNEL, "force_platform refused: this build is not that platform", { # perf-lint: allow alloc logged once per process
			"forced": forced, "sent": own,
		})
	return own
