extends Node

## Non-gating bench: the scope quota's usage sum and oldest-first ordering over 100k index objects (one object per pack). Run: res://examples/content_storage_bench.tscn

const PACKS := 100000


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	var cfg := GSCloudConfig.new()
	cfg.cache_dir = "user://gs_cloud_content_bench"
	cfg.cache_bytes = 0
	var store := GSCloudStore.new(cfg)
	var opened: GSResult = await store.open()
	if not opened.ok:
		print("bench: open failed: ", str(opened.error))
		get_tree().quit(1)
		return
	var now := int(Time.get_unix_time_from_system())
	for i in range(PACKS):
		var h := "%064x" % i
		store._index[h] = {"size": 1024}
		store.packs.records["p%d@1" % i] = {"id": "p%d" % i, "version": "1", "hashes": [h], "pinned": false, "scopes": {"game:g": now - i}, "ephemeral": false}
	var t0 := Time.get_ticks_usec()
	var used := GSCloudScopeQuota.usage(store, "game:g")
	var t1 := Time.get_ticks_usec()
	var refused := GSCloudScopeQuota.make_room(store, "game:g", 1024, 1024, PackedStringArray(), false)
	var t2 := Time.get_ticks_usec()
	print("content storage bench: %d packs, usage %d bytes in %.1f ms, candidate sort and refusal in %.1f ms (refused: %s)" % [PACKS, used, (t1 - t0) / 1000.0, (t2 - t1) / 1000.0, str(not refused.ok)])
	get_tree().quit(0)
