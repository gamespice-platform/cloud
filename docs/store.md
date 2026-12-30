<p align="right"><a href="README.md">← Back to docs</a></p>

# The store

## Content addressing

Objects are stored under their SHA-256, not their path: `<cache>/objects/<aa>/<full-hash>`. This is what makes the rest affordable:

- two games sharing a texture pack download it once;
- republishing re-downloads only what changed;
- a partial download cannot be confused with a different file at the same path, which is what makes HTTP range resume safe;
- verification is a property of the object, done once, in one place.

**`GSCloudStore.commit_partial()` is that one place.** It hashes the partial, requires a match, and only then moves it into `objects/`. Nothing unverified is ever written there, which is why `has()` can be a cheap existence check. Never write to the object directory from anywhere else (`put_bytes()` verifies the same way).

Partials live in a separate directory keyed by hash. The index (`<cache>/index.json`) holds size, last-use and refs, and is disposable: it can always be rebuilt from the directory, because the filenames are the hashes.

## The index is always behind the directory

Objects are flushed the moment they commit (a tab closed mid-download has to keep what finished), while the index is written only at the end of a sync, at mount and at prune. So every run that ends without `close()` leaves a valid, parseable index missing whatever was in flight, and because it parses, `_rebuild_index()` never notices. An untracked object is worse than a missing one: `has()` finds it so it is never re-downloaded, `touch()` cannot stamp it, `_total_bytes` omits it so `shortfall()` under-reports, and `prune()` iterates the index, so **it can never be evicted**. The ceiling stops being a ceiling by whatever the last crash had in flight, permanently, and on mobile that ceiling keeps the app from being killed. `open()` calls `_reconcile_with_disk()`, which adopts what it finds and drops entries whose file is gone, for one directory walk.

## Partials

**A partial is dead once its object exists.** Resume only runs for missing content, so an object arriving by another route (the in-band source after HTTP failed part-way, or another manifest sharing it) strands the partial. `put_bytes()` discards it, and `sweep_partials()` drops any partial whose object is present regardless of age, rather than holding the largest files twice for a day; disk pressure is usually what caused the failover.

A partial's bytes are verified by nothing until the whole object commits; see [sources.md](sources.md#resume).

**On web, partials are not in the cache.** `user://` there is an IndexedDB mirror saved by an asynchronous `FS.syncfs` that lists the files and reads them afterwards; a partial committed (renamed into `objects/`) or discarded in between failed the whole save with "Failed to save IDB file system" (70 times over one Fatal Contact first start), and each save also rewrote the growing partial. So `partials_dir()` is `GSCloudConfig.web_partials_dir` (`/tmp/gs_cloud_partial`, Emscripten's in-memory filesystem) on web, `commit_partial` falls back to copy and remove when the rename crosses filesystems, `open()` removes the old persisted `partial/` an earlier build left, and only the persisted case syncs on discard or sweep. The cost: a reload restarts an unfinished file instead of resuming it. An empty `web_partials_dir` restores the old behaviour (API 26).

**On web, built packs are not in the cache either (API 46).** Godot's web `user://` is loaded whole: at each page load `FS.syncfs` reads every file of the IndexedDB store into the tab's memory, and every game on the origin shares that store. `GSCloudMounter` used to persist a `.pck` per mounted set under `<cache_dir>/packs/`, a second copy of every object, never evicted, so each start of any game loaded every game's objects twice. The release smoke's 14th game (Playlot) loaded for 228 s at 2.6 GiB of storage and the tab crashed. Now `GSCloudConfig.packs_dir()` is `web_packs_dir` (`/tmp/gs_cloud_packs`, in memory) on web, and a pack is rebuilt from the objects at each mount. An empty marker per pack under `built_dir()` stands in for the persisted pack, so the rebuild skips `verify_before_mount` the way a cached pack did. `open()` removes the old persisted `packs/`. The objects themselves are still loaded whole at each start; keeping them out of the mirror needs a page-side store in GameSpice Core's `gs_web.js`.

## One copy: the built pack

A mount copies its objects into one `.pck` ([mounting](mounting.md)). Keeping both stored each map twice: 1.95 GiB for 707.7 MiB of map art. Since API 57, on desktop, mobile and servers (`GSCloudConfig.packs_persisted()`), the pack becomes the only copy (`gs_cloud_store_packed.gd`):

1. After a mount, and at `open()` for packs an older build left, a worker thread reads the pack's directory and hashes every file in it. Only packs an inventory record owns count.
2. `<pack>.pck.objects` records hash, offset and size of each. It counts only while the pack has the size written there.
3. Object files whose hash is in it are deleted. A stop in between loses nothing; the next `open()` finishes it.

`has()`, `read()`, `size_of()` and the index treat a packed object as held. **Open one with `file_for(sha)`, never `path_for(sha)`**: it writes the object out of the pack (hash checked) when there is no file. Deleting or evicting an object removes its pack too, after writing out what other content still needs. A pack that is some object's only copy is never pruned as a spare, and `verify_all()` re-hashes it.

A hosted solo game is two processes on one cache: a builder holds `<pack>.<pid>.part`, a deleter holds `packs/deleting`, and each marks before it looks, so no source vanishes during a build. Two processes that mount different file sets of the same content still make two packs.

## Platform notes

| | |
| --- | --- |
| **Web filesystem** | `user://` is an IndexedDB mirror. `GSWeb.sync_filesystem()` is called after every committed object, not once at the end: a tab closed mid-download must keep what finished. |
| **Web quota** | `GSCloudStore._resolve_limit()` awaits `navigator.storage.estimate()` and uses `web_quota_fraction` of it (`0` takes no share: only `cache_bytes`, `0` there being unlimited, and the measured free space limit a download; `GSCloudStore.web_limit`). An unavailable estimate falls back to the configured ceiling; never assume unlimited. | That ceiling only decides what to evict: when eviction cannot meet it, `GSCloudDownloader.sync` re-measures `free_bytes()` (quota minus usage) and refuses only when that is below what is still to download; an unmeasurable estimate means try anyway.
| **Web CORS** | Every fetch is subject to it and `fetch()` will not say why it failed. A content host must send `Access-Control-Allow-Origin`, `Access-Control-Allow-Headers: Range`, and `Access-Control-Expose-Headers: Content-Length, Content-Range, Accept-Ranges, ETag`. Without `Range`, resume is impossible; without the exposed headers, undetectable. Same-origin content avoids all of it. |
| **No threads on web** | Hashing goes through `GSHashJob` on a `GSScheduler`, sliced against a frame budget when there is no worker. |
| **Mobile** | `mobile_cache_bytes` (1 GiB) replaces `cache_bytes` (4 GiB). Filling a phone's storage gets the app killed. |
| **Dedicated server** | Set `cache_bytes` to 0 (unlimited) or a size of its own. A server mounts every map in its rotation and a mounted object is referenced, so it can never be evicted: past the 4 GiB desktop default the next map is refused ("the content cache is full and everything in it is in use") on a disk with gigabytes free. GameSpice Server Deploy does this for you (`cache_bytes` in `cfg/server/server.yml`, default 0). |

**Eviction order and stale refs.** `add_refs` records the keys this session mounted; the index also persists refs from earlier sessions that nothing has mounted now. Eviction takes unreferenced objects first (least recently used), then objects whose only refs are from an earlier session (other maps' art), and never pinned objects or ones this page holds. `make_room(incoming)` (API 34) runs that order until the browser's measured free space covers `incoming` and returns `{fits, free, freed}`; the downloader calls it before refusing a download the ceiling rejects.

**A quota refusal says what to change.** `prune` fails with `CODE_QUOTA` and a detail naming the bytes freed and needed, the referenced objects and bytes, the limit and the key that sets it (`cache_bytes`, or `mobile_cache_bytes` on a phone, with its `GS_CLOUD_*` variable and `--cloud-*` argument), the disk free at `cache_dir`, and `GSCloudConfig.limit_hint` when the host set one (where its own operators change it). `describe()` (the `client ready` line and `cloud_status`) carries `disk_free` too (API 31).

## Inventory, pins and deletion

The object store knows hashes, not packs, so `inventory.json` (`GSCloudPackBook`) beside the index records which hashes each `id@version` needs, its kind (`game`, `map`, `weapon`, `workshop`), game, last use and pin. `store.inventory()` lists it with `bytes` (shared objects count in each pack), `last_used`, `pinned` and `platform`. `set_pinned(id, bool)` and `set_game_pinned(game, bool)` protect packs from `prune`; on the web a pin also asks the browser for persistent storage. `delete(id, version = "")` frees only objects no other record needs and refuses a pack mounted in this process with `CODE_STATE` (restart first). `quota_report()` returns `free`, `quota`, `usage` and `quota_cause` (`partitioned`, `near-full`, `unreadable` or empty), which the downloader uses in its "not enough room" message. The account site lists what every client holds (`/dashboard/downloaded-content`); `GSCloudInventoryReport.body(store.inventory(), ack)` builds the report it takes (`PUT /api/app/v1/content-inventory`, tRPC `clientContent.report`) and `apply_pending(store, pending)` carries out the delete, pin and unpin actions it answers with, never forcing a delete and acknowledging only a refusal a restart will not cure (an unknown pack). A delete refused because the pack is mounted is also kept in `inventory_deferred.json` (API 53): the next `open()` carries it out before anything mounts and the next report acknowledges it, so a removal made in the account manager takes effect even for the current game's content. The bridge's `sync` op does both in one round trip for the web shell. Its reply also carries `client` (API 53), a random id made once per store by `GSCloudInventoryReport.client_id` and kept in `<cache_dir>.client_id`, outside the cache so clearing downloads keeps it: the site files each browser's rows under it. An embedding page reaches all of this through `GSCloudInventoryBridge` ([web shell](../../gs-server-deploy/docs/web-inventory-bridge.md)).

## Scopes, quota and keep-after-restart

A pack record carries the scopes that use it (`global`, `game:<slug>`, `server:<id>`) with a last-use stamp each, and an `ephemeral` flag. `GSCloudScopeQuota.make_room(store, scope, quota, incoming, protect)` frees the scope's oldest packs until `incoming` fits under `quota` (0 is unlimited); pinned packs, packs mounted or held in this process and anything in `protect` are never evicted. Dropping a pack only removes that scope's claim, and the files go when no scope needs them. When nothing more can go it returns `CODE_QUOTA` with a player message and a context of `needed`, `limit`, `pinned_bytes`, `in_use_bytes` and the actions a menu can offer. `GSCloudSettingsResolver` answers what applies (six layers, the first that sets a field wins) and `GSBytes` parses sizes in either spelling. With keep-after-restart off, `record_pack(manifest, scopes, false)` marks content ephemeral and `open()` sweeps it before anything loads (`GSCloudConfig.sweep_ephemeral_on_open`); `keep_ephemeral()` keeps what is there. `max_pinned_games` and `inventory_max_packs` are settings (0 is unlimited).
