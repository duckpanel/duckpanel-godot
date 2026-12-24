extends RefCounted
## The wire rules the server shares with the SDKs: gzip bodies, retry classification,
## backoff, and the §11.3 limits an event must respect to be sent at all.
##
## Static only, used through `preload`: nothing here holds state.

## A UUIDv4, lowercase and hyphenated, from the OS's random source.
const MAX_NAME_CHARS := 255
const MAX_PROPS := 255
const MAX_VALUE_BYTES := 8 * 1024
const MAX_DEPTH := 3
const MAX_BACKOFF_MS := 300_000
## An event's lifetime in whole days (plan 18 §4.1).
const MIN_TTL_DAYS := 1
const MAX_TTL_DAYS := 3650
const TTL_WARNING := "duckpanel: ttl must be { months, weeks, days } in whole numbers, adding up to 1 to 3650 days; ignored"
const TTL_PARTS := ["months", "weeks", "days"]


static var _id_pattern := RegEx.create_from_string(
	r"\A(?:[0-9]+|[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}|"
	+ r"(?=.*[0-9])(?:[0-9A-Fa-f]{12,}|[A-Za-z0-9_-]{16,}))\z"
)


static var _endpoint_pattern := RegEx.create_from_string(
	r"(?i)\A(https?)://(?:[^/@?#\s\\]*@)?(\[[0-9a-f:.]+\]|[a-z0-9._~-]+)(?::([0-9]{1,5}))?(/[^?#\s\\]*)?(?:[?#].*)?\z"
)


static func endpoint_name(url: String) -> String:
	var parts := _endpoint_pattern.search(url)
	if parts == null:
		return ""
	var host := parts.get_string(2).to_lower()
	if host.begins_with("[") and not host.substr(1, host.length() - 2).is_valid_ip_address():
		return ""
	var port := parts.get_string(3)
	if port.to_int() > 65535:
		return ""
	var standard := 443 if parts.get_string(1).to_lower() == "https" else 80
	if not port.is_empty() and port.to_int() != standard:
		host += ":" + port
	var path := parts.get_string(4)
	return host + ("/" if path.is_empty() else route_name(path))


static func id_like(segment: String) -> bool:
	return _id_pattern.search(segment) != null


static func route_name(path: String) -> String:
	var parts := path.get_slice("?", 0).get_slice("#", 0).split("/")
	for i in parts.size():
		if id_like(parts[i]):
			parts[i] = "*"
	var route := "/".join(parts)
	return "/" if route.is_empty() else route


static func uuid4() -> String:
	var bytes := Crypto.new().generate_random_bytes(16)
	bytes[6] = (bytes[6] & 0x0f) | 0x40
	bytes[8] = (bytes[8] & 0x3f) | 0x80
	var hex := bytes.hex_encode()
	return "%s-%s-%s-%s-%s" % [
		hex.substr(0, 8),
		hex.substr(8, 4),
		hex.substr(12, 4),
		hex.substr(16, 4),
		hex.substr(20, 12),
	]


## The request body: the JSON text gzipped, which is what the server sniffs for.
static func encode(json_text: String) -> PackedByteArray:
	return json_text.to_utf8_buffer().compress(FileAccess.COMPRESSION_GZIP)


## What to do with a batch: it landed, retry it, or give up on it.
static func classify(http_result: int, status: int) -> String:
	if http_result != HTTPRequest.RESULT_SUCCESS:
		return "retry"
	if status >= 200 and status < 300:
		return "ok"
	# 429 is a throttle and 5xx stored nothing: both are worth retrying. Any other
	# status is the batch's own fault, so retrying it would only repeat the answer.
	if status == 429 or status >= 500:
		return "retry"
	return "drop"


## Why the server would refuse this event, or "" when it is fine. `track` refuses such
## an event here, because one bad event makes the server drop its whole batch.
static func invalid_reason(event: String, props: Dictionary) -> String:
	if event.is_empty() or event.length() > MAX_NAME_CHARS:
		return "the event name must be 1 to %d characters" % MAX_NAME_CHARS
	if props.size() > MAX_PROPS:
		return "the event has %d properties, the limit is %d" % [props.size(), MAX_PROPS]
	for name in props:
		var nested := _depth(props[name])
		if nested > MAX_DEPTH:
			return "the property '%s' nests %d levels deep" % [name, nested]
		# JSON has no infinity: Godot writes one as `1e99999`, which the server refuses the
		# whole batch over. NaN is fine, as it is written as null.
		var infinite := _infinite_path(props[name], str(name))
		if not infinite.is_empty():
			return "the property '%s' is infinite" % infinite
		var bytes := JSON.stringify(props[name]).to_utf8_buffer().size()
		if bytes > MAX_VALUE_BYTES:
			return "the property '%s' is %d bytes serialized" % [name, bytes]
	return ""


## A lifetime option as `{"months", "weeks", "days"}` (every part present, whole numbers), or `{}`
## when invalid; callers only pass an option the caller gave. Invalid — `null`, not a dictionary, an unknown key, no part at all, a part that
## is not a whole number from 0, or a total outside 1 to 3650 days counted from `now_ms` — warns
## once (plan 18 §4.4): a number from JSON arrives as a float, so a whole float counts.
static func valid_ttl(value: Variant, now_ms: int) -> Dictionary:
	var ttl := _ttl_parts(value)
	if not ttl.is_empty():
		var days := ttl_days(ttl, now_ms)
		if days >= MIN_TTL_DAYS and days <= MAX_TTL_DAYS:
			return ttl
	push_warning(TTL_WARNING)
	return {}


## The whole days from `time_ms` to the end of `ttl`: the months first, by the UTC calendar
## (31 January plus one month is the last day of February), then the weeks and days. Not capped.
static func ttl_days(ttl: Dictionary, time_ms: int) -> int:
	var start := Time.get_datetime_dict_from_unix_time(floori(time_ms / 1000.0))
	var month0: int = start["month"] - 1 + int(ttl.get("months", 0))
	var year: int = start["year"] + floori(month0 / 12.0)
	var month: int = posmod(month0, 12) + 1
	var day: int = mini(start["day"], _days_in_month(year, month))
	var month_days := _days_from_civil(year, month, day) \
			- _days_from_civil(start["year"], start["month"], start["day"])
	return month_days + 7 * int(ttl.get("weeks", 0)) + int(ttl.get("days", 0))


## The days an event at `time_ms` carries under `ttl`, held to 1..3650: a lifetime checked at
## `init` can come out a day over the cap for an event months later, and capped is closer to
## what was asked than none.
static func event_ttl_days(ttl: Dictionary, time_ms: int) -> int:
	return clampi(ttl_days(ttl, time_ms), MIN_TTL_DAYS, MAX_TTL_DAYS)


static func _ttl_parts(value: Variant) -> Dictionary:
	if not value is Dictionary or value.is_empty():
		return {}
	var parts := {"months": 0, "weeks": 0, "days": 0}
	for key in value:
		if not key is String or not TTL_PARTS.has(key):
			return {}
		var part: Variant = value[key]
		# Anything over 100,000 of any unit is far past ten years, and stops a huge float
		# from overflowing the int below.
		if part is int:
			if part < 0 or part > 100_000:
				return {}
			parts[key] = part
		elif part is float:
			if is_nan(part) or is_inf(part) or part != floor(part) or part < 0 or part > 100_000:
				return {}
			parts[key] = int(part)
		else:
			return {}
	return parts


static func _days_in_month(year: int, month: int) -> int:
	if month == 2:
		var leap := (year % 4 == 0 and year % 100 != 0) or year % 400 == 0
		return 29 if leap else 28
	return 30 if month in [4, 6, 9, 11] else 31


## Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's `days_from_civil`).
static func _days_from_civil(year: int, month: int, day: int) -> int:
	var y := year - 1 if month <= 2 else year
	var era := floori(y / 400.0)
	var yoe := y - era * 400
	var mp := month + 9 if month <= 2 else month - 3
	var doy := floori((153 * mp + 2) / 5.0) + day - 1
	var doe := yoe * 365 + floori(yoe / 4.0) - floori(yoe / 100.0) + doy
	return era * 146097 + doe - 719468


## `min(300 s, 1 s · 2^attempts)` with ±20% jitter, so a retry storm never lines up.
static func backoff_ms(attempts: int, rand01: float) -> int:
	var base := mini(MAX_BACKOFF_MS, 1000 * (1 << mini(attempts, 20)))
	return int(round(base * (0.8 + rand01 * 0.4)))


## The path to the first infinite number in `value` (`a.b[0]`), or "" when it holds none.
## Walks as deep as `_depth`, on the same budget.
static func _infinite_path(value: Variant, path: String, budget: int = MAX_DEPTH + 1) -> String:
	if budget <= 0:
		return ""
	if value is float and is_inf(value):
		return path
	if value is Dictionary:
		for key in value:
			var found := _infinite_path(value[key], "%s.%s" % [path, key], budget - 1)
			if not found.is_empty():
				return found
	# Packed arrays are game-shaped (`PackedFloat32Array` for a position), so they count.
	if value is Array or value is PackedFloat32Array or value is PackedFloat64Array:
		for i in value.size():
			var found := _infinite_path(value[i], "%s[%d]" % [path, i], budget - 1)
			if not found.is_empty():
				return found
	return ""


## How deep a value nests: a scalar is 0, `{"b": {"c": 1}}` is 2. `budget` stops the
## walk on a value nested so deeply that the recursion itself would be the problem.
static func _depth(value: Variant, budget: int = MAX_DEPTH + 1) -> int:
	if budget <= 0:
		return MAX_DEPTH + 1
	var deepest := 0
	if value is Dictionary:
		for key in value:
			deepest = maxi(deepest, _depth(value[key], budget - 1))
		return 1 + deepest
	if value is Array:
		for item in value:
			deepest = maxi(deepest, _depth(item, budget - 1))
		return 1 + deepest
	return 0
