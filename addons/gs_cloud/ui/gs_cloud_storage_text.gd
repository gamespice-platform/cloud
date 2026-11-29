class_name GSCloudStorageText
extends RefCounted
## Strings for the storage panel. Looks the key up in gs-locale when that addon is registered
## (`storage.<key>`), else uses the English text below, so gs-cloud keeps depending on gs-core only.

const PREFIX := "storage."

const EN := {
	"title": "Downloads and storage",
	"scope_global": "All content",
	"scope_game": "Game: %s",
	"scope_server": "Server: %s",
	"used": "%s used",
	"used_of": "%s of %s",
	"unlimited": "no limit",
	"packs": "%d packs",
	"policy": "Download",
	"policy_lazy": "When needed",
	"policy_on_join": "On joining",
	"policy_background": "In the background",
	"keep": "Keep after restart",
	"quota": "Limit",
	"quota_hint": "e.g. 2 GB, empty for none",
	"quota_bad": "Not a size: %s",
	"clear": "Clear",
	"reset": "Reset",
	"refused": "Server suggestion ignored: %s",
	"cleared": "Freed %s",
	"nothing_cleared": "Nothing to clear",
	"background": "Downloading in the background",
	"queued": "Changes saved on this device, will sync when online",
	"synced": "Settings synced",
	"raise_limit": "Raise limit",
	"manage_storage": "Manage storage",
	"clear_downloaded": "Clear downloaded content",
}


## Translated text for [param key]; [param args] fill `%s` / `%d` placeholders.
static func t(key: String, args: Array = []) -> String:
	var loc: Object = GSRegistry.get_service(&"gs_locale")
	var full := PREFIX + key
	if loc != null and loc.has_method("has") and bool(loc.call("has", full)):
		return str(loc.call("t", full, args))
	var text := str(EN.get(key, key))
	return (text % args) if not args.is_empty() else text


static func scope_label(scope: String) -> String:
	if scope == "global":
		return t("scope_global")
	if scope.begins_with("game:"):
		return t("scope_game", [scope.substr(5)])
	if scope.begins_with("server:addr:"):
		return t("scope_server", [scope.substr(12)])
	if scope.begins_with("server:"):
		return t("scope_server", [scope.substr(7)])
	return scope
