extends RefCounted

## Making room for a download before it starts (used by [GSCloudDownloader]).

const CHANNEL := "cloud.dl"


## Evicts for [param need] bytes; when the ceiling refuses, only the measured free space may refuse the download.
# hot-script: rules runs while content is resolved, downloaded, verified or mounted. Per-tick work here: WRITE IT IN RUST.
static func ensure_room(store: RefCounted, need: int, protect: PackedStringArray = PackedStringArray()) -> GSResult:
	var pruned: GSResult = store.prune(need, protect)
	if not pruned.ok and pruned.error.code == GSError.CODE_QUOTA and store.has_measured_free():
		# The ceiling is a share of the quota counted against everything already stored, so it
		# refuses downloads the browser would accept. Only the measured free space may refuse.
		# Other maps' content nothing here has mounted is evicted before the browser is asked to refuse.
		var made: Dictionary = await store.make_room(need, protect)
		var free: int = made["free"]
		if bool(made["fits"]):
			GSLog.info(CHANNEL, "over the cache ceiling but the browser has room; going on",
				{"needed": need, "free": free})
			pruned = GSResult.success(0)
		else:
			var report: Dictionary = await store.quota_report()
			var hint: String = {
				"partitioned": " This page's storage is kept apart from the game site's own, so downloads made there do not count here; open the game directly or clear some content.",
				"near-full": " The browser's storage is nearly full. Delete downloaded content you no longer need.",
				"unreadable": " The browser would not say how much room is left.",
			}.get(report["quota_cause"], " Use \"Clear downloaded content\" in the menu to make room.")
			pruned = GSResult.fail(
				GSError.CODE_QUOTA,
				"Not enough room for this content: it needs %s and the browser has %s free.%s"
					% [GSPaths.format_bytes(need), GSPaths.format_bytes(free), hint],
				str(report["quota_cause"])
			)
	return pruned
