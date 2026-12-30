<p align="right"><a href="README.md">← Back to docs</a></p>

# Mounting

## A mounted resource pack can never be unmounted

There is no `unload_resource_pack`, on any platform, in any version. Once `ProjectSettings.load_resource_pack()` returns, that pack's file table is merged into the virtual filesystem for the life of the process, and the engine does not track which pack contributed which entry, so there is nothing to unwind even in principle.

The brief is "load and unload games while users are connected". The naive implementation (mount game A at `res://game/`, later mount game B at the same paths with `replace_files = true`) is broken in a way that shows up late:

- files that existed in A and not in B **still resolve**, to A's bytes;
- the resource cache may hand back A's instance for a path B also defines;
- nothing errors: the game behaves as a blend of two content sets.

**So gs-cloud never reuses a path.** Content mounts at `res://<mount_root>/<content_id>/<version>/`, with the version in the path. Mounting B cannot shadow A because they do not overlap, and two versions of one content set can be mounted at once.

## Unloading is freeing the nodes

"Unloading" means: tear down the scene tree, release the store's refs so the objects become evictable, and never look at those paths again.

**Tearing down the scene tree is what frees the resources, and nothing else can.** Godot's resource cache holds no reference of its own (a `Resource` registers itself on load and unregisters in its destructor), so a path leaves the cache exactly when the last real reference drops. There is no script-exposed eviction. `GSCloudMounter.purge_resources` therefore reports what is **still referenced**: a leak count, and a real one. Non-zero means the caller did not free its nodes, which is the one thing that breaks re-entering this version later. (It once called `load(path, "", CACHE_MODE_IGNORE)` on every path and counted successes, which returns a new instance and evicts nothing.)

The file-table entries linger: a few kilobytes per mount, against content measured in megabytes. `GSCloudMounter.restart_process()` is the only true unmount; needing it means content is being mounted at colliding paths, which the namespacing exists to prevent.

## A pack says which addon API it needs

A delivered pack carries none of the gs-* addons (the client shell and the server that mount it do), so its scripts compile against this build's addons. A pack written against a newer GameSpice Net than the host has fails to **parse**, mid-load, with "Identifier not declared in the current scope", which reads as a broken pack.

gs-cloud reads the pack's `requires.json` (gs-core's `GSAddonApi`: `{"addons": {"gs_net": 3}}`, written by gs-ci's `package.sh --pack`) **out of the store; since API level 3 it fetches just that file first and refuses before the pack is downloaded**, and checks again between download and mount, and refuses with "This game needs gs-net API level 3 or newer; this client has level 2." as `CODE_VERSION`. Between download and mount, not after: the file is verified like every other object by then, so nothing has to be mounted to read it, and a refusal after a mount would leave the pack's files in the tree for good.

`host_role` is the noun in that sentence (`"build"` unless the host says `"server"` or `"client"`), because gs-cloud mounts the same way on both and the reader needs to know which to update. `addon_api.overrides` is how a test stands in for an older build. A pack whose level is below the host's OLDEST is no longer refused (gs-core API 46): it logs a warning on the `addon_api` channel and mounts. A pack newer than the host is still refused, except in a solo session (`ensure_for_session` with `SESSION_SOLO`, or `session_tag`), where it logs a warning, mounts and runs, and only a real load or parse failure is the error; a server or online session keeps the refusal. `check_requirements(manifest, lenient_newer)` is the call. A pack with no `requires.json` (published before it existed, or from a checkout rather than by gs-ci) is not checked.

A game pack mounted at a prefix carries no global class list, so its own scripts cannot use `class_name`; games reference their files by path. (An addon overlay mounted at the root can add class names: see [addon-packs.md](addon-packs.md#three-engine-facts).)

## A pack can leave files out per side

A manifest entry may carry `"side": "client"` or `"side": "server"` (`GSCloudFile.side`, API level 8; written from the source's `sides.json`, see [publishing.md](publishing.md#a-file-only-one-side-needs-sidesjson)). An entry with no `side` is for both, which is every entry published before the field existed and every file no rule matched.

**The fetcher decides which side it is, never the document.** `GSCloudConfig.side` is `auto`, `client`, `server` or `both`; `auto` is `server` on a headless process and `client` otherwise, and a web build resolves to `client` whatever the setting says (`resolved_side()`), because a browser can only be a client. A host that knows what it is says so: gs-server-deploy's server and its installer set `server`, its client shell sets `client` (so a suite running the shell headless fetches what a player fetches) and `both` while it hosts a solo game in-process, and a listen server or a tool that inspects packs sets `both`. `GSCloudClient` stamps the resolved side on the manifest (`GSCloudManifest.fetch_side`, not part of the document) on every way in: `acquire_manifest`, `download_manifest`, `plan_for`.

**Filtered in one place.** `GSCloudManifest.wanted_files()` leaves out the other side's entries, and it is the list the downloader queues, the plan counts, the mounter checks for "everything required is present", builds the pack from, checks for "readable after mounting" and registers UIDs from, and the code rescan reads. A required lightmap a server skipped is therefore never reported missing on the server, and is still required on a client. Nothing is shared across sides in the cache except by hash.

**Signed.** The tag is in the payload the signature covers: a server or mirror that flips `client` to `server`, or drops the tag, breaks the signature, so nobody can talk a client out of a file it needs with an unsigned field. A side value this build does not know is read as both: a later API level may add one, and refusing it would fail the whole manifest on every released build that day. Fetching it everywhere is what a build before API 8 does with any tag; it costs bytes and never a missing file, and the value is still signed. A side is a fetch hint, never access control: every object of a pack sits on the same public mirrors.

**A process that hosts what it joined gets the rest.** A pack cannot be unmounted, so a shell that mounted a game as a client and then hosts it in-process (solo) would have its server-only files missing under a prefix that is already taken. `GSCloudMounter.covers()` says whether the mount holds every file the manifest now wants; when it does not, `acquire_manifest` and `ensure` fetch the difference and the mounter mounts it as a second pack at the same prefix, replacing nothing (`sides_demo`'s widen section). The same applies to a wider group set: the mounter's `groups` option mounts the files of those groups beside the ungrouped ones, and `covers(manifest, groups)` is false until a group asked for is mounted, so a client that joined on one map and moves to another fetches and mounts that map's group alone (`groups_demo`'s top-up section).

**An older build mounts a tagged pack unchanged.** `GSCloudFile.from_dict` has always ignored keys it does not know, so a build below API 8 reads a tagged entry as an untagged one and fetches both sides, as before. No format version bump: a tagged pack needs nothing new of its reader, it only lets a new one fetch less. An untagged entry serialises without the key, so a pack with no `sides.json` publishes byte-identical manifests and signatures.

## UIDs at mount

An imported asset's binary form refers to its dependencies by UID with the authored absolute path as a fallback, and neither survives being mounted somewhere else. `gs_cloud_mounter_uids.gd` (`register`, called by `GSCloudMounter`) walks the pack's `.import` markers after the mount and points each UID at the mounted copy; see [publishing.md](publishing.md#binary-imports-are-fixed-at-mount). The count is in the mount's log line (`uids=N`).

A UID the host already holds outside the content root is left alone. It is an INFO line when the two files are identical (the sources, or, for a pack with only the imported form, one imported output), otherwise an error. A host file that was never imported has no output to compare, so it still reports the error.

`ResourceUID.set_id` when the host already knows an id, `add_id` when it does not: they are separate calls and the wrong one is an error, which a host that has mounted an earlier version of the same pack will hit.

## The prefix check

`GSCloudMounter._check_prefix` simplifies both sides before comparing, because `"res://a/b/../../evil"` does begin with `"res://a/b/"`. It is a belt independent of the manifest's own validation; see [trust.md](trust.md#both-path-components-are-checked).

## The first mount in a process scans `res://`

The "mounted" log line's `load_ms` is one `ProjectSettings.load_resource_pack` call. Godot 4.7 walks the
project's `res://` tree on the **first** such call in a process (about 5 microseconds per file; the pack's size, its
hashing and its file count do not matter) and the second call takes milliseconds. A project run from a source
checkout with a large tree under `res://` pays it: GameSpice Server Deploy's `games/` links point at whole game
repositories (630,000 files), and its first mount took 1.9 s on a quiet box and 14 to 17 s on a busy one. `.gdignore`
does not help, it is read by the editor scan and not by this walk. An exported build has a pack for `res://` and
no tree, and its mounts log `load_ms` of 10 to 15. Measure a slow first mount by timing a bare
`load_resource_pack` in a scene of the same project before looking at the mounter. Keep large link farms outside the
project directory.

A mount does not hold the menu still. Writing the pack file runs on a thread (not on the web), one mount runs at a
time, and a project run from source also makes the `load_resource_pack` call on a thread. An exported build calls it
inline, so no other thread touches the engine's file table there.
