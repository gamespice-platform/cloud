@tool
class_name GSCloudConfig
extends GSConfig

## Everything configurable about content delivery.
## Layered like every [GSConfig]: exported defaults, JSON file, [code]GS_CLOUD_*[/code] environment, [code]--cloud-*[/code] arguments.

@export_group("Cache")

## Root of the content cache; everything GameSpice Cloud writes lives under here. On web it is inside IndexedDB.
@export var cache_dir: String = "user://gs_cloud"

## Cache ceiling in bytes; 0 is unlimited. Unreferenced objects are evicted LRU past it.
## Defaults to 4 GiB, too much for a phone (see [member mobile_cache_bytes]). [b]A dedicated server
## should set 0[/b]: mounted objects cannot be evicted, so past the ceiling the next map is refused.
## Env [code]GS_CLOUD_CACHE_BYTES[/code], argument [code]--cloud-cache-bytes[/code]; a size such as [code]4GB[/code] works in a file, the environment and the argument (see [method size_keys]).
@export var cache_bytes: int = 4 * 1024 * 1024 * 1024

## Where an operator of this host changes the ceiling, said in a quota refusal beside the GameSpice Cloud
## keys (a host with its own config file sets it, e.g. "cache_bytes in cfg/server/server.yml").
## Not layered from JSON or the environment: it describes the host, it is not a setting.
var limit_hint: String = ""

## Cache ceiling on mobile, where filling the device's storage gets the app
## killed or uninstalled rather than merely inconvenienced.
@export var mobile_cache_bytes: int = 1024 * 1024 * 1024

## Fraction of the browser's reported quota used as the ceiling on web. 0 is no share of it (only [member cache_bytes] applies, and 0 there is unlimited): the measured free space alone then refuses a download that cannot fit, with a message naming the shortfall.
## Not all of it by default: the origin shares the quota, and hitting the real limit is an opaque write failure.
@export_range(0.0, 0.95, 0.05) var web_quota_fraction: float = 0.6

## Ask the browser to make storage persistent, so a low-disk browser is less
## likely to evict the whole cache.
@export var request_persistent_storage: bool = true

@export_group("Content storage")

## How many games the player may pin ("Keep content downloaded"). 0 is unlimited; negative is refused.
@export var max_pinned_games: int = 64

## How many packs one inventory report lists. 0 is unlimited; negative is refused.
@export var inventory_max_packs: int = 2000

## Delete content downloaded with "keep after restart" off when the store next opens, before anything loads.
@export var sweep_ephemeral_on_open: bool = true

@export_group("Integrity")

## Refuse manifests that are not signed by a trusted key.
## [b]Leaving this on separates a content system from a remote code execution system[/b]: packs can contain
## scripts. Turn off only for LAN play, first-party servers or development; it warns every time.
@export var require_signed_manifests: bool = true

## Trusted signing keys, as [code]key_id -> PEM public key[/code]; several is normal while rotating (see [GSCloudSignature]).
## An entry can also say what it is trusted FOR, which matters with more than one publisher:
## [codeblock]
## {
##     "first-party": "-----BEGIN PUBLIC KEY-----\n…",
##     "community-alice": {
##         "key": "-----BEGIN PUBLIC KEY-----\n…",
##         "content_ids": ["alice/*"]
##     }
## }
## [/codeblock]
## A bare PEM means every content id. [method validate] warns about several keys with one unscoped.
@export var trusted_keys: Dictionary = {}

## Re-hash every cached object on startup. Off: minutes for a large cache, and objects are verified on write.
## Turn on to investigate corruption or on storage you do not trust.
@export var verify_cache_on_start: bool = false

## Re-hash an object before mounting it, against storage that changed underneath us
## (a partially evicted IndexedDB, a trimmed mobile sandbox).
@export var verify_before_mount: bool = true

@export_group("Transfer")

## Origins a game without a server fetches from; read by gs-game from the shared client content.json, declared so that file does not warn here.
@export var content_urls: PackedStringArray = PackedStringArray()

## Files fetched at once. A game pack is hundreds of small files, so a cold download is bound by round trips: the reference pack (~460 objects) acquired in 8.2 s at 6
## and 6.6 s at 12 over 40 ms, 50 Mbit/s. Browsers queue past ~6 HTTP/1.1 connections; over HTTP/2 all 12 share one. Stay at or under
## [code]GSHttp.MAX_POOL[/code] (16), which bounds the request nodes.
@export_range(1, 32, 1) var parallel_downloads: int = 12

## Packs downloaded at once (API 19): a collection's dependencies run side by side, each pack with its own share of [member parallel_downloads]. 1 restores one pack at a time.
@export_range(1, 16, 1) var parallel_packs: int = 4

## Fetch a manifest's bundle (one archive of its small objects) when enough are missing.
@export var use_bundles: bool = true
@export var bundle_min_missing: int = 8

## Resume partial downloads with HTTP range requests.
## Needs host support (on web, [code]Accept-Ranges[/code] exposed through CORS); restarts when refused.
@export var resume_downloads: bool = true

## On web, where in-progress downloads are written: Emscripten's in-memory [code]/tmp[/code], because
## the IndexedDB mirror behind [code]user://[/code] fails its save when a partial is renamed mid-sync.
## A reload restarts an unfinished file. Empty: use [method persisted_partials_dir] on web too.
@export var web_partials_dir: String = "/tmp/gs_cloud_partial"

## On web, where [GSCloudMounter] builds packs: in memory, since each page load reads all of [code]user://[/code] into the
## tab and a persisted pack copies its objects (it crashed a full cache's tab; API 46, docs/store.md). Rebuilt per mount.
## Empty: keep packs under [method persisted_packs_dir] on web too.
@export var web_packs_dir: String = "/tmp/gs_cloud_packs"

## Attempts per file before it is treated as failed, across all mirrors.
@export_range(1, 20, 1) var max_attempts_per_file: int = 4

## Bandwidth ceiling in bytes/sec; 0 is unlimited.
## For background downloads during play: saturating the connection is worse than a slower download.
@export var throttle_bytes_per_sec: int = 0

## Per-file timeout in seconds. Generous because it covers a whole file; a timeout that fires on a
## 200 MB pack over a slow link becomes an infinite retry loop.
@export_range(10.0, 3600.0, 10.0) var file_timeout_sec: float = 600.0

## Cancel a download that has received no bytes for this many seconds, then retry or fail it; 0 disables (API 45).
## [member file_timeout_sec] covers a whole file, so a connection that stops mid-file otherwise hangs for all of it:
## a Windows Fatal Contact client froze a map change on a bundle that stopped flowing. Reset by every byte that arrives.
## The same window paces the downloader's "sync waiting" lines, which name what it is still waiting for.
@export_range(0.0, 600.0, 1.0, "or_greater") var stall_timeout_sec: float = 30.0

@export_group("Mirrors and prefetch")

## URL of the site's signed mirror list (`<game origin>/content/mirrors.json`); "" = none (API 13).
@export var mirrors_url: String = ""

## Fetch packs from published community mirrors. Off is the privacy opt-out: a mirror sees
## which addresses fetch which packs, so off means the origin only.
@export var use_mirrors: bool = true

## Most bytes one [method GSCloudClient.prefetch] downloads; a pack that would exceed what is left is skipped.
@export var prefetch_max_bytes: int = 256 * 1024 * 1024

## Most packs one prefetch document may name; the rest are skipped.
@export var prefetch_max_packs: int = 8

## Allow prefetch in a browser, where storage is a quota shared with the whole origin.
@export var prefetch_on_web: bool = false

@export_group("Mounting")

## Which side of a game this process fetches packs as: [code]auto[/code], [code]client[/code],
## [code]server[/code] or [code]both[/code] (API 8). Entries tagged for the other side ([member GSCloudFile.side])
## are never downloaded, cached, mounted or checked for.
## `auto` is server on a headless process, client elsewhere. `both` is a listen server or a republishing
## tool. [b]A web build is always client[/b] (see [method resolved_side]).
@export_enum("auto", "client", "server", "both") var side: String = "auto"

## Verify that no mounted path escapes the manifest's mount prefix.
## [GSPaths.safe_relative] already refuses traversal at parse time; a miss would overwrite the host's
## scripts, so it is checked twice.
@export var enforce_mount_prefix: bool = true

## Load packs with [code]replace_files = true[/code]. [b]Leave off[/b]: version-namespaced mount paths
## need no replacing, and it lets downloaded content shadow shipped files. See [GSCloudMounter].
@export var allow_replace_files: bool = false

@export_group("Progress")

## Seconds between [signal GSCloudClient.progress_changed] emissions; sampled because parallel
## downloads produce thousands of chunk callbacks a second.
@export_range(0.05, 5.0, 0.05) var progress_interval_sec: float = 0.2


func env_prefix() -> String:
	return "GS_CLOUD_"


func cli_prefix() -> String:
	return "--cloud-"


## The byte-size keys: [code]4GB[/code], [code]512MiB[/code] or a plain byte count, 0 unlimited, anything else refused naming the key.
func size_keys() -> PackedStringArray:
	return PackedStringArray(["cache_bytes", "mobile_cache_bytes", "throttle_bytes_per_sec", "prefetch_max_bytes"])


func sensitive_keys() -> PackedStringArray:
	# Public keys are not secret, but a trusted-key set injected through the
	# environment would let anything that can set a variable in the game's
	# process become a content publisher.
	return PackedStringArray(["trusted_keys"])


func validate() -> GSResult:
	if max_pinned_games < 0 or inventory_max_packs < 0:
		return GSResult.fail(GSError.CODE_INVALID, "max_pinned_games and inventory_max_packs must not be negative (0 is unlimited).")
	if cache_dir.strip_edges() == "":
		return GSResult.fail(
			GSError.CODE_INVALID, "cache_dir must not be empty."
		)

	if require_signed_manifests and trusted_keys.is_empty():
		return GSResult.fail(
			GSError.CODE_INVALID,
			"require_signed_manifests is on but no trusted_keys are configured.",
			"add a key, or set require_signed_manifests = false and accept that "
			+ "any server can mount arbitrary content in this client"
		)

	var unscoped := PackedStringArray()

	for key_id in trusted_keys:
		var entry: Variant = trusted_keys[key_id]

		if GSCloudSignature.key_pem(entry).strip_edges() == "":
			return GSResult.fail(
				GSError.CODE_INVALID,
				"trusted_keys['%s'] has no public key." % str(key_id),
				"an entry is a PEM string, or { \"key\": PEM, \"content_ids\": [...] }"
			)

		if GSCloudSignature.key_scope(entry).is_empty():
			unscoped.append(str(key_id))

	# Nothing scoped is a coherent model (a self-hosted operator trusting their own key beside ours): info.
	# Some scoped and some not makes the restriction decorative: warn. Neither is fatal.
	if trusted_keys.size() > 1 and not unscoped.is_empty():
		if unscoped.size() == trusted_keys.size():
			GSLog.info(
				"cloud",
				"every trusted key may sign any content",
				{"keys": trusted_keys.size()}
			)
		else:
			GSLog.warn(
				"cloud",
				"a trusted key is unscoped while others are scoped, so the scopes "
				+ "restrict nothing",
				{
					"unscoped": unscoped,
					"keys": trusted_keys.size(),
					"hint": "give every entry content_ids, or none of them",
				}
			)

	if parallel_downloads < 1:
		return GSResult.fail(
			GSError.CODE_INVALID, "parallel_downloads must be at least 1."
		)

	if prefetch_max_bytes < 0 or prefetch_max_packs < 0:
		return GSResult.fail(GSError.CODE_INVALID, "prefetch_max_bytes and prefetch_max_packs must not be negative.")

	# A typo here (`sever`) would otherwise read as "both" and fetch everything, which works
	# and quietly undoes the setting; or as a side that matches nothing.
	if not side in ["auto", "client", "server", "both"]:
		return GSResult.fail(
			GSError.CODE_INVALID,
			"side must be auto, client, server or both.",
			"got '%s'" % side
		)

	return GSResult.success(null)


## [member side] as the value a manifest filters on: [constant GSCloudFile.SIDE_CLIENT],
## [constant GSCloudFile.SIDE_SERVER], or [constant GSCloudFile.SIDE_BOTH] for both.
func resolved_side() -> String:
	# Web builds are clients only (no listening sockets, no dedicated export), so a config
	# file shared with the desktop build cannot make a browser skip client content.
	if GSPlatform.is_web():
		return GSCloudFile.SIDE_CLIENT
	match side:
		"client":
			return GSCloudFile.SIDE_CLIENT
		"server":
			return GSCloudFile.SIDE_SERVER
		"both":
			return GSCloudFile.SIDE_BOTH
	return GSCloudFile.SIDE_SERVER if GSPlatform.is_headless() else GSCloudFile.SIDE_CLIENT


## The cache ceiling for the platform actually running, resolved so one config file is right everywhere:
## 4 GiB suits desktop, not a phone, and means nothing on web.
func effective_cache_bytes() -> int:
	if GSPlatform.is_mobile():
		return mobile_cache_bytes
	return cache_bytes


## The platform layer (lowest) of the content settings: this build's storage ceiling, everything else the schema default.
func platform_settings() -> Dictionary:
	return {"quota_bytes": effective_cache_bytes()}


## The key that sets [method effective_cache_bytes] here, for a message that tells an operator what to change.
# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func limit_key() -> String:
	return "mobile_cache_bytes" if GSPlatform.is_mobile() else "cache_bytes"


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func objects_dir() -> String:
	return cache_dir.path_join("objects")


## Where in-progress downloads live, apart from [method objects_dir] so a partial is never mistaken
## for a complete object and [method GSCloudStore.has] can be an existence check.
## On web that is [member web_partials_dir], outside the IndexedDB mirror: see there.
func partials_dir() -> String:
	if GSPlatform.is_web() and not web_partials_dir.is_empty():
		return web_partials_dir
	return persisted_partials_dir()


## The partials directory under [member cache_dir], the one every platform but web uses. On web it
## only ever holds what an older build left, which [method GSCloudStore.open] removes.
func persisted_partials_dir() -> String:
	return cache_dir.path_join("partial")


## Whether partials live in the persisted cache, so changing them needs a filesystem sync.
func partials_persisted() -> bool:
	return partials_dir() == persisted_partials_dir()


## Where built packs live: [member web_packs_dir] on web (see there), [method persisted_packs_dir] elsewhere.
func packs_dir() -> String:
	if GSPlatform.is_web() and not web_packs_dir.is_empty():
		return web_packs_dir
	return persisted_packs_dir()


## The packs directory under [member cache_dir]. On web it only ever holds what an older build left,
## which [method GSCloudStore.open] removes.
func persisted_packs_dir() -> String:
	return cache_dir.path_join("packs")


## Whether built packs survive a restart. When they do not, a small marker per pack under [method built_dir]
## records that its objects were verified once, so a rebuild does not re-hash them every start.
func packs_persisted() -> bool:
	return packs_dir() == persisted_packs_dir()


## Markers of packs built (and verified) before, for [method packs_persisted] false; empty files, persisted.
func built_dir() -> String:
	return cache_dir.path_join("built")


# hot-script: rules runs at load, on an event or for tools. Per-tick work here: WRITE IT IN RUST.
func index_path() -> String:
	return cache_dir.path_join("index.json")


## Warns once about settings that are dangerous but legal; called by [GSCloudClient] at startup.
func warn_about_risky_settings() -> void:
	if not require_signed_manifests:
		GSLog.warn(
			"cloud",
			"manifest signature checking is OFF — any server this client "
			+ "connects to can mount arbitrary content, including scripts",
			{"setting": "require_signed_manifests"}
		)

	if allow_replace_files:
		GSLog.warn(
			"cloud",
			"allow_replace_files is ON — downloaded content can shadow files "
			+ "shipped with this project",
			{"setting": "allow_replace_files"}
		)
