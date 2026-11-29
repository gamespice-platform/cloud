class_name GSCloudBackgroundQueue
extends RefCounted

## Orders what the background job downloads: content the current server lists, then the current game, then other games.
## An entry is `{scope, game, server, rank, packs:[{id, version, required}]}`; rank 0 server, 1 current game, 2 other games.
## Rebuilt from the entries on every run, never saved, so a restart resumes from what the store lacks.

const RANK_SERVER := 0
const RANK_GAME := 1
const RANK_OTHER := 2


## The entries by rank, input order kept within a rank.
static func order(entries: Array) -> Array:
	var keyed: Array = []
	for i in entries.size():
		keyed.append([int((entries[i] as Dictionary).get("rank", RANK_OTHER)), i])
	keyed.sort_custom(func(a: Array, b: Array) -> bool: return a[1] < b[1] if a[0] == b[0] else a[0] < b[0])
	var out: Array = []
	for k: Array in keyed:
		out.append(entries[k[1]])
	return out


## The player-facing line when an entry stops at its quota.
static func quota_notice(scope: String, used: int, limit: int, not_downloaded: int) -> String:
	return "%s: %s of %s used, %d packs not downloaded. Raise the limit or pin less." % [
		scope, GSPaths.format_bytes(used), GSPaths.format_bytes(limit), not_downloaded]
