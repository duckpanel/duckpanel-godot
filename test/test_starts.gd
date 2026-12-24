extends RefCounted

const Duckpanel = preload("res://addons/duckpanel/duckpanel.gd")

var t
var now := 812.0
var key := "dpk_starts_%d" % Time.get_ticks_usec()


func _node(drawn: bool, hooks := true):
	var node = Duckpanel.new()
	node.drawn_frames = drawn
	node.engine_hooks = hooks
	node.monotonic_ms = func(): return now
	t.root.add_child(node)
	return node


func _init_node(node, performance := {}) -> void:
	node.init(key, "http://127.0.0.1", {"performance": performance, "capture_errors": false})


func _stop(node) -> void:
	node.free()
	var path := "user://duckpanel/%s.json" % key
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)


func _end(node, drawn: bool) -> void:
	if drawn:
		node._on_frame_post_draw()
	else:
		node._process(0)


func _events(node) -> Array:
	var events := []
	for item in node._client._queue:
		events.append([item.event, item.props.get("$start_kind", item.props.get("$screen_name")), item.props["$duration_ms"]])
	return events


func test_starts() -> void:
	for drawn in [false, true]:
		now = 812
		var node = _node(drawn)
		_init_node(node)
		_end(node, drawn)
		_end(node, drawn)
		t.assert_eq(_events(node), [["$app_start", "cold", 812]], "one cold start")
		node.notification(Node.NOTIFICATION_APPLICATION_RESUMED)
		now += 300
		_end(node, drawn)
		t.assert_eq(_events(node), [["$app_start", "cold", 812], ["$app_start", "warm", 300]], "resume")
		_stop(node)
		now = 60001
		node = _node(drawn)
		_init_node(node)
		_end(node, drawn)
		t.assert_eq(_events(node), [], "late start")
		_stop(node)


func test_before_init() -> void:
	for drawn in [false, true]:
		now = 812
		var node = _node(drawn)
		if drawn:
			_end(node, true)
		else:
			await t.process_frame
		now += 50
		_init_node(node)
		_end(node, drawn)
		t.assert_eq(_events(node), [["$app_start", "cold", 812]], "first frame retained")
		_stop(node)


func test_signal() -> void:
	var node := Duckpanel.new()
	t.assert_eq(node.drawn_frames, DisplayServer.get_name() != "headless", "display")
	node.monotonic_ms = func(): return now
	t.root.add_child(node)
	_init_node(node)
	if DisplayServer.get_name() != "headless":
		await RenderingServer.frame_post_draw
	else:
		await t.process_frame
	t.assert_eq(_events(node), [["$app_start", "cold", 812]], "real frame")
	_stop(node)


func test_scene() -> void:
	var path := "%sa_scene.tscn" % t.fresh_dir()
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string("[gd_scene format=3]\n\n[node name=\"AScene\" type=\"Node\"]\n")
	file.close()
	for mode in ["active", "inactive", "disabled", "manual"]:
		var node = _node(mode == "disabled" or mode == "manual", mode != "manual")
		_init_node(node, {"app_start": mode == "manual", "screen_load": mode != "disabled"})
		t.assert_true(not RenderingServer.frame_post_draw.is_connected(node._on_frame_post_draw), "no draw hook")
		if mode == "inactive":
			node.notification(Node.NOTIFICATION_APPLICATION_FOCUS_OUT)
		await t.process_frame
		t.change_scene_to_file(path)
		await t.scene_changed
		t.assert_eq(node._errors.screen_name, path, "scene set")
		now += 42
		await t.process_frame
		await t.process_frame
		node.screen("manual")
		node.notification(Node.NOTIFICATION_APPLICATION_RESUMED)
		await t.process_frame
		t.assert_eq(_events(node), [["$screen_load", path, 42]] if mode == "active" else [], mode)
		if mode == "manual":
			node._client.record_app_start(5, "cold")
			node._client.record_screen_load(8)
			t.assert_eq(_events(node), [["$app_start", "cold", 5], ["$screen_load", "manual", 8]], "direct")
		_stop(node)
	t.current_scene.queue_free()
	t.current_scene = null


func test_disabled_before_init() -> void:
	for drawn in [false, true]:
		var node = _node(drawn, false)
		t.assert_true(not RenderingServer.frame_post_draw.is_connected(node._on_frame_post_draw), "no capture")
		await t.process_frame
		_init_node(node)
		node.notification(Node.NOTIFICATION_APPLICATION_RESUMED)
		await t.process_frame
		t.assert_eq(_events(node), [], "no automatic starts")
		t.assert_true(not RenderingServer.frame_post_draw.is_connected(node._on_frame_post_draw), "no resume hook")
		_stop(node)


func test_drawn_start_only() -> void:
	var node = _node(true)
	_init_node(node, {"frames": false, "hangs": false, "screen_load": false})
	t.assert_true(RenderingServer.frame_post_draw.is_connected(node._on_frame_post_draw), "pending cold")
	node._on_frame_post_draw()
	t.assert_true(not RenderingServer.frame_post_draw.is_connected(node._on_frame_post_draw), "cold done")
	node._client._queue.clear()  # Closing would flush the cold start to the local endpoint.
	node.notification(Node.NOTIFICATION_APPLICATION_RESUMED)
	t.assert_true(RenderingServer.frame_post_draw.is_connected(node._on_frame_post_draw), "pending warm")
	node.notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)
	t.assert_true(not RenderingServer.frame_post_draw.is_connected(node._on_frame_post_draw), "closed")
	_stop(node)


func test_opt_out() -> void:
	for drawn in [false, true]:
		var node = _node(drawn)
		_init_node(node)
		node.notification(Node.NOTIFICATION_APPLICATION_RESUMED)
		node.opt_out()
		node.notification(Node.NOTIFICATION_APPLICATION_RESUMED)
		t.assert_true(not node.is_processing(), "off")
		t.assert_true(not RenderingServer.frame_post_draw.is_connected(node._on_frame_post_draw), "disconnected")
		node.opt_in()
		_end(node, drawn)
		t.assert_eq(_events(node), [], "no stale starts")
		_stop(node)
