extends Node
## The `Duckpanel` autoload: everything a game touches. It owns the timer, the single
## `HTTPRequest`, the app lifecycle notifications and the browser beacon, and keeps the
## decisions in `client.gd`.
##
## `init` first; before it, request() still sends but skips measurement.

const DEFAULT_ENDPOINT = "https://ingest.duckpanel.io"
const NO_SCREENSHOT_GROUP := "duckpanel_no_screenshot"
const MASK_GROUP := "duckpanel_mask"

## Relative, so the add-on's own files are found from whatever folder it was unpacked into:
## `preload` resolves a relative path against this script's directory.
const Client = preload("client.gd")
const Attachments = preload("attachments.gd")
const Errors = preload("errors.gd")
const Wire = preload("wire.gd")
## The engine logger, loaded by name and only on 4.5+: `Logger` does not exist before it.
const LOGGER_PATH := "error_logger.gd"

## The one line a pre-4.5 engine gets (§7.1): what it loses, and what still works.
const PRE_4_5_NOTICE := "duckpanel: automatic error capture needs Godot 4.5+; capture_error() still works"

## The engine setting an exported game needs for its reports to carry a stack: a release export
## keeps no GDScript call stacks unless this is on, and it is off by default, so the SDK says so
## once rather than leaving a game with frame-less reports and no clue why.
const CALL_STACKS_SETTING := "debug/settings/gdscript/always_track_call_stacks"
## The one line such a build gets. Set it in Project Settings, or the reports arrive without one.
const NO_CALL_STACKS_NOTICE := "duckpanel: this export tracks no GDScript call stacks, so reports carry no stack; set debug/settings/gdscript/always_track_call_stacks to true in Project Settings"

## Where the queue survives a restart: one file per project key.
const STORAGE_DIR := "user://duckpanel"
## How often the queue is looked at. The client decides whether anything is due.
const TICK_MS := 250
const CONTENT_TYPE := "text/plain"
## `HTTPRequest.timeout` is 0 by default, which is no timeout: an endpoint that accepts
## the connection and never answers would hold one batch forever and block every later one.
const REQUEST_TIMEOUT_S := 30.0

var _client: Client
var _errors: Errors
var _attachments: Attachments
## The engine logger while it is registered (`Logger` itself is 4.5+, so it is untyped here).
var _logger
var _base := ""
var _key := ""
var _upload_http: HTTPRequest
var _pending_calls := {}
const METHODS := ["GET", "HEAD", "POST", "PUT", "DELETE", "OPTIONS", "TRACE", "CONNECT", "PATCH"]
var _url := ""
var _http: HTTPRequest
## The batch on the wire: one request in flight at a time.
var _sending := ""
## The browser's `visibilitychange` callback, which Godot drops unless it is held.
var _visibility: JavaScriptObject

## The version that decides automatic capture, as the engine reports it. `Vector2i.ZERO` asks
## the engine: 4.3 / 4.4 cannot run on the machine the suite is proven on, so their path is
## reached through this seam.
var engine_version := Vector2i.ZERO
## For tests, set before init.
var monotonic_ms := Callable()
## Disable automatic measurements before entering the tree, for tests and the conformance adapter.
var engine_hooks := true
var drawn_frames := DisplayServer.get_name() != "headless"
var _cold_pending := false
var _cold_ms := -1.0
var _resume_ms := -1.0
var _screen_ms := -1.0
var _frame_end_ms := -1.0
var debugger_active := EngineDebugger.is_active()
var _last_frame := -2  # Even frame zero must skip the first reading.
var _last_ms := 0.0
var _inactive := false
var _closed := false
## Whether this process is an editor's. Only a release export needs `CALL_STACKS_SETTING`, and
## the suite runs from the editor, so the export side is reached through this seam too.
var in_editor := OS.has_feature("editor")
## Whether this process runs the debug template, which tracks GDScript call stacks without the
## setting: `OS.is_debug_build()` is true in the editor and in a debug export, false only in a
## release export. The suite is a debug build too, so this is a seam for the same reason.
var debug_build := OS.is_debug_build()


func _update_processing() -> void:
	var enabled := engine_hooks and not _closed and _client != null and not _client.is_opted_out()
	var screens := enabled and _client.measures("screen_load")
	if not engine_hooks or _closed or (_client != null and not _client.measures("app_start")):
		_cold_pending = false
		_resume_ms = -1
	if not screens:
		_screen_ms = -1
		_frame_end_ms = -1
	set_process(enabled and (_client.measures_frames or _client.measures_hangs or screens))
	if not is_processing():
		_last_frame = -2
	var start := _cold_pending or _resume_ms >= 0
	var draw := drawn_frames and (screens or start)
	if draw != RenderingServer.frame_post_draw.is_connected(_on_frame_post_draw):
		if draw:
			RenderingServer.frame_post_draw.connect(_on_frame_post_draw)
		else:
			RenderingServer.frame_post_draw.disconnect(_on_frame_post_draw)
	# A start alone needs only one frame, even before init.
	if is_inside_tree():
		var once := not drawn_frames and start and not is_processing()
		if once != get_tree().process_frame.is_connected(_on_frame_post_draw):
			if once:
				get_tree().process_frame.connect(_on_frame_post_draw, CONNECT_ONE_SHOT)
			else:
				get_tree().process_frame.disconnect(_on_frame_post_draw)


func _on_frame_post_draw() -> void:
	if _client != null:
		_frame_end(_client._mono_now())
	else:
		_frame_end(monotonic_ms.call() if monotonic_ms.is_valid() else Time.get_ticks_usec() / 1000.0)


func _frame_end(now: float) -> void:
	if _cold_pending or _resume_ms >= 0:
		if _cold_pending:
			_cold_pending = false
			if _client == null:
				_cold_ms = now
			else:
				_client.record_app_start(now, "cold")
		if _resume_ms >= 0:
			_client.record_app_start(now - _resume_ms, "warm")
			_resume_ms = -1
		_update_processing()
	if not _inactive:
		_frame_end_ms = now
		if _screen_ms >= 0:
			_client.record_screen_load(now - _screen_ms)
			_screen_ms = -1


func _process(_delta: float) -> void:
	var now := _client._mono_now()
	if not drawn_frames:
		_frame_end(now)
	var frame := Engine.get_process_frames()
	var consecutive := frame == _last_frame + 1
	var ms := now - _last_ms
	_last_frame = frame
	_last_ms = now
	if not consecutive or _inactive or OS.low_processor_usage_mode:
		return
	var slow := ms >= _client.hang_threshold_ms
	if slow and debugger_active:
		return
	if _client.measures_frames:
		_client.record_frame(ms, now)
	if slow and _client.measures_hangs:
		_client.record_hang(ms)


func _ready() -> void:
	process_priority = -2147483648
	_cold_pending = engine_hooks
	_update_processing()
	var timer := Timer.new()
	timer.wait_time = TICK_MS / 1000.0
	timer.timeout.connect(_on_tick)
	add_child(timer)
	timer.start()
	# The scene the game moved to is the screen an error is filed under (§7.2). `scene_changed` is
	# newer than 4.3, and a dot-access to a member of an instance is looked up when it runs, not
	# when the file is parsed: this file loads on 4.3 / 4.4, but the signal is not there to
	# connect, hence the guard.
	if get_tree().has_signal("scene_changed"):
		get_tree().scene_changed.connect(_on_scene_changed)


func _exit_tree() -> void:
	# The logger outlives the scene change, not the node it reports for: a freed node's
	# `_log_error` would be called on nothing.
	if _logger != null:
		# By name: a dot-call is resolved when the script is parsed, so naming `remove_logger`
		# as one would make this whole file fail to load on 4.3 / 4.4.
		OS.call("remove_logger", _logger)
		_logger = null


static func resolve_endpoint(endpoint = "") -> Variant:
	if endpoint == null or (endpoint is String and endpoint.strip_edges().is_empty()):
		return DEFAULT_ENDPOINT
	if endpoint is String:
		# Separate the host and optional port from the path before trimming slashes.
		var pattern := RegEx.create_from_string(
			r"(?i)^https?://(\[[0-9a-f:.]+\]|[a-z0-9._~-]+)(?::([0-9]{1,5}))?(/[^\s?#\\]*)?\z"
		)
		var parts := pattern.search(endpoint)
		if parts != null and parts.get_string(2).to_int() <= 65535:
			var host := parts.get_string(1)
			if not host.begins_with("[") or host.substr(1, host.length() - 2).is_valid_ip_address():
				return endpoint.rstrip("/")
	push_warning("duckpanel: invalid endpoint; expected an http(s) base URL without query or fragment")
	return null


func init(key: String, endpoint = "", opts: Dictionary = {}) -> void:
	if _client != null:
		push_warning("duckpanel: init was already called, the first settings stand")
		return
	var base = resolve_endpoint(endpoint)
	if base == null:
		return
	_key = key
	_base = base
	_url = "%s/v1/batch?key=%s" % [base, key.uri_encode()]
	_client = Client.new(key, opts, STORAGE_DIR, _now_ms, monotonic_ms)
	_errors = Errors.new(opts, _now_ms)
	_attachments = Attachments.new(opts, _now_ms, _client._mono_now)
	_attachments.source = _screenshot
	_attachments.no_capture_shown = _no_capture_shown
	_client.attach_attachments(_attachments)
	_errors.attach = _attachments.attach
	_client.attach_errors(_errors)
	if _cold_ms >= 0:
		_client.record_app_start(_cold_ms, "cold")
		_cold_ms = -1
	_update_processing()
	_http = HTTPRequest.new()
	_http.timeout = REQUEST_TIMEOUT_S
	_http.request_completed.connect(_on_request_completed)
	add_child(_http)
	_upload_http = HTTPRequest.new()
	_upload_http.timeout = REQUEST_TIMEOUT_S
	_upload_http.request_completed.connect(_on_upload_completed)
	add_child(_upload_http)
	if OS.has_feature("web"):
		_listen_for_a_hidden_tab()
	_install_engine_logger(is_same(opts.get("attach_logs"), true))
	_warn_if_the_export_has_no_call_stacks()
	# Batches left behind by the last run are due immediately.
	_send_one()


func request(http: HTTPRequest, url: String, custom_headers := PackedStringArray(),
		method := HTTPClient.METHOD_GET, request_data := "") -> Error:
	if _client == null:
		push_warning("duckpanel: request() before init(), sending without measurement")
	for id in _pending_calls.keys():
		if not is_instance_id_valid(id):
			_pending_calls.erase(id)
	var result := http.request(url, custom_headers, method, request_data)
	if result != OK:
		return result
	# A cancelled request emits no completion. Only replace it after a successful start.
	var id := http.get_instance_id()
	if _pending_calls.has(id):
		var previous: Callable = _pending_calls[id]
		if http.request_completed.is_connected(previous):
			http.request_completed.disconnect(previous)
		_pending_calls.erase(id)
	if _client != null and _client.measures("network"):
		var handler := _call_completed.bind(id, _client._mono_now(), url, METHODS[method])
		_pending_calls[id] = handler
		http.request_completed.connect(handler, CONNECT_ONE_SHOT)
	return result


func _call_completed(result: int, code: int, _headers: PackedStringArray, _body: PackedByteArray,
		id: int, start: float, url: String, method: String) -> void:
	# An earlier game handler may already have started the next request.
	var http := instance_from_id(id) as HTTPRequest
	if http == null or not _pending_calls.has(id) or not http.request_completed.is_connected(_pending_calls[id]):
		_pending_calls.erase(id)
	_measure_call(url, method, _client._mono_now() - start, code if result == HTTPRequest.RESULT_SUCCESS else 0)


func _is_own_url(url: String) -> bool:
	return url == _base or (url.begins_with(_base) and url[_base.length()] in ["/", "?", "#"])


func _measure_call(url: String, method: String, ms: float, status: int) -> void:
	if _client == null or not _client.measures("network") or _is_own_url(url):
		return
	var endpoint := Wire.endpoint_name(url)
	if endpoint.is_empty():
		return
	method = method.to_upper()
	if _client.network_name.is_valid():
		var name = _client.network_name.call(url, method, endpoint)
		if name == null:
			return
		if name is String and not name.is_empty():
			endpoint = name
		else:
			push_warning("duckpanel: network_name must return a non-empty String or null, using default")
	_client.record_call(endpoint, method, ms, status)


func track(event: String, props: Dictionary = {}, opts: Dictionary = {}) -> void:
	if _client == null:
		_warn_before_init("track")
		return
	_client.track(event, props, opts)


func time(name: String) -> void:
	if _client == null:
		_warn_before_init("time")
		return
	_client.time(name)


func time_end(name: String, props: Dictionary = {}) -> void:
	if _client == null:
		_warn_before_init("time_end")
		return
	_client.time_end(name, props)


func group(type, id = null, props = null) -> void:
	if _client == null:
		_warn_before_init("group")
		return
	_client.group(type, id, props)


func register(props: Dictionary) -> void:
	if _client == null:
		_warn_before_init("register")
		return
	_client.register(props)


func identify(user_id: String) -> void:
	if _client == null:
		_warn_before_init("identify")
		return
	_client.identify(user_id)


func set_user_properties(props: Dictionary) -> void:
	if _client == null:
		_warn_before_init("set_user_properties")
		return
	_client.set_user_properties(props)


func set_user_properties_once(props: Dictionary) -> void:
	if _client == null:
		_warn_before_init("set_user_properties_once")
		return
	_client.set_user_properties_once(props)


func increment_user_property(name: String, by: float = 1.0) -> void:
	if _client == null:
		_warn_before_init("increment_user_property")
		return
	_client.increment_user_property(name, by)


## A logout. The queue and the outbox stay: they belong to the id that is going away,
## and the normal send still delivers them.
func reset() -> void:
	if _client == null:
		_warn_before_init("reset")
		return
	_attachments.clear_lines()
	_client.reset()
	_upload_http.cancel_request()


## The player turned analytics off: the client drops what it holds and stops filling, and
## `_send_one` keeps everything off the wire, so the timer and the beacon send nothing.
func opt_out() -> void:
	if _client == null:
		_warn_before_init("opt_out")
		return
	_attachments.stop_recording()
	_attachments.clear_lines()
	_client.opt_out()
	_upload_http.cancel_request()
	_update_processing()


## Consent given again. A request already on the wire finishes and is ignored.
func opt_in() -> void:
	if _client == null:
		_warn_before_init("opt_in")
		return
	_client.opt_in()
	_attachments.start_recording()
	_update_processing()


func is_opted_out() -> bool:
	if _client == null:
		return false
	return _client.is_opted_out()


## Sends what is queued now, instead of waiting for the next batch or interval.
func flush() -> void:
	if _client == null:
		_warn_before_init("flush")
		return
	_drain_errors()
	_client.flush()
	_send_one()


func distinct_id() -> String:
	if _client == null:
		_warn_before_init("distinct_id")
		return ""
	return _client.distinct_id()


## An error the game caught itself (§7.1): a handled report, with the backtrace around this
## call and the crumbs before it. The one thing that works on every version the SDK supports.
func capture_error(message: String, context: Dictionary = {}) -> void:
	if _client == null:
		_warn_before_init("capture_error")
		return
	_errors.note_capture(message, context)
	_drain_errors()
	_send_one()


func _on_tick() -> void:
	if _client == null:
		return
	_attachments.expire()
	_upload_one()
	# The engine's errors wait here for the main thread (Review Focus 3).
	_drain_errors()
	_client.tick()
	_client.save_if_dirty()
	_send_one()


## Sets the current screen. Names are sent as given, so keep IDs out of them.
func screen(name: String) -> void:
	if _client == null:
		_warn_before_init("screen")
		return
	_client.screen(name)


## Names a path by removing its query and fragment and replacing ID-like segments with *.
static func route_name(path: String) -> String:
	return Wire.route_name(path)


func _scene_entered(path: String) -> void:
	if _client != null and not path.is_empty():
		_client.screen(route_name(path))


func _on_scene_changed() -> void:
	if _errors == null:
		return
	var scene := get_tree().current_scene
	if scene == null:
		return
	if scene.scene_file_path.is_empty():
		_client.screen(str(scene.name))
	else:
		_scene_entered(scene.scene_file_path)
	if engine_hooks and not _closed and not _inactive and _client.measures("screen_load"):
		_screen_ms = _frame_end_ms


## Registers the engine logger on 4.5+, and says once what a game on 4.3 / 4.4 loses.
func _install_engine_logger(logs: bool) -> void:
	if not _errors.capture_errors and not logs:
		return
	if not _engine_supports_logger():
		if _errors.capture_errors:
			print(PRE_4_5_NOTICE)
		if logs:
			_attachments.logs_supported = false
			push_warning("duckpanel: device logs need Godot 4.5 or newer")
		return
	if logs and not is_opted_out():
		_attachments.start_recording()
	_logger = load(_own_dir().path_join(LOGGER_PATH)).new(
		_errors if _errors.capture_errors else null, _attachments if logs else null)
	OS.call("add_logger", _logger)


## One line, once, for a release export the engine keeps no stacks for: every report it sends will
## arrive without one, and nothing else would ever say why.
func _warn_if_the_export_has_no_call_stacks() -> void:
	# Only a release export loses its stacks. The editor and a debug export track them whatever the
	# setting says, so the line would be false there; and before 4.5 there is no `ScriptBacktrace`
	# to read at all (`_engine_supports_logger()` is the same 4.5), so no setting can give that
	# build a frame and the pre-4.5 line has already said what is missing.
	if in_editor or debug_build or not _engine_supports_logger():
		return
	if bool(ProjectSettings.get_setting(CALL_STACKS_SETTING, false)):
		return
	print(NO_CALL_STACKS_NOTICE)


## Whether the engine has `Logger` / `OS.add_logger` / `ScriptBacktrace`: 4.5 and up.
func _engine_supports_logger() -> bool:
	var version := engine_version
	if version == Vector2i.ZERO:
		var info := Engine.get_version_info()
		version = Vector2i(int(info["major"]), int(info["minor"]))
	return version.x > 4 or (version.x == 4 and version.y >= 5)


## Builds the reports the engine's logger left for this thread, and puts them on disk now: a
## game that dies right after an error still sends the batch it was in.
func _drain_errors() -> void:
	if _client.is_opted_out():
		_errors.clear()
		return
	var reports := _errors.drain()
	if reports.is_empty():
		return
	for report in reports:
		_client.send_error(report)
	_client.flush()
	_client.save_now()


## Posts the oldest batch that is due, unless one is already out.
func _send_one() -> void:
	# An `HTTPRequest` only sends from inside the tree, so a node that is out of it, or
	# a batch already out, waits for a later tick untouched. This is the only place a
	# request starts, so an opted-out player is stopped for the timer, `flush`, the
	# lifecycle flush and a late `request_completed` all at once.
	if _client == null or _client.is_opted_out() or not _sending.is_empty() or not is_inside_tree():
		return
	var send := _client.next_send()
	if send.is_empty():
		return
	_sending = send["batch_id"]
	var headers := PackedStringArray(["Content-Type: " + CONTENT_TYPE])
	var err := _http.request_raw(_url, headers, HTTPClient.METHOD_POST, send["body"])
	if err != OK:
		# The request never left the app, so nothing landed and nothing needs classifying:
		# handing the batch back as a retry sends it again later, one backoff step on.
		_sending = ""
		_client.send_result(send["batch_id"], "retry")


func _on_request_completed(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	var batch_id := _sending
	_sending = ""
	var outcome := Wire.classify(result, code)
	var answer: Variant = null
	if outcome == "ok" and not _attachments.held.is_empty():
		var json := JSON.new()
		if json.parse(body.get_string_from_utf8()) == OK:
			answer = json.data
	_client.send_result(batch_id, outcome, answer)
	_send_one()
	_upload_one()


func _upload_one() -> void:
	if _client == null or _client.is_opted_out() or not is_inside_tree():
		return
	var upload := _attachments.next_upload()
	if upload.is_empty():
		return
	var url := "%s/v1/attachments/%s?key=%s" % [_base, upload.id, _key.uri_encode()]
	var headers := PackedStringArray(["Content-Type: " + upload.type, "Authorization: Bearer " + upload.token])
	if _upload_http.request_raw(url, headers, HTTPClient.METHOD_PUT, upload.bytes) != OK:
		_attachments.upload_result(upload.id, "retry")


func _on_upload_completed(result: int, code: int, _headers: PackedStringArray, _body: PackedByteArray) -> void:
	_attachments.upload_result(_attachments.uploading, Wire.classify(result, code))
	_upload_one()


func _notification(what: int) -> void:
	# The app is closing or being backgrounded, and mobile OSes kill backgrounded apps
	# without a further warning: one last batch, then the queue goes to disk.
	match what:
		NOTIFICATION_WM_CLOSE_REQUEST, NOTIFICATION_APPLICATION_PAUSED, NOTIFICATION_APPLICATION_FOCUS_OUT:
			_inactive = true
			_screen_ms = -1
			_frame_end_ms = -1
			if what == NOTIFICATION_WM_CLOSE_REQUEST:
				_closed = true
				_update_processing()
			_land_everything()
		NOTIFICATION_APPLICATION_FOCUS_IN, NOTIFICATION_APPLICATION_RESUMED:
			_inactive = false
			if (what == NOTIFICATION_APPLICATION_RESUMED and engine_hooks and not _closed
					and _client != null and _client.measures("app_start")):
				_resume_ms = _client._mono_now()
			_last_frame = -2
			_update_processing()


## A hidden tab is the last moment the page gets: flush, persist, then beacon, because
## a page can be frozen before the request above completes.
func _listen_for_a_hidden_tab() -> void:
	_visibility = JavaScriptBridge.create_callback(_on_visibility_changed)
	JavaScriptBridge.get_interface("document").addEventListener("visibilitychange", _visibility)


func _on_visibility_changed(_args: Array) -> void:
	if JavaScriptBridge.get_interface("document").visibilityState != "hidden":
		return
	_land_everything()
	var navigator = JavaScriptBridge.get_interface("navigator")
	# A beacon is never compressed. The outbox keeps the batches, so the normal send
	# acknowledges them and the server dedupes whatever the beacon already delivered.
	for body in _client.beacon_bodies():
		navigator.sendBeacon(_url, body)


func _land_everything() -> void:
	if _client == null:
		return
	# An error that happened a moment ago is part of what a closing app has to land.
	_drain_errors()
	_client.background()
	_client.flush()
	_client.save_now()
	_send_one()


## This script's own folder: whatever name the install unpacked the add-on into.
func _own_dir() -> String:
	return get_script().resource_path.get_base_dir()


func _warn_before_init(call: String) -> void:
	push_warning("duckpanel: %s() before init(), ignored" % call)


func _now_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0)


func _no_capture_shown() -> bool:
	if not is_inside_tree():
		return false
	for node in get_tree().get_nodes_in_group(NO_SCREENSHOT_GROUP):
		if not node is CanvasItem or node.is_visible_in_tree():
			return true
	return false


func _mask_rects(image_size: Vector2i) -> Variant:
	var root := get_tree().root
	var factor := Vector2(image_size) / root.get_visible_rect().size
	var nodes := get_tree().get_nodes_in_group(MASK_GROUP)
	for kind in ["LineEdit", "TextEdit"]:
		nodes.append_array(root.find_children("*", kind, true, false))
	var rects: Array[Rect2i] = []
	for node in nodes:
		if node is CanvasItem and not node.is_visible_in_tree():
			continue
		var local: Variant = null
		if node is CanvasItem and node.get_viewport() == root:
			if node is Control:
				local = Rect2(Vector2.ZERO, node.size)
			elif node.has_method("get_rect"):
				local = node.get_rect()
		if not local is Rect2:
			push_warning("duckpanel: cannot mask %s, skipping screenshot" % node.get_class())
			return null
		var bounds: Rect2 = node.get_global_transform_with_canvas() * local
		var pixels := Rect2(bounds.position * factor, bounds.size * factor).grow(1)
		var start := Vector2i(pixels.position.floor())
		var end := Vector2i(pixels.end.ceil())
		var clipped := Rect2i(start, end - start).intersection(Rect2i(Vector2i.ZERO, image_size))
		if clipped.has_area():
			rects.append(clipped)
	return rects


static func _black_out(image: Image, rects: Array) -> void:
	for rect in rects:
		image.fill_rect(rect, Color.BLACK)


static func _limit_size(image: Image) -> void:
	var longest := maxi(image.get_width(), image.get_height())
	if longest > 1280:
		var size := Vector2(image.get_size()) * (1280.0 / longest)
		image.resize(maxi(1, roundi(size.x)), maxi(1, roundi(size.y)), Image.INTERPOLATE_BILINEAR)


func _masked_image(mask: bool) -> Image:
	if not drawn_frames or not is_inside_tree():
		return null
	var texture := get_tree().root.get_texture()
	if texture == null:
		return null
	var image := texture.get_image()
	if image == null or image.is_empty():
		return null
	if mask:
		var rects: Variant = _mask_rects(image.get_size())
		if rects == null:
			return null
		_black_out(image, rects)
	return image


func _screenshot(mask: bool) -> Dictionary:
	var image := _masked_image(mask)
	if image == null:
		return {}
	_limit_size(image)
	var encode := func(step: int) -> PackedByteArray:
		return image.save_jpg_to_buffer(0.75 if step == 0 else 0.4)
	return {"type": "image/jpeg", "encode": encode}
