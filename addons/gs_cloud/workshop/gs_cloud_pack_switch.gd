class_name GSCloudPackSwitch
extends RefCounted

## Whether a default-installed CDN pack (a game.yml `suggested:` entry ending in `!`) is in use on this device.
##
## A game lists a pack as recommended, the shell downloads it on the first start, and the player may uninstall it (the Workshop toggle, kept in the device file as an "off" id) or start with a [code]--no-<x>-pack[/code] argument. The game then runs without it. This class is the one answer to "is it in use", so a game does not keep its own copy of the argument and device-file reading: it asks [method installed] and, when that is false, shows [method notice_line].
##
## Nothing here removes code: only the pack's content stops being used. Suites and tools set [member force_off] to play without the pack on a machine that has it.

const DEVICE_FILE := "user://gs_cloud/workshop/device.json"

## Content ids a suite or tool plays without, in addition to arguments and the device file.
static var force_off: Dictionary[String, bool] = {}

static var _device: GSCloudWorkshopDevice = null


## True when [param content_id] is in use: not forced off, [param arg] (for example [code]--no-weapons-pack[/code]) is not on the command line, and the device file does not list it.
static func installed(content_id: String, arg: String = "") -> bool:
	if force_off.has(content_id):
		return false
	if arg != "" and (OS.get_cmdline_args().has(arg) or OS.get_cmdline_user_args().has(arg)):
		return false
	return not _device_file().is_off(content_id)


## Forgets the device file read earlier (a pack was just turned on or off) and every forced id.
static func reset() -> void:
	_device = null
	force_off.clear()


## The line a game shows when [param content_id] is off: [param what] names the missing content ("weapons"), the second sentence says how to bring it back.
static func notice_line(what: String) -> String:
	return "No %s installed. Turn the %s pack back on in the Workshop to get them." % [what, what]


static func _device_file() -> GSCloudWorkshopDevice:
	if _device == null:
		var dev := GSCloudWorkshopDevice.new(DEVICE_FILE)
		var _loaded := dev.load_file()
		_device = dev
	return _device
