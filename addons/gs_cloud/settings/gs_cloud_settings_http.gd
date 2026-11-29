class_name GSCloudSettingsHttp
extends Node

## The settings sync's transport: the TMC `content-settings` route over [GSHttp] with the player's bearer token.
## [codeblock]
## var http := GSCloudSettingsHttp.new()
## http.base_url = "https://tmcdev.net"
## http.token_fn = func() -> String: return my_auth.bearer()
## add_child(http)
## sync.transport = http.request
## [/codeblock]
## A game or desktop token uses the default path; a hotspot member token uses [code]/api/app/v1/me/content-settings[/code].

@export var base_url: String = ""
@export var path: String = "/api/app/v1/content-settings"
@export var timeout_sec: float = 15.0

## The signed-in player's bearer token, "" for a guest (which fails with [constant GSError.CODE_AUTH] without a request).
var token_fn: Callable = Callable()

var _http: GSHttp = null


## [param method] is [constant HTTPClient.METHOD_GET], [constant HTTPClient.METHOD_PUT] or [constant HTTPClient.METHOD_DELETE]; the value is the parsed JSON.
func request(method: int, body: Variant) -> GSResult:
	var token := str(token_fn.call()) if token_fn.is_valid() else ""
	if token == "":
		return GSResult.fail(GSError.CODE_AUTH, "Sign in to sync settings.")
	if base_url == "":
		return GSResult.fail(GSError.CODE_STATE, "No settings server configured.")
	if _http == null:
		_http = GSHttp.new()
		_http.name = "SettingsHttp"
		_http.max_retries = 0
		_http.max_response_bytes = 1024 * 1024
		add_child(_http)
	_http.base_url = base_url
	_http.timeout_sec = timeout_sec
	var headers := {"Authorization": "Bearer " + token}
	if method == HTTPClient.METHOD_GET:
		return await _http.get_json(path, headers)
	headers["Content-Type"] = "application/json"
	var sent := await _http.request(method, path, JSON.stringify(body).to_utf8_buffer(), headers)
	if not sent.ok:
		return sent
	var text := str((sent.value as Dictionary).get("body_text", ""))
	var parsed: Variant = JSON.parse_string(text)
	if not (parsed is Dictionary):
		return GSResult.fail(GSError.CODE_PARSE, "Settings reply is not JSON.")
	return GSResult.success(parsed)
