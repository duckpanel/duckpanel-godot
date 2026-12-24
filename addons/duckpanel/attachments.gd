extends RefCounted
## Decide whether an admitted error can carry attachments and hold their encoded bytes.

const Wire = preload("wire.gd")
const MAX_AGE_MS := 86400000
const MAX_BYTES := 307200
const MAX_HELD_BYTES := 5242880

var logs_supported := true
var log_source: Callable = _snapshot
var source := func(_mask: bool) -> Dictionary: return {}
var no_capture_shown := func() -> bool: return false
var clock_ms: Callable
var mono_ms: Callable
var held := {}
var uploading := ""

var _lines := []
var _lines_mutex := Mutex.new()
var _recording := false
var _sgr := RegEx.create_from_string("\u001b\\[[0-9;]*m")
var _logs := false
var _enabled := false
var _all := false
var _mask := true
var _patterns := []
var _veto := Callable()
var _has_veto := false
var _next_ms := 0.0


func _init(opts: Dictionary, clock: Callable, mono: Callable) -> void:
	clock_ms = clock
	mono_ms = mono
	_enabled = is_same(opts.get("attach_screenshot"), true)
	_mask = not is_same(opts.get("mask"), false)
	_all = is_same(opts.get("attach_on"), "all")
	if opts.has("attach_on") and not _all:
		push_warning("duckpanel: invalid attach_on, using unhandled and fatal errors only")
	_logs = is_same(opts.get("attach_logs"), true)
	var patterns = opts.get("no_screenshot_on", [])
	if patterns is Array and patterns.all(func(p): return p is String):
		_patterns = patterns.duplicate()
	else:
		push_warning("duckpanel: invalid no_screenshot_on, disabling screenshots")
		_enabled = false
	_has_veto = opts.has("before_attachment")
	if opts.get("before_attachment") is Callable:
		_veto = opts.before_attachment


func start_recording() -> void:
	_lines_mutex.lock()
	_recording = _logs and logs_supported
	_lines_mutex.unlock()


func stop_recording() -> void:
	_lines_mutex.lock()
	_recording = false
	_lines_mutex.unlock()


func clear_lines() -> void:
	_lines_mutex.lock()
	_lines.clear()
	_lines_mutex.unlock()


func _snapshot() -> Array:
	_lines_mutex.lock()
	var snapshot := _lines.duplicate()
	_lines_mutex.unlock()
	return snapshot


# Engine callbacks can arrive on any thread. Keep each message together.
func add_output(message: String) -> void:
	_lines_mutex.lock()
	if _recording:
		for piece in _sgr.sub(message, "", true).trim_suffix("\n").split("\n"):
			_append_line(piece)
	_lines_mutex.unlock()


func add_engine_error(function: String, file: String, line: int, code: String, rationale: String, error_type: int) -> void:
	# Engine error types in enum order, also parseable on 4.3 and 4.4.
	const KINDS := ["ERROR", "WARNING", "SCRIPT ERROR", "SHADER ERROR"]
	var kind: String = KINDS[error_type] if error_type >= 0 and error_type < KINDS.size() else "ERROR"
	var message := "%s: %s" % [kind, code if rationale.is_empty() else rationale]
	var location := "   at: %s (%s:%d)" % [function, file, line]
	_lines_mutex.lock()
	if _recording:
		_append_line(message)
		_append_line(location)
	_lines_mutex.unlock()


func _append_line(line: String) -> void:
	_lines.append(cut_utf8(line, 2048))
	if _lines.size() > 500:
		_lines.pop_front()


static func screen_blocked(patterns: Array, screen: String) -> bool:
	if screen.is_empty():
		return not patterns.is_empty()
	for pattern in patterns:
		if _matches(pattern, screen):
			return true
	return false


## Only * is special. Reserve the suffix so an earlier occurrence cannot consume it.
static func _matches(pattern: String, screen: String) -> bool:
	var parts := pattern.split("*")
	if parts.size() == 1:
		return screen == pattern
	if not screen.begins_with(parts[0]) or not screen.ends_with(parts[-1]):
		return false
	var pos := parts[0].length()
	for i in range(1, parts.size() - 1):
		if parts[i].is_empty():
			continue
		pos = screen.find(parts[i], pos)
		if pos < 0:
			return false
		pos += parts[i].length()
	return pos <= screen.length() - parts[-1].length()


func attach(report: Dictionary, screen: String) -> void:
	if not is_same(report.get("$mechanism"), "exception"):
		return
	if not (_all or is_same(report.get("$handled"), false) or is_same(report.get("$fatal"), true)):
		return
	if _enabled:
		_screenshot(report, screen)
	if _logs and logs_supported and held.size() < 10:
		_log(report, screen)


static func cut_utf8(line: String, max_bytes: int) -> String:
	var bytes := line.to_utf8_buffer()
	if bytes.size() <= max_bytes:
		return line
	while max_bytes > 0 and (bytes[max_bytes] & 0xc0) == 0x80:
		max_bytes -= 1
	return bytes.slice(0, max_bytes).get_string_from_utf8()


static func cap_lines(lines: Array) -> Array:
	var capped := []
	var remaining := 262144
	for i in range(lines.size() - 1, maxi(-1, lines.size() - 501), -1):
		var line := cut_utf8(lines[i], 2048)
		remaining -= line.to_utf8_buffer().size()
		if remaining < 0:
			break
		capped.append(line)
		remaining -= 1 # Newline before the next older line.
	capped.reverse()
	return capped


func _info(kind: String, report: Dictionary, screen: String) -> Dictionary:
	return {
		"kind": kind, "screen_name": null if screen.is_empty() else screen,
		"error_type": report.get("$error_type"), "handled": report.get("$handled"),
		"fatal": report.get("$fatal"),
	}


func _keep(info: Dictionary) -> bool:
	return _veto.is_valid() and is_same(_veto.call(info), true)


func _log(report: Dictionary, screen: String) -> void:
	var lines := cap_lines(log_source.call())
	if lines.is_empty():
		return
	if _has_veto:
		var info := _info("log", report, screen)
		info.lines = lines
		if not _keep(info):
			return
		var edited = info.get("lines")
		if not edited is Array or not edited.all(func(line): return line is String):
			return
		lines = cap_lines(edited)
		if lines.is_empty():
			return
	var bytes := "\n".join(lines).to_utf8_buffer().compress(FileAccess.COMPRESSION_GZIP)
	_hold(report, "log", "text/plain", bytes)


func _screenshot(report: Dictionary, screen: String) -> void:
	if mono_ms.call() < _next_ms or screen_blocked(_patterns, screen) or no_capture_shown.call():
		return
	if held.size() >= 10:
		return
	if _has_veto and not _keep(_info("screenshot", report, screen)):
		return

	_next_ms = mono_ms.call() + 2000
	var picture: Dictionary = source.call(_mask)
	if picture.is_empty():
		return
	var bytes: PackedByteArray = picture.encode.call(0)
	if bytes.size() > MAX_BYTES:
		bytes = picture.encode.call(1)
	if bytes.is_empty() or bytes.size() > MAX_BYTES:
		return
	_hold(report, "screenshot", picture.type, bytes)


func _hold(report: Dictionary, kind: String, content_type: String, bytes: PackedByteArray) -> void:
	var total := bytes.size()
	for item in held.values():
		total += item.bytes.size()
	if total > MAX_HELD_BYTES:
		return
	var id := Wire.uuid4()
	held[id] = {"bytes": bytes, "type": content_type, "at": clock_ms.call()}
	if not report.has("$attachments"):
		report["$attachments"] = []
	report["$attachments"].append({"id": id, "kind": kind, "bytes": bytes.size()})


func answered(ids: Array, answer: Variant) -> void:
	var wanted = answer.get("attachments") if answer is Dictionary else null
	var remaining := ids.duplicate()
	if wanted is Array:
		for item in wanted:
			if not item is Dictionary:
				continue
			var id = item.get("id")
			var token = item.get("token")
			if id is String and id in remaining and held.has(id) and _valid_token(token):
				held[id].merge({"token": token, "attempts": 0, "next_at": 0}, true)
				remaining.erase(id)
	forget(remaining)


func _valid_token(token: Variant) -> bool:
	if not token is String or token.is_empty():
		return false
	for i in token.length():
		var code: int = token.unicode_at(i)
		if code < 32 or code == 127:
			return false
	return true


func forget(ids: Array) -> void:
	for id in ids:
		held.erase(id)


func clear() -> void:
	held.clear()
	uploading = ""


func expire() -> void:
	var now: int = clock_ms.call()
	for id in held.keys():
		if now - held[id].at >= MAX_AGE_MS:
			held.erase(id)


func next_upload() -> Dictionary:
	if not uploading.is_empty():
		return {}
	expire()
	var now: int = clock_ms.call()
	for id in held:
		var item: Dictionary = held[id]
		if item.has("token") and item.next_at <= now:
			uploading = id
			return {"id": id, "token": item.token, "type": item.type, "bytes": item.bytes}
	return {}


func upload_result(id: String, result: String) -> void:
	if id == uploading:
		uploading = ""
	if not held.has(id):
		return
	var item: Dictionary = held[id]
	if result == "retry":
		item.attempts += 1
		var now: int = clock_ms.call()
		if item.attempts < 5 and now - item.at < MAX_AGE_MS:
			item.next_at = now + Wire.backoff_ms(item.attempts - 1, randf())
			return
	held.erase(id)
