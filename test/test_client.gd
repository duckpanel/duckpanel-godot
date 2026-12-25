extends RefCounted
## The client's queue, batches, retries, cap and session, driven by a fake clock.

const Client = preload("res://addons/duckpanel/client.gd")
const Errors = preload("res://addons/duckpanel/errors.gd")
const Wire = preload("res://addons/duckpanel/wire.gd")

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


func _body(send: Dictionary) -> Dictionary:
	t.assert_true(not send.is_empty(), "a batch is due")
	if send.is_empty():
		return {}
	var plain: PackedByteArray = send["body"].decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)
	return JSON.parse_string(plain.get_string_from_utf8())


func _names(send: Dictionary) -> Array:
	var names := []
	for event in _body(send)["events"]:
		names.append(event["event"])
	return names


func test_batches_at_flush_at() -> void:
	var c := _client()
	for i in 50:
		c.track("e%d" % i)
	var send := c.next_send()
	t.assert_eq(_names(send).size(), 50, "fifty queued events make a batch")
	c.send_result(send["batch_id"], "ok")

	c.track("e50")
	t.assert_eq(c.next_send().is_empty(), true, "one event waits for the interval")
	clock.now += 10_000
	c.tick()
	t.assert_eq(_names(c.next_send()), ["e50"], "the interval builds the second batch")


func test_flushes_on_interval() -> void:
	var c := _client()
	c.track("a")
	c.track("b")
	c.track("c")
	t.assert_eq(c.next_send().is_empty(), true, "nothing goes before the interval")
	clock.now += 10_000
	c.tick()
	t.assert_eq(_names(c.next_send()), ["a", "b", "c"], "the three events go together")


func test_wire_shape() -> void:
	var c := _client()
	c.track("level_up", {"level": 3})
	c.flush()
	var body := _body(c.next_send())
	t.assert_eq(body["batch_id"].length(), 36, "a hyphenated UUID")
	t.assert_eq(body["sdk"]["name"], "godot", "the server records sdk godot")
	var manifest: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://addons/duckpanel/package.json"))
	var plugin := ConfigFile.new()
	t.assert_eq(plugin.load("res://addons/duckpanel/plugin.cfg"), OK, "load plugin metadata")
	t.assert_eq(manifest["version"], "0.1.0", "the npm release version")
	t.assert_eq(plugin.get_value("plugin", "version"), manifest["version"], "plugin matches npm")
	t.assert_eq(body["sdk"]["version"], manifest["version"], "SDK matches npm")
	t.assert_eq(body["sdk"].has("dropped"), false, "nothing dropped yet, so no dropped field")
	var event: Dictionary = body["events"][0]
	t.assert_eq(event["event"], "level_up", "the event name")
	t.assert_eq(int(event["time"]), clock.now, "milliseconds since the epoch")
	t.assert_eq(event["distinct_id"], c.distinct_id(), "the anonymous distinct id")
	for prop in ["$platform", "$screen", "$session_id"]:
		t.assert_true(event["props"].has(prop), "props carry " + prop)
	t.assert_eq(event["props"]["$os"], OS.get_name().to_lower(), "lowercase OS")
	t.assert_eq(event["props"].get("$os_version"), OS.get_version(), "separate OS version")
	t.assert_eq(event["props"]["$locale"], OS.get_locale().replace("_", "-"), "locale tag")
	t.assert_eq(event["props"]["level"], 3, "the caller's property")


func test_retry_reuses_batch_id_and_body() -> void:
	var c := _client()
	c.track("a")
	c.flush()
	var first := c.next_send()
	c.send_result(first["batch_id"], "retry")
	clock.now += 799
	t.assert_eq(c.next_send().is_empty(), true, "no retry before the first backoff")
	clock.now += 401
	var second := c.next_send()
	t.assert_eq(second["batch_id"], first["batch_id"], "the same batch id")
	t.assert_eq(second["body"], first["body"], "a byte-identical body")


func test_drop_removes_batch() -> void:
	var c := _client()
	c.track("a")
	c.flush()
	var send := c.next_send()
	c.send_result(send["batch_id"], "drop")
	t.assert_eq(c.outbox_size(), 0, "the server refused it, so it is gone")
	t.assert_eq(c.pending_events(), 0, "and it holds nothing")


func test_one_in_flight() -> void:
	var c := _client({"flush_at": 1})
	c.track("a")
	c.track("b")
	var first := c.next_send()
	t.assert_eq(c.next_send().is_empty(), true, "one request at a time")
	c.send_result(first["batch_id"], "ok")
	t.assert_eq(_names(c.next_send()), ["b"], "the second batch follows the first")


func test_cap_drops_oldest_and_reports_dropped() -> void:
	var c := _client({"flush_at": 200, "max_queued_events": 100})
	for i in 105:
		c.track("e%d" % i)
	t.assert_eq(c.pending_events(), 100, "the buffer stops at the cap")
	var expected := []
	for i in range(5, 105):
		expected.append("e%d" % i)

	c.flush()
	var first := c.next_send()
	t.assert_eq(_names(first), expected, "the oldest five went")
	t.assert_eq(int(_body(first)["sdk"]["dropped"]), 5, "and they are reported")

	c.send_result(first["batch_id"], "ok")
	c.track("later")
	c.flush()
	var second := _body(c.next_send())
	t.assert_eq(second["sdk"].has("dropped"), false, "the count is reported once")


## A drop can land after a batch was already built, so the batch that gets `ok` may be
## older than the drop. The count must survive it and ride a batch built after it.
func test_dropped_reported_after_older_batch_succeeds() -> void:
	var c := _client({"flush_at": 50, "max_queued_events": 100})
	for i in 101:
		c.track("e%d" % i)
	t.assert_eq(c.pending_events(), 51, "event 101 evicts the oldest batch")
	var older := c.next_send()
	t.assert_eq(_names(older)[0], "e50", "the batch built before the drop goes first")
	t.assert_eq(_body(older)["sdk"].has("dropped"), false, "it was built before the drop")
	c.send_result(older["batch_id"], "ok")

	c.flush()
	c.track("another")
	c.flush()
	var report := c.next_send()
	var later := _body(report)
	t.assert_eq(later["sdk"].has("dropped"), true, "the drop survives the older batch's ok")
	t.assert_eq(int(later["sdk"].get("dropped", 0)), 50, "and a batch built after it reports it")
	c.send_result(report["batch_id"], "ok")
	t.assert_eq(_body(c.next_send())["sdk"].has("dropped"), false, "no duplicate before acknowledgement")


func test_clamped_settings() -> void:
	var catcher = _warn_catcher()
	var low := _client({"flush_at": 0, "flush_interval_ms": 999, "max_queued_events": 99})
	var high := _client({"flush_at": 501, "flush_interval_ms": 600001, "max_queued_events": 100001})
	OS.remove_logger(catcher)
	t.assert_eq([low._flush_at, low._flush_interval_ms, low._max_queued_events], [1, 1000, 100], "minimums")
	t.assert_eq([high._flush_at, high._flush_interval_ms, high._max_queued_events], [500, 600000, 100000], "maximums")
	t.assert_eq(catcher.count("is out of range"), 6, "one warning per clamp")
	t.assert_true(catcher.warnings.has("duckpanel: flush_at 0 is out of range 1–500; using 1"), "warning explains clamp")


func test_invalid_event_refused_others_sent() -> void:
	var c := _client()
	c.track("first")
	c.track("huge", {"blob": "x".repeat(9000)})
	c.track("second")
	c.flush()
	t.assert_eq(_names(c.next_send()), ["first", "second"], "one bad event cannot take the batch")


## JSON has no infinity, and the server refuses the whole batch over one `1e99999`, so an
## event carrying an infinite number is refused here instead.
func test_infinite_number_refused_others_sent() -> void:
	var c := _client()
	c.track("first")
	c.track("broken", {"hp": INF})
	c.track("second")
	c.flush()
	var send := c.next_send()
	t.assert_eq(_names(send), ["first", "second"], "one infinite number cannot take the batch")
	var plain: PackedByteArray = send["body"].decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)
	t.assert_true(not plain.get_string_from_utf8().contains("1e99999"), "the batch has no infinity")


## Super properties are merged in before the check, so a registered infinite number
## refuses every event after it.
func test_infinite_super_prop_refuses_the_event() -> void:
	var c := _client()
	c.register({"bad": INF})
	c.track("dropped")
	c.register({"bad": 1.0})
	c.track("kept")
	c.flush()
	t.assert_eq(_names(c.next_send()), ["kept"], "a registered infinite number refuses the event")


## A game keeps the dictionaries it tracks and edits them later: the queued event has to
## keep the value it was validated with, or it can pass the check and then grow past the
## limits, and the server drops the whole batch over it.
func test_track_copies_the_callers_props() -> void:
	var c := _client()
	var inv := {"a": 1}
	c.track("opened", {"inv": inv})
	inv["a"] = 2
	inv["blob"] = "x".repeat(9000)
	c.flush()
	var props: Dictionary = _body(c.next_send())["events"][0]["props"]
	t.assert_eq(props["inv"]["a"], 1, "the queued event kept the value it was tracked with")
	t.assert_eq(Wire.invalid_reason("opened", props), "", "and it is still within the limits")


## The same for a super property: the copy is taken when it is registered.
func test_register_copies_the_callers_props() -> void:
	var c := _client()
	var flags := {"beta": true}
	c.register({"flags": flags})
	flags["beta"] = false
	c.track("opened")
	c.flush()
	var props: Dictionary = _body(c.next_send())["events"][0]["props"]
	t.assert_eq(props["flags"]["beta"], true, "the super property kept its registered value")


func test_super_props_explicit_wins() -> void:
	var c := _client()
	c.register({"source": "menu", "level": 1})
	c.track("opened", {"level": 2})
	c.flush()
	var props: Dictionary = _body(c.next_send())["events"][0]["props"]
	t.assert_eq(props["source"], "menu", "the super property is attached")
	t.assert_eq(props["level"], 2, "the explicit property wins")


func test_session_rotates_after_30_min() -> void:
	var c := _client({"flush_at": 1})
	var first := _session(c)
	clock.now += 29 * 60 * 1000
	var second := _session(c)
	t.assert_eq(second, first, "one session within thirty minutes")
	clock.now += 30 * 60 * 1000
	t.assert_true(_session(c) != second, "a new session after thirty minutes quiet")


func _session(c: Client) -> String:
	c.track("tick")
	var send := c.next_send()
	var session: String = _body(send)["events"][0]["props"]["$session_id"]
	c.send_result(send["batch_id"], "ok")
	return session


## Opting out is a withdrawal: the queue and the batches already built go, and the file
## on disk is written straight away, so nothing unsent is left behind for a restart.
func test_opt_out_drops_the_queue_and_the_outbox() -> void:
	var c := _client({"flush_at": 3})
	for i in 4:
		c.track("e%d" % i)
	t.assert_eq(c.outbox_size(), 1, "three events built a batch, the fourth waits")
	t.assert_eq(c.pending_events(), 4, "three in the batch and one queued")

	c.opt_out()
	t.assert_eq(c.is_opted_out(), true, "the client reports the opt-out")
	t.assert_eq(c.outbox_size(), 0, "the outbox goes")
	t.assert_eq(c.pending_events(), 0, "and the queue with it")
	t.assert_eq(c.next_send().is_empty(), true, "and nothing is due")

	var restarted := Client.new("dpk_test", {}, dir, clock.ms)
	t.assert_eq(restarted.pending_events(), 0, "the saved file holds no events")
	t.assert_eq(restarted.is_opted_out(), true, "and the opt-out survived the restart")


## Opted out, every call that would store or name something is a quiet no-op: a player
## who turned analytics off must not see a warning for every event the game tracks.
func test_calls_while_opted_out_add_nothing() -> void:
	var c := _client()
	c.opt_out()
	c.track("a")
	c.register({"build": "beta"})
	c.identify("player-1")
	c.set_user_properties({"level": 5})
	c.set_user_properties_once({"first_seen": "2026-11-15"})
	c.increment_user_property("coins", 5)
	c.flush()
	t.assert_eq(c.pending_events(), 0, "nothing is queued while opted out")
	t.assert_eq(c.next_send().is_empty(), true, "and nothing is sent")
	t.assert_eq(c.beacon_bodies(), [], "and a hidden tab beacons nothing")

	c.opt_in()
	t.assert_eq(c.is_opted_out(), false, "opt_in resumes")
	c.track("later")
	c.flush()
	var send := c.next_send()
	t.assert_eq(_names(send), ["later"], "tracking works again")
	t.assert_eq(_body(send)["events"][0]["props"].has("build"), false, "the ignored register stayed ignored")


func test_opt_in_keeps_the_id_and_brings_nothing_back() -> void:
	var c := _client()
	c.track("before")
	var id := c.distinct_id()
	c.opt_out()
	c.opt_in()
	t.assert_eq(c.distinct_id(), id, "the same install keeps its id")
	t.assert_eq(c.pending_events(), 0, "and nothing from before the opt-out comes back")
	c.track("after")
	c.flush()
	t.assert_eq(_names(c.next_send()), ["after"], "only what happened after the opt_in goes")

	var restarted := Client.new("dpk_test", {}, dir, clock.ms)
	t.assert_eq(restarted.is_opted_out(), false, "opting back in survives a restart too")


## A request already on the wire cannot be recalled, so it is left alone: its answer is
## ignored because its batch is gone, and it is never retried.
func test_opt_out_does_not_retry_an_in_flight_batch() -> void:
	var c := _client()
	c.track("a")
	c.flush()
	var send := c.next_send()
	t.assert_true(not send.is_empty(), "a batch is out")

	c.opt_out()
	c.send_result(send["batch_id"], "retry")
	clock.now += 10 * 60 * 1000
	t.assert_eq(c.next_send().is_empty(), true, "the retry is not scheduled")
	c.opt_in()
	clock.now += 10 * 60 * 1000
	t.assert_eq(c.next_send().is_empty(), true, "and not sent after opting back in either")
	t.assert_eq(c.pending_events(), 0, "nothing came back")


## A player turns analytics off before the game has tracked anything: there is nothing to
## drop, but the flag still has to reach the file, or the next launch asks again.
func test_opt_out_on_an_empty_client_is_saved() -> void:
	var c := _client()
	t.assert_eq(c.pending_events(), 0, "nothing was tracked")

	c.opt_out()
	var restarted := Client.new("dpk_test", {}, dir, clock.ms)
	t.assert_eq(restarted.is_opted_out(), true, "an opt-out with nothing to drop still reaches the file")


## A file that says opted out while still carrying events was written before the opt-out,
## by an older build, or by hand. Loading it drops them, so a later opt_in cannot send them.
func test_a_file_carrying_events_while_opted_out_is_cleaned() -> void:
	var c := _client()
	var state := {
		"distinct_id": c.distinct_id(),
		"anon_id": c.distinct_id(),
		"super": {},
		"queue": [{"event": "queued", "time": 1700000000000, "distinct_id": "player-1", "props": {}}],
		"outbox": [
			{"batch_id": "b1", "body": "{}", "attempts": 0, "next_at": 0, "count": 3, "reported": 0}
		],
		"dropped": 2,
		"opted_out": true,
	}
	var file := FileAccess.open("%s/dpk_test.json" % dir, FileAccess.WRITE)
	file.store_string(JSON.stringify(state))
	file.close()

	var loaded := Client.new("dpk_test", {}, dir, clock.ms)
	t.assert_eq(loaded.is_opted_out(), true, "the file still says opted out")
	t.assert_eq(loaded.pending_events(), 0, "the events the file carried are gone")
	t.assert_eq(loaded.outbox_size(), 0, "the outbox with them")
	t.assert_eq(loaded.next_send().is_empty(), true, "and nothing is due")
	loaded.opt_in()
	t.assert_eq(loaded.next_send().is_empty(), true, "nor after opting back in")
	t.assert_eq(loaded.pending_events(), 0, "nothing from before the opt-out comes back")


func test_opt_out_by_default_starts_opted_out() -> void:
	var c := _client({"opt_out_by_default": true})
	t.assert_eq(c.is_opted_out(), true, "a fresh install waits for consent")
	c.track("a")
	c.flush()
	var early := c.next_send()
	t.assert_true(early.is_empty(), "nothing is ready to send")
	if not early.is_empty():
		return
	c.opt_in()
	c.track("b")
	c.flush()
	t.assert_eq(_names(c.next_send()), ["b"], "only the event after consent goes")


func test_a_saved_opt_in_beats_opt_out_by_default() -> void:
	var c := _client()
	c.opt_out()
	c.opt_in()
	var loaded := Client.new("dpk_test", {"opt_out_by_default": true}, dir, clock.ms)
	t.assert_eq(loaded.is_opted_out(), false, "the player's opt-in wins")


func _write_state(text: String) -> void:
	clock = FakeClock.new()
	dir = t.fresh_dir()
	var file := FileAccess.open("%s/dpk_test.json" % dir, FileAccess.WRITE)
	file.store_string(text)
	file.close()


func test_a_legacy_file_without_a_choice_follows_the_default() -> void:
	_write_state('{"distinct_id": "d1", "opted_out": false}')
	var c := Client.new("dpk_test", {"opt_out_by_default": true}, dir, clock.ms)
	t.assert_eq(c.is_opted_out(), true, "legacy false is no choice")
	t.assert_eq(c.distinct_id(), "d1", "the install keeps its id")
	var loaded := Client.new("dpk_test", {}, dir, clock.ms)
	t.assert_eq(loaded.is_opted_out(), false, "the same file follows the game's default")


func test_a_corrupt_file_follows_the_default() -> void:
	_write_state("not json")
	var c := Client.new("dpk_test", {"opt_out_by_default": true}, dir, clock.ms)
	t.assert_eq(c.is_opted_out(), true, "a corrupt file gives no consent")


func test_a_default_out_start_does_not_stick_when_the_option_goes() -> void:
	var c := _client({"opt_out_by_default": true})
	t.assert_eq(c.is_opted_out(), true, "the option starts analytics off")
	c.save_now()
	var loaded := Client.new("dpk_test", {}, dir, clock.ms)
	t.assert_eq(loaded.is_opted_out(), false, "saving the default records no choice")


func test_a_legacy_opt_out_stays_out() -> void:
	_write_state('{"distinct_id": "d1", "opted_out": true}')
	var c := Client.new("dpk_test", {}, dir, clock.ms)
	t.assert_eq(c.is_opted_out(), true, "the older build saved an explicit opt-out")


func test_opt_out_and_opt_in_clear_the_error_trail() -> void:
	var c := _client()
	var errors := Errors.new({}, clock.ms)
	c.attach_errors(errors)
	c.track("secret")
	errors.note_capture("before")
	c.opt_out()
	t.assert_eq(errors.trail(), [], "opt-out clears tracked events")
	t.assert_eq(errors.drain(), [], "opt-out discards pending reports")
	errors.add_crumb("screen", "/x")
	errors.note_capture("during")
	c.opt_in()
	t.assert_eq(errors.trail(), [], "opt-in clears screens seen while opted out")
	t.assert_eq(errors.drain(), [], "opt-in discards pending reports")


func test_the_file_records_the_choice() -> void:
	var c := _client()
	var path := "%s/dpk_test.json" % dir
	c.opt_out()
	var state: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(path))
	t.assert_eq(state.get("opt_choice"), "out", "the file records opt-out")
	t.assert_eq(state.opted_out, true, "older builds see the opt-out")
	c.opt_in()
	state = JSON.parse_string(FileAccess.get_file_as_string(path))
	t.assert_eq(state.get("opt_choice"), "in", "the file records opt-in")
	t.assert_eq(state.opted_out, false, "older builds resume too")


# ── The lifetime of an event (plan 18 §4.4) ────────────────────────────────────────────────

func _events(send: Dictionary) -> Array:
	return _body(send)["events"]


func _warn_catcher():
	if not ClassDB.class_exists("Logger"):
		return null
	var catcher_script = load("res://test/warning_catcher.gd")
	if catcher_script == null:
		return null
	var catcher: Logger = catcher_script.new()
	OS.add_logger(catcher)
	return catcher


func test_no_ttl_option_sends_no_ttl_days() -> void:
	var c := _client()
	c.track("level_up", {"level": 3})
	c.flush()
	var event: Dictionary = _events(c.next_send())[0]
	t.assert_true(not event.has("ttl_days"), "no option, no ttl_days key")
	t.assert_true(not event["props"].has("ttl_days"), "and never inside props")


func test_init_ttl_days_covers_every_event() -> void:
	var c := _client({"ttl": {"days": 30}})
	c.track("a")
	c.set_user_properties({"plan": "pro"})
	c.identify("user-1")
	c.send_error({"$error_type": "TypeError", "$error_message": "boom"})
	c.flush()
	var events := _events(c.next_send())
	var names := events.map(func(event: Dictionary) -> String: return event["event"])
	t.assert_eq(names, ["a", "$set", "$identify", "$error"], "the four events")
	for event in events:
		t.assert_eq(event.get("ttl_days"), 30, "every event carries the init ttl_days: %s" % event["event"])
		t.assert_true(not event["props"].has("ttl_days"), "never inside props: %s" % event["event"])


func test_a_track_ttl_days_goes_on_that_event_only() -> void:
	var c := _client()
	c.track("one", {}, {"ttl": {"days": 7}})
	c.track("two")
	c.flush()
	var events := _events(c.next_send())
	t.assert_eq(events[0].get("ttl_days"), 7, "the per-call lifetime goes on its event")
	t.assert_true(not events[1].has("ttl_days"), "and nowhere else")


func test_both_ttl_options_send_the_smaller() -> void:
	var a := _client({"ttl": {"days": 30}})
	a.track("per_call_shorter", {}, {"ttl": {"days": 7}})
	a.flush()
	t.assert_eq(_events(a.next_send())[0].get("ttl_days"), 7, "the per-call value is smaller")
	var b := _client({"ttl": {"days": 7}})
	b.track("init_shorter", {}, {"ttl": {"days": 30}})
	b.flush()
	t.assert_eq(_events(b.next_send())[0].get("ttl_days"), 7, "the init value is smaller")


func test_invalid_ttl_days_warns_once_and_is_ignored() -> void:
	t.assert_eq(Wire.TTL_WARNING, "duckpanel: ttl must be { months, weeks, days } in whole numbers, adding up to 1 to 3650 days; ignored", "the warning text")
	var catcher = _warn_catcher()
	if catcher == null:
		return
	var invalid := [{"days": 0}, {"days": -1}, {"days": 1.5}, {"days": 3651}, {"weeks": 522},
			{"months": 121}, {"months": 0, "weeks": 0, "days": 0}, {}, {"years": 1}, {"days": "7"},
			{"days": NAN}, {"days": INF}, {"months": 1e300}, 7, null, []]
	for bad in invalid:
		var before: int = catcher.count(Wire.TTL_WARNING)
		var c := _client()
		c.track("kept", {}, {"ttl": bad})
		c.flush()
		var events := _events(c.next_send())
		t.assert_eq(catcher.count(Wire.TTL_WARNING), before + 1, "warns once for %s" % str(bad))
		t.assert_eq(events.size(), 1, "the event is still sent for %s" % str(bad))
		t.assert_eq(events[0]["event"], "kept", "the event name for %s" % str(bad))
		t.assert_true(not events[0].has("ttl_days"), "and carries no ttl_days for %s" % str(bad))
	OS.remove_logger(catcher)


func test_an_invalid_init_ttl_days_warns_once_and_leaves_no_key() -> void:
	var catcher = _warn_catcher()
	if catcher == null:
		return
	var c := _client({"ttl": {"days": 0}})
	t.assert_eq(catcher.count(Wire.TTL_WARNING), 1, "warns once at init")
	c.track("a")
	c.track("b")
	c.flush()
	for event in _events(c.next_send()):
		t.assert_true(not event.has("ttl_days"), "every event goes without one")
	OS.remove_logger(catcher)


func test_an_invalid_per_call_ttl_leaves_the_init_value() -> void:
	var catcher = _warn_catcher()
	if catcher == null:
		return
	var c := _client({"ttl": {"days": 30}})
	c.track("kept", {}, {"ttl": {"days": 1.5}})
	c.flush()
	t.assert_eq(catcher.count(Wire.TTL_WARNING), 1, "the bad per-call value warns once")
	t.assert_eq(_events(c.next_send())[0].get("ttl_days"), 30, "and is treated as absent, so init stands")
	OS.remove_logger(catcher)


func test_identify_and_other_dollar_events_use_the_init_value_only() -> void:
	var c := _client({"ttl": {"days": 30}})
	c.track("$identify", {}, {"ttl": {"days": 1}})
	c.track("$set", {}, {"ttl": {"days": 1}})
	c.flush()
	for event in _events(c.next_send()):
		t.assert_eq(event.get("ttl_days"), 30, "%s uses the init value" % event["event"])

	var without := _client()
	without.track("$identify", {}, {"ttl": {"days": 1}})
	without.track("$set", {}, {"ttl": {"days": 1}})
	without.flush()
	for event in _events(without.next_send()):
		t.assert_true(not event.has("ttl_days"), "%s has no per-call lifetime" % event["event"])


func test_a_queued_event_keeps_its_ttl_days_across_a_restart() -> void:
	var c := _client()
	c.track("a", {}, {"ttl": {"days": 7}})
	c.save_now()
	var restarted := Client.new("dpk_test", {}, dir, clock.ms)
	restarted.flush()
	var send := restarted.next_send()
	t.assert_true(not send.is_empty(), "the stored event is sent after the restart")
	var plain: PackedByteArray = send["body"].decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)
	var text := plain.get_string_from_utf8()
	var event: Dictionary = _events(send)[0]
	t.assert_eq(int(event.get("ttl_days", 0)), 7, "the lifetime survived the restart")
	t.assert_true(text.contains('"ttl_days":7}'), "and goes as a whole number: %s" % text)


func test_a_mixed_ttl_is_sent_as_whole_days_from_the_event_time() -> void:
	# The fake clock starts at 2023-11-14 22:13:20 UTC.
	var c := _client({"ttl": {"months": 3}})
	c.track("mixed", {}, {"ttl": {"months": 1, "weeks": 1, "days": 2}})
	c.track("init_only")
	c.flush()
	var events := _events(c.next_send())
	t.assert_eq(int(events[0].get("ttl_days", 0)), 39, "to 14 December (30 days), then 9 more")
	t.assert_eq(int(events[1].get("ttl_days", 0)), 92, "init's 3 months: to 14 February 2024")


func test_locale_tags() -> void:
	var c := _client()
	t.assert_eq(c._locale_tag("en"), "en", "language alone")
	t.assert_eq(c._locale_tag("zh_Hans_CN"), "zh-Hans-CN", "language, script and region")
	t.assert_eq(c._locale_tag("sr_Latn"), "sr-Latn", "language and script")


func test_track_reserves_error_and_performance_names() -> void:
	var c := _client()
	var catcher = _warn_catcher()
	c.track("$error")
	for event in ["$group_set", "$timing", "$app_start", "$screen_load", "$web_vitals", "$hang", "$frame_stats", "$network_stats"]:
		c.track(event)
		t.assert_eq(catcher.count("duckpanel: %s is the SDK's own event name, ignored" % event), 1, event)
	OS.remove_logger(catcher)
	t.assert_eq(catcher.warnings.count("duckpanel: $error is reserved for error capture"), 1, "error warning")
	t.assert_eq(c.pending_events(), 0, "reserved names queue nothing")
	c.track("valid")
	c.flush()
	t.assert_eq(_names(c.next_send()), ["valid"], "ordinary events still go through")


func test_internal_profile_events_still_queue() -> void:
	var c := _client()
	c.identify("player-1")
	c.set_user_properties({"level": 5})
	c.set_user_properties_once({"first_level": 1})
	c.increment_user_property("coins", 5)
	c.flush()
	t.assert_eq(_names(c.next_send()), ["$identify", "$set", "$set_once", "$add"], "profile events")


func test_screen_on_reports() -> void:
	var c := _client()
	var errors := Errors.new({}, clock.ms)
	c.attach_errors(errors)
	errors.note_capture("before")
	t.assert_true(not errors.drain()[0].has("$screen_name"), "no screen yet")
	var seen := []
	errors.before_send = func(report):
		seen.append(report.get("$screen_name"))
		return report
	c.screen("Order 8841")
	errors.note_capture("after")
	var report: Dictionary = errors.drain()[0]
	t.assert_eq(seen, ["Order 8841"], "before_send sees the screen")
	t.assert_eq(report.get("$screen_name"), "Order 8841", "manual names stay literal")
	t.assert_eq(report["$trail"], [{"t": clock.now, "kind": "screen", "message": "Order 8841"}], "screen crumb")
	c.reset()
	t.assert_eq(errors.screen_name, "Order 8841", "reset keeps the screen")
	c.opt_out()
	c.opt_in()
	t.assert_eq(errors.screen_name, "Order 8841", "consent changes keep the screen")
	c.opt_out()
	c.screen("Settings")
	t.assert_eq(errors.trail(), [], "no crumb while opted out")
	c.opt_in()
	t.assert_eq(errors.screen_name, "Settings", "the UI still moved")


func test_screen_limits() -> void:
	var c := _client()
	var errors := Errors.new({}, clock.ms)
	c.attach_errors(errors)
	var catcher = _warn_catcher()
	c.screen("x".repeat(300))
	t.assert_eq(errors.screen_name, "x".repeat(200), "long name cut")
	t.assert_eq(catcher.count("duckpanel: screen"), 1, "long name warns")
	c.screen("🦆".repeat(200))
	t.assert_eq(errors.screen_name, "🦆".repeat(200), "counts code points")
	t.assert_eq(catcher.count("duckpanel: screen"), 1, "exact limit is fine")
	c.screen("")
	OS.remove_logger(catcher)
	t.assert_eq(catcher.count("duckpanel: screen"), 2, "empty name warns")
	t.assert_eq(errors.screen_name, "🦆".repeat(200), "empty name ignored")
	t.assert_eq(errors.trail().size(), 2, "empty name adds no crumb")


func test_release_fields() -> void:
	var c := _client({"release": "r1", "update_id": "u1", "environment": "staging"})
	c.track("open")
	c.identify("player")
	t.assert_eq(c._queue.size(), 2, "tracked and identify events")
	for event in c._queue:
		t.assert_eq(event.props.get("$release"), "r1", event.event)
		t.assert_eq(event.props.get("$update_id"), "u1", event.event)
		t.assert_eq(event.props.get("$environment"), "staging", event.event)
	c.track("override", {"$release": "caller"})
	t.assert_eq(c._queue.back().props.get("$release"), "caller", "caller wins")
	c = _client({"environment": "production"})
	c.track("open")
	c.identify("player")
	for event in c._queue:
		for key in ["$release", "$update_id", "$environment"]:
			t.assert_true(not event.props.has(key), "omit " + key)
	c = _client({"release": "x".repeat(10240)})
	c.track("open")
	t.assert_eq(c._queue[0].props.get("$release"), "x".repeat(Errors.MAX_FIELD_BYTES), "cut long release")


func test_long_environment() -> void:
	var c := _client({"environment": "x".repeat(10240)})
	c.track("open")
	t.assert_eq(c._queue.size(), 1, "long environment still queues the event")
	if not c._queue.is_empty():
		t.assert_eq(c._queue[0].props.get("$environment"), "x".repeat(Errors.MAX_FIELD_BYTES), "cut long environment")


func test_release_before_send() -> void:
	var opts := {"release": "r1", "update_id": "u1", "environment": "production"}
	var c := _client(opts)
	var errors := Errors.new(opts, clock.ms)
	c.attach_errors(errors)
	errors.before_send = func(report):
		t.assert_eq(report.get("$release"), "r1", "hook sees release")
		t.assert_eq(report.get("$update_id"), "u1", "hook sees update")
		report.erase("$release")
		report.erase("$update_id")
		return report
	errors.note_capture("boom")
	c.send_error(errors.drain()[0])
	var props: Dictionary = c._queue[0].props
	t.assert_eq(props.get("$environment"), "production", "errors include production")
	t.assert_true(not props.has("$release") and not props.has("$update_id"), "hook removals survive")


func test_session_mark() -> void:
	var c := _client()
	c.opt_out()
	c.track("ignored")
	c.opt_in()
	c.track("")
	var errors := Errors.new({"before_send": func(_report): return null}, clock.ms)
	c.attach_errors(errors)
	errors.note_capture("ignored")
	for report in errors.drain():
		c.send_error(report)
	c.track("a")
	c.track("b")
	t.assert_eq(c._queue.size(), 2, "only accepted events queue")
	t.assert_eq(c._queue[0].props.get("$session_start"), true, "first accepted event")
	t.assert_true(not c._queue[1].props.has("$session_start"), "only once")
	c.reset()
	c.track("c")
	t.assert_eq(c._queue.back().props.get("$session_start"), true, "after reset")
	clock.now += 30 * 60 * 1000
	c.track("d")
	t.assert_eq(c._queue.back().props.get("$session_start"), true, "after idle")
	c.save_now()
	var restarted := Client.new("dpk_test", {}, dir, clock.ms)
	restarted.track("e")
	t.assert_eq(restarted._queue.back().props.get("$session_start"), true, "mark resets on launch")


func test_session_mark_performance() -> void:
	var c := _client()
	c._queue_performance("$frame_stats", {}, {}, true)
	c.record_app_start(100, "cold")
	c.track("a")
	t.assert_true(not c._queue[0].props.has("$session_start"), "summary never marked")
	t.assert_eq(c._queue[1].props.get("$session_start"), true, "app start takes the mark")
	t.assert_true(not c._queue[2].props.has("$session_start"), "already marked")


func test_reserved_props() -> void:
	var c := _client()
	var catcher = _warn_catcher()
	c.register({"$session_start": "x", "plan": "pro"})
	c.track("a", {"$session_start": false, "$groups": {}, "$utm_source": "x"})
	c.track("b", {"$session_start": true})
	if catcher != null:
		OS.remove_logger(catcher)
		t.assert_eq(catcher.warnings.size(), 3, "one warning per call")
		t.assert_eq(catcher.count("$session_start"), 3, "names session mark")
		t.assert_eq(catcher.count("$groups"), 1, "names groups")
		t.assert_eq(catcher.count("$utm_source"), 1, "names source")
	t.assert_eq(c._super_props, {"plan": "pro"}, "only ordinary properties registered")
	var props: Dictionary = c._queue[0].props
	t.assert_eq(props.get("$session_start"), true, "caller cannot suppress mark")
	t.assert_true(not props.has("$groups") and not props.has("$utm_source"), "reserved keys dropped")
	t.assert_true(not c._queue[1].props.has("$session_start"), "caller cannot add mark")


func test_session_mark_counts_in_limits() -> void:
	var c := _client({"release": "1", "update_id": "2"})
	c.register({"plan": "pro"})
	var props := {}
	var base := c._super_props.size() + c._auto_props.size() + c._release_props().size() + 1
	for i in Wire.MAX_PROPS - base:
		props["key%d" % i] = i
	var catcher = _warn_catcher()
	c.track("full", props)
	if catcher != null:
		OS.remove_logger(catcher)
		t.assert_eq(catcher.count("256 properties"), 1, "the mark exceeds the property limit")
	t.assert_eq(c._queue.size(), 0, "refuse the oversized first event")
	c.track("next")
	t.assert_eq(c._queue.back().props.get("$session_start"), true, "refusal preserves the mark")


func test_screen_on_events() -> void:
	var c := _client({"capture_errors": false})
	c.track("open")
	c.screen("Shop")
	c.track("browse")
	c.identify("player")
	c.set_user_properties({"level": 1})
	c.set_user_properties_once({"first_level": 1})
	c.increment_user_property("coins", 5)
	c.track("override", {"$screen_name": "caller"})
	c.screen("Cart")
	c.record_screen_load(10)
	c.time("checkout")
	c.time_end("checkout")
	t.assert_true(not c._queue[0].props.has("$screen_name"), "no screen yet")
	for event in c._queue.slice(1, 6):
		t.assert_eq(event.props.get("$screen_name"), "Shop", event.event)
	t.assert_eq(c._queue[6].props.get("$screen_name"), "caller", "caller wins")
	t.assert_eq(c._queue[7].event, "$screen_load", "screen load without error capture")
	t.assert_eq(c._queue[7].props.get("$screen_name"), "Cart", "current screen")
	t.assert_eq(c._queue.back().event, "$timing", "timer completed")
	t.assert_true(not c._queue.back().props.has("$screen_name"), "timing omits screen")

	c = _client()
	var errors := Errors.new({}, clock.ms)
	c.attach_errors(errors)
	c.screen("Shop")
	errors.note_capture("boom")
	c.send_error(errors.drain()[0])
	t.assert_eq(c._queue.back().event, "$error", "queued error report")
	t.assert_eq(c._queue.back().props.get("$screen_name"), "Shop", "screen on error")


func test_screen_name_counts_in_limits() -> void:
	var c := _client()
	c.track("start")
	var props := {}
	var base := c._auto_props.size() + c._release_props().size() + 1
	for i in Wire.MAX_PROPS - base:
		props["key%d" % i] = i
	c.track("full", props)
	t.assert_eq(c._queue.size(), 2, "accept the full event without a screen")
	t.assert_eq(c._queue.back().props.size(), Wire.MAX_PROPS, "exactly at the property limit")
	c.screen("Shop")
	var catcher = _warn_catcher()
	c.track("full", props)
	if catcher != null:
		OS.remove_logger(catcher)
		t.assert_eq(catcher.count("%d properties" % (Wire.MAX_PROPS + 1)), 1, "screen adds one property")
	t.assert_eq(c._queue.size(), 2, "refuse the same event with a screen")


func test_groups_on_events() -> void:
	var c := _client()
	c.screen("Shop")
	c.group("company", "acme", {"plan": "pro"})
	c.track("buy")
	c.identify("buyer")
	c.set_user_properties({"a": 1})
	c.send_error({})
	c.group("team", "blue", {})
	var first: Dictionary = c._queue[0]
	t.assert_eq(first.event, "$group_set", "group event")
	t.assert_eq(first.props["$group_type"], "company", "type")
	t.assert_eq(first.props["$group_id"], "acme", "id")
	t.assert_eq(first.props["$set"], {"plan": "pro"}, "properties")
	t.assert_eq(first.props["$session_start"], true, "first event")
	t.assert_eq(first.props["$screen_name"], "Shop", "screen")
	for i in 5:
		t.assert_eq(c._queue[i].props.get("$groups"), {"company": "acme"}, "snapshot")
	t.assert_eq(c._queue[5].props["$set"], {}, "empty properties still send")
	c._queue_performance("$frame_stats", {}, {}, true)
	c.record_app_start(100, "cold")
	c.time("load")
	c.time_end("load")
	for event in c._queue.slice(6):
		t.assert_true(not event.props.has("$groups"), event.event)


func test_invalid_groups() -> void:
	var c := _client()
	for key in ["a", "b", "c", "d", "e"]:
		c.group(key, key)
	var catcher = _warn_catcher()
	for args in [["Company", "x", {}], ["a".repeat(41), "x", {}], ["a", "", {}],
			["a", "x".repeat(256), {}], ["a", 1, {}], ["a", "x", []],
			["sixth", "x", {}], ["a", "x", {"bad": INF}]]:
		c.group(args[0], args[1], args[2])
	c.register({"large": "x".repeat(Wire.MAX_VALUE_BYTES)})
	c.group("a", "replacement", {})
	OS.remove_logger(catcher)
	t.assert_eq(catcher.warnings.size(), 9, "each refusal warns")
	t.assert_eq(c.pending_events(), 0, "nothing sent")
	t.assert_eq(c._groups, {"a": "a", "b": "b", "c": "c", "d": "d", "e": "e"}, "unchanged")


func test_error_budget_with_groups() -> void:
	var c := _client()
	for i in 5:
		c.group("a".repeat(39) + str(i), "😀".repeat(255))
	c.register({"large": "x".repeat(10000)})
	var budget := Errors.MAX_REPORT_BYTES - Errors.CLIENT_PROPS_RESERVE_BYTES
	c.send_error({"data": "x".repeat(budget - JSON.stringify({"data": ""}).length())})
	t.assert_eq(c.pending_events(), 1, "report fits")
	t.assert_eq(c._queue[0].props["$groups"].size(), 5, "fallback keeps groups")
	t.assert_true(not c._queue[0].props.has("large"), "fallback drops super props")
