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


const Duckpanel = preload("res://addons/duckpanel/duckpanel.gd")
const NodeTests = preload("res://test/test_node.gd")
const ErrorsOnPurpose = preload("res://test/errors_on_purpose.gd")


func _node(opts: Dictionary, version := Vector2i.ZERO) -> Duckpanel:
	var node := Duckpanel.new()
	node.engine_version = version
	t.root.add_child(node)
	node.init("dpk_logs_%d" % Time.get_ticks_usec(), "http://127.0.0.1:1", opts)
	return node


func _stop(node: Duckpanel) -> void:
	var path := "user://duckpanel/%s.json" % node._key
	node.free()
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)


func test_engine_output_in_order() -> void:
	var node := _node({"attach_logs": true, "capture_errors": false})
	print("plain")
	print_rich("[b]rich[/b]")
	printerr("stderr")
	print("first\n\nlast")
	var thread := Thread.new()
	thread.start(func(): print("worker"))
	thread.wait_to_finish()
	push_warning("watch")
	var output: Array = node._attachments.log_source.call()
	t.assert_eq(output.slice(0, 8), ["plain", "rich", "stderr", "first", "", "last", "worker", "WARNING: watch"], "engine lines")
	t.assert_true(output.size() == 9 and output[8].begins_with("   at: push_warning ("), "warning location")
	output.clear()
	t.assert_eq(node._attachments.log_source.call().size(), 9, "snapshot is independent")
	_stop(node)


func test_logging_disabled() -> void:
	for opts in [{}, {"capture_errors": false}, {"capture_errors": false, "attach_logs": "yes"}]:
		var node := _node(opts)
		print("ignored")
		t.assert_eq(node._attachments.log_source.call(), [], "no output")
		t.assert_eq(node._logger != null, opts.is_empty(), "only automatic reports need a logger")
		_stop(node)


func test_logging_consent() -> void:
	var node := _node({"attach_logs": true, "opt_out_by_default": true})
	var source := node._attachments.log_source
	print("private")
	t.assert_eq(source.call(), [], "initial opt out")
	node.opt_in()
	print("public")
	t.assert_eq(source.call(), ["public"], "opt in")
	node.opt_out()
	print("private")
	t.assert_eq(source.call(), [], "opt out clears and stops")
	node.opt_in()
	print("previous player")
	node.reset()
	t.assert_eq(source.call(), [], "reset clears")
	_stop(node)


func test_recorded_line_limits() -> void:
	var node := _node({"attach_logs": true})
	for i in 501:
		node._attachments.add_output(str(i))
	node._attachments.add_output("é".repeat(1200))
	var output: Array = node._attachments.log_source.call()
	t.assert_eq(output.size(), 500, "bounded before attachment")
	if not output.is_empty():
		t.assert_eq(output[0], "2", "oldest dropped")
		t.assert_eq(output[-1], "é".repeat(1024), "cut on entry")
	_stop(node)


func test_logs_before_4_5() -> void:
	var warnings := NodeTests.EndpointWarnings.new()
	OS.add_logger(warnings)
	var node := _node({"attach_logs": true}, Vector2i(4, 4))
	OS.remove_logger(warnings)
	t.assert_eq(warnings.messages.count("duckpanel: device logs need Godot 4.5 or newer"), 1, "one warning")
	t.assert_true(node._logger == null, "no logger")
	node._attachments.log_source = func(): return ["ignored"]
	t.assert_eq(_report(node._attachments), [], "unsupported")
	_stop(node)


func test_script_error_with_device_log() -> void:
	var node := _node({"attach_logs": true})
	print("p4 marker")
	ErrorsOnPurpose.new().boom()
	var reports: Array = node._errors.drain()
	t.assert_eq(reports.size(), 1, "one automatic report")
	if not reports.is_empty():
		var items: Array = reports[0].get("$attachments", [])
		t.assert_eq(items.size(), 1, "one log")
		if not items.is_empty():
			t.assert_eq(items[0].kind, "log", "log listed")
			var body := _text(node._attachments.held[items[0].id].bytes)
			t.assert_true(body.contains("p4 marker\nSCRIPT ERROR: "), "output includes the triggering error")
	_stop(node)


func test_unknown_engine_error_type() -> void:
	var a := Attachments.new({"attach_logs": true}, clock.ms, clock.ms)
	a.start_recording()
	a.add_engine_error("run", "game.gd", 7, "unknown", "", 99)
	a.add_output("later")
	t.assert_eq(a.log_source.call(), ["ERROR: unknown", "   at: run (game.gd:7)", "later"], "unknown type falls back to ERROR")
