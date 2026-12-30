<p align="right"><a href="README.md">← Back to docs</a></p>

# Content settings sync and the storage panel

How the player's download settings reach the TMC account and back, and the screen that edits them. The settings model is in [content-storage.md](content-storage.md); this is the client side.

## Pieces

| Class | Job |
| --- | --- |
| `GSCloudSettingsSync` | pull on start or login, push on change, re-merge a 409, keep an offline queue in `user://gs_cloud/content-settings.json` |
| `GSCloudSettingsHttp` | the transport: a Node with `base_url`, `path`, `token_fn`; `request(method, body)` returns the parsed JSON |
| `GSCloudServerHint` | a server's `client_content` suggestion as layer 4; `refused()` names what the player's limits turned down |
| `GSCloudContentStorage` | the model the client owns as `client.content`: scopes for a download, make-room, rows for the panel, clear |
| `GSCloudStoragePanel` | the Control; text through `GSCloudStorageText` (gs-locale keys `storage.<key>`, English fallback) |

## Wiring

```gdscript
var http := GSCloudSettingsHttp.new()         # add_child it
http.base_url = "https://tmc.example"
http.token_fn = func() -> String: return my_token()
client.content.sync.transport = http.request
await client.content.sync_now()               # on login; also after a reconnect
client.content.set_context("arena", server_id, server_addr)   # before downloads
GSCloudServerHint.apply(client.content.resolver, handshake)   # the server's client_content
var panel := GSCloudStoragePanel.new(); add_child(panel); panel.bind(client.content, job_progress)
```

## Rules

- An edit is a patch (field to value, null to unset), applied locally at once and queued. A 409 takes the row the server returned, replays the patch over it, retries (4 times).
- Offline, 5xx, 429 and timeouts are success with the edit queued; 401 is `CODE_AUTH`, also queued. Other 4xx drop the edit.
- Only `global`, `game:<slug>` and `server:<numeric id>` go to the account. `server:addr:...` stays on the device.
- Edits go to the device-class row (desktop, web, mobile) when that row already sets the field, else to `all`.
- A download records `game:<slug>` and `server:<id>` on the pack; `make_room` enforces each scope's limit before fetching and a refusal is `CODE_QUOTA` with `context.actions`.
- The overall (`global`) limit is enforced from the resolver: the player's own, else the platform default; 0 is unlimited.
- The inventory report carries `scopes` per pack (never `global`, newest 32).

## Units

`GSBytes` and the website's `bytes.ts` use binary units (KB = KiB = 1024) and agree on `examples/fixtures/bytes_parity.json` (checked by `examples/bytes_parity_selftest.tscn`; the same table, byte for byte, passes `ParseBytes` in website-city `src/types/bytes_parity.json`). Fractions round half up (`0.3KB` = 307), a bare or `B` fraction, `1e3`, `1_000`, `1 2GB` and a sign are refused naming the field. Change one side and the table in both repos together.

`GSCloudConfig` accepts sizes such as `4GB` for `cache_bytes`, `mobile_cache_bytes`, `throttle_bytes_per_sec` and `prefetch_max_bytes` from file, env and CLI.

## Tests

`examples/content_sync_selftest.tscn`, `examples/storage_panel_selftest.tscn`, `examples/bytes_parity_selftest.tscn`.
