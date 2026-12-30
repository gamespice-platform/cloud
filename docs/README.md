<p align="right"><a href="../README.md">← Back to README</a></p>

# GameSpice Cloud docs

The reasoning behind content delivery, one subject per file. [CLAUDE.md](../CLAUDE.md) has the short rules; these say why.

| File | What it covers |
| --- | --- |
| [mounting.md](mounting.md) | Why a path is never reused, what unloading can and cannot do, the addon-API check, UIDs at mount, the prefix check |
| [trust.md](trust.md) | The manifest as the trust boundary, path components, the envelope, the key floor, scoped keys |
| [client.md](client.md) | The registry name and who finds it, `acquire` and `ensure`, local manifests |
| [collections.md](collections.md) | Downloading a whole map set: bundle vs collection manifest vs as is, and the overall job progress |
| [store.md](store.md) | Content addressing, the index against the directory, partials, platform notes |
| [content-storage.md](content-storage.md) | Design: download policies (lazy, on join, background), keep after restart, per-game and per-server quotas with LRU, account sync, the GameSpice dashboard |
| [sources.md](sources.md) | The three sources, why a source is skipped, the in-band bounds, resume, the downloader |
| [cdn-publish.md](cdn-publish.md) | Publishing through the site with a creator token: claim, manifest, presigned PUTs, finalize, the licence gate, `content.lock.json`, stores as packs |
| [source-lock.md](source-lock.md) | Byte-identical source packs: `publish_pack.sh --source-lock`, `lock_verify.sh --tree/--fetch`, `lock_cover.py` |
| [publishing.md](publishing.md) | The CLI, imported assets, path rewriting, binary imports, `GSCloudRegistry` |
| [addon-packs.md](addon-packs.md) | Newer addons over a build: the engine facts, the safeguards, the browser, the test |
| [auto-update.md](auto-update.md) | `GSCloudAutoUpdate`: a dedicated server restarting itself onto newer packs; the exit-code contract, when-empty, the warning countdown, the config keys and cvars |
| [workshop.md](workshop.md) | The Workshop contract: `provides`, `GSContentIndex`, session tags, the sync client, solo launch, online isolation, script packs |
| [testing.md](testing.md) | The seven demos and the fan-out trap |
| [history.md](history.md) | The bugs, and how each looked |
