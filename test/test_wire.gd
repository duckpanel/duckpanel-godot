extends RefCounted
## The wire rules the server and the web SDK already agree on.

const Wire = preload("res://addons/duckpanel/wire.gd")

var t


func test_gzip_magic() -> void:
	var body: PackedByteArray = Wire.encode("{}")
	t.assert_true(body.size() > 2, "the body has content")
	t.assert_eq(body[0], 0x1f, "first gzip magic byte")
	t.assert_eq(body[1], 0x8b, "second gzip magic byte")
	var plain := body.decompress_dynamic(-1, FileAccess.COMPRESSION_GZIP)
	t.assert_eq(plain.get_string_from_utf8(), "{}", "it decompresses to the JSON it was given")


func test_classify() -> void:
	var ok := HTTPRequest.RESULT_SUCCESS
	t.assert_eq(Wire.classify(ok, 200), "ok", "200")
	t.assert_eq(Wire.classify(ok, 429), "retry", "429 is a throttle")
	t.assert_eq(Wire.classify(ok, 500), "retry", "500 stored nothing")
	t.assert_eq(Wire.classify(ok, 503), "retry", "503 stored nothing")
	t.assert_eq(Wire.classify(ok, 400), "drop", "400 is the batch's own fault")
	t.assert_eq(Wire.classify(ok, 401), "drop", "401 is the batch's own fault")
	t.assert_eq(Wire.classify(HTTPRequest.RESULT_CANT_CONNECT, 0), "retry", "a transport failure")


func test_backoff() -> void:
	t.assert_eq(Wire.backoff_ms(0, 0.5), 1000, "first wait is a second")
	t.assert_eq(Wire.backoff_ms(3, 0.5), 8000, "the wait doubles per attempt")
	t.assert_eq(Wire.backoff_ms(20, 0.5), 300000, "capped at five minutes")
	t.assert_eq(Wire.backoff_ms(0, 0.0), 800, "jitter reaches 20% below")
	t.assert_eq(Wire.backoff_ms(0, 1.0), 1200, "jitter reaches 20% above")


func test_uuid4() -> void:
	var shape := RegEx.new()
	shape.compile("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
	var one := Wire.uuid4()
	t.assert_true(shape.search(one) != null, "a lowercase hyphenated UUIDv4: %s" % one)
	t.assert_true(Wire.uuid4() != one, "two calls differ")


func test_invalid_reason() -> void:
	t.assert_eq(Wire.invalid_reason("level_up", {"level": 3}), "", "a normal event")
	t.assert_true(Wire.invalid_reason("", {}) != "", "an empty event name")
	t.assert_true(Wire.invalid_reason("x".repeat(256), {}) != "", "a 256-character event name")
	t.assert_eq(Wire.invalid_reason("x".repeat(255), {}), "", "a 255-character event name")
	var many := {}
	for i in 256:
		many["p%d" % i] = i
	t.assert_true(Wire.invalid_reason("event", many) != "", "256 properties")
	var at_limit := {}
	for i in 255:
		at_limit["p%d" % i] = i
	t.assert_eq(Wire.invalid_reason("event", at_limit), "", "255 properties")
	t.assert_true(Wire.invalid_reason("event", {"blob": "x".repeat(9000)}) != "", "a 9 KB value")
	t.assert_true(
		Wire.invalid_reason("event", {"a": {"b": {"c": {"d": [1]}}}}) != "", "a value four deep"
	)
	t.assert_eq(Wire.invalid_reason("event", {"a": {"b": {"c": [1]}}}), "", "a value three deep")


## JSON has no infinity, so Godot writes one as `1e99999` and the server refuses the whole
## batch over it: the SDK has to refuse the event on its own.
func test_infinite_numbers_refused() -> void:
	t.assert_eq(Wire.invalid_reason("event", {"a": 1.5}), "", "a finite float")
	t.assert_eq(Wire.invalid_reason("event", {"a": NAN}), "", "NaN is written as null")
	t.assert_true(Wire.invalid_reason("event", {"a": INF}) != "", "an infinite float")
	t.assert_true(Wire.invalid_reason("event", {"a": -INF}) != "", "a negative infinite float")
	var nested := Wire.invalid_reason("event", {"a": {"b": [1.0, INF]}})
	t.assert_true(nested != "", "an infinite float in a nested array")
	t.assert_true(nested.contains("a.b[1]"), "the reason names where it is: %s" % nested)
	# Packed arrays are what games hold coordinates in, and JSON.stringify writes their INF
	# as `1e99999` just the same.
	var packed32 := Wire.invalid_reason("event", {"a": PackedFloat32Array([1.5, INF])})
	t.assert_true(packed32 != "", "an infinite float in a PackedFloat32Array")
	t.assert_true(packed32.contains("a[1]"), "the reason names where it is: %s" % packed32)
	var packed64 := Wire.invalid_reason("event", {"a": PackedFloat64Array([INF])})
	t.assert_true(packed64 != "", "an infinite float in a PackedFloat64Array")


## A lifetime option: any mix of whole months, weeks and days adding up to 1 to 3650 days from the
## event's time; the months by the UTC calendar. Invalid warns and is `{}` (plan 18 §4.4).
func test_ttl_days() -> void:
	var at := func(iso: String) -> int: return Time.get_unix_time_from_datetime_string(iso) * 1000
	t.assert_eq(Wire.ttl_days({"days": 3}, at.call("2026-03-10T12:00:00")), 3, "days are days")
	t.assert_eq(Wire.ttl_days({"weeks": 2}, at.call("2026-03-10T12:00:00")), 14, "a week is seven days")
	t.assert_eq(Wire.ttl_days({"weeks": 1, "days": 3}, at.call("2026-03-10T12:00:00")), 10, "they mix")
	t.assert_eq(Wire.ttl_days({"months": 1}, at.call("2026-01-15T08:00:00")), 31, "to 15 February")
	t.assert_eq(Wire.ttl_days({"months": 1}, at.call("2026-02-15T08:00:00")), 28, "to 15 March")
	t.assert_eq(Wire.ttl_days({"months": 3}, at.call("2026-01-01T00:00:00")), 90, "to 1 April")
	t.assert_eq(Wire.ttl_days({"months": 12}, at.call("2027-06-01T00:00:00")), 366, "across 29 February 2028")
	t.assert_eq(Wire.ttl_days({"months": 1}, at.call("2026-01-31T23:59:59")), 28, "31 January to 28 February")
	t.assert_eq(Wire.ttl_days({"months": 1}, at.call("2028-01-31T10:00:00")), 29, "to 29 February, a leap year")
	t.assert_eq(Wire.ttl_days({"months": 1, "days": 3}, at.call("2026-01-31T10:00:00")), 31, "to 3 March")
	t.assert_eq(Wire.ttl_days({"months": 2, "weeks": 1, "days": 2}, at.call("2026-03-10T00:00:00")), 70, "every part")
	t.assert_eq(Wire.ttl_days({"months": 14}, at.call("2026-11-30T00:00:00")), 426, "across a year end, to 30 January 2028")
	t.assert_eq(Wire.ttl_days({"months": 120}, at.call("2026-03-10T00:00:00")), 3653, "ten calendar years")
	t.assert_eq(Wire.event_ttl_days({"months": 120}, at.call("2026-03-10T00:00:00")), 3650, "an event's is capped")

	var now: int = at.call("2026-03-10T00:00:00")
	t.assert_eq(Wire.valid_ttl({"days": 1}, now), {"months": 0, "weeks": 0, "days": 1}, "one day")
	t.assert_eq(Wire.valid_ttl({"days": 3650}, now)["days"], 3650, "ten years of days")
	t.assert_eq(Wire.valid_ttl({"weeks": 521}, now)["weeks"], 521, "521 weeks")
	t.assert_eq(Wire.valid_ttl({"months": 119}, now)["months"], 119, "119 months")
	t.assert_eq(Wire.valid_ttl({"days": 7.0}, now)["days"], 7, "a whole float, as JSON parses every number")
	for bad in [{}, {"days": 0}, {"days": 3651}, {"weeks": 522}, {"months": 121}, {"days": -1},
			{"days": 1.5}, {"days": "7"}, {"days": NAN}, {"days": INF}, {"months": 1e300},
			{"years": 1}, {"days": 1, "hours": 2}, {1: 2}, 7, "7d", [], null]:
		t.assert_eq(Wire.valid_ttl(bad, now), {}, "invalid: %s" % str(bad))


func test_route_names() -> void:
	t.assert_eq(Wire.route_name(""), "/", "empty path")
	var routes := {
		"/orders/8841": "/orders/*",
		"/orders/8841?tab=items": "/orders/*",
		"/docs/v1/intro#top": "/docs/v1/intro",
		"/settings/profile": "/settings/profile",
		"/u/3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f/edit": "/u/*/edit",
		"/blog/2024/12/my-post": "/blog/*/*/my-post",
		"/level_1": "/level_1",
		"/": "/",
		"res://levels/level_1.tscn": "res://levels/level_1.tscn",
	}
	for path in routes:
		t.assert_eq(Wire.route_name(path), routes[path], path)


func test_id_like() -> void:
	for segment in ["8841", "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f", "9fceb02d0ae598e95dc970b74767f19372d61af8", "abcDEF123456ghiJKL"]:
		t.assert_eq(Wire.id_like(segment), true, segment)
	for segment in ["deadbeefcafe", "report-2024", "level_1", "v1", "٣٣", "１２"]:
		t.assert_eq(Wire.id_like(segment), false, segment)


func test_endpoint_name() -> void:
	var cases := {
		"https://api.example.com/users/8841/orders": "api.example.com/users/*/orders",
		"https://API.Example.com/v1/users": "api.example.com/v1/users",
		"https://api.example.com:443/a": "api.example.com/a",
		"http://localhost:8080/items/42?x=1#f": "localhost:8080/items/*",
		"http://localhost:80/items": "localhost/items",
		"https://u:p@api.example.com/x": "api.example.com/x",
		"https://api.example.com/orders/3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f": "api.example.com/orders/*",
		"https://api.example.com/commits/9fceb02d0ae598e95dc970b74767f19372d61af8": "api.example.com/commits/*",
		"https://api.example.com/files/deadbeefcafe": "api.example.com/files/deadbeefcafe",
		"https://api.example.com/tokens/abcDEF123456ghiJKL": "api.example.com/tokens/*",
		"https://api.example.com/v2/report-2024": "api.example.com/v2/report-2024",
		"https://api.example.com": "api.example.com/",
		"https://api.example.com/search?q=1": "api.example.com/search",
		"not a url": "",
	}
	for url in cases:
		t.assert_eq(Wire.endpoint_name(url), cases[url], url)
