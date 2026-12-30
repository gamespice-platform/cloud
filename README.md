[![Cloud - GameSpice addon](https://raw.githubusercontent.com/gamespice-platform/cloud/main/docs/banner.png)](https://moddingcommunity.com/a/26-gs-cloud)

Runtime content delivery for Godot 4.7+. A server hands a client a manifest. The client downloads what it is missing, verifies it and mounts it, so a game does not have to bake all its content into the download. It works on Windows, macOS, Linux, Android, iOS and in the browser. Part of the [**GameSpice**](https://gamespice.net) platform: a family of Godot addons, alongside [GameSpice Core](https://github.com/gamespice-platform/core), [GameSpice Server](https://github.com/gamespice-platform/server) and [GameSpice Auth](https://github.com/gamespice-platform/auth).

A GameSpice addon under the MIT licence, built with Claude Code. Three offline headless demos test it: `sync_demo`, `http_demo` and `store_demo` in `examples/`. The games in [Zee's Games](https://zeesgames.com) are built on the GameSpice addons and run on live servers, so content delivery is used in real play.

## Install / Getting started

1. Copy `addons/gs_core/` and `addons/gs_cloud/` into your project.
2. Enable both in *Project > Project Settings > Plugins*.

```bash
git clone https://github.com/gamespice-platform/cloud
cp -r cloud/addons/gs_cloud your-project/addons/   # then enable the plugin
```

## Use

```gdscript
var cloud := GSCloudClient.new()
add_child(cloud)

cloud.config = GSCloudConfig.new()
cloud.config.trusted_keys = {"default": PUBLIC_KEY_PEM}

await cloud.start()

cloud.phase_changed.connect(func(_p, text): status_label.text = text)
cloud.progress_changed.connect(func(p): bar.value = p.fraction * 100.0)

var res := await cloud.acquire("https://cdn.example.com/dm_arena/manifest.json")
if res.ok:
    get_tree().change_scene_to_file(res.value)
```

## Publish content

The headless CLI makes a key and publishes a directory:

```bash
godot --headless --path . --script addons/gs_cloud/publish/gs_cloud_cli.gd -- \
    keygen --private keys/content.key --public keys/content.pub

godot --headless --path . --script addons/gs_cloud/publish/gs_cloud_cli.gd -- \
    publish --source content/dm_arena --out dist/dm_arena \
    --id dm_arena --version 1.2.0 --entry dm_arena.tscn --key keys/content.key
```

The output is a static directory with a `manifest.json` and an `objects/` tree. Any web server or CDN can host it with no configuration.

To publish through the site to the CDN and pin the result in `content.lock.json`, use `tools/publish_pack.sh` (`tools/publish_pack.ps1` on Windows). The token goes in `$GS_CLI_TOKEN`, never an argument.

```bash
tools/publish_pack.sh --source content/dm_arena --id dm_arena --version 1.2.0 --lock content.lock.json
tools/publish_pack.sh --source content/dm_arena --id dm_arena --bump patch   # only changed files travel
tools/publish_pack.sh versions --id dm_arena                                 # what the CDN holds
```

Every option and a worked example are in [docs/cdn-publish.md](docs/cdn-publish.md).

## What it does

| Feature | What it does |
| --- | --- |
| Content-addressed cache | Files are stored under their SHA-256. Two games sharing an asset download it once, and a republish downloads only what changed. |
| Signed manifests | A manifest decides what is mounted, and Godot packs can contain scripts, so it is signed. Verification is on by default. |
| Downloads | Parallel and resumable, with mirror failover, HTTP range resume, a circuit breaker per source, bandwidth throttling, progress and ETA. |
| Sources | HTTP or CDN, a local directory (development, LAN, bundled content), and in-band over the game connection for servers with no web host. |
| Namespaced mounting | Content mounts at `res://<root>/<content_id>/<version>/`, which is what makes swapping games at runtime work. |
| Server auto-update | A dedicated server checks for newer signed versions of the packs it runs and restarts to install them. It restarts at once when empty, otherwise after waiting for empty or a countdown that players see. On by default (`enabled` in its config). See [docs/auto-update.md](docs/auto-update.md). |
| Quota awareness | Browser storage estimates, mobile ceilings, and least-recently-used eviction that never evicts content in use. |

## Two things to know first

**Godot cannot unmount a resource pack.** The API does not exist. gs-cloud gives every content set its own versioned path, so nothing ever needs replacing. "Unloading" means dropping references, not freeing the file table. See [docs/mounting.md](docs/mounting.md#a-mounted-resource-pack-can-never-be-unmounted).

**Unsigned content is remote code execution.** `require_signed_manifests` is on by default, and the config refuses to validate without a trusted key. You can turn it off for LAN or first-party servers; it warns every time. See [docs/trust.md](docs/trust.md).

## More documentation

The [docs index](docs/README.md) lists everything. Start with [docs/client.md](docs/client.md), [docs/sources.md](docs/sources.md), [docs/store.md](docs/store.md) and [docs/publishing.md](docs/publishing.md).

## Test

```bash
godot --headless --path . --import
godot --headless --path . res://examples/sync_demo.tscn
godot --headless --path . res://examples/http_demo.tscn
godot --headless --path . res://examples/store_demo.tscn
```

| Demo | What it checks |
| --- | --- |
| `sync_demo` | Generates a keypair, publishes a small content set, syncs and mounts it, reads a file back, then releases and re-acquires it. |
| `http_demo` | Serves the published directory from a small GDScript test server: mirror failover, URL layout, range resume, a host that refuses ranges, and a mirror serving corrupt bytes. |
| `store_demo` | Drives the cache alone: least-recently-used eviction, references keeping mounted content, a cache that cannot shrink saying so, and index rebuild after an unclean shutdown. |

All three run offline and headless and exit non-zero on any failure.

## Used by

### Zee's Games

Zee's Games is a collection of games I made on GameSpice, for demonstration and for fun. They show what the platform can do, and they run on live servers you can join. Anybody can create games on GameSpice, and each addon is its own repository and can be used separately from the games and from the rest of GameSpice.

Every game in the collection vendors it:

- [Fatal Contact](https://zeesgames.com/fatal-contact)
- [Airdrift](https://zeesgames.com/airdrift)
- [Playlot](https://zeesgames.com/playlot)
- [Hungario](https://zeesgames.com/hungario)
- [Buses From Hell](https://zeesgames.com/buses-from-hell)
- [Smash Copter](https://zeesgames.com/smash-copter)
- [Zombie Zone](https://zeesgames.com/zombie-zone)
- [Hide n Seek](https://zeesgames.com/hide-n-seek)
- [Prop Hunt](https://zeesgames.com/prop-hunt)
- [Murder Mystery](https://zeesgames.com/murder-mystery)
- [Deathrun](https://zeesgames.com/deathrun)
- [Wipeout](https://zeesgames.com/wipeout)
- [Dangerous Delivery](https://zeesgames.com/dangerous-delivery)
- [Look At Me](https://zeesgames.com/look-at-me)

The whole collection is at [zeesgames.com](https://zeesgames.com).

## Documentation

- [`docs/addon-packs.md`](docs/addon-packs.md): Newer addons over a build: the engine facts, the safeguards, the browser, the test.
- [`docs/auto-update.md`](docs/auto-update.md): GSCloudAutoUpdate: a dedicated server restarting itself onto newer packs; the exit-code contract, when-empty, the warning countdown, the config...
- [`docs/cdn-publish.md`](docs/cdn-publish.md): Publishing through the site with a creator token: claim, manifest, presigned PUTs, finalize, the licence gate, content.lock.json, stores as packs.
- [`docs/client.md`](docs/client.md): The registry name and who finds it, acquire and ensure, local manifests.
- [`docs/collections.md`](docs/collections.md): Downloading a whole map set: bundle vs collection manifest vs as is, and the overall job progress.
- [`docs/content-storage.md`](docs/content-storage.md): Design: download policies (lazy, on join, background), keep after restart, per-game and per-server quotas with LRU, account sync, the GameSpice...
- [`docs/content-sync.md`](docs/content-sync.md): How the player's download settings reach the TMC account and back, and the screen that edits them.
- [`docs/history.md`](docs/history.md): The bugs, and how each looked.
- [`docs/mounting.md`](docs/mounting.md): Why a path is never reused, what unloading can and cannot do, the addon-API check, UIDs at mount, the prefix check.
- [`docs/publishing.md`](docs/publishing.md): The CLI, imported assets, path rewriting, binary imports, GSCloudRegistry.
- [`docs/source-lock.md`](docs/source-lock.md): Byte-identical source packs: publish_pack.sh --source-lock, lock_verify.sh --tree/--fetch, lock_cover.py.
- [`docs/sources.md`](docs/sources.md): The three sources, why a source is skipped, the in-band bounds, resume, the downloader.
- [`docs/store.md`](docs/store.md): Content addressing, the index against the directory, partials, platform notes.
- [`docs/testing.md`](docs/testing.md): The seven demos and the fan-out trap.
- [`docs/trust.md`](docs/trust.md): The manifest as the trust boundary, path components, the envelope, the key floor, scoped keys.
- [`docs/workshop.md`](docs/workshop.md): The Workshop contract: provides, GSContentIndex, session tags, the sync client, solo launch, online isolation, script packs.

## Status

GameSpice is still a big work in progress and in active development. A lot of it works, but it is not ready yet.

GameSpice and the games built on it are now over 1.5 million lines of code as a whole. There is a lot to it, and that is a big part of why things take time. It is developed by one person right now, [gamemann](https://github.com/gamemann).

Expect rough edges and breaking changes. No dates are promised. Report problems on the [issue tracker](https://github.com/gamespice-platform/cloud/issues).

## Licence

MIT. See [LICENSE](LICENSE). Only the TMC back-end web infrastructure is not open source.
