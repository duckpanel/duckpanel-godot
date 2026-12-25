extends SceneTree

const SDK = preload("res://addons/duckpanel/duckpanel.gd")
const Version = preload("res://addons/duckpanel/version.gd")

var no_capture: Control
var now := 0.0
var sdk := SDK.new()
var reader := Thread.new()
var logger := WarningLogger.new()


class WarningLogger extends Logger:
	func _log_error(function, _file, _line, code, rationale, _notify, _type, _traces) -> void:
		if function == "push_warning":
			print(JSON.stringify({"warning": code if not code.is_empty() else rationale}))


func _initialize() -> void:
	print(JSON.stringify({"hello": {
		"sdk": SDK.Client.SDK_NAME,
		"version": Version.VERSION,
		"contract": "1.3",
		"capabilities": [
			"device_info", "app_version", "storage", "sync_storage",
			"lifecycle", "gzip", "auto_errors", "dev_environment", "release_on_events",
			"groups", "session_start", "screen_on_events", "app_start", "screen_load", "hangs", "frames", "network", "screenshot", "logs",
		],
		"skips": {
			"C-PLAT-4": "GDScript has no exception objects.",
			"C-PLAT-9": "Native Godot has no browser beacon.",
			"C-PLAT-11": "Engine error hooks require native tests.",
		},
	}}))
	# Give the headless game a project version for the app_version fallback.
	ProjectSettings.set_setting("application/config/version", "1.0.0")
	sdk.monotonic_ms = func(): return now
	sdk.engine_hooks = false
	root.add_child(sdk)
	OS.add_logger(logger)
	reader.start(_read_commands)


func _read_commands() -> void:
	while true:
		# The report-budget command exceeds the default 1024-byte buffer.
		var line := OS.read_string_from_stdin(1024 * 1024)
		if line.is_empty():
			quit.call_deferred()
			return
		var command: Dictionary = JSON.parse_string(line)
		_execute.call_deferred(command)
		if command.cmd == "close":
			return


func _execute(command: Dictionary) -> void:
	var value = null
	var options: Dictionary = command.get("options", {})
	# Untyped: the group limits send props that are not an object, which the SDK must refuse itself.
	var props = command.get("props", {})
	match command.cmd:
		"init":
			if options.get("network_name") == "test":
				options.network_name = _network_name
			if options.get("before_attachment") == "test":
				options.before_attachment = func(info):
					if info.kind == "screenshot":
						return false
					info.lines = [JSON.stringify({
						"kind": info.kind, "screen_name": info.screen_name,
						"error_type": info.error_type, "handled": info.handled,
						"fatal": info.fatal, "count": info.lines.size(),
					})]
					return true
			sdk.init(command.key, options.get("endpoint", ""), options)
		"attachment_source":
			if command.has("log"):
				var lines: Array = command.log
				sdk._attachments.log_source = func(): return lines.duplicate()
			var shot = command.get("screenshot")
			sdk._attachments.source = func(mask: bool) -> Dictionary:
				if shot == null or (mask and command.get("masking") == "unavailable"):
					return {}
				var encode := func(step: int) -> PackedByteArray:
					var data := PackedByteArray()
					data.resize(int(shot.bytes if step == 0 else shot.get("reencoded_bytes", shot.bytes)))
					data.fill(0)
					return data
				return {"type": "image/" + shot.format, "encode": encode}
		"mark_no_capture":
			if command.on and not is_instance_valid(no_capture):
				no_capture = Control.new()
				no_capture.add_to_group(SDK.NO_SCREENSHOT_GROUP)
				root.add_child(no_capture)
			elif not command.on and is_instance_valid(no_capture):
				no_capture.free()
		"endpoint_name": value = SDK.Wire.endpoint_name(command.url)
		"perf_start": sdk._client.record_app_start(command.duration_ms, command.kind)
		"perf_screen": sdk._client.record_screen_load(command.duration_ms)
		"perf_frames":
			for ms in command.durations_ms:
				sdk._client.record_frame(ms)
		"perf_calls":
			for entry in command.calls:
				sdk._measure_call(entry.url, entry.method, entry.duration_ms, entry.get("status", 0))
		"perf_hang": sdk._client.record_hang(command.duration_ms)
		"endpoint": value = SDK.resolve_endpoint(command.get("endpoint", ""))
		"clock":
			now += command.advance_ms
			sdk._on_tick()
		"screen": sdk.screen(command.name)
		"route": sdk._scene_entered(command.path)
		"route_name": value = SDK.route_name(command.route)
		"time": sdk.time(command.name)
		"time_end": sdk.time_end(command.name, props)
		"track": sdk.track(command.event, props, options)
		"identify": sdk.identify(command.user_id)
		"set": sdk.set_user_properties(props)
		"set_once": sdk.set_user_properties_once(props)
		"add":
			if props.size() != 1:
				_error(command.id, "Godot increments one property per call")
				return
			sdk.increment_user_property(props.keys()[0], props.values()[0])
		"group": sdk.group(command.type, command.get("group_id"), command.get("props"))
		"register": sdk.register(props)
		"reset": sdk.reset()
		"opt_out": sdk.opt_out()
		"opt_in": sdk.opt_in()
		"has_opted_out": value = sdk.is_opted_out()
		"capture_error":
			if command.get("unhandled", false):
				sdk._errors.note_engine_error("", "", 0, command.message, "", [])
				sdk._drain_errors()
			else:
				sdk.capture_error(command.message, command.get("context", {}))
		"flush":
			sdk.flush()
			if not sdk._sending.is_empty():
				await sdk._http.request_completed
		"background": sdk.notification(Node.NOTIFICATION_APPLICATION_PAUSED)
		"close": sdk.notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)
		"ttl_days": value = SDK.Wire.ttl_days(command.ttl, int(command.time_ms))
		_:
			_error(command.id, "Unknown command: " + command.cmd)
			return
	print(JSON.stringify({"id": command.id, "ok": true, "value": value}))
	if command.cmd == "close":
		quit()


func _network_name(url: String, _method: String, default_name: String) -> Variant:
	if "/drop/" in url:
		return null
	return "renamed" if "/rename/" in url else default_name


func _error(id, message: String) -> void:
	print(JSON.stringify({"id": id, "ok": false, "error": message}))


func _finalize() -> void:
	reader.wait_to_finish()
	OS.remove_logger(logger)
