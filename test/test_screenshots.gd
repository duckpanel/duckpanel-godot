extends RefCounted

const Attachments = preload("res://addons/duckpanel/attachments.gd")
const Client = preload("res://addons/duckpanel/client.gd")
const Errors = preload("res://addons/duckpanel/errors.gd")
const FakeClock = preload("res://test/test_client.gd").FakeClock

var t
var clock := FakeClock.new()
var mono := 0
var masks := []
var sizes := [100]
var steps := []


func _encode(step: int) -> PackedByteArray:
	steps.append(step)
	var bytes := PackedByteArray()
	bytes.resize(sizes[step])
	return bytes


func _source(mask: bool) -> Dictionary:
	masks.append(mask)
	return {} if sizes.is_empty() else {"type": "image/jpeg", "encode": _encode}


func _camera(opts := {"attach_screenshot": true}) -> Attachments:
	var a := Attachments.new(opts, clock.ms, func(): return mono)
	a.source = _source
	return a


func _report(a: Attachments, handled := false, fatal := false, mechanism := "exception") -> Dictionary:
	var report := {"$mechanism": mechanism, "$error_type": "Error", "$handled": handled, "$fatal": fatal}
	a.attach(report, "")
	return report


func test_eligibility_and_listing() -> void:
	_report(_camera({}))
	_report(_camera({"attach_screenshot": "yes"}))
	var a := _camera()
	_report(a, true)
	_report(a, false, true, "hang")
	t.assert_eq(masks, [], "only opted-in eligible exceptions")
	var item = _report(a, true, true)["$attachments"][0]
	var uuid := RegEx.new()
	uuid.compile("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
	t.assert_true(uuid.search(item.id) != null, "uuid4")
	t.assert_eq(item, {"id": item.id, "kind": "screenshot", "bytes": 100}, "listing")
	t.assert_eq(a.held[item.id].bytes.size(), 100, "held")
	t.assert_eq(a.held[item.id].type, "image/jpeg", "content type")
	t.assert_eq(a.held[item.id].at, clock.now, "wall clock")
	_report(_camera({"attach_screenshot": true, "attach_on": "all"}), true)
	t.assert_eq(masks, [true, true], "fatal and all")


func test_window_and_mask() -> void:
	var a := _camera({"attach_screenshot": true, "mask": false})
	_report(a)
	_report(a)
	mono = 1999
	_report(a)
	t.assert_eq(masks, [false], "one attempt")
	mono = 2000
	_report(a)
	t.assert_eq(masks, [false, false], "window elapsed")
	sizes = []
	a = _camera()
	t.assert_true(not _report(a).has("$attachments"), "mask unavailable")
	_report(a)
	t.assert_eq(masks, [false, false, true], "failed attempt counts")


func test_screens() -> void:
	var patterns := ["Checkout", "/settings/*"]
	for screen in ["", "Checkout", "/settings/profile", "/settings/a/b", "/settings/"]:
		t.assert_true(Attachments.screen_blocked(patterns, screen), "blocked " + screen)
	for screen in ["checkout", "Checkout2", "/settings", "Home"]:
		t.assert_true(not Attachments.screen_blocked(patterns, screen), "allowed " + screen)
	t.assert_true(not Attachments.screen_blocked([], ""), "unknown without list")
	t.assert_true(Attachments.screen_blocked(["*?*x"], "a?bx"), "literal question mark")
	t.assert_true(not Attachments.screen_blocked(["a?"], "ab"), "no wildcard question mark")
	var a := _camera({"attach_screenshot": true, "no_screenshot_on": patterns})
	a.attach({"$mechanism": "exception", "$handled": false}, "Checkout")
	t.assert_eq(masks, [], "blocked screen prevents capture")
	a = _camera()
	a.no_capture_shown = func(): return true
	_report(a)
	t.assert_eq(masks, [], "marker prevents capture")


func test_bad_options() -> void:
	var w = load("res://test/warning_catcher.gd").new()
	OS.add_logger(w)
	for bad in ["Home", [1]]:
		var a := _camera({"attach_screenshot": true, "no_screenshot_on": bad})
		_report(a)
		_report(a)
	_report(_camera({"attach_screenshot": true, "attach_on": "bad", "attach_logs": true}), true)
	OS.remove_logger(w)
	t.assert_eq(w.count("duckpanel: invalid no_screenshot_on"), 2, "once per bad list")
	t.assert_eq(w.count("duckpanel: invalid attach_on"), 1, "invalid eligibility")
	t.assert_eq(w.count("duckpanel: device logs"), 1, "unsupported logs")
	t.assert_eq(masks, [], "fail closed")


func test_veto() -> void:
	var broken = preload("res://test/errors_on_purpose.gd").new()
	broken.calls = 1
	for hook in [func(_i): return false, func(_i): return null, func(_i): return 1, broken.keep_or_fail, Callable()]:
		_report(_camera({"attach_screenshot": true, "before_attachment": hook}))
	t.assert_eq(masks, [], "only true keeps")
	var seen := []
	var keep := func(info):
		seen.append(info)
		return true
	_report(_camera({"attach_screenshot": true, "before_attachment": keep}))
	t.assert_eq(masks, [true], "kept")
	t.assert_eq(seen, [{"kind": "screenshot", "screen_name": null, "error_type": "Error",
		"handled": false, "fatal": false}], "veto info")


func test_veto_does_not_start_window() -> void:
	var decisions := [false, true]
	var hook := func(_info): return decisions.pop_front()
	var a := _camera({"attach_screenshot": true, "before_attachment": hook})
	_report(a)
	t.assert_eq(masks, [], "veto skips source")
	_report(a)
	t.assert_eq(masks, [true], "can capture immediately after veto")


func test_encoding_and_caps() -> void:
	sizes = [409600, 204800]
	t.assert_eq(_report(_camera())["$attachments"][0].bytes, 204800, "smaller encoding")
	sizes = [409600, 358400]
	t.assert_true(not _report(_camera()).has("$attachments"), "still too big")
	sizes = [307200]
	t.assert_eq(_report(_camera())["$attachments"][0].bytes, 307200, "exact cap")
	t.assert_eq(steps, [0, 1, 0, 1, 0], "one retry only above cap")
	var a := _camera()
	for i in 10:
		a.held[i] = {"bytes": PackedByteArray()}
	_report(a)
	t.assert_eq(masks.size(), 3, "no capture at ten")
	a.held.erase(0)
	_report(a)
	t.assert_eq(masks.size(), 4, "can capture immediately below ten")
	a = _camera()
	var full := PackedByteArray()
	full.resize(5242880)
	a.held[0] = {"bytes": full}
	t.assert_true(not _report(a).has("$attachments"), "total cap")
	mono += 2000
	sizes = [100]
	full.resize(5242780)
	a.held[0] = {"bytes": full}
	t.assert_eq(_report(a)["$attachments"][0].bytes, 100, "exactly 5 MiB held")


func test_report_admission_and_budget() -> void:
	var a := _camera({"attach_screenshot": true, "attach_on": "all"})
	var errors := Errors.new({}, clock.ms)
	errors.attach = a.attach
	errors.before_send = func(_r): return null
	errors.note_capture("drop")
	errors.drain()
	t.assert_eq(masks, [], "dropped by hook")
	errors.before_send = Callable()
	for i in range(Errors.PER_MINUTE + 1):
		errors.note_capture("same", {"large": "x".repeat(65536)})
		var reports := errors.drain()
		if i == Errors.PER_MINUTE:
			t.assert_eq(reports, [], "rate limited")
			break
		var report = reports[0]
		t.assert_true(report.has("$attachments") and not report.has("$context"), "listing survives trim")
		mono += 2000
	t.assert_eq(masks.size(), Errors.PER_MINUTE, "only admitted reports")


func test_batch_answer_and_cleanup() -> void:
	var a := _camera()
	var c := Client.new("test", {}, t.fresh_dir(), clock.ms)
	c.attach_attachments(a)
	for token in ["", "bad\nheader", "bad\u007f", 1, "good"]:
		var report := _report(a)
		var id = report["$attachments"][0].id
		c.send_error(report)
		mono += 2000
		c.send_error(_report(a))
		mono += 2000
		c.flush()
		c.send_result(c.next_send().batch_id, "ok", {"attachments": [{"id": id, "token": token}]})
		if token is String and token == "good":
			t.assert_eq(a.next_upload().id, id, "wanted")
			t.assert_eq(a.next_upload(), {}, "one at a time")
			a.upload_result(id, "ok")
		t.assert_eq(a.held, {}, "unwanted or completed")
	for result in ["ok", "drop", "evict", "queued", "reset", "opt_out"]:
		c.send_error(_report(a))
		mono += 2000
		if result != "queued":
			c.flush()
		match result:
			"evict", "queued":
				c._max_queued_events = 0
				c._trim()
				c._max_queued_events = 100
			"reset", "opt_out":
				c.call(result)
			_:
				c.send_result(c.next_send().batch_id, result)
		t.assert_eq(a.held, {}, result)


func test_old_outbox() -> void:
	var dir = t.fresh_dir()
	var c = Client.new("test", {}, dir, clock.ms)
	c.track("event")
	c.flush()
	c._outbox[0].erase("attachments")
	c.save_now()
	c = Client.new("test", {}, dir, clock.ms)
	c.attach_attachments(_camera())
	c.send_result(c.next_send().batch_id, "ok")
	t.assert_eq(c.pending_events(), 0, "old file")


func test_upload_limits() -> void:
	var a := _camera()
	for status in [200, 409, 503, 0]:
		var id = _report(a)["$attachments"][0].id
		mono += 2000
		a.answered([id], {"attachments": [{"id": id, "token": "t"}]})
		if status == 0:
			clock.now += 86400000
			a.expire()
		else:
			for i in (5 if status == 503 else 1):
				t.assert_eq(a.next_upload().id, id, "due")
				a.upload_result(id, Attachments.Wire.classify(HTTPRequest.RESULT_SUCCESS, status))
				t.assert_eq(a.next_upload(), {}, "no immediate retry")
				clock.now += 60000
		t.assert_eq(a.held, {}, "completed or expired")


func test_answer_only_applies_to_its_batch() -> void:
	var a := _camera()
	var first = _report(a)["$attachments"][0].id
	mono += 2000
	var second = _report(a)["$attachments"][0].id
	a.answered([first], {"attachments": [{"id": second, "token": "wrong"}]})
	t.assert_eq(a.held.keys(), [second], "only the other batch remains")
	t.assert_eq(a.next_upload(), {}, "its token was ignored")
	a.answered([second], {"attachments": "invalid"})
	t.assert_eq(a.held, {}, "malformed answer")
