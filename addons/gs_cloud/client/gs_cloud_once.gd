extends RefCounted

## One run of a coroutine at a time: a caller that arrives while it is running waits for that run's result.

signal _done(result: GSResult)

var _running := false


func run(work: Callable) -> GSResult:
	if _running:
		return await _done
	_running = true
	var res: GSResult = await work.call()
	_running = false
	_done.emit(res)
	return res
