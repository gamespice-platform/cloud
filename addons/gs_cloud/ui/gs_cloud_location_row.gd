extends VBoxContainer
## The "download folder" control of a settings screen (desktop only): the folder in use, Change and
## Use default. A menu adds it by path: `GSMenuRow.custom(..., Row.build).only_native()`.

const _Location := preload("../gs_cloud_location.gd")
const _Self := preload("gs_cloud_location_row.gd")

var _path := Label.new()
var _status := Label.new()
var _dialog: FileDialog = null


## [param kit] is the menu's GSMenuKit (duck-typed; GameSpice Menu is not a dependency), or null.
static func build(kit: Object = null) -> Control:
	var row := _Self.new()
	row._assemble(kit)
	return row


func _assemble(kit: Object) -> void:
	# Narrow enough for a settings screen 480 px wide; the menu gives it more where there is room.
	custom_minimum_size.x = 160.0
	size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_path.clip_text = true
	_path.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_path.mouse_filter = Control.MOUSE_FILTER_STOP
	add_child(_path)
	var buttons := HBoxContainer.new()
	add_child(buttons)
	for spec: Array in [["Change…", _pick], ["Use default", _choose.bind("")]]:
		var button := Button.new()
		button.text = spec[0]
		button.pressed.connect(spec[1])
		if kit != null and kit.has_method(&"dress_row_button"):
			kit.call(&"dress_row_button", button, false)
		buttons.add_child(button)
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(_status)
	_show_folder(_Location.current())
	_say(_Location.notice)


func _show_folder(dir: String) -> void:
	_path.text = ProjectSettings.globalize_path(dir)
	_path.tooltip_text = _path.text


func _say(text: String) -> void:
	_status.text = text
	_status.visible = text != ""


func _pick() -> void:
	if _dialog == null:
		_dialog = FileDialog.new()
		_dialog.access = FileDialog.ACCESS_FILESYSTEM
		_dialog.file_mode = FileDialog.FILE_MODE_OPEN_DIR
		_dialog.use_native_dialog = true
		_dialog.title = "Download folder"
		_dialog.dir_selected.connect(_choose)
		add_child(_dialog)
	_dialog.popup_centered_ratio(0.6)


func _choose(dir: String) -> void:
	var result := _Location.set_chosen(dir)
	if not result.ok:
		_say(result.error.message)
		return
	var text := "From the next start: %s. Downloaded maps are moved there." % ProjectSettings.globalize_path(str(result.value))
	for missing in _Location.away():
		text += " Downloads in %s cannot be reached now. Reconnect it and they are brought over at a later start." % ProjectSettings.globalize_path(missing)
	_say(text)
