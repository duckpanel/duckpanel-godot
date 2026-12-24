extends RefCounted
## Error capture: the `$error` report of the wire (§7.2), the device rate limit (§7.3) and the
## trail of what the game did before it.
##
## Two things reach it. `capture_error` is the game reporting an error itself, on the main
## thread. Engine script errors arrive through `error_logger.gd` (4.5+), which may run on any
## thread: it leaves plain data here, and the main thread builds the reports in `drain`.
##
## What is never read: a script's variables. A backtrace is read for a frame's function, file
## and line only, and it is captured with `Engine.capture_script_backtraces(false)` (Global
## Constraints, §7.4).

## The wire's caps on a report (§7.2, `ingest/wire.rs`): a whole-report budget and a cap per
## part, which put together exceed it, so the budget is enforced here too.
const MAX_REPORT_BYTES := 64 * 1024
const MAX_MESSAGE_BYTES := 8 * 1024
const MAX_FIELD_BYTES := 1024
const MAX_FRAMES := 100
const MAX_CRUMBS := 100
const MAX_CRUMB_BYTES := 2 * 1024

## What the client puts around a report before the server counts it: the super props, the auto
## props and `$session_id`. A report trimmed to exactly the cap is one the server refuses —
## with the whole batch it rides in.
const CLIENT_PROPS_RESERVE_BYTES := 1024

## §7.3: at most this many reports a minute for one key, which is type + message + top frame.
const PER_MINUTE := 5
const WINDOW_MS := 60 * 1000
## Past this many keys, the ones whose window has closed are dropped.
const MAX_KEYS := 1000

## The SDK's own code: a frame here is not the game's, so it is not in-app.
const ADDONS_DIR := "res://addons/"

## The type a report the game makes itself carries: Godot has no error classes to name.
const HANDLED_TYPE := "Error"
## The type an engine script error carries.
const SCRIPT_ERROR_TYPE := "ScriptError"

var capture_errors := true
var environment := "production"
var release := ""
var screen_name := ""
var attach := Callable()
## Called with the report; returns it (edited or not), or `null` to drop it (§7.4).
var before_send: Callable
## The clock the limiter and the crumbs read, in milliseconds. The node passes its own.
var clock_ms: Callable

var _trail: Array[Dictionary] = []
## The rate limiter's windows: one key to the admissions inside the last minute.
var _windows := {}
## Whether the engine can read a backtrace at all. 4.3 / 4.4 have no `ScriptBacktrace`, so their
## reports carry no frames; the node's version seam does not reach this, so the flag is its own.
var backtraces_supported := true
## The raw material of every report not built yet, from whichever thread saw the error.
var _pending: Array[Dictionary] = []
var _mutex := Mutex.new()
## Set while a report is being built and queued: a failure inside the SDK's own capture path
## is dropped where it happens rather than turned into another report (Review Focus 2).
var _busy := false


func _init(opts: Dictionary, clock: Callable) -> void:
	clock_ms = clock
	backtraces_supported = Engine.has_method("capture_script_backtraces")
	capture_errors = bool(opts.get("capture_errors", true))
	var chosen := str(opts.get("environment", ""))
	environment = chosen if not chosen.is_empty() else default_environment()
	before_send = opts.get("before_send", Callable())
	# §7.2: the app's version is the project's own, and `+<build>` is Godot's business.
	release = str(opts.get("release", ProjectSettings.get_setting("application/config/version", "")))


## `development` when the game runs from the editor, `production` otherwise (Global
## Constraints).
static func default_environment() -> String:
	return "development" if OS.has_feature("editor") else "production"


## One tracked event in the trail: the game's own name and props, which are sent anyway.
func add_event_crumb(event: String, props: Dictionary) -> void:
	_add_crumb({"t": _now(), "kind": "event", "message": event, "data": props.duplicate(true)})


## One step of what the game was doing, capped as it goes in.
func add_crumb(kind: String, message: String, data: Dictionary = {}) -> void:
	var crumb := {"t": _now(), "kind": kind, "message": message}
	if not data.is_empty():
		crumb["data"] = data.duplicate(true)
	_add_crumb(crumb)


## The crumbs before an error, oldest first.
func trail() -> Array:
	return _trail.duplicate(true)


func clear_trail() -> void:
	_trail.clear()


## Discard the trail and any reports still waiting for the main thread.
func clear() -> void:
	clear_trail()
	_mutex.lock()
	_pending.clear()
	_mutex.unlock()


## A report the game made itself. Safe from any thread, though today only the main one calls it.
func note_capture(message: String, context: Dictionary = {}) -> void:
	# `finite` and not `duplicate(true)`: it is the same deep copy the report needs, one container
	# per level and `null` past the budget, and a context that holds itself makes `duplicate(true)`
	# recurse until the engine gives up — an engine error printed from inside the SDK's own capture
	# path, and a report so deep that the next copy of it errors again.
	_note({
		"type": HANDLED_TYPE,
		"message": message,
		"frames": _captured_frames(),
		"handled": true,
		"context": finite(context),
	})


## One engine script error, from `error_logger.gd`, on whichever thread raised it. Only plain
## data is left behind: the report is built on the main thread, which is where the client, the
## trail and `before_send` belong (Review Focus 3).
func note_engine_error(function: String, file: String, line: int, code: String, rationale: String, backtraces: Array) -> void:
	# Two reasons to drop it: the SDK's own failure caught mid-capture is not a report, and
	# automatic capture can be turned off.
	if _busy or not capture_errors:
		return
	_note({
		"type": SCRIPT_ERROR_TYPE,
		"message": rationale if not rationale.is_empty() else code,
		"frames": _frames_of(backtraces, function, file, line),
		"handled": false,
		"context": {},
	})


## Hands one report's raw material to the main thread: a worker appends while the tick is
## draining, and neither may see half of the other's list.
func _note(source: Dictionary) -> void:
	_mutex.lock()
	_pending.append(source)
	_mutex.unlock()


## The reports that are due, built here and in order. Main thread only: it reads the trail,
## calls `before_send` and touches the rate limiter.
func drain() -> Array:
	_mutex.lock()
	var sources := _pending
	_pending = []
	_mutex.unlock()
	if sources.is_empty():
		return []
	var reports: Array = []
	_busy = true
	for source in sources:
		var report := _report_of(source)
		if not report.is_empty():
			reports.append(report)
	_busy = false
	return reports


## One wire frame: `res://addons/` is the SDK's own code, every other `res://` file is the
## game's. An engine file is neither.
func frame(function: String, file: String, line: int) -> Dictionary:
	var result := {
		"function": cut(function, MAX_FIELD_BYTES),
		"file": cut(file, MAX_FIELD_BYTES),
		"in_app": in_app(file),
	}
	if line >= 1:
		result["line"] = line
	return result


static func in_app(file: String) -> bool:
	return file.begins_with("res://") and not file.begins_with(ADDONS_DIR)


## The limiter's key: what the server fingerprints an issue on, so a storm of one error spends
## one allowance.
static func limit_key(report: Dictionary) -> String:
	var frames: Array = report.get("$frames", [])
	var top: Dictionary = frames[0] if not frames.is_empty() and frames[0] is Dictionary else {}
	return "%s\n%s\n%s\n%s\n%s" % [
		report.get("$error_type", ""),
		report.get("$error_message", ""),
		top.get("function", ""),
		top.get("file", ""),
		top.get("line", ""),
	]


## A string inside `max_bytes` of UTF-8, which is what the wire counts.
static func cut(text: String, max_bytes: int) -> String:
	var bytes := text.to_utf8_buffer()
	if bytes.size() <= max_bytes:
		return text
	# Back up while the first excluded byte continues a character.
	while max_bytes > 0 and (bytes[max_bytes] & 0xC0) == 0x80:
		max_bytes -= 1
	return bytes.slice(0, max_bytes).get_string_from_utf8()


func _add_crumb(crumb: Dictionary) -> void:
	_trail.append(_fitted(crumb))
	while _trail.size() > MAX_CRUMBS:
		_trail.pop_front()


## A crumb at the wire's 2 KiB: the data goes first, because the message is what a reader needs
## to know what the game was doing.
func _fitted(crumb: Dictionary) -> Dictionary:
	var fitted := crumb
	if _json_bytes(fitted) < 0 or _json_bytes(fitted) > MAX_CRUMB_BYTES:
		fitted.erase("data")
	var message := str(fitted.get("message", ""))
	while _json_bytes(fitted) > MAX_CRUMB_BYTES and message.length() > 1:
		message = message.substr(0, message.length() / 2)
		fitted["message"] = message
	return fitted


## The current backtrace's frames, with the SDK's own dropped from the top, and none at all on
## 4.3 / 4.4, where there is no way to read one. The variables are never captured.
func _captured_frames() -> Array:
	if not backtraces_supported:
		return []
	var frames := _frames_from(Engine.call("capture_script_backtraces", false))
	while not frames.is_empty() and str(frames[0].get("file", "")).begins_with(ADDONS_DIR):
		frames.pop_front()
	return frames


## The frames of the first captured backtrace, or the one the engine named when it captured
## none: `(function, file, line)` is what the error itself carries.
func _frames_of(backtraces: Array, function: String, file: String, line: int) -> Array:
	var frames := _frames_from(backtraces)
	if frames.is_empty():
		frames.append(frame(function, file, line))
	return frames


## One captured backtrace as wire frames: only `get_frame_function`, `get_frame_file` and
## `get_frame_line` are read, never a variable (Global Constraints).
func _frames_from(backtraces: Array) -> Array:
	var frames: Array = []
	if backtraces.is_empty():
		return frames
	var trace: Variant = backtraces[0]
	for i in trace.get_frame_count():
		frames.append(frame(trace.get_frame_function(i), trace.get_frame_file(i), trace.get_frame_line(i)))
		if frames.size() >= MAX_FRAMES:
			break
	return frames


## The `$error` props, or `{}` when the report is dropped: by `before_send`, or by the rate
## limit, which counts what it holds back.
func _report_of(source: Dictionary) -> Dictionary:
	var report := {
		"$error_type": cut(str(source["type"]), MAX_FIELD_BYTES),
		"$error_message": cut(str(source["message"]), MAX_MESSAGE_BYTES),
		"$frames": source["frames"],
		"$trail": trail(),
		"$handled": bool(source["handled"]),
		"$mechanism": "exception",
		"$fatal": false,
		"$repeats": 0,
		"$environment": environment,
	}
	if not screen_name.is_empty():
		report["$screen_name"] = screen_name
	if not release.is_empty():
		report["$release"] = cut(release, MAX_FIELD_BYTES)
	var context: Dictionary = source["context"]
	if not context.is_empty():
		report["$context"] = context

	var report_after: Variant = report
	if before_send.is_valid():
		report_after = before_send.call(report)
		if not report_after is Dictionary:
			# Dropped, or a hook that failed: either way there is no report.
			return {}
	var admit := _admit(limit_key(report_after))
	if not admit["send"]:
		return {}
	report_after["$repeats"] = admit["repeats"]
	# JSON has no infinity: Godot writes one as `1e99999`, which the server refuses the whole
	# batch over. The report path skips `Wire.invalid_reason`, so it is neutralised here instead,
	# as the web SDK's JSON round-trip does — and in `send_error` too, for what the client merges
	# in after this.
	report_after = finite(report_after)
	if attach.is_valid():
		attach.call(report_after, screen_name)
	_hold_to_budget(report_after)
	return report_after


## §7.3's limiter: `PER_MINUTE` reports a minute for one key, and the ones held back are counted
## so the next report sent for that key carries the count.
func _admit(key: String) -> Dictionary:
	var now := _now()
	var window: Variant = _windows.get(key)
	if window == null:
		if _windows.size() >= MAX_KEYS:
			_evict(now)
		window = {"admitted": [], "suppressed": 0}
		_windows[key] = window
	var admitted: Array = window["admitted"].filter(func(when: int) -> bool: return now - when < WINDOW_MS)
	window["admitted"] = admitted
	if admitted.size() >= PER_MINUTE:
		window["suppressed"] = int(window["suppressed"]) + 1
		return {"send": false, "repeats": 0}
	admitted.append(now)
	var repeats := int(window["suppressed"])
	window["suppressed"] = 0
	return {"send": true, "repeats": repeats}


## A storm with varying messages is one key per message, so the keys whose window has closed go.
func _evict(now: int) -> void:
	for key in _windows.keys():
		var admitted: Array = _windows[key]["admitted"]
		var newest: int = admitted[admitted.size() - 1] if not admitted.is_empty() else -1
		if newest < 0 or now - newest >= WINDOW_MS:
			_windows.erase(key)


## Drops content until the report fits the wire's 64 KiB: the trail from its oldest crumb, then
## the frames from the deepest, and the context only as a last resort. The top frames are what
## an issue is fingerprinted on, so they are the last to go.
func _hold_to_budget(report: Dictionary) -> void:
	var budget := MAX_REPORT_BYTES - CLIENT_PROPS_RESERVE_BYTES
	if _json_bytes(report) < 0:
		# A context JSON cannot encode costs only the context, not the report.
		report.erase("$context")
	var crumbs: Array = report.get("$trail", [])
	while not crumbs.is_empty() and _json_bytes(report) > budget:
		crumbs.pop_front()
	var frames: Array = report.get("$frames", [])
	while not frames.is_empty() and _json_bytes(report) > budget:
		frames.pop_back()
	if _json_bytes(report) > budget:
		report.erase("$context")


## `value` as JSON can carry it, at most `budget` containers deep: every infinity becomes `null`
## (JSON has no infinity), and so does everything past the budget. Inside a report it is one
## container less, because the report is the first container and a game's `$context` the second:
## `$context` survives 31 of those 32 levels.
## Fresh containers, never the caller's own: a typed `Array[float]` or `Dictionary[String, float]`
## refuses the `null` an infinity becomes, so writing in place would leave the infinity in and
## print two engine errors from inside the SDK's capture path.
## shortcut: past the budget the whole branch becomes `null` instead of the value it held, so
## nothing nested deeper than the budget ever reaches the wire and a container that holds itself
## ends in that `null`. A legitimate context nested past the budget loses that branch: the price
## of a rule that wants no depth cap anywhere else.
static func finite(value: Variant, budget: int = 32) -> Variant:
	if budget <= 0:
		return null
	if value is float and is_inf(value):
		return null
	if value is Dictionary:
		var out := {}
		for key in value:
			out[key] = finite(value[key], budget - 1)
		return out
	# A packed float array cannot hold the null an infinity becomes: a plain array can.
	if value is Array or value is PackedFloat32Array or value is PackedFloat64Array:
		var list := []
		for i in value.size():
			list.append(finite(value[i], budget - 1))
		return list
	return value


## A value's size as JSON in bytes, or -1 when JSON cannot encode it at all.
static func _json_bytes(value: Variant) -> int:
	var text := JSON.stringify(value)
	return -1 if text.is_empty() else text.to_utf8_buffer().size()


func _now() -> int:
	return int(clock_ms.call())
