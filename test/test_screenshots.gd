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

const SDK = preload("res://addons/duckpanel/duckpanel.gd")


func _sdk() -> SDK:
	var sdk := SDK.new()
	sdk.engine_hooks = false
	t.root.add_child(sdk)
	return sdk


func test_mask_geometry() -> void:
	var sdk := _sdk()
	var size := Vector2i(t.root.get_visible_rect().size) * 2
	var layer := CanvasLayer.new()
	sdk.add_child(layer)
	layer.offset = Vector2(10, 20)
	layer.scale = Vector2(2, 2)
	var control := Control.new()
	layer.add_child(control)
	control.add_to_group(SDK.MASK_GROUP)
	control.position = Vector2(12, 5)
	control.size = Vector2(12, 6)
	t.assert_eq(sdk._mask_rects(size), [Rect2i(67, 59, 50, 26)], "layer and image scale")
	control.rotation_degrees = 90
	t.assert_eq(sdk._mask_rects(size), [Rect2i(43, 59, 26, 50)], "rotated bounds")
	control.hide()
	var sprite := Sprite2D.new()
	sdk.add_child(sprite)
	sprite.texture = ImageTexture.create_from_image(Image.create(10, 8, false, Image.FORMAT_RGB8))
	sprite.add_to_group(SDK.MASK_GROUP)
	t.assert_eq(sdk._mask_rects(size), [Rect2i(0, 0, 11, 9)], "clipped sprite, hidden control")
	sprite.free()
	for field in [LineEdit.new(), TextEdit.new()]:
		sdk.add_child(field)
		field.position = Vector2(10, 10)
		field.size = Vector2(48, 48)
		var expected := Rect2i(Vector2i(19, 19), Vector2i((field.size * 2).ceil()) + Vector2i(2, 2))
		t.assert_eq(sdk._mask_rects(size), [expected.intersection(Rect2i(Vector2i.ZERO, size))], field.get_class())
		field.free()
	sdk.free()


func test_unmappable_masks() -> void:
	var sdk := _sdk()
	var spatial := Node3D.new()
	sdk.add_child(spatial)
	spatial.add_to_group(SDK.MASK_GROUP)
	t.assert_eq(sdk._mask_rects(Vector2i.ONE), null, "no canvas rect")
	spatial.free()
	var viewport := SubViewport.new()
	sdk.add_child(viewport)
	var control := Control.new()
	viewport.add_child(control)
	control.add_to_group(SDK.MASK_GROUP)
	t.assert_eq(sdk._mask_rects(Vector2i.ONE), null, "other viewport")
	sdk.free()


func test_capture_markers_and_no_frame() -> void:
	var sdk := _sdk()
	sdk.drawn_frames = false
	t.assert_eq(sdk._screenshot(true), {}, "no frame")
	var marker := Control.new()
	marker.add_to_group(SDK.NO_SCREENSHOT_GROUP)
	t.assert_eq(sdk._no_capture_shown(), false, "outside tree")
	sdk.add_child(marker)
	t.assert_true(sdk._no_capture_shown(), "shown")
	marker.hide()
	t.assert_eq(sdk._no_capture_shown(), false, "hidden")
	var plain := Node.new()
	sdk.add_child(plain)
	plain.add_to_group(SDK.NO_SCREENSHOT_GROUP)
	t.assert_true(sdk._no_capture_shown(), "plain node")
	sdk.free()


func test_fill_and_resize() -> void:
	var image := Image.create(800, 1600, false, Image.FORMAT_RGB8)
	image.fill(Color.WHITE)
	SDK._black_out(image, [Rect2i(10, 10, 20, 20)])
	t.assert_eq(image.get_pixel(29, 29), Color.BLACK, "inside")
	t.assert_eq(image.get_pixel(30, 30), Color.WHITE, "outside")
	SDK._limit_size(image)
	t.assert_eq(image.get_size(), Vector2i(640, 1280), "portrait aspect")


func test_windowed_screenshot() -> void:
	if DisplayServer.get_name() == "headless":
		print("SKIP windowed screenshot test (headless)")
		return
	var sdk := _sdk()
	var label := Label.new()
	label.text = "Secret"
	var texture := TextureRect.new()
	var solid := Image.create(80, 40, false, Image.FORMAT_RGB8)
	solid.fill(Color.RED)
	texture.texture = ImageTexture.create_from_image(solid)
	var field := LineEdit.new()
	field.text = "Private"
	var safe := ColorRect.new()
	safe.color = Color.GREEN
	var y := 10
	for item in [label, texture, field, safe]:
		sdk.add_child(item)
		item.position = Vector2(10, y)
		item.size = Vector2(120, 40)
		y += 55
	label.add_to_group(SDK.MASK_GROUP)
	texture.add_to_group(SDK.MASK_GROUP)
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	var image := sdk._masked_image(true)
	t.assert_true(image != null, "frame available")
	if image != null:
		var factor: Vector2 = Vector2(image.get_size()) / t.root.get_visible_rect().size
		for item in [label, texture, field]:
			var rect := Rect2i(Rect2(item.position * factor, item.size * factor).grow(-2))
			var black := true
			for x in range(rect.position.x, rect.end.x):
				for row in range(rect.position.y, rect.end.y):
					if image.get_pixel(x, row) != Color.BLACK:
						black = false
			t.assert_true(black, item.get_class())
		var centre := Vector2i(safe.get_rect().get_center() * factor)
		t.assert_eq(image.get_pixelv(centre), safe.color, "safe colour")
	var picture := sdk._screenshot(true)
	t.assert_eq(picture.get("type"), "image/jpeg", "format")
	if picture.has("encode"):
		var bytes: PackedByteArray = picture.encode.call(0)
		var decoded := Image.new()
		t.assert_eq(decoded.load_jpg_from_buffer(bytes), OK, "JPEG decodes")
		t.assert_true(maxi(decoded.get_width(), decoded.get_height()) <= 1280, "dimensions")
		t.assert_true(bytes.size() <= 307200, "byte limit")
	sdk.free()


func test_fractional_mask_edges() -> void:
	var sdk := _sdk()
	var control := Control.new()
	sdk.add_child(control)
	control.add_to_group(SDK.MASK_GROUP)
	control.position = Vector2(10.6, 10.6)
	control.size = Vector2(20.6, 20.6)
	var size := Vector2i(t.root.get_visible_rect().size)
	t.assert_eq(sdk._mask_rects(size), [Rect2i(9, 9, 24, 24)], "cover pixel 31 and its padding")
	sdk.free()
