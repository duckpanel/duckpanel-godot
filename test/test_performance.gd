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
	var expected := {"$name": "checkout", "$duration_ms": 1234, "cart": 3, "$session_id": c._session_id, "$session_start": true}
	if Errors.default_environment() != "production":
		expected["$environment"] = Errors.default_environment()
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


func test_performance_switches() -> void:
	var kinds := ["app_start", "screen_load", "hangs", "frames", "network"]
	var defaults := _client()
	var catcher = _warnings()
	var switched := _client({"performance": {"frames": false, "web_vitals": false, "other": true}})
	OS.remove_logger(catcher)
	t.assert_eq(catcher.warnings.size(), catcher.count("no saved state"), "ignored keys are silent")
	var zero := _client({"performance_sample_rate": 0})
	var one := _client({"performance_sample_rate": 1})
	var off := _client({"performance": {"app_start": false, "hangs": false}, "performance_sample_rate": 0})
	for kind in kinds:
		t.assert_true(defaults.measures(kind), kind + " defaults on")
		t.assert_eq(switched.measures(kind), kind != "frames", kind + " switch")
		t.assert_eq(zero.measures(kind), kind in ["app_start", "hangs"], kind + " at zero")
		t.assert_true(one.measures(kind), kind + " at one")
		t.assert_true(not off.measures(kind), kind + " disabled")
	defaults.opt_out()
	for kind in kinds:
		t.assert_true(not defaults.measures(kind), kind + " opted out")
	for c in [defaults, switched, zero, one, off]:
		c.opt_out()
		for kind in kinds:
			t.assert_true(not c.measures(kind), kind + " off without consent")
		c.opt_in()
		for kind in kinds:
			var enabled: bool = c != off and not (c == switched and kind == "frames")
			t.assert_eq(c.measures(kind), enabled and (c != zero or kind in ["app_start", "hangs"]), kind + " restored")


func test_invalid_sample_rates() -> void:
	for rate in [1.5, -1, "x", null, NAN, INF]:
		var catcher = _warnings()
		var c := _client({"performance_sample_rate": rate})
		OS.remove_logger(catcher)
		t.assert_eq(catcher.count("duckpanel: performance_sample_rate"), 1, str(rate))
		t.assert_eq(c.measures("frames"), not (rate is int and rate == -1), str(rate))


func test_summary_window() -> void:
	var c := _client()
	c.attach_errors(Errors.new({}, clock.ms))
	c.register({"plan": "pro"})
	mono = 90000
	for ms in [3, 4, 5, 16, 17, 18, 700, 701, 2001]:
		c.record_frame(ms)
	c.screen("menu")
	c.record_frame(16.5)
	mono += 59999
	c.record_call("/", "get", 10)
	c.record_call("/", "GET", 11, 404)
	c.record_call("/", "get", 30001, 500)
	c.record_call("/", "post", 10, 200)
	c.tick()
	t.assert_eq(c.pending_events(), 0, "not due")
	mono += 1
	c.tick()
	t.assert_eq(c._queue.size(), 4, "shared window")
	var frames = c._queue[0]
	t.assert_eq(frames.event, "$frame_stats", "frames")
	t.assert_eq(frames.props["$scene"], "unknown", "no screen")
	t.assert_eq(frames.props["$buckets"], [2,1,0,2,1,0,0,0,0,0,0,0,1,1,0,1], "frame counts")
	t.assert_eq(c._queue[1].props["$scene"], "menu", "current screen")
	t.assert_eq(c._queue[1].props["$buckets"][3], 1, "rounded")
	var calls = c._queue[2]
	t.assert_eq(calls.event, "$network_stats", "calls")
	t.assert_eq(calls.props["$endpoint"], "/", "endpoint")
	t.assert_eq(calls.props["$method"], "GET", "method")
	t.assert_eq(calls.props["$failed"], 2, "no answer and server error")
	t.assert_eq(calls.props["$buckets"], [1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,1], "call counts")
	t.assert_eq(c._queue[3].props["$method"], "POST", "separate method")
	for event in c._queue:
		for key in ["plan", "$session_id", "$screen", "$locale"]:
			t.assert_eq(event.props.has(key), false, key)
		for count in event.props["$buckets"]:
			t.assert_eq(typeof(count), TYPE_INT, "integer count")


func test_summary_limits() -> void:
	var c := _client({"flush_at": 100})
	c.attach_errors(Errors.new({}, clock.ms))
	for i in 11:
		c.screen(str(i))
		c.record_frame(1)
	for i in 51:
		c.record_call(str(i), "get", 1)
	c.record_call("0", "get", 1)
	c.background()
	t.assert_eq(c._queue.size(), 62, "bounded groups")
	for i in 10:
		t.assert_eq(c._queue[i].props["$scene"], str(i), "first scenes")
	t.assert_eq(c._queue[10].props["$scene"], "other", "scene overflow")
	for i in 50:
		t.assert_eq(c._queue[11 + i].props["$endpoint"], str(i), "first pairs")
	t.assert_eq(c._queue[11].props["$failed"], 2, "first retained")
	t.assert_eq(c._queue.back().props["$endpoint"], "other", "pair overflow")
	t.assert_eq(c._queue.back().props["$method"], "OTHER", "method overflow")


func test_summary_consent_and_switches() -> void:
	for opts in [{"performance": {"frames": false, "network": false}}, {"performance_sample_rate": 0}]:
		var disabled := _client(opts)
		disabled.record_frame(1)
		disabled.record_call("/", "get", 1)
		disabled.background()
		t.assert_eq(disabled.pending_events(), 0, "disabled")
	var c := _client()
	c.record_frame(1)
	c.opt_out()
	c.record_call("/", "get", 1)
	c.opt_in()
	c.background()
	t.assert_eq(c.pending_events(), 0, "consent")
	c.record_frame(1)
	c.reset()
	c.background()
	t.assert_eq(c.pending_events(), 1, "reset keeps window")


func test_summary_invalid_values_and_session() -> void:
	var c := _client()
	var w = _warnings()
	for ms in [-1, NAN, INF]:
		c.record_frame(ms)
		c.record_call("/", "get", ms)
	OS.remove_logger(w)
	t.assert_eq(w.count("duckpanel: "), 6, "invalid measurements")
	for active in [false, true]:
		if active:
			c.track("play")
		var session := c._session_id
		var last := c._last_track_at
		clock.now += Client.SESSION_TIMEOUT_MS
		c.record_frame(1)
		c.background()
		t.assert_eq(c._session_id, session, "no rotation")
		t.assert_eq(c._last_track_at, last, "no session activity")
		t.assert_eq(c._queue.back().props["$buckets"], [1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0], "only valid frame")


func test_summary_lifecycle_batch() -> void:
	for what in [Node.NOTIFICATION_WM_CLOSE_REQUEST, Node.NOTIFICATION_APPLICATION_PAUSED]:
		var node := Duckpanel.new()
		node._client = _client()
		node._errors = Errors.new({}, clock.ms)
		node._client.record_frame(1)
		node._notification(what)
		t.assert_eq(node._client.outbox_size(), 1, "already flushed")
		var batch = JSON.parse_string(node._client.beacon_bodies()[0])
		t.assert_eq(batch.events[0].event, "$frame_stats", "in lifecycle batch")
		node.free()


func test_app_start() -> void:
	var c := _client({"performance_sample_rate": 0, "app_version": "1"})
	c.register({"plan": "pro"})
	var w = _warnings()
	c.record_app_start(812, "cold")
	c.record_app_start(60001, "warm")
	t.assert_eq(w.warnings.size(), 0, "overlong start silently dropped")
	c.record_app_start(-1, "cold")
	c.record_app_start(INF, "cold")
	OS.remove_logger(w)
	t.assert_eq(w.count("duckpanel: "), 2, "invalid starts warn")
	t.assert_eq(c._queue.size(), 1, "only valid start at rate zero")
	t.assert_eq(c._queue[0].event, "$app_start", "start")
	var expected := {"$duration_ms": 812, "$start_kind": "cold", "$session_id": c._session_id, "$session_start": true}
	if Errors.default_environment() != "production":
		expected["$environment"] = Errors.default_environment()
	for key in ["$platform", "$os", "$os_version", "$app_version", "$device_model"]:
		if c._auto_props.has(key):
			expected[key] = c._auto_props[key]
	t.assert_eq(c._queue[0].props, expected, "only performance properties")


func test_screen_load() -> void:
	var c := _client({"flush_at": 100})
	c.attach_errors(Errors.new({}, clock.ms))
	c.record_screen_load(240)
	c.screen("Home")
	c.record_screen_load(60001)
	t.assert_eq(c.pending_events(), 0, "missing screen or too long")
	c.record_screen_load(240)
	t.assert_eq(c._queue[0].event, "$screen_load", "load")
	t.assert_eq(c._queue[0].props["$screen_name"], "Home", "current screen")
	t.assert_eq(c._queue[0].props["$duration_ms"], 240, "duration")
	mono += 59999
	for i in 60:
		c.record_screen_load(240)
	t.assert_eq(c.pending_events(), 60, "minute limit")
	mono += 1
	c.record_screen_load(240.5)
	c.record_screen_load(300)
	t.assert_eq(c.pending_events(), 61, "only first slot expired")
	t.assert_eq(c._queue.back().props["$duration_ms"], 241, "rounded half up")


func test_hang() -> void:
	var c := _client({"performance_sample_rate": 0})
	c.attach_errors(Errors.new({}, clock.ms))
	c.record_hang(499)
	c.record_hang(600)
	c.record_hang(600)
	t.assert_eq(c._queue.size(), 1, "threshold and cooldown")
	t.assert_eq(c._queue[0].event, "$hang", "hang")
	t.assert_eq(c._queue[0].props["$duration_ms"], 600, "duration")
	t.assert_true(not c._queue[0].props.has("$screen_name"), "unknown screen omitted")
	c.screen("Home")
	mono += 9999
	c.record_hang(800)
	mono += 1
	c.record_hang(700)
	t.assert_eq(c._queue.size(), 2, "cooldown expired")
	t.assert_eq(c._queue.back().props["$screen_name"], "Home", "screen")
	t.assert_eq(c._queue.back().props["$duration_ms"], 700, "next hang")


func test_hang_threshold() -> void:
	for pair in [[100, 250], ["x", 500], [INF, 500], [800, 800]]:
		var threshold: int = pair[1]
		var w = _warnings()
		var c := _client({"hang_threshold_ms": pair[0]})
		OS.remove_logger(w)
		t.assert_eq(c.hang_threshold_ms, threshold, "effective threshold")
		t.assert_eq(w.count("hang_threshold_ms"), 0 if threshold == 800 else 1, "threshold warning")
		c.record_hang(threshold - 10)
		t.assert_eq(c.pending_events(), 0, "below threshold")
		c.record_hang(threshold + 10)
		t.assert_eq(c.pending_events(), 1, "above threshold")


func test_recorder_switches() -> void:
	var off := _client({"performance": {"app_start": false, "screen_load": false, "hangs": false}})
	var out := _client()
	out.opt_out()
	for c in [off, out]:
		c.attach_errors(Errors.new({}, clock.ms))
		c.screen("Home")
		c.record_app_start(812, "cold")
		c.record_screen_load(240)
		c.record_hang(600)
		t.assert_eq(c.pending_events(), 0, "disabled or opted out")
	var zero := _client({"performance_sample_rate": 0})
	zero.attach_errors(Errors.new({}, clock.ms))
	zero.screen("Home")
	zero.record_screen_load(240)
	t.assert_eq(zero.pending_events(), 0, "sampled out")


func test_release_fields() -> void:
	for env in ["staging", "production"]:
		var c := _client({"release": "r1", "update_id": "u1", "environment": env})
		c.time("load")
		c.time_end("load")
		c.record_app_start(100, "cold")
		c._queue_performance("$frame_stats", {}, {}, true)
		t.assert_eq(c._queue.size(), 3, "timing, start and summary")
		for event in c._queue:
			t.assert_eq(event.props.get("$release"), "r1", event.event)
			t.assert_eq(event.props.get("$update_id"), "u1", event.event)
			t.assert_eq(event.props.get("$environment"), null if env == "production" else env, event.event)
