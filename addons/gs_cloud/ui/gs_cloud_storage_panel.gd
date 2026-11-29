class_name GSCloudStoragePanel
extends VBoxContainer
## Downloads and storage: one block per scope (all content, this game, this server, others) with usage,
## a quota bar, the download policy, keep-after-restart, a limit entry and a Clear button, plus a line for
## background progress. Bind a [GSCloudContentStorage] and call [method refresh]; it rebuilds on `changed`.
## Text goes through [GSCloudStorageText] (gs-locale when registered).

signal action_requested(action: String, scope: String)

var content: GSCloudContentStorage = null
var progress: GSCloudJobProgress = null
var protect: PackedStringArray = PackedStringArray()

var _list := VBoxContainer.new()
var _status := Label.new()
var _bg := Label.new()
var _bars := {}


func _init() -> void:
	name = "StoragePanel"
	var title := Label.new()
	title.name = "Title"
	title.text = GSCloudStorageText.t("title")
	add_child(title)
	_list.name = "Scopes"
	add_child(_list)
	_bg.name = "Background"
	_bg.visible = false
	add_child(_bg)
	_status.name = "Status"
	add_child(_status)


## [param p_progress] is optional: a job progress tracker whose text shows as the background line.
func bind(p_content: GSCloudContentStorage, p_progress: GSCloudJobProgress = null) -> void:
	if content != null and content.changed.is_connected(refresh):
		content.changed.disconnect(refresh)
	content = p_content
	progress = p_progress
	if content != null:
		content.changed.connect(refresh)
	refresh()


func refresh() -> void:
	for c in _list.get_children():
		_list.remove_child(c)
		c.queue_free()
	_bars.clear()
	if content == null:
		return
	for row in content.rows():
		_list.add_child(_build(row))
	refresh_progress()


## Updates only the background line; cheap enough to call every frame or on a progress signal.
func refresh_progress() -> void:
	_bg.visible = progress != null and not progress.snapshot().is_empty() and int(progress.snapshot().get("total_packs", 0)) > 0
	if _bg.visible:
		_bg.text = "%s: %s" % [GSCloudStorageText.t("background"), progress.text()]


func scope_names() -> PackedStringArray:
	var out := PackedStringArray()
	for row in content.rows() if content != null else []:
		out.append(str(row["scope"]))
	return out


func quota_bar(scope: String) -> ProgressBar:
	return _bars.get(scope, null)


func status_text() -> String:
	return _status.text


## What the Clear button does; also callable from tests and menus.
func clear(scope: String) -> GSResult:
	var res := content.clear_scope(scope, protect)
	_show_clear(res)
	return res


## What the policy picker does.
func pick_policy(scope: String, policy: String) -> GSResult:
	return content.set_field(scope, "policy", policy)


## What the limit entry does: "2 GB" sets it, empty removes it, anything else shows an error and changes nothing.
func enter_quota(scope: String, text: String) -> GSResult:
	var clean := text.strip_edges()
	if clean == "":
		return content.set_field(scope, "quota_bytes", null)
	var parsed := GSBytes.parse(clean, "quota_bytes")
	if not parsed.ok:
		_status.text = GSCloudStorageText.t("quota_bad", [clean])
		return parsed
	return content.set_field(scope, "quota_bytes", int(parsed.value))


## Shows the actions of a CODE_QUOTA refusal as buttons below the list; pressing one emits [signal action_requested].
func show_refusal(err: GSError) -> void:
	_status.text = err.message
	var actions: Array = (err.context as Dictionary).get("actions", []) if err != null else []
	for a: Dictionary in actions:
		var b := Button.new()
		b.text = GSCloudStorageText.t(str(a["id"]))
		b.pressed.connect(func() -> void: action_requested.emit(str(a["id"]), ""))
		_list.add_child(b)


func _show_clear(res: GSResult) -> void:
	if not res.ok:
		_status.text = res.error.message if res.error != null else ""
		return
	var freed := int((res.value as Dictionary).get("freed", 0))
	_status.text = GSCloudStorageText.t("cleared", [GSPaths.format_bytes(freed)]) if freed > 0 else GSCloudStorageText.t("nothing_cleared")


func _build(row: Dictionary) -> Control:
	var scope := str(row["scope"])
	var box := VBoxContainer.new()
	box.name = scope.replace(":", "_")
	var head := Label.new()
	head.name = "Head"
	head.text = GSCloudStorageText.scope_label(scope)
	if bool(row["current"]):
		head.text += " *"
	box.add_child(head)

	var quota := int(row["quota"])
	var bar := ProgressBar.new()
	bar.name = "Quota"
	bar.show_percentage = false
	bar.max_value = 1.0
	bar.value = clampf(float(row["ratio"]), 0.0, 1.0) if quota > 0 else 0.0
	box.add_child(bar)
	_bars[scope] = bar

	var use := Label.new()
	use.name = "Usage"
	var used := GSPaths.format_bytes(int(row["bytes"]))
	use.text = "%s, %s" % [
		GSCloudStorageText.t("used_of", [used, GSPaths.format_bytes(quota)]) if quota > 0 else GSCloudStorageText.t("used", [used]),
		GSCloudStorageText.t("packs", [int(row["packs"])]),
	]
	box.add_child(use)

	var line := HBoxContainer.new()
	box.add_child(line)
	var pick := OptionButton.new()
	pick.name = "Policy"
	for i in GSCloudContentSettings.POLICIES.size():
		var p: String = GSCloudContentSettings.POLICIES[i]
		pick.add_item(GSCloudStorageText.t("policy_" + p), i)
		pick.set_item_metadata(i, p)
		if p == str(row["policy"]):
			pick.select(i)
	pick.item_selected.connect(func(i: int) -> void: pick_policy(scope, str(pick.get_item_metadata(i))))
	line.add_child(pick)

	var keep := CheckBox.new()
	keep.name = "Keep"
	keep.text = GSCloudStorageText.t("keep")
	keep.button_pressed = bool(row["keep"])
	keep.toggled.connect(func(on: bool) -> void: content.set_field(scope, "keep_after_restart", on))
	line.add_child(keep)

	var limit := LineEdit.new()
	limit.name = "Limit"
	limit.placeholder_text = GSCloudStorageText.t("quota_hint")
	limit.text = GSPaths.format_bytes(quota) if quota > 0 else ""
	limit.text_submitted.connect(func(t: String) -> void: enter_quota(scope, t))
	line.add_child(limit)

	var clr := Button.new()
	clr.name = "Clear"
	clr.text = GSCloudStorageText.t("clear")
	clr.pressed.connect(func() -> void: clear(scope))
	line.add_child(clr)

	var refused := PackedStringArray(row["hint_refused"])
	if not refused.is_empty():
		var note := Label.new()
		note.name = "Refused"
		note.text = GSCloudStorageText.t("refused", [", ".join(refused)])
		box.add_child(note)
	return box
