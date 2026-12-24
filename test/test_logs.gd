extends RefCounted

const Attachments = preload("res://addons/duckpanel/attachments.gd")
const FakeClock = preload("res://test/test_client.gd").FakeClock

var t
var clock := FakeClock.new()
var lines := ["one", "deuxé"]
var reads := 0


func _logs(opts := {"attach_logs": true}) -> Attachments:
	var a := Attachments.new(opts, clock.ms, clock.ms)
	a.log_source = func():
		reads += 1
		return lines
	a.source = func(_mask): return {"type": "image/jpeg", "encode": func(_step): return PackedByteArray([1])}
	return a


func _report(a: Attachments, handled := false, fatal := false, mechanism := "exception", screen := "") -> Array:
	var report := {"$mechanism": mechanism, "$error_type": "Error", "$handled": handled, "$fatal": fatal}
	a.attach(report, screen)
	return report.get("$attachments", [])


func _text(bytes: PackedByteArray) -> String:
	return bytes.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP).get_string_from_utf8()


func test_listing() -> void:
	var a := _logs()
	var items := _report(a)
	t.assert_eq(items.size(), 1, "one log")
	if items.is_empty():
		return
	var item = items[0]
	var uuid := RegEx.new()
	uuid.compile("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
	t.assert_true(uuid.search(item.id) != null, "uuid4")
	var held = a.held[item.id]
	t.assert_eq(item, {"id": item.id, "kind": "log", "bytes": held.bytes.size()}, "listing")
	t.assert_eq(held.type, "text/plain", "content type")
	t.assert_eq(held.at, clock.now, "wall clock")
	t.assert_eq(_text(held.bytes), "one\ndeuxé", "gzip")


func test_eligibility() -> void:
	t.assert_eq(_report(_logs({})), [], "default")
	t.assert_eq(_report(_logs({"attach_logs": "yes"})), [], "strict opt-in")
	var a := _logs()
	a.logs_supported = false
	t.assert_eq(_report(a), [], "unsupported")
	a.logs_supported = true
	t.assert_eq(_report(a, true), [], "handled")
	t.assert_eq(_report(a, false, true, "hang"), [], "not exception")
	t.assert_eq(reads, 0, "no reads")
	t.assert_eq(_report(a, true, true).size(), 1, "fatal")
	t.assert_eq(_report(_logs({"attach_logs": true, "attach_on": "all"}), true).size(), 1, "all")
	lines.clear()
	t.assert_eq(_report(a), [], "no lines")


func test_screenshot_rules() -> void:
	var both := {"attach_logs": true, "attach_screenshot": true}
	var a := _logs(both)
	t.assert_eq(_report(a).map(func(i): return i.kind), ["screenshot", "log"], "order")
	for i in 2:
		t.assert_eq(_report(a)[0].kind, "log", "no window")
	a = _logs(both)
	a.source = func(_mask): return {}
	t.assert_eq(_report(a)[0].kind, "log", "mask unavailable")
	both.no_screenshot_on = ["*"]
	a = _logs(both)
	a.no_capture_shown = func(): return true
	t.assert_eq(_report(a)[0].kind, "log", "unknown screen and marker")


func test_caps() -> void:
	for ch in ["é", "€", "😀"]:
		var size: int = ch.to_utf8_buffer().size()
		t.assert_eq(Attachments.cut_utf8("x" + ch, size), "x", "partial")
		t.assert_eq(Attachments.cut_utf8("x" + ch, size + 1), "x" + ch, "exact")
	lines.clear()
	for i in range(1, 600):
		lines.append("L%d" % i)
	lines.append("é".repeat(3000))
	var a := _logs()
	var expected := lines.slice(100)
	expected[-1] = "é".repeat(1024)
	t.assert_eq(_text(a.held[_report(a)[0].id].bytes), "\n".join(expected), "last 500")
	lines.clear()
	for i in 500:
		lines.append(str(i).rpad(2048, "x"))
	t.assert_true(Attachments.cap_lines(lines) == lines.slice(-127), "count separators too")


func test_veto_edits() -> void:
	lines = ["x".repeat(3000)]
	var edit := func(info):
		t.assert_eq(info, {"kind": "log", "screen_name": null, "error_type": "Error",
			"handled": false, "fatal": false, "lines": ["x".repeat(2048)]}, "capped info")
		info.lines[0] = "edited"
		return true
	var a := _logs({"attach_logs": true, "before_attachment": edit})
	t.assert_eq(_text(a.held[_report(a)[0].id].bytes), "edited", "in place")
	t.assert_eq(lines[0].length(), 3000, "source unchanged")
	var replace := func(info):
		if info.kind == "screenshot":
			return false
		t.assert_eq(info.screen_name, "Home", "known screen")
		info.lines = ["é".repeat(3000)]
		return true
	a = _logs({"attach_logs": true, "attach_screenshot": true, "before_attachment": replace})
	var items := _report(a, false, false, "exception", "Home")
	t.assert_eq(items.size(), 1, "only log")
	t.assert_eq(_text(a.held[items[0].id].bytes), "é".repeat(1024), "replacement capped")


func test_veto_drops() -> void:
	var broken = preload("res://test/errors_on_purpose.gd").new()
	broken.calls = 1
	for hook in [func(_i): return false, func(_i): return null, func(_i): return 1, broken.keep_or_fail, Callable(), "bad"]:
		t.assert_eq(_report(_logs({"attach_logs": true, "before_attachment": hook})), [], "only true")
	for bad in [[], "bad", ["ok", 1]]:
		var edit := func(info):
			info.lines = bad
			return true
		t.assert_eq(_report(_logs({"attach_logs": true, "before_attachment": edit})), [], "invalid edits")


func test_held_limits() -> void:
	var a := _logs({"attach_logs": true, "attach_screenshot": true})
	for i in 9:
		a.held[i] = {"bytes": PackedByteArray()}
	t.assert_eq(_report(a).map(func(i): return i.kind), ["screenshot"], "last slot")
	t.assert_eq(_report(a), [], "full")
	t.assert_eq(reads, 0, "check before source")
	var full := PackedByteArray()
	full.resize(5242880)
	a.held = {0: {"bytes": full}}
	t.assert_eq(_report(a), [], "byte limit")
