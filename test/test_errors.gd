extends RefCounted
## Error capture: the `$error` report, the limiter and the trail, the engine `Logger` and the
## version seam. Each test drives a real `Duckpanel` node against the throwaway HTTP server
## `test_node.gd` already has, and asserts on what actually leaves the SDK.
##
## The script errors a test needs are raised from `test/errors_on_purpose.gd`, which is the one
## file `check.sh` lets a `SCRIPT ERROR` line come from.

const Duckpanel = preload("res://addons/duckpanel/duckpanel.gd")
const ErrorsOnPurpose = preload("res://test/errors_on_purpose.gd")
const NodeTests = preload("res://test/test_node.gd")

const Responder = NodeTests.Responder

## How long a test waits for the node before it calls the exchange a failure.
const TIMEOUT_MS := 5000

var t

## The key this test's state file is under: it is removed when the test returns.
var _key := ""


## The node as the autoload has it: in the tree, pointed at the test's endpoint.
func _node(r: Responder, opts: Dictionary = {}) -> Duckpanel:
	_key = "dpk_errors_%d" % Time.get_ticks_usec()
	var node := Duckpanel.new()
	node.name = "Duckpanel"
	t.root.add_child(node)
	node.init(_key, r.endpoint(), opts.merged({"performance": {"app_start": false}}))
	return node


## Serves requests frame by frame until `done` holds, then fails the test on a timeout.
func _until(r: Responder, done: Callable) -> void:
	var deadline := Time.get_ticks_msec() + TIMEOUT_MS
	while true:
		r.poll()
		if done.call():
			return
		if Time.get_ticks_msec() > deadline:
			t.assert_true(false, "the node sent nothing within %d ms" % TIMEOUT_MS)
			return
		await t.process_frame


## Serves the responder for `ms` milliseconds without a request arriving: for "nothing is sent".
func _quiet(r: Responder, ms: int) -> void:
	var deadline := Time.get_ticks_msec() + ms
	while Time.get_ticks_msec() < deadline:
		r.poll()
		await t.process_frame


## Stops the server, takes the node out of the tree and deletes its state file.
func _stop(node: Node, r: Responder) -> void:
	r.stop()
	node.get_parent().remove_child(node)
	node.free()
	for suffix in ["", ".tmp"]:
		var path := "user://duckpanel/%s.json%s" % [_key, suffix]
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)


## The `$error` props of one recorded request, oldest first: the body is gzipped JSON.
func _reports(request: Dictionary) -> Array:
	var body: PackedByteArray = request["body"]
	var plain := body.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)
	var reports: Array = []
	for event in JSON.parse_string(plain.get_string_from_utf8())["events"]:
		if event["event"] == "$error":
			reports.append(event["props"])
	return reports


## The environment the Global Constraints give a game that is not running from the editor.
func _environment() -> String:
	return "development" if OS.has_feature("editor") else "production"


func test_error_mechanism_and_unknown_lines() -> void:
	var seen := []
	var hook := func(report: Dictionary) -> Dictionary:
		seen.append(report.get("$mechanism"))
		return report
	var errors := preload("res://addons/duckpanel/errors.gd").new({"before_send": hook}, func(): return 0)
	var expected := {"function": "f", "file": "res://a.gd", "in_app": true}
	for line in [0, -1]:
		t.assert_eq(errors.frame("f", "res://a.gd", line), expected, "omit an unknown line")
	errors.note_capture("handled")
	errors.note_engine_error("f", "res://a.gd", 0, "failed", "", [])
	var reports := errors.drain()
	t.assert_eq(seen, ["exception", "exception"], "before_send sees both mechanisms")
	t.assert_eq(reports.size(), 2, "both reports survive the hook")
	for report in reports:
		t.assert_eq(report.get("$mechanism"), "exception", "report carries its mechanism")
	if reports.size() == 2:
		t.assert_eq(reports[1].get("$frames"), [expected], "fallback frame omits an unknown line")


func test_capture_error_sends_handled_report_with_res_frames() -> void:
	# A project version alone does not supply a release.
	var had := ProjectSettings.has_setting("application/config/version")
	var was = ProjectSettings.get_setting("application/config/version", "")
	ProjectSettings.set_setting("application/config/version", "1.2.3")

	var r := Responder.new()
	var node := _node(r)
	node.track("level_up", {"level": 2})
	# The game keeps the dictionary it handed over and may edit it afterwards: the report has to
	# keep what it was captured with, which is why the capture copies instead of aliasing.
	var context := {"where": "test"}
	var source := FileAccess.get_file_as_string("res://test/test_errors.gd")
	var line := source.split("\n").find('\tnode.capture_error("boom", context)') + 1
	node.capture_error("boom", context)
	context["where"] = "changed"
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return

	var reports := _reports(r.requests[0])
	t.assert_eq(reports.size(), 1, "one capture_error, one report")
	var report: Dictionary = reports[0] if not reports.is_empty() else {}
	t.assert_eq(report.get("$error_type"), "Error", "a report the game made itself is an Error")
	t.assert_eq(report.get("$error_message"), "boom", "with the message the game gave it")
	t.assert_eq(report.get("$handled"), true, "capture_error is a handled report")
	t.assert_eq(report.get("$fatal"), false, "and never fatal")
	t.assert_eq(report.get("$repeats"), 0, "the first of its key, so no repeats yet")
	t.assert_true(not report.has("$release") and not report.has("$update_id"), "no release or update without options")
	t.assert_eq(report.get("$environment"), _environment(), "the environment follows the editor feature")
	t.assert_eq(report.get("$context"), {"where": "test"},
		"the context rides along untouched, and the caller's own edit never reached it")

	var frames: Array = report.get("$frames", [])
	t.assert_true(not frames.is_empty(), "a handled report carries a backtrace")
	if not frames.is_empty():
		var top: Dictionary = frames[0]
		t.assert_eq(top.get("file"), "res://test/test_errors.gd", "the top frame is the game's own file")
		t.assert_eq(top.get("function"), "test_capture_error_sends_handled_report_with_res_frames", "and its function")
		t.assert_eq(top.get("line"), line, "on the line capture_error was called from")
		t.assert_eq(top.get("in_app"), true, "a game file is in-app")
		for frame in frames:
			t.assert_true(not frame.has("column"), "GDScript frames have no column")
			t.assert_true(not str(frame.get("file", "")).begins_with("res://addons/"), "no SDK frame stays at the top")

	var trail: Array = report.get("$trail", [])
	t.assert_eq(trail.size(), 1, "the one tracked event is the one crumb")
	if not trail.is_empty():
		t.assert_eq(trail[0].get("kind"), "event", "a tracked event is an event crumb")
		t.assert_eq(trail[0].get("message"), "level_up", "named as the event was")
		t.assert_eq(trail[0].get("data"), {"level": 2.0}, "with what was tracked, as JSON sends it")
	_stop(node, r)
	if had:
		ProjectSettings.set_setting("application/config/version", was)
	else:
		ProjectSettings.set_setting("application/config/version", "")


func test_script_error_becomes_unhandled_report() -> void:
	var r := Responder.new()
	var node := _node(r)
	# A real script error: the engine's logger sees it, the main thread builds the report.
	ErrorsOnPurpose.new().boom()
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return

	var reports := _reports(r.requests[0])
	t.assert_eq(reports.size(), 1, "one script error, one report")
	var report: Dictionary = reports[0] if not reports.is_empty() else {}
	t.assert_eq(report.get("$error_type"), "ScriptError", "an engine script error is a ScriptError")
	t.assert_eq(report.get("$handled"), false, "the game did not catch it")
	t.assert_true(str(report.get("$error_message")).contains("Nonexistent function"), "the engine's own message")
	var frames: Array = report.get("$frames", [])
	t.assert_true(not frames.is_empty(), "a script error carries its backtrace")
	if not frames.is_empty():
		t.assert_eq(frames[0].get("file"), "res://test/errors_on_purpose.gd", "the file that errored")
		t.assert_eq(frames[0].get("function"), "boom", "the function that errored")
		t.assert_eq(frames[0].get("line"), ErrorsOnPurpose.boom_line, "on the line that errored")
		t.assert_eq(frames[0].get("in_app"), true, "a game file is in-app")
	_stop(node, r)


func test_warnings_are_not_reported() -> void:
	var r := Responder.new()
	var node := _node(r)
	push_warning("duckpanel test: an engine warning is not an error")
	node.flush()
	# Longer than the node's 250 ms tick, so the tick had its chance to send something too.
	await _quiet(r, 700)
	t.assert_eq(r.requests.size(), 0, "an engine warning is never reported")
	_stop(node, r)


func test_logger_reentry_is_ignored() -> void:
	# `before_send` raises a script error on its second report. That error happens inside the
	# SDK's own capture path, so it must be dropped where it is raised (Review Focus 2).
	var purpose := ErrorsOnPurpose.new()
	var r := Responder.new()
	var node := _node(r, {"before_send": Callable(purpose, "keep_or_fail")})
	purpose.boom()
	purpose.boom()
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return

	var reports := _reports(r.requests[0])
	t.assert_eq(reports.size(), 1, "the report before the failure goes, the failure does not")
	t.assert_eq(node._errors._pending.size(), 0, "the SDK's own error was dropped, not queued")
	t.assert_eq(node._client.pending_events(), 1, "and nothing else was built from it")
	# The node still works afterwards: the guard is a flag, not a stuck state.
	ErrorsOnPurpose.new().boom()
	node.flush()
	await _until(r, func() -> bool: return _reports_of(r).size() >= 2)
	t.assert_eq(_reports_of(r).size(), 2, "a later error is reported again")
	_stop(node, r)


## Every `$error` prop across every request the responder answered, oldest first.
func _reports_of(r: Responder) -> Array:
	var reports: Array = []
	for request in r.requests:
		reports.append_array(_reports(request))
	return reports


func test_error_from_thread_is_sent_once() -> void:
	var r := Responder.new()
	var node := _node(r)
	var worker := ErrorsOnPurpose.new()
	var thread := Thread.new()
	thread.start(Callable(worker, "boom"))
	thread.wait_to_finish()
	# Nothing is built where the error happened: the worker only left raw data behind.
	t.assert_eq(node._client.pending_events(), 0, "no report is built on the worker's thread")
	t.assert_eq(node._errors._pending.size(), 1, "the error waits for the main thread's tick")

	# The node's own tick drains it: this test never calls flush.
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return
	var reports := _reports(r.requests[0])
	t.assert_eq(reports.size(), 1, "one error from a worker thread, one report")
	if not reports.is_empty():
		var frames: Array = reports[0].get("$frames", [])
		t.assert_true(not frames.is_empty(), "with the worker's own backtrace")
		if not frames.is_empty():
			t.assert_eq(frames[0].get("function"), "boom", "from the function that errored")
			t.assert_eq(frames[0].get("file"), "res://test/errors_on_purpose.gd", "in the file that errored")
	_stop(node, r)


func test_storm_is_rate_limited_with_repeats() -> void:
	var r := Responder.new()
	var node := _node(r)
	# One error, 300 times in a frame: the same key, so one allowance (§7.3).
	var offset := [0]
	node._errors.clock_ms = func() -> int: return int(node._now_ms()) + offset[0]
	for i in 300:
		node._errors.note_engine_error("storm", "res://game/storm.gd", 7, "storm boom", "", [])
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return

	var first := _reports(r.requests[0])
	t.assert_eq(first.size(), 5, "300 of one error spend the allowance of 5, and no more")
	for report in first:
		t.assert_eq(report.get("$repeats"), 0, "nothing was held back before the first of them")

	# The next minute: one more error, and the count of what was held back rides on it.
	offset[0] = 61_000
	node._errors.note_engine_error("storm", "res://game/storm.gd", 7, "storm boom", "", [])
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 2)
	if r.requests.size() < 2:
		_stop(node, r)
		return
	var sent := _reports_of(r)
	t.assert_eq(sent.size(), 6, "5 reports, then one more in the new minute")
	if sent.size() >= 6:
		t.assert_eq(sent[5].get("$repeats"), 295, "the 295 held back ride on the next report sent")
	_stop(node, r)


func test_addons_frames_not_in_app() -> void:
	var r := Responder.new()
	var node := _node(r)
	t.assert_eq(node._errors.frame("f", "res://addons/duckpanel/client.gd", 12).get("in_app"), false,
		"the SDK's own file is not the game's code")
	t.assert_eq(node._errors.frame("f", "res://game/player.gd", 12).get("in_app"), true,
		"any other res:// file is")
	t.assert_eq(node._errors.frame("f", "core/variant/variant_utility.cpp", 12).get("in_app"), false,
		"an engine file is not the game's code either")

	# A real report starts at the game's code: the SDK's own frames are dropped from the top.
	node.capture_error("from the game's own call")
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return
	var reports := _reports(r.requests[0])
	var frames: Array = reports[0].get("$frames", []) if not reports.is_empty() else []
	t.assert_true(not frames.is_empty(), "the report has frames")
	for frame in frames:
		t.assert_true(not str(frame.get("file", "")).begins_with("res://addons/"), "and not one of them is the SDK's")
	_stop(node, r)


func test_no_variables_in_report() -> void:
	var r := Responder.new()
	var node := _node(r)
	ErrorsOnPurpose.new().with_a_secret()
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return

	t.assert_eq(_reports(r.requests[0]).size(), 1, "the report is sent, so the check below is not vacuous")
	# The raw body: a variable's value would be in it wherever the report hid it.
	var body: PackedByteArray = r.requests[0]["body"]
	var plain := body.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP).get_string_from_utf8()
	t.assert_true(not plain.contains("s3cret"), "a local variable's value is never in a report")
	t.assert_true(not plain.contains("m3mber"), "nor a member variable's value")
	_stop(node, r)


func test_scene_change_is_a_crumb() -> void:
	var r := Responder.new()
	var node := _node(r)
	# A real scene, because the crumb names the scene's file: an in-memory one has no path.
	var path := "%sa_scene.tscn" % t.fresh_dir()
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string("[gd_scene format=3]\n\n[node name=\"AScene\" type=\"Node\"]\n")
	file.close()
	t.change_scene_to_file(path)
	await t.process_frame
	await t.process_frame

	node.capture_error("after a scene change")
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return
	var reports := _reports(r.requests[0])
	var trail: Array = reports[0].get("$trail", []) if not reports.is_empty() else []
	var screens := trail.filter(func(crumb: Dictionary) -> bool: return crumb.get("kind") == "screen")
	t.assert_eq(screens.size(), 1, "the scene change is one screen crumb")
	if not screens.is_empty():
		t.assert_eq(screens[0].get("message"), path, "naming the scene's file")
		t.assert_eq(reports[0].get("$screen_name"), path, "the report names the scene")
	_stop(node, r)
	if t.current_scene != null:
		var scene: Node = t.current_scene
		t.current_scene = null
		scene.queue_free()


func test_pre_4_5_prints_once() -> void:
	# 4.3 and 4.4 cannot run here, so the version they report comes through the node's seam.
	var catcher_script = load("res://test/notice_catcher.gd")
	if not ClassDB.class_exists("Logger"):
		# No `Logger` to observe a print with: on 4.3 / 4.4 the notice is one line in the log.
		return
	t.assert_true(catcher_script != null, "the notice catcher compiles")
	if catcher_script == null:
		return
	var catcher: Logger = catcher_script.new()
	OS.add_logger(catcher)

	var r := Responder.new()
	_key = "dpk_errors_%d" % Time.get_ticks_usec()
	var node := Duckpanel.new()
	node.name = "Duckpanel"
	node.engine_version = Vector2i(4, 4)
	t.root.add_child(node)
	node.init(_key, r.endpoint())

	t.assert_eq(catcher.count(Duckpanel.PRE_4_5_NOTICE), 1, "exactly one line says automatic capture needs 4.5+")
	t.assert_true(node._logger == null, "and no engine logger is installed there")
	t.assert_eq(node._errors.capture_errors, true, "capture stays on: only the automatic half is missing")

	node.capture_error("4.4 still reports what the game catches")
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	t.assert_eq(_reports_of(r).size(), 1, "capture_error() still works on 4.3 / 4.4")
	_stop(node, r)
	OS.remove_logger(catcher)


func test_release_without_call_stacks_prints_once() -> void:
	# An export keeps no GDScript call stacks unless the setting is on, and the setting is off by
	# default. The suite runs from the editor, so the export side comes through the node's seam.
	var catcher_script = load("res://test/notice_catcher.gd")
	if not ClassDB.class_exists("Logger"):
		return
	t.assert_true(catcher_script != null, "the notice catcher compiles")
	if catcher_script == null:
		return
	var was = ProjectSettings.get_setting(Duckpanel.CALL_STACKS_SETTING, false)
	ProjectSettings.set_setting(Duckpanel.CALL_STACKS_SETTING, false)
	var catcher: Logger = catcher_script.new()
	OS.add_logger(catcher)

	var r := Responder.new()
	var node := _exported_node(r)
	t.assert_eq(catcher.count(Duckpanel.NO_CALL_STACKS_NOTICE), 1,
		"one line says an export without the setting sends no stack")
	_stop(node, r)

	# With the setting on, the same build says nothing: there is nothing to fix.
	ProjectSettings.set_setting(Duckpanel.CALL_STACKS_SETTING, true)
	var quiet := Responder.new()
	var fixed := _exported_node(quiet)
	t.assert_eq(catcher.count(Duckpanel.NO_CALL_STACKS_NOTICE), 1, "and only the build without it says it")
	_stop(fixed, quiet)

	OS.remove_logger(catcher)
	ProjectSettings.set_setting(Duckpanel.CALL_STACKS_SETTING, was)


## A node that starts as an exported game does: the seams `in_editor` and `debug_build` are what
## say which export it is, and `version` is what the engine reports.
func _exported_node(r: Responder, version := Vector2i.ZERO, debug := false) -> Duckpanel:
	_key = "dpk_errors_%d" % Time.get_ticks_usec()
	var node := Duckpanel.new()
	node.name = "Duckpanel"
	node.in_editor = false
	node.debug_build = debug
	node.engine_version = version
	t.root.add_child(node)
	node.init(_key, r.endpoint())
	return node


func test_debug_export_says_nothing_about_call_stacks() -> void:
	# A debug export is the debug template the editor itself runs, and that template tracks
	# GDScript call stacks without the setting: the line would be false there. The suite is a
	# debug build too, so the release side of that seam is what a test says.
	var catcher_script = load("res://test/notice_catcher.gd")
	if not ClassDB.class_exists("Logger"):
		return
	var was = ProjectSettings.get_setting(Duckpanel.CALL_STACKS_SETTING, false)
	ProjectSettings.set_setting(Duckpanel.CALL_STACKS_SETTING, false)
	var catcher: Logger = catcher_script.new()
	OS.add_logger(catcher)

	var r := Responder.new()
	var node := _exported_node(r, Vector2i.ZERO, true)
	t.assert_eq(catcher.count(Duckpanel.NO_CALL_STACKS_NOTICE), 0,
		"a debug export keeps its stacks, so it is told nothing")
	_stop(node, r)

	OS.remove_logger(catcher)
	ProjectSettings.set_setting(Duckpanel.CALL_STACKS_SETTING, was)


func test_4_4_export_says_nothing_about_call_stacks() -> void:
	# Before 4.5 there is no `ScriptBacktrace` to read at all, so no setting gives that build a
	# stack: the pre-4.5 line has already said what is missing, and a second line about a setting
	# cannot help it.
	var catcher_script = load("res://test/notice_catcher.gd")
	if not ClassDB.class_exists("Logger"):
		return
	var was = ProjectSettings.get_setting(Duckpanel.CALL_STACKS_SETTING, false)
	ProjectSettings.set_setting(Duckpanel.CALL_STACKS_SETTING, false)
	var catcher: Logger = catcher_script.new()
	OS.add_logger(catcher)

	var r := Responder.new()
	var node := _exported_node(r, Vector2i(4, 4))
	t.assert_eq(catcher.count(Duckpanel.PRE_4_5_NOTICE), 1, "the pre-4.5 line is the one it gets")
	t.assert_eq(catcher.count(Duckpanel.NO_CALL_STACKS_NOTICE), 0,
		"and nothing about a setting that cannot give it frames")
	_stop(node, r)

	OS.remove_logger(catcher)
	ProjectSettings.set_setting(Duckpanel.CALL_STACKS_SETTING, was)


func test_capture_errors_false_keeps_manual_capture() -> void:
	# Automatic capture off: no logger, no notice about the automatic half, and the errors the
	# game catches itself still reported.
	var catcher_script = load("res://test/notice_catcher.gd")
	if catcher_script == null:
		return
	var catcher: Logger = catcher_script.new()
	OS.add_logger(catcher)

	var r := Responder.new()
	var node := _node(r, {"capture_errors": false})
	t.assert_eq(node._logger, null, "no engine logger is installed")
	t.assert_eq(catcher.count(Duckpanel.PRE_4_5_NOTICE), 0, "and nothing is said about a missing automatic half")

	node.capture_error("the game caught this itself")
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	var reports := _reports_of(r)
	t.assert_eq(reports.size(), 1, "capture_error() still sends with automatic capture off")
	if not reports.is_empty():
		t.assert_eq(reports[0].get("$handled"), true, "as a handled report")
		t.assert_eq(reports[0].get("$error_message"), "the game caught this itself", "with the game's message")
	_stop(node, r)
	OS.remove_logger(catcher)


func test_frames_are_empty_when_the_engine_cannot_read_a_backtrace() -> void:
	# 4.3 and 4.4 have no `ScriptBacktrace` to read, so a report from them has no frames. The
	# node's version seam does not reach this: the flag is the seam for it.
	var r := Responder.new()
	var node := _node(r)
	node._errors.backtraces_supported = false
	node.capture_error("no backtrace on 4.4")
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	var reports := _reports_of(r)
	t.assert_eq(reports.size(), 1, "the report still goes")
	if not reports.is_empty():
		t.assert_eq(reports[0].get("$frames"), [], "with no frames at all")
		t.assert_eq(reports[0].get("$error_message"), "no backtrace on 4.4", "and the message the game gave it")
	_stop(node, r)


func test_trail_keeps_the_last_100_crumbs() -> void:
	var r := Responder.new()
	var node := _node(r)
	for i in 105:
		node._errors.add_crumb("step", "crumb %d" % i)
	node.capture_error("after 105 crumbs")
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	var reports := _reports_of(r)
	t.assert_eq(reports.size(), 1, "the report goes")
	if reports.is_empty():
		_stop(node, r)
		return
	var trail: Array = reports[0].get("$trail", [])
	t.assert_eq(trail.size(), 100, "the trail is capped at 100 crumbs")
	if trail.size() == 100:
		t.assert_eq(trail[0].get("message"), "crumb 5", "the five oldest are the ones gone")
		t.assert_eq(trail[99].get("message"), "crumb 104", "and the newest one is last")
	_stop(node, r)


func test_a_fat_crumb_loses_its_data_not_its_message() -> void:
	var r := Responder.new()
	var node := _node(r)
	# 4 KiB of data and a message the cap has to halve, so both shapes of the trim run.
	node._errors.add_crumb("step", "a step", {"blob": "x".repeat(4096)})
	node._errors.add_crumb("step", "m".repeat(5000))
	node.capture_error("after two fat crumbs")
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	var reports := _reports_of(r)
	t.assert_eq(reports.size(), 1, "the report goes")
	if reports.is_empty():
		_stop(node, r)
		return
	var trail: Array = reports[0].get("$trail", [])
	t.assert_eq(trail.size(), 2, "both crumbs are kept")
	if trail.size() == 2:
		t.assert_eq(trail[0].get("message"), "a step", "the fat crumb keeps its message")
		t.assert_eq(trail[0].has("data"), false, "and loses the data that did not fit")
		var halved := str(trail[1].get("message"))
		t.assert_true(halved.length() < 5000, "an over-long message is cut down")
		t.assert_eq(halved, "m".repeat(halved.length()), "from the end, so what it said still reads")
	for crumb in trail:
		t.assert_true(JSON.stringify(crumb).to_utf8_buffer().size() <= 2 * 1024, "every crumb fits the wire's 2 KiB")
	_stop(node, r)


## A report captured from `depth` frames down: the trail can be filled by the test, but the
## frames are the real backtrace, so the budget's "from the deepest" needs a deep stack. The
## message is the caller's, because the limiter counts a key by message and top frame: three
## reports sharing one would spend three of the five a minute, and a later capture of the same
## message would be dropped for a reason no test asked for.
func _deep_capture(node: Duckpanel, depth: int, context: Dictionary, message: String) -> void:
	if depth <= 0:
		_capture_at_the_bottom(node, context, message)
		return
	_deep_capture(node, depth - 1, context, message)


## Its own function, so the top frame of a report made this way is recognisable.
func _capture_at_the_bottom(node: Duckpanel, context: Dictionary, message: String) -> void:
	node.capture_error(message, context)


func test_a_report_is_held_to_the_whole_report_budget() -> void:
	# §7.2's budget is smaller than the crumb cap, the frame cap and the context put together:
	# what goes first is what a reader can live without, the oldest crumbs, then the deepest
	# frames (the top ones are what the server fingerprints an issue on), then the context.
	var r := Responder.new()
	var node := _node(r)

	# A report with nothing extra on it: its frames are the whole stack, which is what the
	# trims below are measured against.
	_deep_capture(node, 120, {}, "deep 1")
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	var plain := _reports(r.requests[0])
	t.assert_eq(plain.size(), 1, "one capture, one report")
	if plain.is_empty():
		_stop(node, r)
		return
	var full: Array = plain[0].get("$frames", [])
	t.assert_true(full.size() > 1, "a deep stack has frames")
	t.assert_eq(full[0].get("function") if not full.is_empty() else "", "_capture_at_the_bottom",
		"and the innermost frame is the one that captured")

	# 100 crumbs of ~700 bytes with a 45 KiB context: the crumbs put the report over, so the
	# oldest of them go and the newest stay.
	for i in 100:
		node._errors.add_crumb("step", "crumb %d" % i, {"blob": "x".repeat(600)})
	_deep_capture(node, 120, {"blob": "y".repeat(45 * 1024)}, "deep 2")
	await _until(r, func() -> bool: return r.requests.size() >= 2)
	var crumbed := _reports(r.requests[1])
	t.assert_eq(crumbed.size(), 1, "one capture, one report")
	if crumbed.is_empty():
		_stop(node, r)
		return
	var kept: Array = crumbed[0].get("$trail", [])
	t.assert_true(kept.size() < 100, "the budget took crumbs")
	t.assert_eq(Array(crumbed[0].get("$frames", [])).size(), full.size(),
		"and left the frames alone, because the crumbs paid for the report")
	if kept.size() < 100 and not kept.is_empty():
		t.assert_eq(kept[kept.size() - 1].get("message"), "crumb 99", "the newest crumb stays")
		t.assert_eq(kept[0].get("message"), "crumb %d" % (100 - kept.size()),
			"and the crumbs that went are the oldest ones")

	# A 60 KiB context with the crumbs still in the trail: every crumb goes, then the frames
	# are cut from the deepest, so the frame that captured the report is still the top one.
	_deep_capture(node, 120, {"blob": "z".repeat(60 * 1024)}, "deep 3")
	await _until(r, func() -> bool: return r.requests.size() >= 3)
	var framed := _reports(r.requests[2])
	t.assert_eq(framed.size(), 1, "one capture, one report")
	if framed.is_empty():
		_stop(node, r)
		return
	t.assert_eq(Array(framed[0].get("$trail", [])).size(), 0, "a context that big costs every crumb")
	var frames: Array = framed[0].get("$frames", [])
	t.assert_true(frames.size() < full.size(), "and then the frames go")
	t.assert_true(frames.size() > 0, "the top ones are the last to go")
	if not frames.is_empty():
		t.assert_eq(frames[0].get("function"), "_capture_at_the_bottom",
			"the frames that went are the deepest ones")

	# 70 KiB of the game's own data, which does not compress, so the report is past the budget
	# on its own: the context goes and the report shrinks to its fixed props. Left alone it is
	# what the server refuses the whole batch over.
	var blob := Marshalls.raw_to_base64(Crypto.new().generate_random_bytes(70 * 1024))
	node.capture_error("70 KiB of context", {"blob": blob})
	await _until(r, func() -> bool: return r.requests.size() >= 4)
	var huge := _reports(r.requests[3])
	t.assert_eq(huge.size(), 1, "the report still goes")
	if huge.is_empty():
		_stop(node, r)
		return
	var report: Dictionary = huge[0]
	t.assert_eq(report.has("$context"), false, "a context past the budget goes altogether")
	t.assert_eq(Array(report.get("$trail", [])).size(), 0, "as do the crumbs, from the oldest")
	t.assert_eq(Array(report.get("$frames", [])).size(), 0, "and the frames, from the deepest")
	var props := JSON.stringify(report).to_utf8_buffer()
	# The budget the capture holds its own report to: 64 KiB less what the client adds around it.
	t.assert_true(props.size() <= 64512, "the props fit the 64 KiB whole-report budget")
	# The same props gzipped, which is the form the client sends. It is not a server cap: the wire
	# caps the body at 1 MiB compressed and the report at 64 KiB whole, and the assertion above is
	# what keeps the report inside the second one.
	t.assert_true(props.compress(FileAccess.COMPRESSION_GZIP).size() <= 65280,
		"and fit it gzipped")
	_stop(node, r)


func test_an_infinite_number_rides_as_null() -> void:
	# Godot writes an infinity as `1e99999`, and `serde_json` answers `number out of range`: the
	# server refuses the whole batch, the report and the analytics events with it. The report
	# path skips `Wire.invalid_reason`, so the capturing side has to neutralise it.
	var r := Responder.new()
	var node := _node(r)
	# A game's own typed containers: a typed array refuses the `null` an infinity becomes, so
	# the fix has to build a fresh untyped one rather than write into the game's.
	var speeds: Array[float] = [INF, 1.0]
	var stats: Dictionary[String, float] = {"hp": INF, "mp": 1.0}
	var drops: Array[float] = [INF, 2.0]
	node._errors.add_crumb("step", "moved", {"pos": INF})
	node._errors.add_crumb("step", "dropped", {"drops": drops})
	node.capture_error("bad position", {
		"hp": INF,
		"nested": {"speed": -INF},
		"packed": PackedFloat32Array([INF, 1.0]),
		"speeds": speeds,
		"stats": stats,
	})
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	var reports := _reports_of(r)
	t.assert_eq(reports.size(), 1, "the report goes")
	if reports.is_empty():
		_stop(node, r)
		return

	var body: PackedByteArray = r.requests[0]["body"]
	var plain := body.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP).get_string_from_utf8()
	t.assert_true(not plain.contains("e99999"), "no infinity reaches the gzipped body")
	t.assert_eq(reports[0].get("$context"),
		{
			"hp": null,
			"nested": {"speed": null},
			"packed": [null, 1.0],
			"speeds": [null, 1.0],
			"stats": {"hp": null, "mp": 1.0},
		},
		"an infinity in the context goes out as null, as the web SDK's JSON round-trip does")
	var trail: Array = reports[0].get("$trail", [])
	t.assert_eq(trail.size(), 2, "both crumbs are there")
	if trail.size() == 2:
		t.assert_eq(trail[0].get("data"), {"pos": null}, "an infinity in a crumb's data too")
		t.assert_eq(trail[1].get("data"), {"drops": [null, 2.0]},
			"and in a typed array a game handed over")
	_stop(node, r)


func test_an_infinite_super_prop_rides_as_null_in_a_report() -> void:
	# `register` is merged in by the client after the capture neutralised the report's own fields,
	# and the report path skips `Wire.invalid_reason`: a super prop that is infinite used to reach
	# the wire as `1e99999` on the report path too, and cost the batch and the events with it.
	var r := Responder.new()
	var node := _node(r)
	node.register({"hp": INF})
	node.capture_error("boom")
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	var reports := _reports_of(r)
	t.assert_eq(reports.size(), 1, "the report goes")
	if reports.is_empty():
		_stop(node, r)
		return

	var body: PackedByteArray = r.requests[0]["body"]
	var plain := body.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP).get_string_from_utf8()
	t.assert_true(not plain.contains("e99999"), "no super prop's infinity reaches the gzipped body")
	t.assert_eq(reports[0].get("hp"), null, "the super prop that rode with it goes out as null")

	# The event path is untouched: `track` still refuses an event whose merged props are infinite
	# instead of nulling what the game registered, because that is what Plan 9 pinned.
	node.track("level_up")
	node.flush()
	await _quiet(r, 200)
	t.assert_eq(r.requests.size(), 1, "a track with that same super prop is still refused, not sent")
	_stop(node, r)


func test_a_context_nested_past_the_budget_carries_no_infinity() -> void:
	# The budget is a depth, not a count: a game whose context nests past it used to hand the
	# rest of the context to the wire as it was, so an infinity at the bottom of it reached the
	# server as `1e99999` and cost the whole batch, the game's analytics events with it.
	var r := Responder.new()
	var node := _node(r)
	var deep: Dictionary = {"hp": INF}
	for i in 40:
		deep = {"level": deep}
	node.capture_error("a context 41 levels deep", deep)
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	var reports := _reports_of(r)
	t.assert_eq(reports.size(), 1, "one capture, one report")
	if reports.is_empty():
		_stop(node, r)
		return

	var body: PackedByteArray = r.requests[0]["body"]
	var plain := body.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP).get_string_from_utf8()
	t.assert_true(not plain.contains("e99999"), "no infinity reaches the gzipped body, however deep it sat")
	# What the wire counts: the report at 64 KiB whole, and the body at 1 MiB compressed.
	var props := JSON.stringify(reports[0]).to_utf8_buffer()
	t.assert_true(props.size() <= 64512, "the report still fits the 64 KiB whole-report budget")
	t.assert_true(body.size() <= (1 << 20), "and the body still fits the wire's 1 MiB")

	# What did arrive is no deeper than the budget, and the branch past it is a `null` where the
	# game's own number used to be: the part that could not be checked is the part that goes.
	var context: Variant = reports[0].get("$context")
	# One container less than the walk's 32: the report is the first container and the context the
	# second, so a game's `$context` survives 31 levels inside one.
	t.assert_eq(_nesting(context), 31, "the context that arrived is one level shallower than the budget")
	var leaf: Variant = context
	while leaf is Dictionary and leaf.has("level"):
		leaf = leaf["level"]
	t.assert_eq(leaf, null, "and the branch past the budget is null, not the game's own data")
	_stop(node, r)


func test_a_self_referencing_context_stays_bounded() -> void:
	# A context that holds itself: the walk has to end, the report has to be one the wire can
	# carry, and nothing may print an engine error from inside the SDK's own capture path.
	var r := Responder.new()
	var node := _node(r)
	var cyc := {"where": "a context that contains itself"}
	cyc["self"] = cyc
	node.capture_error("a context that contains itself", cyc)
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	var reports := _reports_of(r)
	t.assert_eq(reports.size(), 1, "one capture, one report")
	if reports.is_empty():
		_stop(node, r)
		return

	var body: PackedByteArray = r.requests[0]["body"]
	var plain := body.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP).get_string_from_utf8()
	t.assert_true(not plain.contains("e99999"), "no infinity is written into it either")
	t.assert_true(body.size() <= (1 << 20), "and the body fits the wire's 1 MiB")
	var context: Variant = reports[0].get("$context")
	t.assert_true(_nesting(context) <= 32, "the context that arrived is no deeper than the budget")
	# The cycle ends where the budget does, in a `null`: the walk is finite, so neither this
	# report nor a `JSON.stringify` of it can run away.
	var leaf: Variant = context
	var steps := 0
	while leaf is Dictionary and leaf.has("self") and steps < 200:
		leaf = leaf["self"]
		steps += 1
	t.assert_true(steps < 200, "the walk down the cycle ends")
	t.assert_eq(leaf, null, "at a null where the budget ran out")
	_stop(node, r)


## How deep a value nests, counting containers: what a report's context came to on the wire.
## The value a report carries has been through the wire's JSON, so it holds no cycle.
func _nesting(value: Variant) -> int:
	if value is Dictionary:
		var deepest := 0
		for key in value:
			deepest = maxi(deepest, _nesting(value[key]))
		return 1 + deepest
	if value is Array:
		var deepest := 0
		for item in value:
			deepest = maxi(deepest, _nesting(item))
		return 1 + deepest
	return 0


## The engine API newer than the SDK's 4.3 floor: `Logger` and `ScriptBacktrace` (4.5), and the
## three methods that hand them around. A dot-call on a native-class *singleton* is resolved
## when the script is parsed, so `OS.add_logger(...)` makes the whole addon fail to load on
## 4.3 / 4.4, before a single `capture_error` can run; so does naming a class the engine does
## not have in a type position. They are reached by name instead: `OS.call("add_logger", ...)`.
const FOUR_FIVE_ONLY := ["add_logger", "remove_logger", "capture_script_backtraces"]
const FOUR_FIVE_ONLY_NAMES := ["Logger", "ScriptBacktrace"]
## The one file that may name them, because only a 4.5+ engine loads it, and by path.
const FOUR_FIVE_ONLY_FILE := "error_logger.gd"


func test_addon_reaches_4_5_only_api_by_name() -> void:
	# The directory, not a list of names: a script added tomorrow is scanned the day it lands.
	var files: Array = Array(DirAccess.get_files_at("res://addons/duckpanel")).filter(
		func(file: String) -> bool: return file.ends_with(".gd"))
	t.assert_true(files.size() >= 6, "every script in the addon is scanned, not a hardcoded few")
	for file in files:
		var text := FileAccess.get_file_as_string("res://addons/duckpanel/%s" % file)
		t.assert_true(not text.is_empty(), "%s is readable" % file)
		# Comments name them in prose; only what the parser sees counts.
		var code := _code_lines(text)
		for name in FOUR_FIVE_ONLY:
			var dot_call := func(line: String) -> bool: return line.contains(".%s(" % name)
			t.assert_true(not code.any(dot_call), "%s reaches %s() by name, never by a dot-call" % [file, name])
		if file == FOUR_FIVE_ONLY_FILE:
			continue
		for name in FOUR_FIVE_ONLY_NAMES:
			var names_it := func(line: String) -> bool: return line.contains(name)
			t.assert_true(not code.any(names_it), "%s never names %s, which 4.3 / 4.4 do not have" % [file, name])

	# `Tree.scene_changed` is newer than 4.3 too. A dot-access to a member of an instance is
	# resolved when it runs, not when the file is parsed, so the file loads either way: the
	# `connect` has to sit inside the guard, where 4.3 never reaches it.
	var node_source := FileAccess.get_file_as_string("res://addons/duckpanel/duckpanel.gd")
	var guard := ""
	var connect_line := ""
	for line in _code_lines(node_source):
		if line.contains("has_signal(\"scene_changed\")"):
			guard = line
		elif line.contains("scene_changed.connect("):
			connect_line = line
	t.assert_true(not guard.is_empty(), "the scene signal is only reached behind a has_signal() guard")
	t.assert_true(not connect_line.is_empty(), "and it is connected")
	t.assert_true(_indent(connect_line) > _indent(guard), "the connect sits inside the guard")


## The lines a GDScript parser sees: the comment on a line, and any line that is only a
## comment, dropped.
func _code_lines(text: String) -> Array:
	var lines: Array = []
	for line in text.split("\n"):
		var hash := line.find("#")
		var code := line if hash < 0 else line.substr(0, hash)
		if not code.strip_edges().is_empty():
			lines.append(code)
	return lines


## How far a line is indented, in characters: the addon indents with tabs, so that counts them.
func _indent(line: String) -> int:
	var body := line.strip_edges(true, false)
	return line.length() - body.length()


func test_reset_and_capture_inside_wire_limits() -> void:
	var r := Responder.new()
	var node := _node(r, {"release": "custom", "update_id": "patch", "environment": "staging"})
	node.track("before_logout")
	node.reset()
	node.register({"large": "x".repeat(60000), "small": true})
	var prefix := "a".repeat(8190)
	node.capture_error(prefix + "€")
	var path := "user://duckpanel/%s.json" % _key
	t.assert_true(FileAccess.file_exists(path) and FileAccess.get_file_as_string(path).contains("$error"), "capture saved before return")
	await _until(r, func() -> bool: return not _reports_of(r).is_empty())
	for report in _reports_of(r):
		t.assert_eq(report.get("$trail"), [], "logout clears the trail")
		t.assert_eq(report.get("$release"), "custom", "release override")
		t.assert_eq(report.get("$update_id"), "patch", "update id")
		t.assert_eq(report.get("$environment"), "staging", "error carries the configured environment")
		t.assert_eq(report.get("$error_message") == prefix, true, "cut before the three-byte character")
		t.assert_true(JSON.stringify(report).to_utf8_buffer().size() <= 65536, "report fits")
		t.assert_true(not report.has("large") and not report.has("small"), "omit all super properties")
	_stop(node, r)


func test_scene_route_and_empty_path() -> void:
	var node := Duckpanel.new()
	var now := func(): return 1700000000000
	node._client = Duckpanel.Client.new("dpk_test", {}, t.fresh_dir(), now)
	node._errors = Duckpanel.Errors.new({}, now)
	node._client.attach_errors(node._errors)
	var catcher = load("res://test/warning_catcher.gd").new()
	OS.add_logger(catcher)
	node._scene_entered("/orders/8841?tab=2")
	node._scene_entered("")
	OS.remove_logger(catcher)
	t.assert_eq(catcher.warnings, [], "automatic scenes never warn")
	node._errors.note_capture("after")
	var report: Dictionary = node._errors.drain()[0]
	t.assert_eq(report.get("$screen_name"), "/orders/*", "scene route")
	t.assert_eq(report["$trail"].size(), 1, "empty path ignored")
	t.assert_eq(report["$trail"][0].get("message"), "/orders/*", "normalized crumb")
	node.free()


func test_scene_name_cut_warns() -> void:
	var r := Responder.new()
	var node := _node(r)
	var scene := Node.new()
	scene.name = "界".repeat(201)
	t.root.add_child(scene)
	var previous: Node = t.current_scene
	t.current_scene = scene
	var catcher = load("res://test/warning_catcher.gd").new()
	OS.add_logger(catcher)
	node._on_scene_changed()
	t.assert_eq(node._errors.screen_name, "界".repeat(200), "root name cut")
	scene.scene_file_path = "res://" + "x".repeat(201) + ".tscn"
	node._on_scene_changed()
	OS.remove_logger(catcher)
	t.assert_eq(node._errors.screen_name, scene.scene_file_path.left(200), "path cut")
	t.assert_eq(catcher.count("screen() name cut to 200"), 2, "both scene names warn")
	t.current_scene = previous
	scene.free()
	_stop(node, r)


func test_screen_state_across_consent_and_reset() -> void:
	var r := Responder.new()
	var node := _node(r)
	node.screen("Home")
	node.opt_out()
	t.assert_eq(node._errors.screen_name, "Home", "opt out keeps screen")
	node.screen("Menu")
	t.assert_eq(node._errors.screen_name, "Menu", "screen changes while opted out")
	t.assert_eq(node._errors.trail(), [], "no screen crumb")
	t.assert_eq(node._client.pending_events(), 0, "no screen load")
	node.opt_in()
	node.reset()
	t.assert_eq(node._errors.screen_name, "Menu", "reset keeps screen")
	_stop(node, r)
