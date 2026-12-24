extends RefCounted

const Duckpanel = preload("res://addons/duckpanel/duckpanel.gd")

var t
var now := 10000.0
var key := "dpk_frames_%d" % Time.get_ticks_usec()


func _ms() -> float:
	return now


func _node(performance := {}, engine_hooks := true) -> Duckpanel:
	var node := Duckpanel.new()
	node.engine_hooks = engine_hooks
	node.monotonic_ms = _ms
	t.root.add_child(node)
	t.assert_true(not node.is_processing(), "idle before init")
	performance = performance.merged({"app_start": false}, true)
	node.init(key, "http://127.0.0.1", {"performance": performance, "capture_errors": false})
	return node


func _stop(node: Duckpanel) -> void:
	node.free()
	var path := "user://duckpanel/%s.json" % key
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)


func _buckets(node: Duckpanel) -> Array:
	return node._client._summaries.frames.get("unknown", {}).get("$buckets", [])


func test_real_frames_and_pause() -> void:
	var node := _node()
	t.assert_true(node.is_processing(), "hook enabled")
	for i in 5:
		now += 16
		await t.process_frame
	t.assert_eq(_buckets(node), [0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], "skip first of five")
	t.paused = true
	await t.process_frame
	await t.process_frame
	now += 2000
	t.paused = false
	await t.process_frame
	t.assert_eq(_buckets(node), [0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], "skip gap")
	t.assert_eq(node._client._queue.size(), 0, "no hang")
	_stop(node)


# Direct calls share an engine frame. Advance the counter relative to that frame.
func _step(node: Duckpanel, ms: float) -> void:
	now += ms
	if node._last_frame >= 0:
		node._last_frame = Engine.get_process_frames() - 1
	node._process(0)


func test_frame_times_and_hang() -> void:
	var node := _node()
	node._process(0)
	t.assert_eq(_buckets(node), [], "first reading only")
	for ms in [16, 17, 700]:
		_step(node, ms)
	t.assert_eq(_buckets(node), [0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0], "frame times")
	var queue := node._client._queue
	t.assert_eq(queue.size(), 1, "one hang")
	if not queue.is_empty():
		t.assert_eq(queue[0].event, "$hang", "hang event")
		t.assert_eq(queue[0].props["$duration_ms"], 700, "hang duration")
	_stop(node)


func test_inactive_and_resume() -> void:
	for pair in [
		[Node.NOTIFICATION_APPLICATION_FOCUS_OUT, Node.NOTIFICATION_APPLICATION_FOCUS_IN],
		[Node.NOTIFICATION_APPLICATION_PAUSED, Node.NOTIFICATION_APPLICATION_RESUMED],
	]:
		var node := _node()
		node._process(0)
		node.notification(pair[0])
		_step(node, 2000)
		node.notification(pair[1])
		_step(node, 2000)
		t.assert_eq(_buckets(node), [], "inactive and first frame back")
		t.assert_eq(node._client._queue.size(), 0, "no background hang")
		_step(node, 16)
		t.assert_eq(_buckets(node), [0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], "resumed")
		_stop(node)


func test_debugger_and_low_processor_usage() -> void:
	var node := _node()
	node._process(0)
	node.debugger_active = true
	_step(node, 2000)
	_step(node, 16)
	node.debugger_active = false
	var previous := OS.low_processor_usage_mode
	OS.low_processor_usage_mode = true
	_step(node, 2000)
	OS.low_processor_usage_mode = previous
	t.assert_eq(_buckets(node), [0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], "only short debug frame")
	t.assert_eq(node._client._queue.size(), 0, "no hang")
	_stop(node)


func test_hook_lifetime() -> void:
	var node := _node()
	node.opt_out()
	t.assert_true(not node.is_processing(), "off after opt-out")
	node.opt_in()
	t.assert_true(node.is_processing(), "on after opt-in")
	node.notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)
	t.assert_true(not node.is_processing(), "off after close")
	_stop(node)
	node = _node({"frames": false, "hangs": false, "screen_load": false})
	t.assert_true(not node.is_processing(), "all off")
	_stop(node)


func test_frame_memory() -> void:
	var node := _node()
	node._process(0)
	_step(node, 16)
	var previous := Engine.get_process_frames() - 1
	var before := OS.get_static_memory_usage()
	var start := Time.get_ticks_usec()
	for i in 100000:
		now += 16
		node._last_frame = previous
		node._process(0)
	var elapsed := Time.get_ticks_usec() - start
	t.assert_eq(OS.get_static_memory_usage(), before, "steady memory")
	print(elapsed / 100000.0, " µs per frame")
	t.assert_eq(_buckets(node), [0, 0, 0, 100001, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], "all recorded")
	_stop(node)


func test_engine_hooks_disabled() -> void:
	var node := _node({}, false)
	t.assert_true(not node.is_processing(), "disabled after init")
	await t.process_frame
	now += 86400001
	await t.process_frame
	t.assert_eq(_buckets(node), [], "clock jump is not a frame")
	t.assert_eq(node._client._queue.size(), 0, "no automatic events")
	node.opt_out()
	node.opt_in()
	node.notification(Node.NOTIFICATION_APPLICATION_FOCUS_IN)
	node.notification(Node.NOTIFICATION_APPLICATION_RESUMED)
	t.assert_true(not node.is_processing(), "still disabled after opt-in and resume")
	await t.process_frame
	t.assert_eq(node._client._queue.size(), 0, "no automatic resume event")
	node._client.record_frame(16)
	t.assert_eq(_buckets(node), [0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], "manual frame")
	_stop(node)
