class_name GSCloudTokenBucket
extends RefCounted

## Paces a byte stream to [member rate] bytes per second: each reservation occupies bytes/rate seconds after the ones before it, so
## any number of workers sharing one bucket together stay under the rate. 0 is unlimited. Time is passed in so a test can drive it.

## Bytes per second; 0 = unlimited.
var rate: int = 0

var _free_at_ms: int = 0


## Seconds the caller waits before it may move [param bytes], and books that time.
func reserve(bytes: int, now_ms: int) -> float:
	if rate <= 0 or bytes <= 0:
		return 0.0
	var start := maxi(now_ms, _free_at_ms)
	_free_at_ms = start + int(ceil(float(bytes) * 1000.0 / float(rate)))
	return float(start - now_ms) / 1000.0


## Forgets booked time (a new rate or a long pause starts clean).
func reset() -> void:
	_free_at_ms = 0
