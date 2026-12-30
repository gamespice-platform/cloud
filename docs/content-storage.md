<p align="right"><a href="README.md">← Back to docs</a></p>

# Content storage: download settings, quotas and the user dashboard

Status: **design, not built** (2026-11-28). Owner request: lazy loading stays the default; add "download everything in the background", "keep downloads after restart" (on by default), and a quota per game or server (MB/GB/TB) that evicts the oldest content first. Settings have global defaults plus per-game and per-server overrides, work in the web client and native, and are kept per account on TMC (the back end) and edited on GameSpice (the front end), in a new user dashboard.

This document is the contract for the work. The Nightly tasks `content-storage-p1` to `content-storage-p7` implement it.

## What exists today

Most of the machinery is already here. The redesign adds a **settings layer and scoping** on top of it; it does not replace the store.

| Piece | Where | What it already does |
| --- | --- | --- |
| Content-addressed store | gs-cloud `GSCloudStore` ([store.md](store.md)) | Objects by SHA-256, verified once in `commit_partial`, index rebuilt from disk, one global ceiling (`cache_bytes` 4 GiB desktop, `mobile_cache_bytes` 1 GiB, web `web_quota_fraction` 0.6 of `navigator.storage.estimate()`, 0 = unlimited) |
| LRU eviction | `gs_cloud_store_eviction.gd` | Unreferenced first, then stale-session refs, oldest `used` first; never pinned or held-now objects; `make_room(incoming)`; `CODE_QUOTA` message names the key to change |
| Pack inventory and pins | `GSCloudPackBook` (`inventory.json`) | Per `id@version`: kind (`game`/`map`/`weapon`/`workshop`), game, hashes, last use, pin; `set_pinned`, `set_game_pinned`, `delete`, `clear_unpinned`, `quota_report` |
| Lazy maps | game-fatal-contact `game/fc_maps.gd` (`mount_delivered`), gs-map `GSMapLoader.ensure_content`, `ensure_groups_at(path, ["map-<id>"])` | A map pack (or its `map-<id>` group) is fetched on a map change |
| Server-chosen timing | gs-server-deploy `metadata: maps_delivery: lazy / server / client` (gs-server-deploy `docs/configuration.md`) | Per game: fetch on change, mount on the server first, or send to every client before load |
| Prefetch | `GSCloudClient.prefetch` (`gs_cloud_client_prefetch.gd`) | Downloads a server's packs before connecting without mounting; `prefetch_max_bytes` 256 MiB, `prefetch_max_packs` 8, off on web (`prefetch_on_web`) |
| Bandwidth | `throttle_bytes_per_sec` (global, 0 = off) | One global throttle; no per-job cap, no pause during play |
| Metered policy, per-device overrides | `GSCloudWorkshopDevice` (`device.json`), `workshop_metered` ask/`workshop_ask_over_bytes` | Device-only toggles for Workshop packs |
| Clear downloads | gs-server-deploy shell, "Clear downloaded content..." (gs-server-deploy `docs/web-client.md`) | Writes a pending flag, restarts, clears before anything mounts |
| Web persistence | gs-core `GSWeb.sync_filesystem`, `navigator.storage.persist()` on pin, `GSCloudAddonSet.persisted` | `user://` is Emscripten IDBFS, fully resident in tab memory (measured, P7); flushed after each committed object; partials live in MEMFS `/tmp` |
| Account inventory | website-city (TMC) `ClientContent`, `PUT /api/app/v1/content-inventory`, tRPC `clientContent`, `/dashboard/downloaded-content`; gs-cloud `GSCloudInventoryReport` / `GSCloudInventoryBridge` | Every device and the browser report what they hold; the site queues delete/pin/unpin/clearAll; clients apply and ack |
| Settings framework | gs-settings `GSSettingsManager` | Declared, validated settings, scopes `DEVICE` / `ACCOUNT` / `SERVER_CLAMPED`, file and memory stores, auto-built settings panel from `GSConfig`; account store left to the host |
| Per-app settings on TMC | website-city `AppSettingsExtra` (section + version + JSON, 409 on stale write, audit `AppSettingsEvent`) | The place for a game developer's defaults |
| Member pages | website-gs `/account` (name, avatar, points, sign-out), `/account/avatar` (studio), `/games/<slug>/avatar`, `/workshop/mine`; TMC member API through `/api/me/<what>` (four writes + workshop actions, CSRF + same origin) | No storage, no settings, no single dashboard |
| Desktop app | tmc-app (GameSpice App, Tauri) | Launches the native shell with the cache flags; reports through the device token; no storage UI of its own |

Gaps, in short: one global ceiling only; no per-game or per-server quota; no "download everything" policy beyond the capped prefetch; no "do not keep after restart"; settings are config keys and env vars, not player settings; nothing is synced per account; the GameSpice site has no dashboard; `GSCloudPackBook.MAX_PINNED_GAMES` (64) and the inventory API's 2000-pack body are hard caps.

## Settings model

One document type, `content-settings/1`, resolved per **scope**:

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `policy` | `lazy` \| `on_join` \| `background` | `lazy` | When content is fetched (see Policies) |
| `keep_after_restart` | bool | `true` | Off: what this scope downloaded is deleted at the next start |
| `quota_bytes` | int bytes, `0` = unlimited | `0` (per game/server); global from the platform table below | Most this scope may hold; LRU-evicted past it |
| `background_bytes_per_sec` | int, `0` = unlimited | `0` | Cap for `background` and `on_join` downloads only; never slows a download the game is waiting on |
| `background_while_playing` | `pause` \| `throttle` \| `full` | `pause` | What a background job does while a match is live |
| `metered` | `ask` \| `never` \| `always` | `ask` | Background downloads on a metered connection (reuses `workshop_metered` semantics) |

A field that is absent in a layer **inherits**; it is never "default". That is what makes overrides partial: a per-server override that only sets `quota_bytes` keeps the game's policy.

### Scopes and precedence

Scopes: `global`, `game:<app slug>`, `server:<server id>` (TMC server id; a LAN or unlisted server uses `server:addr:<host:port>`, local only).

Effective value of a field for a pack used by game G on server S, first layer that sets it wins:

1. **Player, per server** (`server:S`)
2. **Player, per game** (`game:G`)
3. **Player, global**
4. **Server operator hint** (`client_content:` in the server's `server.yml`, sent in the handshake)
5. **Game developer default** (TMC `AppSettingsExtra` section `content`, shipped in the pack manifest's metadata as a fallback)
6. **Platform default** (this addon's `GSCloudConfig`, per platform)

Hard constraints sit outside the layers and always apply:

- **Required content is required.** A pack the server lists in `dependencies` / `server_dependencies` (`maps_delivery: client`/`server`) downloads whatever the policy says; a player cannot opt out of joining requirements, only not join.
- **An operator hint can only ask for less traffic on the client than the game default, never more.** A server cannot push `background` onto players (that would let any server spend players' bandwidth); it can recommend `lazy` or `on_join`, and the UI shows "recommended by this server". This mirrors gs-settings' rule that a server clamps but never reads.
- **The global quota is the physical ceiling.** Per-scope quotas are carved out of it; the sum may exceed it (they are limits, not reservations).

Platform defaults (layer 6), all configurable, `0` = unlimited:

| Platform | Global `quota_bytes` | `background_bytes_per_sec` | Notes |
| --- | --- | --- | --- |
| Desktop native | 4 GiB (today's `cache_bytes`) | 0 | |
| Mobile | 1 GiB (`mobile_cache_bytes`) | 0, metered `ask` | |
| Web | `web_quota_fraction` 0.6 of the browser estimate | 0 | See the web backend note on RAM |
| Dedicated server | 0 (unlimited) | n/a | Unchanged: gs-server-deploy `TMC_CACHE_BYTES` |

Existing config keys stay the layer-6 source and keep their env/CLI forms (`GS_CLOUD_CACHE_BYTES`, `--cloud-cache-bytes`); a launch flag still wins over everything for operators and tests, and the `client ready` line says which layer set each value.

### Units

Sizes are stored as integer bytes. Input accepts `500MB`, `2GB`, `1.5TB` and `512MiB`/`2GiB`/`1TiB`, plus a bare byte count; one parser in gs-core (`GSBytes.parse`, beside `GSPaths.format_bytes`) and one in website-city (`src/types/bytes.ts`) with the same test table. Anything unparseable or negative is refused with a message naming the field, never clamped. Display uses `GSPaths.format_bytes` (binary units) everywhere so the dashboard and the game show the same number.

## Policies

| Policy | Fetches | When | Evicts to make room |
| --- | --- | --- | --- |
| `lazy` (default) | What the next scene needs: the game pack, then a map pack or `map-<id>` group on a map change | On demand | Yes, LRU within the scope, then globally |
| `on_join` | Everything the server lists (rotation, collections expanded) before connecting | Before join, under the loading cover with one bar (`begin_job` / `job_register` / `job_download`) | Yes, but never evicts another pack of the same join |
| `background` | Everything the game or server offers (server map list, the game's collections, subscribed Workshop packs for that game) | After the session is up and idle; paused or throttled during live play | **No.** It stops at the scope quota with a notice ("Fatal Contact: 2.1 of 2.0 GB used, 14 maps not downloaded. Raise the limit or pin less.") instead of churning its own content |

**Pin** is not a policy; it is a per-pack or per-game flag (existing `set_pinned` / `set_game_pinned`) that means "never evict, always keep after restart". A pin on a pack not yet downloaded queues it on the background job.

**Background job rules.** One job per process (`GSCloudBackgroundJob`), a queue ordered by: content the current server lists, then the current game, then other games with `background`. It uses the existing downloader pool with its own byte budget (token bucket at `background_bytes_per_sec`) and lowest priority, yields the pool to any on-demand download at once, honours `background_while_playing` from the game's live-play signal (the shell already knows: "content fetch during live play"), and on web downloads but never mounts (mounting costs main-thread time; mounting stays lazy). It resumes after a restart from the queue it rebuilds, never from a saved list of URLs.

## Keep after restart

`keep_after_restart: false` on a scope marks every pack downloaded under it `ephemeral` in the pack book. At the next start, before anything mounts (the same slot as the shell's `clear_pending()`), `sweep_ephemeral()` deletes ephemeral packs that are not pinned, freeing only objects no kept pack needs. No delete happens in the running process: mounted packs cannot be unmounted and Windows cannot delete an open `.pck`.

- Turning it back on clears the flag on packs still present.
- A pin always wins (a pinned pack is kept).
- On web the sweep runs at the next page open; closing a tab cannot be relied on to run code.
- A shared object belongs to every pack that needs it; ephemeral content shared with kept content stays.

## Quota and eviction

**Attribution.** The pack book gains `scopes: {"game:<slug>": last_used, "server:<id>": last_used}` per record, stamped whenever the pack is mounted or downloaded for that scope. A scope's usage is the sum of the bytes of the packs attributed to it (shared objects count in each pack, as `inventory()` already does). A pack used by two servers counts in both.

**Eviction for a scope** runs when a download for that scope would put it over its quota:

1. Candidates: packs attributed to the scope, not pinned, not mounted or in flight in this process (`held_now`), not part of the current join.
2. Order: least recently used **for that scope** first.
3. Evicting drops the pack's claim on that scope. Objects are deleted only when no record and no other scope still needs them; otherwise the scope's usage drops while the bytes stay for the other scope. That is correct: the quota limits what a game or server holds, while the global quota limits the disk.
4. The global ceiling then runs today's order (unreferenced, stale refs, LRU) as before.

**Failing loudly.** If eviction cannot make room because everything left is pinned or in use, the download fails with `CODE_QUOTA` and a player-visible message, not only a log line (the `playlot-map-art-quota-1` lesson): what needs how much, how much is pinned and in use, the scope's limit and where to change it, with buttons **Raise limit**, **Manage storage** (opens the panel on that scope) and **Clear downloaded content**. Required content for a join that cannot fit fails the join with the same message.

**No hard caps.** Every bound is a setting with `0` = unlimited: `MAX_PINNED_GAMES` becomes a config key, and the TMC inventory body limit (2000 packs, 1 MiB) becomes an env var, validated at start-up.

## Storage backends: one interface

`GSCloudStore` stays the only writer of objects. The redesign puts its file access behind `GSCloudStorageBackend` so the web can change without touching the rules:

| Method | Native (`user://gs_cloud`) | Web today (IDBFS `user://`) | Web later (OPFS, P7 recommends) |
| --- | --- | --- | --- |
| `write_partial` / `commit(hash)` | file, rename | MEMFS `/tmp` partial, copy into IDBFS, `syncfs` | OPFS `createSyncAccessHandle` in a worker |
| `has` / `size_of` / `remove` | file ops | file ops + `syncfs` | OPFS |
| `open_for_mount(hash)` | path | path | copy into MEMFS for `load_resource_pack`, drop after |
| `estimate()` | disk free at `cache_dir` | `navigator.storage.estimate()` | same |
| `persist()` | no-op | `navigator.storage.persist()` | same |

**Web RAM (P7, measured 2026-11-28).** Yes: the IDBFS backend keeps every stored byte in tab memory, and a multi-GB cache is a multi-GB tab. Emscripten's IDBFS mirrors IndexedDB into the in-memory filesystem (MEMFS), populates it at start, and `force_fs_sync` only copies changes back to IndexedDB, so the resident copy is never dropped. The bytes sit in the wasm heap and MEMFS buffers, not in the JS heap: `performance.memory` stays at 25-60 MB throughout, so JS-heap gauges miss it. Use `measureUserAgentSpecificMemory` or renderer RSS.

Method: PH, one Chromium (Playwright, persistent profile, headless, SwiftShader), a minimal Godot 4.7.2 web export (single-threaded, the shell's engine) that mimics the store: fetch real fc-dm-maps objects from the dev CDN, write a MEMFS partial with `FileAccess`, commit into `user://gs_cloud/objects/<aa>/<sha256>`, `force_fs_sync` per object. Staged fills of one profile, with a page reload between stages. Unique corpus 2.09 GiB (3553 objects). A first run was discarded: `HTTPRequest.download_file` writes no file on web, so the harness now takes the body from `request_completed` like the real downloader.

| Stored in `user://` | Memory attributed to the page (`measureUserAgentSpecificMemory`) | Renderer RSS after fill, settled (peak) | `estimate().usage` | Fill time (this stage) | Reload to ready with that much already stored |
| --- | --- | --- | --- | --- | --- |
| 0 | 28 MB JS heap | 1.5 GB (empty-page baseline, SwiftShader, noisy 1.3-1.9) | 5 MB | n/a | 4.3 s |
| 257 MB | 332 MB | 2.0 GB (2.1) | 230 MB | 102 s | 6.8 s (at 257) |
| 523 MB | 640 MB | 1.5 GB (2.1) | 472 MB | 61 s | 7.5 s (at 523) |
| 1037 MB | 1233 MB | 1.9 GB (2.2) | 895 MB | 134 s | 10.3 s (at 1037) |
| 2063 MB | 2370 MB | 3.2 GB (3.7) | 1654 MB | 237 s | not measured at 2 GB (next reload) |

The page-attributed memory is about 1.15x the stored bytes at every size (the figure to trust); renderer RSS is noisy at the low end but is +1.7 GB over baseline at 2 GB. Reload to ready grows about 3 s per 500 MB because start-up reads the whole store into MEMFS. `estimate().usage` is below the stored bytes (IndexedDB compression and accounting) and never showed pressure. Quota was about 10 GB (best-effort bucket, `persisted()` false, `persist()` not granted in headless), no `QuotaExceededError`, no sync failures and no eviction up to 2 GB. A quota-override run (`Storage.overrideQuotaForOrigin`, 512 MB) was inconclusive: the override reported `usage` 0 and the fill crawled without surfacing an error before I stopped it, so eviction at the quota edge is still unmeasured. Cache that matters must be pinned with `persist()`; without it the browser may drop the whole origin's storage under pressure, not individual objects.

Mounted packs cost more: the mounter builds a per-pack `.pck` into `user://gs_cloud/packs`, so a mounted pack is held twice (objects plus the built pack), in MEMFS and in IndexedDB. Budget about 2.3x the pack size for packs that are mounted, not measured here.

OPFS comparison (same corpus, a dedicated worker with `createSyncAccessHandle`, 1 GB written): page-attributed memory 2 MB, renderer RSS 540-600 MB (about baseline), `usage` 1025 MB, 1074 MB in 162 s, a 120 MB random read-back in 0.7 s. Memory is flat in the stored size; reload cost does not grow with the cache.

**OPFS and the Godot web export.** Availability: `navigator.storage.getDirectory()` and `createWritable` exist on the main thread; `createSyncAccessHandle` exists only in dedicated workers (`mainThreadSyncHandle` false). The shell ships a single-threaded engine (`thread_support=false`) with a threaded twin `index-mt` used only under `crossOriginIsolated` and `SharedArrayBuffer`. `Atomics.wait` throws on the main thread, so the engine's main thread cannot block on a worker, with or without COOP/COEP. Consequence: an OPFS backend must be asynchronous from Godot's side (a JavaScriptBridge callback/promise bridge to a worker that owns the handles), it cannot sit behind a synchronous file API. COOP/COEP is needed only for the threaded twin and does not gate OPFS. Godot has no OPFS file system and `load_resource_pack` reads only the engine's virtual file system, so a pack must be staged into MEMFS (or fetched as bytes) at mount time and dropped after.

**Recommendation.** Keep IDBFS for small caches and put OPFS (worker, async) behind `GSCloudStorageBackend` for web. Until it lands, the web default scope quota stays at about 512 MB (cache of 1-2 GB measured as workable but costing 1.2-2.4 GB of tab memory and 3-10 s extra start), the dashboard says "browser storage, held in memory while the game runs", and `MAX_PINNED_GAMES` on web counts mounted-pack doubling.

**Interface changes P1 needs for OPFS.** Make the web-relevant methods awaitable, and keep metadata off the file system:

- `has` and `size_of` answer from the in-memory index, never from a file probe; the index loads once at start (a JSON file in IDBFS stays fine, it is small).
- `commit(hash)`, `remove(hash)` and `open_for_mount(hash)` are coroutines (`await`); native backends return immediately.
- `write_partial` takes a chunk sink instead of a path: the downloader streams chunks to the backend; OPFS appends through the worker; MEMFS/native keep the file.
- `open_for_mount(hash)` returns a staged readable path (MEMFS copy on web) plus a `release()`, so `load_resource_pack` and `path_for` consumers (mounter, warm, addon_set, overlay, eviction) do not assume the object path exists on disk.
- `estimate()` and `persist()` unchanged.

## Sync with the account (TMC back end)

The player's layers 1 to 3 live on TMC, so they follow the account between the desktop app, the browser and other devices.

- **Model** (website-city): `UserContentSettings { userId, scopeKind (global|game|server), scopeId, platform (all|desktop|web|mobile), value Json, version Int, updatedAt }`, unique on `(userId, scopeKind, scopeId, platform)`, validated against the `content-settings/1` schema in `src/types/client-content/settings.ts`, stale write = 409 like `AppSettingsExtra`.
- **Per platform.** Policy and keep-after-restart default to `platform: all`. Quotas default per platform class (a 500 GB desktop limit must not become a phone's limit): the editor writes the current device's class unless the player picks "all devices". A device-only override (`device.json`, like the Workshop's) still beats the account for that machine, for the cases where one PC differs.
- **Routes.** App: `GET/PUT /api/app/v1/content-settings` (device token, same shape as `content-inventory`). Site: tRPC `contentSettings.list/set/reset`. GameSpice: new hotspot member routes `me/content-settings` and `me/content-inventory`, forwarded by website-gs `/api/me/content-settings` and `/api/me/content-inventory` with the existing CSRF and same-origin checks. Game developer defaults: `AppSettingsExtra` section `content` (owner-editable in the app's settings page).
- **Client.** gs-cloud fetches on sign-in and on the inventory relay's round trip (the web bridge's `sync` op gains `settings`), caches the last good document at `user://gs_cloud/content-settings.json`, and works from it offline or signed out. Signed out, layers 1 to 3 are device-local only. Conflicts: last writer by `version`; the client never merges silently, it re-reads on 409.
- **Inventory report** gains per-pack `scopes` and per-scope `{used, quota}` so the dashboard can draw usage without a client online.

## Security

- Settings carry numbers, enums and ids only; **never paths or URLs**. Scope ids are validated (`[a-z0-9-]` slugs, numeric server ids, `host:port`), bounded in length, and unknown fields are kept but ignored.
- Every object is still verified by hash in `commit_partial` and manifests by signature (`require_signed_manifests`, [trust.md](trust.md)); the background job uses the same downloader, so nothing new reaches `objects/`.
- Server hints are bounded and only allowed to reduce client traffic (see precedence); a hint can never name content outside what the server already lists.
- Remote actions from the dashboard (delete, pin, clear, settings) keep today's rules: never force-delete a mounted pack, acknowledge only refusals a restart will not cure.
- Writes from website-gs need the member session, CSRF and same origin; the device token path needs the token's own user.

## Telemetry

Counters, not traces, reported with the inventory round trip (every 5 minutes on web, on sync for the app) and to gs-telemetry when it is present: bytes downloaded per scope and policy, cache hits/misses at mount, evictions (count, bytes, reason: scope/global/ephemeral), quota refusals (scope, needed, free), background job progress and pauses, time from map vote to mount. No per-frame work; counters are incremented at download, mount and eviction events only.

## The user dashboard (GameSpice front end)

website-gs `/account` becomes the dashboard; TMC keeps password, email, two-factor and deletion. Data comes only from TMC's member API, as today.

| Section | Route | Contents | Source |
| --- | --- | --- | --- |
| Overview | `/account` | Name, avatar thumbnail, points per pool, recent games, storage summary per device, sign-out | `me`, `me/points`, `me/content-inventory` |
| Profile | `/account/profile` | Display name, bio, links (read from TMC; edits that TMC opens to hotspots) | `me/profile` (needs a TMC route) |
| Avatar | `/account/avatar` | The existing studio; per-game avatars (`/games/<slug>/avatar`) listed here | unchanged |
| Workshop | `/account/workshop` | Subscriptions (subscribe/pause/scope, today's `/workshop/mine`), my uploads, collections | `subscriptions`, existing workshop actions |
| Downloads & storage | `/account/storage` | Per device (App, Web): total used / quota bar; per game and per server rows with used, quota, policy, keep-after-restart, last used; actions Pin, Unpin, Clear, Delete; editable defaults (global) with per-game and per-server overrides, "inherits from ..." shown on every field | `me/content-inventory`, `me/content-settings` |
| Settings | `/account/settings` | Language, timezone, notifications (TMC `UserSettings`), synced game settings (gs-settings `ACCOUNT` scope) | `me/settings` (needs a TMC route) |
| Security | link | TMC `/account/security` | TMC |

In the games (gs-server-deploy shell and the desktop app) the same storage page exists in-game as **Settings > Downloads**: built from a `GSConfig` by gs-ui like every other settings panel, plus the per-game/per-server table, so it works offline and on servers without a site session. The website-city `/dashboard/downloaded-content` page stays as TMC's own and reuses the same pure code.

## Phases

| Phase | Repos | Size | What | Reuses |
| --- | --- | --- | --- | --- |
| P1 settings + quota core | gs-cloud, gs-core | M | `content-settings/1` schema and resolver (6 layers, inherit, constraints), `GSBytes.parse`, pack-book `scopes` + `ephemeral`, per-scope quota and LRU, `sweep_ephemeral`, loud `CODE_QUOTA` detail with scope, config keys for former caps | store, eviction, pack book, gs-settings defs |
| P2 background job | gs-cloud | M | `GSCloudBackgroundJob`: queue, token-bucket cap, pause/throttle in play, metered, stop-at-quota notice, `on_join` through the one-bar job; web downloads without mounting | prefetch, downloader pool, job progress |
| P3 back end | website-city | M | `UserContentSettings` + schema, app/tRPC/hotspot routes, inventory `scopes` + per-scope usage, `AppSettingsExtra` section `content`, inventory env limits; **owner deploy** (prisma push) | `ClientContent`, `AppSettingsExtra`, relay |
| P4 client sync + shell UI | gs-cloud, gs-server-deploy | M | settings fetch/cache/offline, bridge `sync` gains settings, handshake `client_content` hints from `server.yml`, scope ids passed into `acquire`/`ensure`, in-game Settings > Downloads with quota message actions | inventory bridge/report, clear-pending, gs-ui panels |
| P5 dashboard | website-gs (+ tmc-global if shared UI) | L | Dashboard IA above, storage page, settings page, member proxy routes, nine languages, `docs/content-storage.md` there | `/account`, avatar studio, workshop actions, member fetch |
| P6 games + app | game-fatal-contact, game-playlot, game-airdrift, tmc-app | S | Pass scope (game slug, server id) from `fc_maps.gd` / map loaders; developer defaults in `game.yml`; GameSpice App links its settings to the shell page | `maps_delivery` |
| P7 web backend study | gs-cloud, gs-core | S study (M if OPFS goes ahead) | Study done (see Web RAM): IDBFS holds every byte in tab memory; OPFS worker backend is the follow-up behind `GSCloudStorageBackend` (M) | `GSWeb` |

Order: P1 then P2 and P3 in parallel, then P4, then P5 and P6; P7 any time (one browser, staging only).

## Background job (P2, API 40)

`GSCloudBackgroundJob` (`addons/gs_cloud/background/`) downloads a game's or server's packs without mounting them. It is a Node: `setup(client, resolver)`, then `await run(entries)` with `entries = [{scope, game, server, rank, packs: [{id, version, required}]}]`. Rank 0 is the server, 1 the current game, 2 other games.

| Rule | How |
| --- | --- |
| Policy | `should_fetch` per pack; `lazy` fetches only `required`, `on_join` only with `moment = "join"`, `background` always. Required packs bypass the gate. |
| Cap | `background_bytes_per_sec` through `GSCloudTokenBucket` (0 = unlimited); the job sets `GSCloudDownloader.rate_fn`, awaited per file, which also does the pause and pacing. |
| Play | `set_playing(bool)`; `pause` holds at the next file, `throttle` caps at `play_rate`, `full` ignores play. |
| On-demand first | the job holds while the downloader pool runs workers it did not start. |
| Metered | `never` or a "no" stops the run (`metered`); `ask` emits `metered_question(bytes)`, stops (`metered_ask`); call `answer_metered(bool)` and `run` again. |
| Quota | `make_room`; `background` never evicts, `on_join` may but not what its own run fetched. A refusal stops that scope with `quota_stopped(scope, notice, error, not_downloaded)`; the error is `CODE_QUOTA` with the three menu actions. |
| Resume | every `run` rebuilds the queue; held packs cost nothing and partials resume by range. |

For the Downloads panel (P4): signals `progress(snapshot)`, `pack_done(key)`, `pack_failed(key, error)`, `quota_stopped`, `metered_question`, `finished(summary)`; `snapshot()` returns `{state, reason, current, current_done_bytes, done_bytes, packs_done, packs_total, rate}`; `cancel()`. One job runs per process.

Web: nothing blocks the main thread (per-file awaits, chunked writes) and every store call is awaited, so an OPFS backend (P7) can replace IDBFS without touching the job. Because IDBFS keeps all bytes in tab memory (about 1.15x), the web default quota should be about 512 MB; that default is set by the caller (P7), not here.

## Tests

- **gs-cloud headless selftests** (via hv, PH): resolver precedence table (every layer, inherit, constraint cases, server hint asking for more refused), units parser table, scope quota LRU with shared objects across two scopes, pinned/in-use never evicted, `CODE_QUOTA` detail text, ephemeral sweep across a simulated restart, background job stop-at-quota and yield-to-on-demand, offline settings cache.
- **gs-server-deploy**: handshake hint parsing and bounds, panel smoke headless.
- **website-city / website-gs**: node:test for the pure settings schema, merge and byte parser (shared table), route validation; checks through `phcheck-site` on PH, never the heavy lane here.
- **Browser** (Playwright, staging01 or PH only, one browser, never on this box): dashboard storage page actions against dev; web shell persistence across reload with keep on/off; IDBFS RAM measurement (P7).

## Performance

Nothing runs per frame. Resolution is per download or mount event and cached per scope until settings change; eviction sorts the index only when a quota is crossed; the background job's token bucket ticks on the downloader's existing progress callbacks; telemetry counters increment at events. Hashing already runs sliced through `GSHashJob`. No Rust unless a profile shows the index (JSON, rewritten at sync/mount/prune) or the eviction sort mattering at large object counts; measure at 100k objects in P1 before deciding.

## Open questions (recommended default in bold)

1. Units: SI (`GB` = 10^9) or binary? **Accept both spellings, store bytes, display binary (GiB) like the rest of the platform.**
2. Should quotas sync across devices? **Per platform class (desktop/web/mobile), with a device-only override.**
3. Can a server operator force `on_join`? **No; only via required dependencies, and hints may only lower client traffic.**
4. Does `background` also cover subscribed Workshop packs? **Yes, for the game in scope, under the same quota.**
5. OPFS for web now or after measuring? **Resolved by P7: measured, IDBFS costs about 1.15x stored bytes in tab memory, OPFS worker is flat; build the OPFS backend as a follow-up and keep the web default quota small until then.**
