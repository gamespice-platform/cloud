extends RefCounted

## [method GSCloudStore.verify_all]: re-hashes every cached object and drops the ones that fail.
## An object held by the page's gs_objects store has no file and is kept: it is checked against its hash each
## time a download of it is answered from there.


const CHANNEL := "cloud.store"


static func run(store: RefCounted, scheduler: GSScheduler) -> GSResult:
	var checked := 0
	var dropped := 0

	var hashes: Array[String] = []
	var jobs: Array[GSJob] = []
	for h in store._index.keys():
		var path: String = store.path_for(h)
		if not FileAccess.file_exists(path):
			# Held by gs_objects: checked against its hash each time a download of it is answered from there.
			if not store.is_held(h) and not store._packed.holds(h):
				store._forget(h)
				dropped += 1
			continue
		hashes.append(h)
		jobs.append(GSHashJob.new(path, h))

	# Submitted together: one await per object costs a frame each when the jobs
	# run on worker threads (GSCloudMounter._verify_objects says more).
	var results := await scheduler.run_all(jobs)
	for i in results.size():
		var h := hashes[i]
		var path: String = store.path_for(h)
		var res := results[i]
		checked += 1

		if not res.ok:
			GSLog.warn(
				CHANNEL,
				"cached object failed verification; dropping it",
				{"hash": h.substr(0, 12), "why": res.error.code}
			)
			store.remove_object(h)
			store._forget(h)
			dropped += 1

	dropped += await store._packed.verify(store)
	store.flush_index()

	GSLog.info(
		CHANNEL, "cache verified", {"checked": checked, "dropped": dropped}
	)

	return GSResult.success({"checked": checked, "dropped": dropped})
