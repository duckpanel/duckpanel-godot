extends RefCounted
## The queue, the batches and the retry rules, mirrored from `@duckpanel/web's src/client.ts`.
## No networking and no timers: the caller injects a clock and a directory, reads
## `next_send` when it is ready to post, and feeds the HTTP result back into
## `send_result`. The state is written to one JSON file per key in that directory.

## Relative, so the add-on's own files are found from whatever folder it was unpacked into.
const Summaries = preload("summaries.gd")
const Wire = preload("wire.gd")
const Errors = preload("errors.gd")
const Version = preload("version.gd")

const SDK_NAME := "godot"

## Quiet for this long and the next event starts a new session.
const SESSION_TIMEOUT_MS := 30 * 60 * 1000

## The event name an error report travels under (§7.1).
const ERROR_EVENT := "$error"

## Only the SDK may set these event properties.
const RESERVED_PROPS := [
	"$session_start", "$groups", "$referrer_host", "$utm_source", "$utm_medium", "$utm_campaign", "$utm_term", "$utm_content",
]
const RESERVED_EVENTS := [
	ERROR_EVENT, "$group_set", "$timing", "$app_start", "$screen_load", "$web_vitals", "$hang", "$frame_stats", "$network_stats",
]

## A tick saves at most this often, so a busy session does not write per event.
const SAVE_INTERVAL_MS := 1000

var _key: String
var _storage_dir: String
var network_name := Callable()
var _clock: Callable
var _monotonic_ms: Callable
var _timers := {}
var _flush_at: int
var _flush_interval_ms: int
var _max_queued_events: int
## The lifetime every event gets by default (`{"months", "weeks", "days"}`); `{}` is none.
var _ttl := {}

var _distinct: String
## The anonymous id: the same as `distinct_id` until `identify` separates them.
var _anon: String
var _session_id: String
var _session_marked := false
var _last_track_at: int
var _last_build_at: int
var _super_props := {}
var _groups := {}
static var _group_type := RegEx.create_from_string("^[a-z0-9_]{1,40}\\z")
var screen_name := ""
var release: String
var update_id: String
var environment: String
var _auto_props := {}
## The error capture, when `init` started one: it sees every tracked event as a crumb.
var _errors
var _attachments
var _queue: Array = []
var _outbox: Array = []
var _dropped := 0
var _performance := {}
var _measures := {}
var measures_frames := false
var measures_hangs := false
var hang_threshold_ms := 500.0
var _last_hang := -INF
var _screen_load_times: Array[float] = []
var _summaries := Summaries.new()
var _sample_rate := 1.0
var _sample := -1.0
var _opt_out_by_default := false
## Only the player can choose "in" or "out". Until then the game's default applies.
var _opt_choice := ""
## While analytics is off, no events are stored or sent.
var _opted_out := false
## The batch already handed to `next_send` and not yet answered, so only one is out.
var _in_flight := ""
## Whether the saved file is behind the state in memory.
var _dirty := false
var _last_save_at := 0


func _init(key: String, opts: Dictionary, storage_dir: String, clock_ms: Callable, monotonic_ms: Callable = Callable()) -> void:
	_key = key
	_storage_dir = storage_dir.trim_suffix("/")
	_clock = clock_ms
	if opts.get("network_name") is Callable:
		network_name = opts["network_name"]
	_monotonic_ms = monotonic_ms
	_flush_at = _setting(opts, "flush_at", 50, 1, 500)
	_flush_interval_ms = _setting(opts, "flush_interval_ms", 10_000, 1000, 600_000)
	_max_queued_events = _setting(opts, "max_queued_events", 10_000, 100, 100_000)
	if opts.get("performance") is Dictionary:
		_performance = opts["performance"].duplicate()
	var threshold = opts.get("hang_threshold_ms", 500)
	if not (threshold is int or threshold is float) or not is_finite(threshold):
		push_warning("duckpanel: hang_threshold_ms must be a finite number, using 500")
	elif threshold < 250:
		push_warning("duckpanel: hang_threshold_ms below minimum, using 250")
		hang_threshold_ms = 250
	else:
		hang_threshold_ms = threshold
	var rate = opts.get("performance_sample_rate", 1.0)
	if not (rate is int or rate is float) or not is_finite(rate):
		push_warning("duckpanel: performance_sample_rate must be a finite number, using 1")
	else:
		_sample_rate = clampf(rate, 0.0, 1.0)
		if rate != _sample_rate:
			push_warning("duckpanel: performance_sample_rate out of range, using %s" % _sample_rate)
	_session_id = Wire.uuid4()
	release = Errors.cut(str(opts.get("release", "")), Errors.MAX_FIELD_BYTES)
	update_id = Errors.cut(str(opts.get("update_id", "")), Errors.MAX_FIELD_BYTES)
	environment = Errors.cut(str(opts.get("environment", "")), Errors.MAX_FIELD_BYTES)
	if environment.is_empty():
		environment = Errors.default_environment()
	_auto_props = _make_auto_props(str(opts.get("app_version", "")))
	_opt_out_by_default = bool(opts.get("opt_out_by_default", false))
	if opts.has("ttl"):
		_ttl = Wire.valid_ttl(opts["ttl"], int(clock_ms.call()))
	_load()
	if _sample < 0:
		_sample = randf()
		while _sample == 1.0: # randf includes both endpoints.
			_sample = randf()
		_dirty = true
	_last_track_at = _now()
	_refresh_measures()
	_last_build_at = _last_track_at


## For the add-on's own measuring.
func measures(kind: String) -> bool:
	return _measures.get(kind, false)


func _refresh_measures() -> void:
	for kind in ["app_start", "hangs", "screen_load", "frames", "network"]:
		var sampled: bool = kind in ["app_start", "hangs"] or _sample < _sample_rate
		_measures[kind] = sampled and not _opted_out and not is_same(_performance.get(kind), false)
	measures_frames = measures("frames")
	measures_hangs = measures("hangs")


func _setting(opts: Dictionary, key: String, fallback: int, low: int, high: int) -> int:
	var value := int(opts.get(key, fallback))
	var bounded := clampi(value, low, high)
	if value != bounded:
		push_warning("duckpanel: %s %d is out of range %d–%d; using %d" % [key, value, low, high, bounded])
	return bounded


func track(event: String, props: Dictionary = {}, opts: Dictionary = {}) -> void:
	if _opted_out:
		return
	if event in RESERVED_EVENTS:
		if event == ERROR_EVENT:
			push_warning("duckpanel: $error is reserved for error capture")
		else:
			push_warning("duckpanel: %s is the SDK's own event name, ignored" % event)
		return
	var now := _now()
	_touch(now)

	# Auto and session properties sit under the caller's, so the caller always wins.
	var merged := _merged(_caller_props(props), true)

	var reason := Wire.invalid_reason(event, merged)
	if not reason.is_empty():
		push_warning("duckpanel: refused the event '%s': %s" % [event, reason])
		return

	# The crumbs are the app's own props, and the trail caps them as they go in.
	if _errors != null:
		_errors.add_event_crumb(event, props)
	_enqueue(event, now, merged, _ttl_for(event, now, opts))


## Queues a report the error capture built. Its caps are the `$error` ones (§7.2) and they are
## the capture's business: `invalid_reason` would refuse a report the server accepts, and one
## refused event costs the whole batch. That is why the merged report is neutralised here instead
## of refused: the capture could not see the super props this merge adds, and an infinity among
## them would cost the batch (and the events in it) just the same.
func send_error(props: Dictionary) -> void:
	if _opted_out:
		return
	var now := _now()
	_touch(now)
	var report: Dictionary = Errors.finite(_merged(props, false))
	if JSON.stringify(report).to_utf8_buffer().size() > Errors.MAX_REPORT_BYTES:
		if not _super_props.is_empty():
			report = Errors.finite(_merged(props, false, false))
		if _super_props.is_empty() or JSON.stringify(report).to_utf8_buffer().size() > Errors.MAX_REPORT_BYTES:
			push_warning("duckpanel: refused an oversized error report")
			return
	_enqueue(ERROR_EVENT, now, report, _ttl_for(ERROR_EVENT, now, {}))


## The error capture this client's events feed as crumbs, and whose reports it sends.
func attach_errors(errors) -> void:
	_errors = errors
	errors.client_ref = weakref(self)


func attach_attachments(a) -> void:
	_attachments = a


func _mono_now() -> float:
	return _monotonic_ms.call() if _monotonic_ms.is_valid() else Time.get_ticks_usec() / 1000.0


## For the add-on's own measuring.
func record_app_start(ms: float, kind: String) -> void:
	if measures("app_start") and _valid_measurement(ms) and ms <= 60000:
		_queue_performance("$app_start", {"$duration_ms": roundi(ms), "$start_kind": kind})


func record_screen_load(ms: float) -> void:
	if not measures("screen_load") or not _valid_measurement(ms) or ms > 60000:
		return
	if screen_name.is_empty():
		return
	var now := _mono_now()
	if _screen_load_times.size() == 60:
		if now - _screen_load_times.front() < 60000:
			return
		_screen_load_times.pop_front()
	_screen_load_times.append(now)
	_queue_performance("$screen_load", {"$duration_ms": roundi(ms), "$screen_name": screen_name})


func record_hang(ms: float) -> void:
	if not measures_hangs or not _valid_measurement(ms) or ms < hang_threshold_ms:
		return
	var now := _mono_now()
	if now - _last_hang < 10000:
		return
	_last_hang = now
	_send_hang(ms)


func _send_hang(ms: float) -> void:
	var fields := {"$duration_ms": roundi(ms)}
	if not screen_name.is_empty():
		fields["$screen_name"] = screen_name
	_queue_performance("$hang", fields)


func _valid_measurement(ms: float) -> bool:
	if not is_finite(ms) or ms < 0:
		push_warning("duckpanel: invalid performance measurement, ignored")
		return false
	return true


func record_frame(ms: float, now := -1.0) -> void:
	if measures_frames:
		_summaries.record_frame(screen_name if not screen_name.is_empty() else "unknown", ms, _mono_now() if now < 0 else now)


func record_call(endpoint: String, method: String, ms: float, status: int = 0) -> void:
	if measures("network"):
		_summaries.record_call(endpoint, method, ms, status, _mono_now())


func background() -> void:
	for fields in _summaries.frames.values():
		_queue_performance("$frame_stats", fields, {}, true)
	for fields in _summaries.calls.values():
		_queue_performance("$network_stats", fields, {}, true)
	_summaries = Summaries.new()


func time(name: String) -> void:
	if _opted_out:
		return
	if name.is_empty() or name.length() > Wire.MAX_NAME_CHARS:
		push_warning("duckpanel: timer name must be 1 to %d characters" % Wire.MAX_NAME_CHARS)
		return
	if _timers.has(name):
		push_warning("duckpanel: timer '%s' already running, restarted" % name)
	elif _timers.size() >= 100:
		push_warning("duckpanel: 100 timers already running, ignored")
		return
	_timers[name] = _mono_now()


func time_end(name: String, props: Dictionary = {}) -> void:
	if _opted_out:
		return
	if not _timers.has(name):
		push_warning("duckpanel: timer '%s' not running" % name)
		return
	var duration := int(round(_mono_now() - _timers[name]))
	_timers.erase(name)
	if duration > 86_400_000:
		push_warning("duckpanel: timing over 24 hours, ignored")
		return
	_queue_performance("$timing", {"$name": name, "$duration_ms": duration}, props)


func _queue_performance(event: String, fields: Dictionary, caller: Dictionary = {}, summary := false) -> void:
	if _opted_out:
		return
	var now := _now()
	var props := _release_props()
	for key in ["$platform", "$os", "$os_version", "$app_version", "$device_model"]:
		if _auto_props.has(key):
			props[key] = _auto_props[key]
	if not summary:
		_touch(now)
		props["$session_id"] = _session_id
	for key in caller:
		if str(key).begins_with("$"):
			push_warning("duckpanel: timing properties cannot start with $, ignored")
			return
	props.merge(caller, true)
	props.merge(fields, true)
	_add_session_mark(props)
	var reason := Wire.invalid_reason(event, props)
	if not reason.is_empty():
		push_warning("duckpanel: refused the event '%s': %s" % [event, reason])
		return
	_enqueue(event, now, props.duplicate(true), _ttl_for(event, now, {}))


func screen(name: String) -> void:
	if name.is_empty():
		push_warning("duckpanel: screen() needs a name, ignored")
		return
	if name.length() > 200:
		push_warning("duckpanel: screen() name cut to 200 characters")
		name = name.left(200)
	screen_name = name
	if _errors != null:
		_errors.screen_name = name
		if not _opted_out:
			_errors.add_crumb("screen", name)


func _caller_props(props: Dictionary) -> Dictionary:
	var dropped: Array[String] = []
	for key in RESERVED_PROPS:
		if props.has(key):
			dropped.append(key)
	if dropped.is_empty():
		return props
	var clean := props.duplicate()
	for key in dropped:
		clean.erase(key)
	push_warning("duckpanel: ignored reserved properties: " + ", ".join(dropped))
	return clean


func _valid_group(type, id) -> bool:
	return type is String and _group_type.search(type) != null and id is String \
			and not id.is_empty() and id.length() <= 255 and (_groups.has(type) or _groups.size() < 5)


func group(type, id = null, props = null) -> void:
	if _opted_out:
		return
	if id == null:
		if not type is String or _group_type.search(type) == null:
			push_warning("duckpanel: invalid group type")
		elif _groups.erase(type):
			_dirty = true
		return
	if not _valid_group(type, id) or (props != null and not props is Dictionary):
		push_warning("duckpanel: invalid group type, id, properties or group limit exceeded")
		return
	if props == null:
		_groups[type] = id
		_dirty = true
		return
	var next := _groups.duplicate()
	next[type] = id
	var now := _now()
	var merged := _merged({"$group_type": type, "$group_id": id, "$set": props}, true)
	merged["$groups"] = next.duplicate()
	# Count a pending session start without advancing the session on refusal.
	if now - _last_track_at >= SESSION_TIMEOUT_MS:
		merged["$session_start"] = true
	var reason := Wire.invalid_reason("$group_set", merged)
	if not reason.is_empty():
		push_warning("duckpanel: refused $group_set: " + reason)
		return
	_touch(now)
	merged["$session_id"] = _session_id
	_groups = next
	_enqueue("$group_set", now, merged, _ttl_for("$group_set", now, {}))


func register(props: Dictionary) -> void:
	if _opted_out:
		return
	_super_props.merge(_caller_props(props).duplicate(true), true)
	_dirty = true


## Names the player: an `$identify` event linking the anonymous id to `user_id`, which
## every later event carries. The same id twice changes nothing, so it sends nothing.
func identify(user_id: String) -> void:
	if _opted_out:
		return
	if user_id.is_empty():
		push_warning("duckpanel: identify() needs a user id, ignored")
		return
	if user_id == _distinct:
		return
	_distinct = user_id
	track("$identify", {"$anon_distinct_id": _anon})


## Nested under `$set` so a user property can never collide with an auto prop.
func set_user_properties(props: Dictionary) -> void:
	track("$set", {"$set": props})


func set_user_properties_once(props: Dictionary) -> void:
	track("$set_once", {"$set_once": props})


func increment_user_property(name: String, by: float = 1.0) -> void:
	track("$add", {"$add": {name: by}})


## A logout: a new anonymous id, no super props, a new session. The queue and the
## outbox stay, because they belong to the id that is going away and are still sent.
func reset() -> void:
	if _attachments != null:
		_attachments.clear()
	_anon = Wire.uuid4()
	_distinct = _anon
	_super_props = {}
	_groups = {}
	if _errors != null:
		_errors.clear_trail()
	_session_id = Wire.uuid4()
	_session_marked = false
	_last_track_at = _now()
	_dirty = true


func distinct_id() -> String:
	return _distinct


## A withdrawal of consent: the queue and every batch built from it go, and the file is
## written now, so nothing unsent survives the opt-out on disk. A request already on the
## wire cannot be recalled; its batch is gone, so its answer finds nothing to retry.
func opt_out() -> void:
	if _attachments != null:
		_attachments.clear()
	_summaries = Summaries.new()
	_timers.clear()
	_opt_choice = "out"
	_opted_out = true
	_refresh_measures()
	if _errors != null:
		_errors.clear()
	_queue = []
	_outbox = []
	_dropped = 0
	_dirty = true
	save_now()


## Consent given again: the same install and the same `distinct_id`, and nothing from
## before the opt-out comes back.
func opt_in() -> void:
	_opt_choice = "in"
	_opted_out = false
	_refresh_measures()
	if _errors != null:
		_errors.clear()
	_dirty = true
	save_now()


func is_opted_out() -> bool:
	return _opted_out


## Writes the state when it changed and a second has passed since the last write.
func save_if_dirty() -> void:
	if not _dirty or _now() - _last_save_at < SAVE_INTERVAL_MS:
		return
	_save()


## Writes the state now: closing, pausing and losing focus cannot wait for the second.
func save_now() -> void:
	_save()


## Every pending batch's JSON text, uncompressed, for a browser beacon. The queue is
## turned into a batch first, and the outbox keeps it: the normal send acknowledges it
## and the server dedupes whatever the beacon already delivered.
func beacon_bodies() -> Array[String]:
	var bodies: Array[String] = []
	if _opted_out:
		return bodies
	_build_batch()
	for entry in _outbox:
		bodies.append(entry["body"])
	return bodies


## Builds a batch from the queue now, if it holds anything.
func flush() -> void:
	_build_batch()


## Builds a batch once `flush_interval_ms` has passed since the last one.
func tick() -> void:
	if _summaries.started >= 0 and _mono_now() - _summaries.started >= 60000:
		background()
	if _queue.is_empty():
		return
	if _now() - _last_build_at >= _flush_interval_ms:
		_build_batch()


## The oldest batch that is due, gzipped, or `{}` when nothing is due or one is out.
func next_send() -> Dictionary:
	if _opted_out or not _in_flight.is_empty():
		return {}
	var now := _now()
	for entry in _outbox:
		if entry["next_at"] <= now:
			_in_flight = entry["batch_id"]
			return {"batch_id": entry["batch_id"], "body": Wire.encode(entry["body"])}
	return {}


func send_result(batch_id: String, result: String, answer: Variant = null) -> void:
	if _in_flight == batch_id:
		_in_flight = ""
	for entry in _outbox:
		if entry["batch_id"] != batch_id:
			continue
		_dirty = true
		match result:
			"ok", "drop":
				if _attachments != null:
					var ids = entry.get("attachments", [])
					if result == "ok":
						_attachments.answered(ids, answer)
					else:
						_attachments.forget(ids)
				_outbox.erase(entry)
			_:
				# `attempts` counts the retries already made, so the first wait is 1 s.
				entry["next_at"] = _now() + Wire.backoff_ms(entry["attempts"], randf())
				entry["attempts"] += 1
		return


## Queued events plus events already in a batch: what a full buffer would cost.
func pending_events() -> int:
	var total := _queue.size()
	for entry in _outbox:
		total += entry["count"]
	return total


func outbox_size() -> int:
	return _outbox.size()


## Starts a new session when the last event is old enough, and remembers this one.
func _touch(now: int) -> void:
	if now - _last_track_at >= SESSION_TIMEOUT_MS:
		_session_id = Wire.uuid4()
		_session_marked = false
	_last_track_at = now


func _release_props() -> Dictionary:
	var props := {}
	if not release.is_empty():
		props["$release"] = release
	if not update_id.is_empty():
		props["$update_id"] = update_id
	if environment != "production":
		props["$environment"] = environment
	return props


## The props as they go on the wire: auto and session properties sit under the caller's, so the
## caller always wins. The caller keeps its own dictionaries and arrays and may edit them after
## the call, so the limits are checked on a copy: a queued event cannot grow past them.
func _merged(props: Dictionary, include_release_and_screen: bool, include_super := true) -> Dictionary:
	var merged := _super_props.duplicate() if include_super else {}
	merged.merge(_auto_props, true)
	if include_release_and_screen:
		merged.merge(_release_props(), true)
		if not screen_name.is_empty():
			merged["$screen_name"] = screen_name
	merged["$session_id"] = _session_id
	merged.merge(props, true)
	if not _groups.is_empty():
		merged["$groups"] = _groups
	_add_session_mark(merged)
	return merged.duplicate(true)


## The lifetime an event carries: the SDK's own `$` events (and `$error`) have no per-call
## option and keep the init value; any other event sends the smaller of the two, when both
## are given, each counted in days from the event's own time. Zero is no lifetime.
func _ttl_for(event: String, now: int, opts: Dictionary) -> int:
	var init_days := 0 if _ttl.is_empty() else Wire.event_ttl_days(_ttl, now)
	if event.begins_with("$"):
		return init_days
	var own := 0
	if opts.has("ttl"):
		var ttl := Wire.valid_ttl(opts["ttl"], now)
		if not ttl.is_empty():
			own = Wire.event_ttl_days(ttl, now)
	if own == 0:
		return init_days
	if init_days == 0:
		return own
	return mini(own, init_days)


func _add_session_mark(props: Dictionary) -> void:
	if not _session_marked and props.has("$session_id"):
		props["$session_start"] = true
	else:
		props.erase("$session_start")


## The one queue path: what a batch is built from, and when.
func _enqueue(event: String, now: int, props: Dictionary, ttl_days: int = 0) -> void:
	var queued := {"event": event, "time": now, "distinct_id": _distinct, "props": props}
	if ttl_days > 0:
		queued["ttl_days"] = ttl_days
	_queue.append(queued)
	if props.has("$session_start"):
		_session_marked = true
	_dirty = true
	_trim()
	if _queue.size() >= _flush_at:
		_build_batch()


func _attachment_ids(events: Array) -> Array:
	var ids := []
	for event in events:
		var items = event.props.get("$attachments")
		if items is Array:
			for item in items:
				if item is Dictionary and item.get("id") is String:
					ids.append(item.id)
	return ids


func _build_batch() -> void:
	if _queue.is_empty():
		return
	var events := _queue.slice(0, _flush_at)
	var ids := _attachment_ids(events)
	var batch_id := Wire.uuid4()
	var sdk := {"name": SDK_NAME, "version": Version.VERSION}
	if _dropped > 0:
		sdk["dropped"] = _dropped
	var body := JSON.stringify({"batch_id": batch_id, "sdk": sdk, "events": events})
	if body.is_empty():
		# A property JSON cannot encode: the events are lost, and counted as lost.
		if _attachments != null:
			_attachments.forget(ids)
		_dropped += events.size()
		_queue = _queue.slice(events.size())
		return
	_queue = _queue.slice(events.size())
	_dropped = 0
	# The body is final here, so a retry resends exactly the same bytes.
	_outbox.append({
		"batch_id": batch_id,
		"body": body,
		"attempts": 0,
		"next_at": 0,
		"count": events.size(),
		"attachments": ids,
	})
	_dirty = true
	_last_build_at = _now()


## Drops the oldest data once the cap is passed, counting what went: the oldest built
## batches first, then the oldest queued events. A batch goes whole, so an eviction can
## land below the cap.
func _trim() -> void:
	var total := pending_events()
	while total > _max_queued_events and not _outbox.is_empty():
		var oldest: Dictionary = _outbox.pop_front()
		if _attachments != null:
			_attachments.forget(oldest.get("attachments", []))
		_dropped += oldest["count"]
		total -= oldest["count"]
	while total > _max_queued_events and not _queue.is_empty():
		var event = _queue.pop_front()
		if _attachments != null:
			_attachments.forget(_attachment_ids([event]))
		_dropped += 1
		total -= 1


## The one file this client owns: nothing else is shared, so two keys never mix.
func _file_path() -> String:
	return "%s/%s.json" % [_storage_dir, _key]


## The saved state, or a fresh start. Only the file itself is read: the temporary one is
## only ever the thing a rename replaces it with.
func _load() -> void:
	_distinct = Wire.uuid4()
	_anon = _distinct
	_super_props = {}
	_groups = {}
	_queue = []
	_outbox = []
	_dropped = 0
	_opted_out = _opt_out_by_default
	var path := _file_path()
	if not FileAccess.file_exists(path):
		push_warning("duckpanel: no saved state at %s, starting fresh" % path)
		return
	# Parsed on an instance rather than with `JSON.parse_string`, which also prints its
	# own error: a corrupt file is a warning here, not a failure.
	var json := JSON.new()
	if json.parse(FileAccess.get_file_as_string(path)) != OK or not json.data is Dictionary:
		push_warning("duckpanel: %s is not a saved state, starting fresh" % path)
		return
	var saved: Dictionary = json.data
	var sample = saved.get("sample")
	if sample is float and sample >= 0 and sample < 1:
		_sample = sample
	if typeof(saved.get("distinct_id")) == TYPE_STRING and not str(saved["distinct_id"]).is_empty():
		_distinct = saved["distinct_id"]
		_anon = str(saved.get("anon_id", _distinct))
	if typeof(saved.get("super")) == TYPE_DICTIONARY:
		_super_props = saved["super"]
	if saved.get("groups") is Dictionary:
		for type in saved.groups:
			if _valid_group(type, saved.groups[type]):
				_groups[type] = saved.groups[type]
	if typeof(saved.get("queue")) == TYPE_ARRAY:
		_queue = saved["queue"]
	if typeof(saved.get("outbox")) == TYPE_ARRAY:
		_outbox = saved["outbox"]
	_dropped = int(saved.get("dropped", 0))
	if saved.get("opt_choice") in ["out", "in"]:
		_opt_choice = saved["opt_choice"]
	elif bool(saved.get("opted_out", false)):
		# Older builds wrote false even when the player had never chosen.
		_opt_choice = "out"
	if not _opt_choice.is_empty():
		_opted_out = _opt_choice == "out"
	# JSON has one number type, so every count and time comes back a float.
	for event in _queue:
		event["time"] = int(event["time"])
		# JSON has one number type, so a stored lifetime comes back a float and the wire
		# wants a whole number: `ttl_days: 7.0` would be dropped by the server.
		if event.has("ttl_days"):
			event["ttl_days"] = int(event["ttl_days"])
	for entry in _outbox:
		entry["next_at"] = 0
		for field in ["attempts", "count"]:
			entry[field] = int(entry.get(field, 0))
	# An opted-out player's file holds nothing. A queue or an outbox in one was written
	# before the opt-out, by an older build, or by hand, so it goes now and the cleaned
	# file is written back: everything that would send or save those events is elsewhere.
	if _opted_out:
		_queue = []
		_outbox = []
		_dropped = 0
		_dirty = true


## Writes through `<file>.tmp`, then renames it over the file: a kill in the middle of
## the write leaves the previous state whole instead of half of a new one.
func _save() -> void:
	_last_save_at = _now()
	DirAccess.make_dir_recursive_absolute(_storage_dir)
	var path := _file_path()
	var text := JSON.stringify({
		"sample": _sample,
		"distinct_id": _distinct,
		"anon_id": _anon,
		"super": _super_props,
		"groups": _groups,
		"queue": _queue,
		"outbox": _outbox,
		"dropped": _dropped,
		"opt_choice": _opt_choice,
		"opted_out": _opt_choice == "out",
	})
	if text.is_empty():
		push_warning("duckpanel: cannot serialize the state at %s" % path)
		return
	var file := FileAccess.open(path + ".tmp", FileAccess.WRITE)
	if file == null:
		push_warning("duckpanel: cannot write %s (%s)" % [path + ".tmp", error_string(FileAccess.get_open_error())])
		return
	file.store_string(text)
	file.close()
	var err := DirAccess.rename_absolute(path + ".tmp", path)
	if err != OK:
		push_warning("duckpanel: cannot replace %s (%s)" % [path, error_string(err)])
		return
	_dirty = false


func _locale_tag(locale: String) -> String:
	return locale.replace("_", "-")


func _make_auto_props(app_version: String) -> Dictionary:
	var screen := DisplayServer.screen_get_size()
	var version := app_version
	if version.is_empty():
		version = str(ProjectSettings.get_setting("application/config/version", ""))
	var props := {
		"$platform": OS.get_name().to_lower(),
		"$os": OS.get_name().to_lower(),
		"$os_version": OS.get_version(),
		"$screen": "%dx%d" % [screen.x, screen.y],
		"$locale": _locale_tag(OS.get_locale()),
	}
	if not version.is_empty():
		props["$app_version"] = version
	return props


func _now() -> int:
	return int(_clock.call())
