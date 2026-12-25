extends RefCounted
## The `Duckpanel` autoload: the timer, the `HTTPRequest`, the lifecycle flush and the
## browser beacon. Each test talks to a throwaway HTTP server on 127.0.0.1.

const Duckpanel = preload("res://addons/duckpanel/duckpanel.gd")

## How long a test waits for the node before it calls the exchange a failure.
const TIMEOUT_MS := 5000

var t

## The key this test's state file is under: it is removed when the test returns.
var _key := ""


## A one-request-at-a-time HTTP server: it answers from `codes` (200 once that is spent)
## and records what it was sent.
class Responder:
	var server := TCPServer.new()
	var port := 0
	var answer := ""
	var codes: Array[int] = []
	var requests: Array[Dictionary] = []

	var _peer: StreamPeerTCP
	var _buffer := PackedByteArray()

	func _init() -> void:
		server.listen(0, "127.0.0.1")
		port = server.get_local_port()

	func endpoint() -> String:
		return "http://127.0.0.1:%d" % port

	func stop() -> void:
		if _peer != null:
			_peer.disconnect_from_host()
			_peer = null
		server.stop()

	## Reads what arrived since the last frame, and answers a request once it is whole.
	func poll() -> void:
		if _peer == null:
			if not server.is_connection_available():
				return
			_peer = server.take_connection()
			_buffer = PackedByteArray()
		_peer.poll()
		var waiting := _peer.get_available_bytes()
		if waiting > 0:
			_buffer.append_array(_peer.get_partial_data(waiting)[1])
		var end := _header_end()
		if end < 0:
			return
		var head := _buffer.slice(0, end).get_string_from_utf8()
		var body := _buffer.slice(end + 4)
		var length := _content_length(head)
		if body.size() < length:
			return
		var request_line := head.split("\r\n")[0].split(" ")
		requests.append({
			"method": request_line[0] if request_line.size() > 0 else "",
			"path": request_line[1] if request_line.size() > 1 else "",
			"head": head.to_lower(),
			"raw_head": head,
			"at": Time.get_ticks_msec(),
			"body": body.slice(0, length),
		})
		_answer()

	func _answer() -> void:
		var status: int = codes.pop_front() if not codes.is_empty() else 200
		var response := "HTTP/1.1 %d Status\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % [status, answer.to_utf8_buffer().size(), answer]
		_peer.put_data(response.to_utf8_buffer())
		_peer.disconnect_from_host()
		_peer = null
		_buffer = PackedByteArray()

	## The body is binary, so the head is cut by bytes, not by characters.
	func _header_end() -> int:
		for i in maxi(0, _buffer.size() - 3):
			if _buffer[i] == 13 and _buffer[i + 1] == 10 and _buffer[i + 2] == 13 and _buffer[i + 3] == 10:
				return i
		return -1

	func _content_length(head: String) -> int:
		for line in head.split("\r\n"):
			if line.to_lower().begins_with("content-length:"):
				return int(line.split(":")[1].strip_edges())
		return 0


## A server that takes a request and never answers it, holding the connection open, so
## the client sees a stall rather than a close. Only the SDK's own timeout ends it.
class Stalled extends Responder:
	var held: Array[StreamPeerTCP] = []

	func _answer() -> void:
		held.append(_peer)
		_peer = null
		_buffer = PackedByteArray()


## The node as the autoload has it: in the tree, pointed at the test's endpoint.
func _node(r: Responder) -> Duckpanel:
	_key = "dpk_node_%d" % Time.get_ticks_usec()
	var node := Duckpanel.new()
	node.name = "Duckpanel"
	t.root.add_child(node)
	node.init(_key, r.endpoint())
	return node


func _node_with(r: Responder, opts: Dictionary) -> Duckpanel:
	_key = "dpk_node_%d" % Time.get_ticks_usec()
	var node := Duckpanel.new()
	node.name = "Duckpanel"
	t.root.add_child(node)
	node.init(_key, r.endpoint(), opts)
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


## The node's state lives in user://duckpanel, not in a test directory: remove it here.
func _stop(node: Node, r: Responder) -> void:
	r.stop()
	node.get_parent().remove_child(node)
	node.free()
	for suffix in ["", ".tmp"]:
		var path := "user://duckpanel/%s.json%s" % [_key, suffix]
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	if DirAccess.dir_exists_absolute("user://duckpanel") and DirAccess.get_files_at("user://duckpanel").is_empty():
		DirAccess.remove_absolute("user://duckpanel")


func test_init_uses_node_screenshot() -> void:
	var r := Responder.new()
	var sdk := _node(r)
	t.assert_eq(sdk._attachments.source, sdk._screenshot, "init uses the node's screenshot callable")
	_stop(sdk, r)


func test_node_sends_gzip_to_batch_route() -> void:
	var r := Responder.new()
	var node := _node(r)
	node.track("level_up")
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return

	var request: Dictionary = r.requests[0]
	t.assert_eq(request["method"], "POST", "the batch is a POST")
	t.assert_eq(request["path"], "/v1/batch?key=" + _key, "the batch route carries the key")
	t.assert_true(request["head"].contains("content-type: text/plain"), "text/plain keeps it out of preflight")
	t.assert_eq(request["body"].slice(0, 2), PackedByteArray([0x1f, 0x8b]), "a gzipped body")
	_stop(node, r)


func test_node_retries_after_503_same_body() -> void:
	var r := Responder.new()
	r.codes = [503]
	var node := _node(r)
	node.track("a")
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 2)
	if r.requests.size() < 2:
		_stop(node, r)
		return

	t.assert_eq(r.requests[1]["body"], r.requests[0]["body"], "the retry resends the same bytes")
	_stop(node, r)


## Mobile OSes kill a backgrounded app without warning, so the close, the pause and the
## focus loss all have to land the queue on disk.
func test_close_request_persists() -> void:
	var r := Responder.new()
	var node := _node(r)
	node.track("closed")
	node.notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)

	var path := "user://duckpanel/%s.json" % _key
	t.assert_true(FileAccess.file_exists(path), "closing writes the state")
	if FileAccess.file_exists(path):
		var state = JSON.parse_string(FileAccess.get_file_as_string(path))
		var held: int = state["queue"].size()
		for entry in state["outbox"]:
			held += int(entry["count"])
		t.assert_eq(held, 1, "with the event it held")
	node._drain_errors()
	t.assert_eq(node._client.pending_events(), 1, "closing adds no error")
	node.notification(Node.NOTIFICATION_APPLICATION_PAUSED)
	node._drain_errors()
	t.assert_eq(node._client.pending_events(), 1, "pausing adds no error")
	_stop(node, r)


## An endpoint that accepts the connection and never answers must not hold `_sending`
## forever: without a timeout every later batch would queue behind it.
func test_a_stalled_request_times_out_and_retries() -> void:
	var r := Stalled.new()
	var node := _node(r)
	t.assert_eq(node._http.timeout, 30.0, "a stalled request gives up after 30 seconds, not never")
	# The SDK allows 30 s; shortened here so the test does not wait for it.
	node._http.timeout = 0.5
	node.track("a")
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 2)
	if r.requests.size() < 2:
		_stop(node, r)
		return

	t.assert_eq(_batch_id(r.requests[1]), _batch_id(r.requests[0]), "the retry reuses the batch id")
	t.assert_eq(r.requests[1]["body"], r.requests[0]["body"], "and resends the same bytes")
	_stop(node, r)


## The batch id inside one recorded request's gzipped body.
func _batch_id(request: Dictionary) -> String:
	var body: PackedByteArray = request["body"]
	var plain: PackedByteArray = body.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)
	return JSON.parse_string(plain.get_string_from_utf8())["batch_id"]


func test_calls_before_init_are_ignored() -> void:
	var node := Duckpanel.new()
	node.name = "Duckpanel"
	t.root.add_child(node)
	node.track("ignored")
	var logger := EndpointWarnings.new()
	OS.add_logger(logger)
	node.group("team", "blue")
	OS.remove_logger(logger)
	t.assert_true(str(logger.messages).contains("group() before init"), "warn before init")
	node.register({"a": 1})
	node.identify("ignored")
	node.set_user_properties({"a": 1})
	node.set_user_properties_once({"a": 1})
	node.increment_user_property("a")
	node.reset()
	node.opt_out()
	node.opt_in()
	node.flush()
	t.assert_eq(node.distinct_id(), "", "no client before init, so no id")
	t.assert_eq(node.is_opted_out(), false, "nothing is opted out before init")
	node.notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)
	t.root.remove_child(node)
	node.free()


## Opted out, the timer, `flush` and the close notification must all stay off the wire.
func test_nothing_is_sent_after_opt_out() -> void:
	var r := Responder.new()
	var node := _node(r)
	node.track("before")
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	t.assert_eq(r.requests.size(), 1, "the first event went")

	node.opt_out()
	t.assert_eq(node.is_opted_out(), true, "the node reports the opt-out")
	node.track("after")
	node.flush()
	node.notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)
	await _quiet(r, 1000)
	t.assert_eq(r.requests.size(), 1, "nothing is posted after opt_out, on the timer or otherwise")

	node.opt_in()
	node.track("back")
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 2)
	t.assert_eq(r.requests.size(), 2, "and the same node sends again after opt_in")
	_stop(node, r)


## A batch waiting for its retry is dropped with the outbox: the backoff must not wake it.
func test_a_pending_retry_is_dropped_by_opt_out() -> void:
	var r := Responder.new()
	r.codes = [503]
	var node := _node(r)
	node.track("a")
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	t.assert_eq(r.requests.size(), 1, "the first attempt went")

	node.opt_out()
	# The first retry is due a second after the failure, and a tick looks every 250 ms.
	await _quiet(r, 1500)
	t.assert_eq(r.requests.size(), 1, "the scheduled retry never goes")
	_stop(node, r)


## Serves the responder for `ms` milliseconds without a request arriving: the inverse of
## `_until`, for the tests that assert nothing is sent.
func _quiet(r: Responder, ms: int) -> void:
	var deadline := Time.get_ticks_msec() + ms
	while Time.get_ticks_msec() < deadline:
		r.poll()
		await t.process_frame


func test_an_opted_out_capture_sends_nothing_later() -> void:
	var r := Responder.new()
	var seen := []
	var node := _node_with(r, {"before_send": func(report):
		seen.append(report)
		return report
	})
	node.opt_out()
	node.capture_error("x")
	node.opt_in()
	node.flush()
	await _quiet(r, 300)
	t.assert_eq(r.requests.size(), 0, "the error never goes")
	t.assert_eq(seen, [], "before_send never sees the error")
	_stop(node, r)


## The autoload passes the lifetime option through: `init`'s third argument and `track`'s.
func test_node_track_and_init_pass_ttl_days() -> void:
	var r := Responder.new()
	var node := _node_with(r, {"ttl": {"days": 30}})
	node.track("with_own", {}, {"ttl": {"days": 7}})
	node.track("with_init")
	node.flush()
	await _until(r, func() -> bool: return r.requests.size() >= 1)
	if r.requests.is_empty():
		_stop(node, r)
		return
	var plain: PackedByteArray = r.requests[0]["body"].decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)
	var body: Dictionary = JSON.parse_string(plain.get_string_from_utf8())
	var events: Array = body["events"]
	t.assert_eq(int(events[0].get("ttl_days", 0)), 7, "track's third argument reaches the wire")
	t.assert_eq(int(events[1].get("ttl_days", 0)), 30, "init's ttl_days reaches every event")
	_stop(node, r)


class EndpointWarnings extends Logger:
	var messages := []

	func _log_error(function, _file, _line, code, rationale, _notify, _type, _traces) -> void:
		if function == "push_warning":
			messages.append(code if not code.is_empty() else rationale)


func test_endpoint_resolution() -> void:
	var hosted := "https://ingest.duckpanel.io"
	t.assert_eq(Duckpanel.DEFAULT_ENDPOINT, hosted, "public default")
	t.assert_eq(Duckpanel.resolve_endpoint(), hosted, "omitted endpoint")
	for value in [null, "", "   ", "\t\n"]:
		t.assert_eq(Duckpanel.resolve_endpoint(value), hosted, "unset endpoint")
	var base := "https://ingest.acme.dev"
	for value in [base, base + "///"]:
		t.assert_eq(Duckpanel.resolve_endpoint(value), base, "strip trailing slashes")
	var prefix := "http://localhost:8090/duckpanel"
	t.assert_eq(Duckpanel.resolve_endpoint(prefix + "/"), prefix, "keep path")
	var logger := EndpointWarnings.new()
	OS.add_logger(logger)
	for value in ["ftp://x.example", "x.example", "https://x.example/?a=1", "https://x.example/#f", 42, "https:///path", "http://x:bad"]:
		t.assert_eq(Duckpanel.resolve_endpoint(value), null, "reject " + str(value))
		t.assert_eq(logger.messages, ["duckpanel: invalid endpoint; expected an http(s) base URL without query or fragment"], "exact warning")
		logger.messages.clear()
	OS.remove_logger(logger)


func test_invalid_then_prefixed_endpoint() -> void:
	var r := Responder.new()
	_key = "dpk_node_%d" % Time.get_ticks_usec()
	var node := Duckpanel.new()
	t.root.add_child(node)
	node.init(_key, "ftp://x")
	t.assert_true(node._client == null, "invalid endpoint leaves client uninitialised")
	if node._client == null:
		node.track("ignored")
		node.flush()
		node.init(_key, r.endpoint() + "/prefix///")
		node.track("accepted")
		node.flush()
		await _until(r, func() -> bool: return not r.requests.is_empty())
		if not r.requests.is_empty():
			t.assert_eq(r.requests[0].path, "/prefix/v1/batch?key=" + _key, "prefixed route")
	_stop(node, r)


func test_network_self_calls() -> void:
	var r := Responder.new()
	var node := _node_with(r, {})
	var calls: Dictionary = node._client._summaries.calls
	node._base = "http://127.0.0.1:808"
	for suffix in ["", "/v1/batch", "?x", "#y"]:
		node._measure_call(node._base + suffix, "get", 1, 200)
	t.assert_true(calls.is_empty(), "skip the base and its paths, queries and fragments")
	node._measure_call(node._base + "0/x", "get", 1, 200)
	t.assert_eq(calls.size(), 1, "measure a longer port")
	node._base = "https://ingest.example.io"
	node._measure_call(node._base + ".other.net/a", "get", 1, 200)
	t.assert_eq(calls.size(), 2, "measure a longer host")
	_stop(node, r)


func test_network_naming() -> void:
	var r := Responder.new()
	var rename := func(url, method, name):
		if url.ends_with("/drop"):
			return null
		if name == "example.com/*" and method == "POST":
			return "items"
		return 42
	var node := _node_with(r, {"network_name": rename})
	node._measure_call(r.endpoint() + "/v1/batch", "post", 1, 200)
	node._measure_call("https://example.com/drop", "get", 1, 200)
	for status in [0, 499, 500, 503]:
		node._measure_call("https://u:p@example.com/123?q=1#f", "post", 1, status)
	var logger := EndpointWarnings.new()
	OS.add_logger(logger)
	node._measure_call("https://example.com/default", "get", 1, 200)
	OS.remove_logger(logger)
	t.assert_true(str(logger.messages).contains("network_name"), "invalid callback result warns")
	var calls: Dictionary = node._client._summaries.calls
	t.assert_eq(calls.keys(), [["items", "POST"], ["example.com/default", "GET"]], "only named calls")
	t.assert_eq(calls.get(["items", "POST"], {}).get("$failed"), 3, "no answer and server errors")
	_stop(node, r)


class GameServer extends Responder:
	func _answer() -> void:
		_peer.put_data("HTTP/1.1 201 Created\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".to_utf8_buffer())
		_peer.disconnect_from_host()
		_peer = null


func test_network_request() -> void:
	var r := GameServer.new()
	var node := Duckpanel.new()
	t.root.add_child(node)
	var now := [10.0]
	node.monotonic_ms = func(): return now[0]
	var http := HTTPRequest.new()
	node.add_child(http)
	var replies := []
	http.request_completed.connect(func(result, code, headers, body): replies.append([result, code, headers, body]))
	var logger := EndpointWarnings.new()
	OS.add_logger(logger)
	t.assert_eq(node.request(http, r.endpoint()), OK, "before init")
	OS.remove_logger(logger)
	t.assert_true(str(logger.messages).contains("before init"), "warn before init")
	await _until(r, func(): return replies.size() == 1)
	_key = "dpk_node_%d" % Time.get_ticks_usec()
	node.init(_key, r.endpoint() + "/sdk")
	var url := r.endpoint() + "/items/123?q=1#fragment"
	t.assert_eq(node.request(http, url, PackedStringArray(["X-Test: yes"]), HTTPClient.METHOD_POST, "data"), OK, "sent")
	t.assert_eq(node.request(http, r.endpoint()), ERR_BUSY, "busy")
	now[0] += 20
	await _until(r, func(): return replies.size() == 2)
	t.assert_eq(replies.back(), [HTTPRequest.RESULT_SUCCESS, 201, PackedStringArray(["Content-Length: 2", "Connection: close"]), "ok".to_utf8_buffer()], "game response")
	t.assert_eq(r.requests.back().method, "POST", "method")
	t.assert_true(r.requests.back().head.contains("x-test: yes"), "custom header")
	t.assert_eq(r.requests.back().body, "data".to_utf8_buffer(), "request data")
	var calls: Dictionary = node._client._summaries.calls
	var pair := ["127.0.0.1:%d/items/*" % r.port, "POST"]
	t.assert_eq(calls.keys(), [pair], "one redacted endpoint")
	t.assert_eq(calls.get(pair, {}).get("$buckets"), [0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], "one 20ms call")
	r.stop()
	t.assert_eq(node.request(http, url), OK, "start refused connection")
	await _until(r, func(): return replies.size() == 3)
	t.assert_eq(calls.get([pair[0], "GET"], {}).get("$failed"), 1, "refused")
	_stop(node, r)


func test_network_disabled_and_freed() -> void:
	for opts in [{"performance": {"network": false}}, {}]:
		var r := Responder.new()
		var node := _node_with(r, opts)
		if opts.is_empty():
			var abandoned := Responder.new()
			var pending := HTTPRequest.new()
			node.add_child(pending)
			t.assert_eq(node.request(pending, abandoned.endpoint()), OK, "in flight")
			pending.free()
			abandoned.stop()
			node.opt_out()
		var http := HTTPRequest.new()
		node.add_child(http)
		var replies := []
		http.request_completed.connect(func(result, _code, _headers, _body): replies.append(result))
		t.assert_eq(node.request(http, r.endpoint()), OK, "still sent")
		t.assert_eq(http.request_completed.get_connections().size(), 1, "no measurement handler")
		t.assert_eq(node._pending_calls, {}, "freed request forgotten")
		await _until(r, func(): return not replies.is_empty())
		t.assert_eq(node._client._summaries.calls, {}, "nothing recorded")
		_stop(node, r)


func test_network_cancelled_request() -> void:
	var r := Responder.new()
	var game := Responder.new()
	var stalled := Stalled.new()
	var node := _node(r)
	var http := HTTPRequest.new()
	node.add_child(http)
	t.assert_eq(node.request(http, stalled.endpoint() + "/cancelled"), OK, "first request")
	await _until(stalled, func(): return not stalled.held.is_empty())
	http.cancel_request()
	stalled.stop()
	t.assert_eq(node.request(http, game.endpoint() + "/next"), OK, "reuse")
	await _until(game, func(): return node._pending_calls.is_empty())
	t.assert_eq(node._client._summaries.calls.keys(), [["127.0.0.1:%d/next" % game.port, "GET"]], "only the second request")
	game.stop()
	_stop(node, r)


func test_requested_upload() -> void:
	for status in [200, 503]:
		var r := Responder.new()
		r.codes = [200, status, 200]
		r.answer = '{"attachments":[{"id":"wanted","token":"Token"}]}'
		var node := _node(r)
		var bytes := PackedByteArray([0, 255, 10])
		for id in ["wanted", "other"]:
			node._attachments.held[id] = {"at": node._now_ms(), "bytes": bytes, "type": "image/jpeg"}
			node._client.send_error({"$attachments": [{"id": id}]})
		node.flush()
		await _until(r, func(): return node._attachments.held.is_empty())
		t.assert_eq(r.requests.size(), 3 if status == 503 else 2, "only wanted, retry on 503")
		for req in r.requests.slice(1):
			t.assert_eq(req.method, "PUT", "method")
			t.assert_eq(req.path, "/v1/attachments/wanted?key=" + _key, "upload URL")
			t.assert_true(req.raw_head.contains("Authorization: Bearer Token"), "token")
			t.assert_true(req.head.contains("content-type: image/jpeg"), "type")
			t.assert_eq(req.body, bytes, "raw bytes")
		if r.requests.size() == 3:
			t.assert_true(r.requests[2].at - r.requests[1].at >= 800, "backoff")
		_stop(node, r)


func test_opt_out_stops_upload() -> void:
	var r := Stalled.new()
	var node := _node(r)
	var a = node._attachments
	a.held.x = {"at": node._now_ms(), "bytes": PackedByteArray([1]), "type": "image/jpeg"}
	a.answered(["x"], {"attachments": [{"id": "x", "token": "t"}]})
	node._on_tick()
	await _until(r, func(): return not r.held.is_empty())
	node.opt_out()
	t.assert_eq(node._upload_http.get_http_client_status(), HTTPClient.STATUS_DISCONNECTED, "cancelled")
	var until := Time.get_ticks_msec() + 1500
	await _until(r, func(): return Time.get_ticks_msec() >= until)
	t.assert_eq(r.requests.size(), 1, "no further PUT")
	_stop(node, r)
