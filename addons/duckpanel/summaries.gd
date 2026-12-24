extends RefCounted
## One shared window, grouped in order of first appearance.

const FRAMES = [4, 8, 12, 17, 25, 33, 50, 75, 100, 150, 250, 400, 700, 1000, 2000]
const CALLS = [10, 25, 50, 100, 150, 250, 400, 600, 1000, 1500, 2500, 4000, 6000, 10000, 30000]

var started := -1.0
var frames := {}
var calls := {}


static func bucket(ms: float, bounds: Array) -> int:
	if not is_finite(ms) or ms < 0:
		push_warning("duckpanel: invalid performance measurement, ignored")
		return -1
	return bounds.bsearch(int(round(ms)))


static func _counts() -> Array:
	var counts := []
	counts.resize(16)
	counts.fill(0)
	return counts


func record_frame(scene: String, ms: float, now: float) -> void:
	var index := bucket(ms, FRAMES)
	if index < 0:
		return
	if started < 0:
		started = now
	if frames.size() >= 10 and not frames.has(scene):
		scene = "other"
	if not frames.has(scene):
		frames[scene] = {"$scene": scene, "$buckets": _counts()}
	frames[scene]["$buckets"][index] += 1


func record_call(endpoint: String, method: String, ms: float, status: int, now: float) -> void:
	var index := bucket(ms, CALLS)
	if index < 0:
		return
	if started < 0:
		started = now
	var pair := [endpoint, method.to_upper()]
	if calls.size() >= 50 and not calls.has(pair):
		pair = ["other", "OTHER"]
	if not calls.has(pair):
		calls[pair] = {"$endpoint": pair[0], "$method": pair[1], "$buckets": _counts(), "$failed": 0}
	calls[pair]["$buckets"][index] += 1
	if status == 0 or status >= 500:
		calls[pair]["$failed"] += 1
