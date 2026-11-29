extends Node

## GSBytes against the table the website's bytes.ts is held to (examples/fixtures/bytes_parity.json): the same text must mean the same number of bytes.
## Run: res://examples/bytes_parity_selftest.tscn

const TABLE := "res://examples/fixtures/bytes_parity.json"
const EXPECTED_ROWS := 51  # 26 ok + 25 bad; update with the table (the website test pins the same count)


func _ready() -> void:
	var read := GSPaths.read_json(TABLE)
	var passed := 0
	var failed := 0
	var total := 0
	if not read.ok:
		print("FAILED reading table: ", read.error.message)
		get_tree().quit(1)
		return
	for pair: Array in read.value["ok"]:
		total += 1
		var r := GSBytes.parse(str(pair[0]))
		if r.ok and int(r.value) == int(pair[1]):
			passed += 1
		else:
			failed += 1
			print("  FAIL: '%s' should be %d, got %s" % [pair[0], int(pair[1]), str(r.value) if r.ok else r.error.message])
	for text: String in read.value["bad"]:
		total += 1
		if GSBytes.parse(text).ok:
			failed += 1
			print("  FAIL: '%s' should be refused" % text)
		else:
			passed += 1
	print("bytes parity: %d passed, %d failed" % [passed, failed])
	get_tree().quit(1 if failed > 0 or total != EXPECTED_ROWS else 0)
