extends Node

## GSCloudPackSwitch: forced off, off in the device file, back on, the notice text.
## Run: godot --headless --path . res://examples/pack_switch_selftest.tscn

var _fail := 0
var _n := 0


func _ok(c: bool, what: String) -> void:
	_n += 1
	if not c:
		_fail += 1
		print("FAIL: ", what)


func _ready() -> void:
	GSCloudPackSwitch.reset()
	_ok(GSCloudPackSwitch.installed("gamemann/zee-gs-weapons"), "on by default")
	GSCloudPackSwitch.force_off["gamemann/zee-gs-weapons"] = true
	_ok(not GSCloudPackSwitch.installed("gamemann/zee-gs-weapons"), "forced off")
	_ok(GSCloudPackSwitch.installed("other/pack"), "forcing one id leaves another on")
	GSCloudPackSwitch.reset()
	var dev := GSCloudWorkshopDevice.new("user://pack_switch_selftest.json")
	dev.set_off("a/b", true)
	var _saved := dev.save_file()
	GSCloudPackSwitch._device = GSCloudWorkshopDevice.new("user://pack_switch_selftest.json")
	var _loaded := GSCloudPackSwitch._device.load_file()
	_ok(not GSCloudPackSwitch.installed("a/b"), "off in the device file")
	_ok(GSCloudPackSwitch.installed("c/d"), "another id is still on")
	DirAccess.remove_absolute(ProjectSettings.globalize_path("user://pack_switch_selftest.json"))
	GSCloudPackSwitch.reset()
	_ok(GSCloudPackSwitch.notice_line("weapons").begins_with("No weapons installed"), "notice names what is missing")
	print("pack_switch_selftest: %d checks, %d failed" % [_n, _fail])
	get_tree().quit(1 if _fail > 0 else 0)
