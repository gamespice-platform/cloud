extends RefCounted

## GameSpice Cloud's API level. The rule for bumping it is on [GSAddonApi].
##
## LEVEL rises by one for anything a game or a tool could call that did not exist before.
## OLDEST is raised to LEVEL when something that could have been called is removed or
## changes meaning.

# 1: everything before this file existed (an absent file reads as 1).
# 2: GSCloudPublisher.extra_files (pack path -> file outside the source).
# 3: acquire refuses a pack whose requires.json asks for more than this build has BEFORE
#    downloading it (CODE_VERSION, no pack bytes fetched).
# 4: GSCloudPublisher.ship_import_sources (off: an imported asset's source is left out of
#    the pack; the CLI's --with-sources turns it back on).
# 5: provides in the manifest (GSCloudProvides), GSCloudScriptScan, GSCloudClient.session_tag / ensure_for_session
#    (uid_policy add_only, allow_root), mounted packs fill GSContentIndex. Needs GameSpice Core API 9.
# 6: GSCloudWorkshop (workshop/): the sync client, GSCloudWorkshopConfig / List / Device, registry name gs_workshop.
# 7: GSCloudWorkshop.client_platform / request_platform / force_platform (the site reviews
#    script packs per platform).
# 8: GSCloudFile.side (client / server, signed in the manifest), GSCloudConfig.side and
#    resolved_side(), GSCloudManifest.fetch_side / side_counts(), GSCloudPublisher.side_rules
#    and the source's sides.json. An older build ignores the field and fetches both sides.
# 9: GSCloudManifest.bundle (one ZIP of the small objects, signed), GSCloudPublisher.write_bundle,
#    GSCloudConfig.use_bundles; the HTTP source's fetch_bundle. An older client ignores the field.
# 10: GSCloudSliceLoader.loaded / named_class_scripts, GSCloudClient.warm_content (its on_progress callable).
# 11: GSCloudPublisher.script_tokens_dir (pre-tokenized .gdc + .gd.remap in place of .gd text).
# 12: GSCloudAutoUpdate / GSCloudAutoUpdateConfig (server/): a dedicated server restarts onto newer packs.
# 13: GSCloudMirrorList (the site's signed mirrors.json, key scope _platform/mirrors), GSCloudConfig.mirrors_url /
#     use_mirrors / prefetch_max_bytes / prefetch_max_packs / prefetch_on_web, GSCloudClient.load_mirror_list /
#     mirror_list / mirror_alternatives / prefetch / parse_prefetch, GSCloudSourceHttp.mirror_list / bases_for
#     (published mirrors before the origin, per-base demotion; the breaker counts files, not bases).
# 14: GSCloudMirrorList.parse_signed(bytes, trusted_keys, now_unix, newest_seen): refuses a signed list older than the
#     newest accepted (replay of an old mirror list).
# 15: GSCloudManifest.dependencies (signed {id, version} list), GSCloudPublisher.dependencies / CLI --depends;
#     GSCloudClient acquires them first (skipped when mounted or already in the store). An older build ignores the field.
# 16: GSCloudSuggested, GSCloudWorkshop.suggested, workshop_suggested (config), GSCloudWorkshopDevice.suggested_mode:
#     a game's suggested packs (its map packs) mount by default for a solo session, with opt-outs.
# 17: GSCloudSuggested.MODE_ASK / asks / device_choice / mode_for_choice, GSCloudWorkshop.set_device_suggested_mode:
#     the per-device Off / Ask / Auto switch for suggested packs; ask prompts once through ask_fn and a refusal skips only those.
# 18: GSCloudJobProgress, GSCloudClient.job / begin_job / end_job / job_progress_changed (one overall bar for a many-pack job).
# 19: GSCloudConfig.parallel_packs (default 4), GSCloudDownloaderPool, GSCloudClient.pool: a collection's dependencies download side by side.
# 20: GSCloudClient.job_register / job_register_manifest / job_download / job_begin_unpack / read_pack_file, GSCloudJobProgress.begin_unpack /
#     note_unpacked (snapshot gains phase, unpack_done, unpack_total), GSCloudWorkshop.defer_mount / mount_pending: one outer job whose total
#     is fixed up front, every download first and every mount after. Additive; a caller that never opens an outer job is unchanged.
# 21: GSCloudInventoryReport (the account site's downloaded-content report body and its pending actions) and the
#     bridge's `sync` op. Additive.
# 22: grouped files are mounted, not only downloaded: GSCloudMounter.mount's `groups` option and covers' groups,
#     GSCloudClient.ensure_groups_at (a game's per-map top-up) and GSCloudFile.ALL_GROUPS ("*", every group). Additive.
# 23: GSCloudClient.job_register / job_register_manifest take `groups`: an outer job counts and downloads them. Additive.
# 24: GSCloudAddonSet.groups: an addon overlay holds this side's files and the chosen groups (default every group). Additive.
# 25: groups.json rules also match an imported output relocated to _imported/ by the asset it stands for (as sides.json does). Additive.
# 26: GSCloudConfig.web_partials_dir / persisted_partials_dir / partials_persisted: on web, partials live in the
#     in-memory /tmp, outside the IndexedDB mirror whose sync they broke; commit moves across filesystems. Additive.
# 27: GSCloudSourceHttp retries a base after 429/5xx (throttle_retries, server_error_retries, backoff_base_sec,
#     backoff_max_sec; Retry-After honoured), download_with_backoff, backoff_delay, retry_limit, throttle_remaining_sec. Additive.
# 28: GSCloudWorkshop takes addon packs for a game whose accepts.kinds has "addon": summary.addons, addon_dirs,
#     addon_clash, addon_running, REASON_ADDON_UNAPPROVED; config workshop_max_addon_packs; max_packs 0 is no limit. Additive.
# 29: GSCloudAddonSet.mount_now / MountNow / SHELL_CLASSES_BUILD: mount the planned overlay in the running process
#     (what a shell does for a first visit whose overlay only adds addons). Additive.
# 30: GSCloudAddonSet.version_of / has_pack: the build's lock is found under the old
#     (`modcommunity/dot-<name>`) or the new (`gamespice-platform/<name>`) id, and `gamespice-platform/` is a default
#     namespace. Additive.
# 31: GSCloudConfig.limit_key / limit_hint, GSCloudStore describe() disk_free; a quota refusal names the limit, the
#     key that sets it, referenced bytes and the disk free. Additive.
# 32: GSCloudSliceLoader.cached_scripts and setting gs_cloud/warm/list_file: a pack's `warm.txt` names the scripts its
#     scene needs, the cover waits for those only and the rest compile behind it. Mount lines carry phase msec. Additive.
# 33: GSCloudStore.web_limit; GSCloudConfig.web_quota_fraction 0 means no share of the browser quota (only cache_bytes
#     and the measured free space limit a download). Additive.
# 34: GSCloudStore.make_room / GSCloudClient.make_room (evict what this process does not hold until the browser's measured
#     free space covers a download) and prune treats refs left by an earlier session as evictable, after unreferenced objects. Additive.
# 35: GSCloudClient.job_download(skip_preflight): download a launch job's packs without the requirements preflight, so a game's
#     pack can download beside the addon overlay it is checked against. Additive.
# 36: GSCloudAddonSet.late_pack: fetch the groups an overlay left out, pack them and mount them in place, so a web
#     shell can start on the early groups and top up in the background. Additive.
# 37: GSCloudSuggested recommended entries (a trailing `!` in from_entries), uninstall_warning, dropped_recommended, GSCloudWorkshop.uninstall_warning:
#     the text a menu shows before a recommended pack is removed. Additive.
# 38: GSCloudAddonSet derives file groups from a pack's groups.json when its signed manifest tags none (the site's publish
#     path), so a web overlay fetches only the groups it asked for. gs_cloud_publisher_groups.gd rules_of/tag are shared. Additive.
# 39: content storage settings and quotas. GSCloudSettingsResolver (six layers, first set wins), GSCloudContentSettings, GSCloudScopeQuota
#     (per game or server quota, oldest-first, pinned and in-use kept), keep-after-restart sweep (GSCloudStore.keep_ephemeral,
#     record_pack scopes/keep), GSCloudConfig.max_pinned_games / inventory_max_packs / sweep_ephemeral_on_open. Needs GameSpice Core API 52 (GSBytes). Additive.
# 40: content storage p2. GSCloudBackgroundJob (background/): the background download engine (token-bucket cap, pause/throttle in play, metered, yield to on-demand,
#     stop at the scope quota), GSCloudTokenBucket, GSCloudBackgroundGate, GSCloudBackgroundQueue, GSCloudDownloader.rate_fn.
# 41: setting gs_cloud/warm/unlisted ("lazy" default, "background" = before): with a warm list the unlisted scripts are
#     not compiled behind the cover but at first use (GSCloudSliceLoader.unlisted / load_unlisted); the class prewarm
#     takes only listed classes; GSCloudSliceLoader.code_only, and named_class_scripts skips comments and strings. Additive.
# 42: the shared warm-list recorder, addons/gs_cloud/warm/gs_cloud_warm_record.tscn (`-- [--scene S] [--out warm.txt]`; client scene
#     from game.yml `client_scene` else the main scene; prints `WARM_LIST` lines without --out), moved out of FC. Additive.
# 43: real loading progress. A content job (GSCloudJobProgress) reports GSLoadProgress (download in bytes, then unpack in packs), and
#     GSCloudSliceLoader.stage reports each resource of load_all (the script warm under the cover uses "content").
#     Needs GameSpice Core API 57 (GSLoadProgress). Additive.
# 44: `GSCloudPackSwitch.installed(id, arg)`: whether a default-installed (`!`) suggested pack is in use on this device (argument,
#     device-file off id, test force), the shared answer FC and Playlot ask before using a CDN pack's content. Additive.
# 45: `GSCloudConfig.stall_timeout_sec` (30 s, 0 = off): a download with no bytes for that long is cancelled, then retried or failed;
#     "sync failed" carries `why`, "sync waiting" names the pending requests, `GSCloudSourceHttp.describe_pending()`.
#     Needs GameSpice Core API 63 (GSHttp.stall_timeout_sec); older cores parse and run with no watchdog. Additive.
# 46: GSCloudConfig.web_packs_dir / packs_dir / persisted_packs_dir / packs_persisted / built_dir: on web, built packs live in
#     memory (/tmp/gs_cloud_packs), not in the IndexedDB mirror every page load reads whole; GSCloudStore.open removes the old
#     persisted packs/. GSCloudMounter.pack_known. Additive.
# 47: GSCloudStore.is_held / remove_object / held_fn / drop_fn / clear_fn: an object the page's gs_objects store holds (no file under
#     user://) keeps its index entry through open, has() and verify_all, is fetched one by one (never in a bundle, never counted
#     against the room check), and is dropped from gs_objects when evicted, deleted or cleared. Needs GameSpice Core API 65
#     (GSWeb.object_held / drop_object / clear_objects). Additive.
# 48: GSCloudStore.prune_built_packs: built packs (packs_dir) and markers (built_dir) no installed content owns are removed at open and
#     after delete, and the packs are kept within the cache size (least recently written first, never pinned or in use). Additive.
# 49: a pack acquired with named groups (a game's own pack: the current map's `map-<id>`) derives its file groups from groups.json
#     when the signed manifest tags none, as 38 does for addon overlays; before, such a client got every group. Additive.
# 50: an ungrouped `_imported/` output joins the groups of its asset (the md5 in its name) when a manifest is parsed, and when groups are
#     derived from groups.json; packs published before 25 sent every map's meshes to a client that asked for one. Additive.
# 51: GSCloudFile.is_unread_texture: a browser or Mac whose GPU reads the desktop copy of a texture (`.s3tc.ctex`, `.bptc.ctex`) no longer
#     downloads the phone copy (`.etc2.ctex`, `.astc.ctex`) beside it. Additive.
# 52: desktop download location: gs_cloud_location.gd (the player's folder, or the launcher's --cloud-cache-dir, moving downloads), ui/gs_cloud_location_row.gd,
# GSCloudClient.storage_notice; a relocated desktop client has no default cache size limit.
# 53: a delete the account site asks for while its content is mounted is carried out at the store's next open, then acknowledged. The bridge's `sync` reply names
#     the browser (`client`, GSCloudInventoryReport.client_id). Additive.
# 54: item settings (needs GameSpice Core API 73): publishing merges item_settings.json into provides.settings, `provides` keeps
#     `settings` and `items`, GSCloudItemSettings (effective values with operator overrides, account sync), and GSCloudWorkshop
#     leaves out items the player turned off; GSCloudWorkshop.push_item_settings() sends unsent changes at once.
#     Per-server items: GSCloudServerItems, GSCloudWorkshop.sync_server() (a join mounts data-only items online). Additive.
# 55: item settings are kept per account on a shared device, a join never brings along a mounted code pack, and a guest join's
#     server list is undone for a pack the account subscribes to (GSCloudServerItems.widen_subscribed). Needs GameSpice Core API 74.
# 56: GSCloudClient.cancel(key) stops one pack's download (`id@version`) instead of all, and progress_changed carries `key`. Additive.
# 57: content is stored once: a built pack becomes the only copy of its objects (`<pack>.pck.objects` lists them) and their files are
#     deleted after the pack reads back with the same hashes, at open for an older install and after a mount.
#     GSCloudStore.file_for (an object as a file, written out when only a pack holds it), reclaim_packed. Use file_for, not path_for, to open one. Additive.
const LEVEL := 57
const OLDEST := 1
