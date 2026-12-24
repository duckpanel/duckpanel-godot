extends RefCounted
## Decide whether an admitted error can carry a screenshot and hold its encoded bytes.

const Wire = preload("wire.gd")
const MAX_BYTES := 307200
const MAX_HELD_BYTES := 5242880

var source := func(_mask: bool) -> Dictionary: return {}
var no_capture_shown := func() -> bool: return false
var clock_ms: Callable
var mono_ms: Callable
var held := {}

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
	if is_same(opts.get("attach_logs"), true):
		push_warning("duckpanel: device logs are not supported yet")
	var patterns = opts.get("no_screenshot_on", [])
	if patterns is Array and patterns.all(func(p): return p is String):
		_patterns = patterns.duplicate()
	else:
		push_warning("duckpanel: invalid no_screenshot_on, disabling screenshots")
		_enabled = false
	_has_veto = opts.has("before_attachment")
	if opts.get("before_attachment") is Callable:
		_veto = opts.before_attachment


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
	if not _enabled or not is_same(report.get("$mechanism"), "exception"):
		return
	if not (_all or is_same(report.get("$handled"), false) or is_same(report.get("$fatal"), true)):
		return
	if mono_ms.call() < _next_ms or screen_blocked(_patterns, screen) or no_capture_shown.call():
		return
	if held.size() >= 10:
		return
	if _has_veto:
		var info := {
			"kind": "screenshot", "screen_name": null if screen.is_empty() else screen,
			"error_type": report.get("$error_type"), "handled": report.get("$handled"),
			"fatal": report.get("$fatal"),
		}
		if not _veto.is_valid() or not is_same(_veto.call(info), true):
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
	var total := bytes.size()
	for item in held.values():
		total += item.bytes.size()
	if total > MAX_HELD_BYTES:
		return
	var id := Wire.uuid4()
	held[id] = {"bytes": bytes, "type": picture.type, "at": clock_ms.call()}
	report["$attachments"] = [{"id": id, "kind": "screenshot", "bytes": bytes.size()}]
