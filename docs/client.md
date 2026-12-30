<p align="right"><a href="README.md">← Back to docs</a></p>

# GSCloudClient

## The registry name

`GSCloudClient` publishes itself in `GSRegistry` under `SERVICE` (`gs_cloud_client`, also GameSpice Core's `GSContent.SERVICE`), and that one line is load-bearing for addons that deliberately do not import this one:

| Who | For what | Without the registration |
| --- | --- | --- |
| GameSpice Server's `GSClientLink` | downloading a game's content | a client can never fetch anything |
| GameSpice Server's `GSGameManager` | releasing the previous game's content | content is never released on a map change |
| GameSpice Server's `GSBuiltinCommands` | the `content` console command | reports nothing |
| GameSpice User Avatar's `GSAvatarCatalogue` | a cosmetic's content id to a path | cloud-delivered cosmetics are unreachable |
| GameSpice Map's `GSMapLoader` / `GSMapSyncClient` | a map by id and version | delivered maps cannot load |

All are duck-typed and look under the same name, and **none of them errors when it is absent**, because each treats an absent cloud as "this deployment ships its content in the build", which is a legitimate configuration and therefore indistinguishable from the bug.

It registers in `_ready`, not in `start()`: `start()` awaits (the browser reports its storage quota asynchronously), and a consumer resolving the service in between would get null from a client about to work. Nothing found this way has to be started; `acquire()` starts itself.

## acquire and ensure

Two ways to name content:

- **`acquire(manifest_url, groups)`** is the URL form, used by GameSpice Server: an operator wrote the URL in a game's configuration.
- **`ensure(content_id, version)` and `is_mounted(content_id, version)`** are the id form, used by GameSpice Map: a catalogue of two hundred maps should not repeat the CDN hostname two hundred times. `ensure` resolves a manifest URL from `manifest_url_template` against `local_search_dirs` first and `http_base_urls` second, tries each in order, and **checks that the manifest it gets back agrees about its own id and version** before mounting anything: a mirror serving the wrong document would otherwise mount somebody else's content under the id the caller asked for.

Load-bearing details:

- **A local manifest is read, not requested.** `HTTPRequest` cannot fetch `res://` or `user://`, so a deployment serving content off the disk could reach every object and not the one document naming them.
- **A scheme-less string is not automatically a path.** A page served from its content's origin (the one CORS-free browser configuration) uses a root-relative URL like `/content/x/1.0.0/manifest.json`. So the three file schemes are local outright, anything else with a scheme is not, and a bare path is local only if the file is actually there.
- **A published directory holds the manifest and its objects**, so `ensure` adopts the directory a local manifest came from into the local source.

**Groups are fetched and mounted, then topped up.** `groups` selects the files of those download groups beside every ungrouped file (docs/publishing.md); `"*"` (`GSCloudFile.ALL_GROUPS`) selects every group, which is what a server or solo host that may load any map asks for. Asking again with another group fetches and mounts only the difference (docs/mounting.md). A game that knows its own root but not the id and version it was published as calls `ensure_groups_at(path, groups)`, typically `["map-<id>"]` on a map change; it finds the acquired content holding `path` and tops it up, and answers `""` when nothing acquired holds it, which is the run-from-source case where every file is already on disk.

`download_manifest()` and `resolve_manifest()` are the download-without-mount halves `ensure()` is built from; the addon-pack path uses them because an addon pack must never also be mounted at its own content prefix.

A failed sync says why: `GSCloudDownloader` keeps the first required file's failure in the summary's detail, while the summary's code stays `CODE_NETWORK` regardless, because callers branch on codes.

## Dependencies: a shared store is its own content

A manifest may list `dependencies` (`[{"id", "version"}]`, API level 15, signed with the rest of the payload; `GSCloudPublisher.dependencies`, CLI `--depends id@version`). `acquire_manifest` acquires each one through `ensure` before it downloads the pack itself: a dependency already mounted returns at once, and one whose files are already in the store downloads nothing, so a client pays for a shared store once however many packs name it. A pack that fails to get its dependency is refused with the dependency's key in the message and mounts nothing.

- **The version is exact**, because a mounted pack never unmounts and content mounts at `res://<mount_root>/<id>/<version>/`. A store that grows is published as a new version holding the old files too (same hashes, so a client downloads only the difference) and a pack built later names the newer one; an older pack keeps working against the older mount. `dependency_prefix(id, version)` says where a dependency is mounted, "" when it is not.
- **Loops and depth.** A chain deeper than four, or a pack reached again while its own dependencies are being acquired, is refused with `CODE_INVALID`: joining the acquisition already running would wait for itself. At most eight dependencies per manifest, 128 when the manifest has no files of its own ([collections](collections.md)).
- **An older build ignores the field** and mounts the pack without the dependency, so the content that needs it fails to find its files; the pack's `requires.json` is the place to say it needs this API level.
- `examples/dependency_demo.tscn` covers it.

## Compiling a pack's scripts before its scene loads

Without threads (a browser), `load()` of a delivered scene compiles its whole script closure in one frame: game-fatal-contact's main scene was 5.4 s, about 550 scripts, most of them addon classes the pack's scripts name. `warm_content(tree, keys)` compiles them first through `GSCloudSliceLoader`, a slice per frame: the addon classes the pack's sources name (`named_class_scripts`, a word scan of the code with comments and string literals blanked by `code_only`; exported scripts report no dependencies), then the pack's own scripts. Keep the returned loader until the scene's `load()` is done, because its `loaded` array is what keeps the cache from dropping them. `GSClientLink` calls it before every delivered scene; it returns at once where there are threads. What it cannot split is one script's own compile (the FC client script, 2600 lines, about 0.6 s).

## Overall progress of a many-pack job (API 18)

`GSCloudClient.job_progress_changed(snapshot)` carries one `GSCloudJobProgress` snapshot for everything a dependency chain or a workshop sync downloads: `fraction`, `done_bytes` / `total_bytes`, `done_packs` / `total_packs`, `bytes_per_sec`, `eta_sec` (-1 unknown). Totals come from the planned manifests before the first byte moves. Values are set, never added (monotonic, clamped to the pack total), so a retry or a resume is never counted twice; `examples/job_progress_selftest.tscn` covers it.

## One bar for a whole launch

A caller that fetches several packs (the shell's solo launch) opens one outer job with `begin_job`, registers every pack's missing bytes up front with `job_register(refs)` (or `job_register_manifest`), runs `await job_download()` to fetch everything without mounting, then calls `job_begin_unpack()` and `ensure`s each pack, which now finds everything in the store. The total is fixed before the first byte, the fraction only rises, and the snapshot's `phase` flips from `download` to `unpack` with `unpack_done` / `unpack_total` counting mounts. `read_pack_file(manifest, path)` fetches one file of a pack without mounting it, so a launch can read a game's descriptor before the total is fixed. `GSCloudWorkshop.defer_mount` plans and registers subscribed packs during `sync()` and holds the mounting until `mount_pending()`.

Warm-up is tunable by project settings, all optional: `gs_cloud/warm/budget_msec` (compile time per frame under the cover, default 40), `gs_cloud/warm/blocking_msec` (the longest the cover waits; 0, the default, warms everything first; above 0 the rest is compiled afterwards at `gs_cloud/warm/background_budget_msec` per frame, default 3, and a script used before then compiles at first use as without warming), and `gs_cloud/warm/skip_dirs` (more directory names to skip). Scripts already cached are skipped. The real browser cost is still to be measured (the log's `warm_ms`, `frames`, `deferred`).

**A warm list** (API 32) keeps the cover from waiting on scripts the scene does not need before it opens (on FC about 17% of the 771 it warmed, 2 to 2.5 s of a 13.4 s warm on staging02). A pack ships a text file at its root, named by `gs_cloud/warm/list_file` (default `warm.txt`; "" turns the list off), one script path per line, relative to the pack root (`#` starts a comment, only `.gd` lines count, a path the pack does not hold is looked up under `res://`, for an addon the host ships). `warm_content` then blocks only on the listed scripts, still addon classes first, and leaves the rest to compile at first use (API 41, `gs_cloud/warm/unlisted` = `lazy`, the default): they wait in the loader's `unlisted`, and a game that would rather compile them while idle calls `loader.load_unlisted(tree, budget_msec)` once it is showing. `background` restores the old behaviour, every unlisted script compiled right after the cover drops at `background_budget_msec`, which on the single web thread competed with FC's first seconds. With a list the class prewarm during the download also takes only the classes the list names. A listed script it had not found by scan blocks too. A pack without the file warms everything, as before. The `scripts warmed` line reports `listed` (-1 = no list) and `unlisted`. Make the list with `GSCloudSliceLoader.cached_scripts(root = "res://", GSCloudClient.WARM_SKIP_DIRS)`: call it when the scene becomes playable, in a native run (threads, so nothing was warmed ahead and the cache holds only what the scene loaded), and write the result one path per line. Every game records it the same way with the shared recorder, from the game's root: `hv . scene res://addons/gs_cloud/warm/gs_cloud_warm_record.tscn` prints the list as `WARM_LIST <path>` lines (`--out warm.txt` writes it where the run keeps files; `--scene` picks another scene than game.yml's `client_scene`). Re-record when the game's scripts change: a stale list only moves compiles between the cover and the first frames, it never breaks a load.

The `mounted` line carries where the mount's time went, in msec: `build_ms` (assembling or reusing the pack), `load_ms` (`load_resource_pack`), `check_ms` (the prefix check), `uids_ms` (UID registration) and `index_ms` (the store's references and index).

## Where downloads are kept (desktop)

| Case | Folder |
| --- | --- |
| The player picked one in Settings | that folder (a `gamespice-downloads` subfolder unless it is empty or holds nothing but a store), over either row below |
| Launched by the GameSpice app (it passes `--cloud-cache-dir=<app data>/game-cache`; any absolute disk path from `--cloud-cache-dir`, `GS_CLOUD_CACHE_DIR` or the config file) | that folder |
| Run locally | `user://gs_cloud` |
| A `user://` folder the game set (the shell's `--content-cache off` session cache) | as set, never overridden |
| Web, mobile, a server | unchanged |

- A change takes effect at the next start, which moves the downloads (rename, else copy then delete). A store already there keeps its records (the lists are merged). Another spelling of the current folder (letter case, a link) is not a move.
- The launcher's folder is shared by every game, so moving out of it copies: the originals stay for the others until "Clear game downloads". The same holds for a folder two games picked: each folder lists its users (`.gs_users`), and the originals are deleted only when the mover is the only one. Copying is safe, taking another game's downloads is not.
- A folder left while out of reach ("Use default" or another pick with the drive unplugged) is remembered (`away()`), the player is told, and its downloads are brought over at the first start that finds it.
- Folder missing or not writable, or a move that fails: the old or default folder is used and `storage_notice()` says why. Nothing is deleted.
- The 4 GiB default `cache_bytes` is lifted for these clients, so downloaded maps are not evicted. A limit you set stays. A folder picked outside the launcher's is recorded as a line in `<launcher folder>/elsewhere.txt`, which the app reads so "Clear game downloads" empties it too.
- A menu adds the control with `ui/gs_cloud_location_row.gd` (`build(kit) -> Control`). Check: `examples/location_selftest.tscn`.
