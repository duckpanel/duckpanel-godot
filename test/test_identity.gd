extends RefCounted
## Identity: `$identify`, the user-property events and `reset`. All of them are ordinary
## tracked events, so they travel the queue and are saved like any other.

const Client = preload("res://addons/duckpanel/client.gd")

var t
var clock: FakeClock
var dir: String


## The injected clock: the test moves `now` forward, the client reads it.
class FakeClock:
	var now := 1700000000000

	func ms() -> int:
		return now


func _client(opts: Dictionary = {}) -> Client:
	clock = FakeClock.new()
	dir = t.fresh_dir()
	return Client.new("dpk_test", opts, dir, clock.ms)


func _events(send: Dictionary) -> Array:
	t.assert_true(not send.is_empty(), "a batch is due")
	if send.is_empty():
		return []
	var plain: PackedByteArray = send["body"].decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)
	return JSON.parse_string(plain.get_string_from_utf8())["events"]


## `identify` links the anonymous id to the user id, and every later event carries it.
func test_identify_links_and_switches() -> void:
	var c := _client()
	var anon := c.distinct_id()
	c.identify("u1")
	c.track("level_up")
	c.flush()

	var events := _events(c.next_send())
	t.assert_eq(events.size(), 2, "the identify and the later event")
	if events.size() < 2:
		return
	t.assert_eq(events[0]["event"], "$identify", "identify is a $identify event")
	t.assert_eq(events[0]["distinct_id"], "u1", "sent as the user id")
	t.assert_eq(events[0]["props"]["$anon_distinct_id"], anon, "linking the anonymous id")
	t.assert_eq(events[1]["distinct_id"], "u1", "every later event uses the user id")


func test_identify_same_id_twice_sends_once() -> void:
	var c := _client()
	c.identify("u1")
	c.identify("u1")
	c.flush()

	t.assert_eq(_events(c.next_send()).size(), 1, "the second identify changes nothing, so it sends nothing")
	t.assert_eq(c.distinct_id(), "u1", "the id stands")


func test_identify_empty_refused() -> void:
	var c := _client()
	var anon := c.distinct_id()
	c.identify("")
	c.flush()

	t.assert_eq(c.next_send().is_empty(), true, "an empty user id queues no event")
	t.assert_eq(c.distinct_id(), anon, "and the anonymous id stands")


func test_identity_survives_restart() -> void:
	var c := _client()
	var anon := c.distinct_id()
	c.identify("u1")
	c.track("a")
	c.save_now()

	var again := Client.new("dpk_test", {}, dir, clock.ms)
	t.assert_eq(again.distinct_id(), "u1", "the identified id comes back from disk")
	t.assert_eq(again.pending_events(), 2, "with the events it held")

	again.identify("u2")
	again.flush()
	var events := _events(again.next_send())
	t.assert_eq(events.back()["props"]["$anon_distinct_id"], anon, "the anonymous id survives too")


## User properties are nested, so they can never collide with an auto prop, and each
## event still carries the auto props.
func test_set_user_properties_shapes() -> void:
	var c := _client()
	c.set_user_properties({"level": 3})
	c.set_user_properties_once({"first_day": "monday"})
	c.increment_user_property("coins", 5.0)
	c.increment_user_property("gems")
	c.flush()

	var events := _events(c.next_send())
	t.assert_eq(events.size(), 4, "one event per call")
	if events.size() < 4:
		return
	t.assert_eq(events[0]["event"], "$set", "set_user_properties is $set")
	t.assert_eq(events[0]["props"]["$set"].keys(), ["level"], "nested under $set")
	t.assert_eq(int(events[0]["props"]["$set"]["level"]), 3, "with the caller's property")
	t.assert_eq(events[1]["event"], "$set_once", "set_user_properties_once is $set_once")
	t.assert_eq(events[1]["props"]["$set_once"], {"first_day": "monday"}, "nested under $set_once")
	t.assert_eq(events[2]["event"], "$add", "increment_user_property is $add")
	t.assert_eq(float(events[2]["props"]["$add"]["coins"]), 5.0, "nested under $add, by the amount")
	t.assert_eq(float(events[3]["props"]["$add"]["gems"]), 1.0, "one by default")
	for event in events:
		t.assert_true(event["props"].has("$platform"), "each is an ordinary event with the auto props")


## A logout: a new anonymous id, no super props, a new session. What was already queued
## stays, because it belongs to the id that is going away.
func test_reset_new_anonymous_id() -> void:
	var c := _client()
	var anon := c.distinct_id()
	c.register({"plan": "pro"})
	c.identify("u1")
	c.track("before_reset")
	c.reset()
	t.assert_true(c.distinct_id() != anon and c.distinct_id() != "u1", "a fresh anonymous id")

	c.track("after_reset")
	c.flush()

	var events := _events(c.next_send())
	t.assert_eq(events.size(), 3, "the queue from before the reset is still there")
	if events.size() < 3:
		return
	t.assert_eq(events[1]["distinct_id"], "u1", "an event queued before the reset keeps its id")
	t.assert_eq(events[2]["distinct_id"], c.distinct_id(), "the next one uses the new anonymous id")
	t.assert_eq(events[2]["props"].has("plan"), false, "the super props are gone")
	t.assert_true(events[2]["props"]["$session_id"] != events[1]["props"]["$session_id"], "and the session is new")
