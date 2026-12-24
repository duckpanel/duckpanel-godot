extends RefCounted

const Client = preload("res://addons/duckpanel/client.gd")
const Duckpanel = preload("res://addons/duckpanel/duckpanel.gd")
const Errors = preload("res://addons/duckpanel/errors.gd")
const FakeClock = preload("res://test/test_client.gd").FakeClock

var t
var clock := FakeClock.new()
var mono := 0.0


func _ms() -> float:
	return mono


func _client(opts := {}) -> Client:
	return Client.new("dpk_test", opts, t.fresh_dir(), clock.ms, _ms)


func _warnings():
	var catcher = load("res://test/warning_catcher.gd").new()
	OS.add_logger(catcher)
	return catcher


func test_checkout() -> void:
	var c := _client({"ttl": {"days": 7}, "app_version": "1"})
	var errors := Errors.new({}, clock.ms)
	c.attach_errors(errors)
	c.register({"plan": "pro", "$platform": "super"})
	c.time("checkout")
	clock.now += 10 * 86_400_000
	mono += 1234
	c.time_end("checkout", {"cart": 3})
	t.assert_eq(c._queue.size(), 1, "one timing")
	var event: Dictionary = c._queue[0]
	t.assert_eq(event.event, "$timing", "event name")
	t.assert_eq(event.time, clock.now, "wall time")
	t.assert_eq(event.ttl_days, 7, "init lifetime")
	var expected := {"$name": "checkout", "$duration_ms": 1234, "cart": 3, "$session_id": c._session_id}
	for key in ["$platform", "$os", "$os_version", "$app_version", "$device_model"]:
		if c._auto_props.has(key):
			expected[key] = c._auto_props[key]
	t.assert_eq(event.props, expected, "only performance properties")
	t.assert_eq(typeof(event.props["$duration_ms"]), TYPE_INT, "whole milliseconds")
	t.assert_eq(errors.trail(), [], "no timing crumb")


func test_timer_limits() -> void:
	var c := _client()
	var w = _warnings()
	c.time_end("missing")
	c.time("a")
	mono += 100
	c.time("a")
	mono += 50
	c.time_end("a")
	t.assert_eq(w.count("duckpanel: "), 2, "missing and restart warn")
	t.assert_eq(c._queue[0].props["$duration_ms"], 50, "restart replaces start")
	c.time("")
	c.time("😀".repeat(256))
	t.assert_eq(w.count("duckpanel: "), 4, "invalid names warn")
	for i in 100:
		c.time("t%d" % i)
	t.assert_eq(w.count("duckpanel: "), 4, "all slots available")
	c.time("t100")
	t.assert_eq(w.count("duckpanel: "), 5, "full")
	c.time_end("t100")
	t.assert_eq(w.count("not running"), 2, "overflow never started")
	c.time_end("t0")
	c.time("new")
	c.time_end("new")
	OS.remove_logger(w)
	t.assert_eq(c._queue.size(), 3, "only restarted, first and new sent")
	t.assert_eq(c._queue[1].props["$name"], "t0", "first retained")
	t.assert_eq(c._queue[2].props["$name"], "new", "slot reused")


func test_durations_and_invalid_props() -> void:
	var c := _client()
	var w = _warnings()
	c.time("long")
	mono += 86_400_001
	c.time_end("long")
	for props in [{"$x": 1}, {"bad": INF}]:
		c.time("a")
		c.time_end("a", props)
	OS.remove_logger(w)
	t.assert_eq(w.count("duckpanel: "), 3, "overlong and invalid properties warn")
	t.assert_eq(c._queue.size(), 0, "all refused")
	for pair in [[86_400_000, 86_400_000], [0.5, 1], [2.5, 3], [1.4, 1]]:
		c.time("a")
		mono += pair[0]
		c.time_end("a")
		t.assert_eq(c._queue.back().props["$duration_ms"], pair[1], "rounded duration")


func test_timer_consent() -> void:
	var c := _client()
	c.time("a")
	c.opt_out()
	var w = _warnings()
	c.time("")
	c.time_end("missing")
	t.assert_eq(w.warnings.size(), 0, "silent while out")
	c.opt_in()
	c.time_end("a")
	OS.remove_logger(w)
	t.assert_eq(w.count("not running"), 1, "opt out discarded timer")
	t.assert_eq(c._queue.size(), 0, "nothing sent")
	c.time("a")
	c.reset()
	c.time_end("a")
	t.assert_eq(c._queue.size(), 1, "reset keeps timer")


func test_node_timing() -> void:
	var node := Duckpanel.new()
	var w = _warnings()
	node.time("a")
	node.time_end("a")
	OS.remove_logger(w)
	t.assert_eq(w.count("before init"), 2, "both need init")
	node.monotonic_ms = _ms
	node.init(Client.Wire.uuid4(), "", {"capture_errors": false})
	node.time("a")
	mono += 42
	node.time_end("a")
	t.assert_eq(node._client._queue[0].event, "$timing", "node queues timing")
	t.assert_eq(node._client._queue[0].props["$duration_ms"], 42, "node passes clock")
	node.free()
