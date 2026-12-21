extends RefCounted
## The file layer: one JSON file per key in the injected directory, written through a
## temporary file that is then renamed, and at most once a second unless asked now.

const Client = preload("res://addons/duckpanel/client.gd")

var t
var clock: FakeClock
var dir: String


## The injected clock: the test moves `now` forward, the client reads it.
class FakeClock:
	var now := 1700000000000

	func ms() -> int:
		return now


func _setup(key: String = "dpk_test") -> Client:
	clock = FakeClock.new()
	dir = t.fresh_dir()
	return _open(key)


func _open(key: String) -> Client:
	return Client.new(key, {}, dir, clock.ms)


func _path(key: String) -> String:
	return dir + key + ".json"


func _stored(key: String = "dpk_test") -> Dictionary:
	if not FileAccess.file_exists(_path(key)):
		return {}
	var parsed = JSON.parse_string(FileAccess.get_file_as_string(_path(key)))
	return parsed if parsed is Dictionary else {}


## The events a saved file holds: the queue plus the counts of its batches.
func _stored_events(key: String = "dpk_test") -> int:
	var state := _stored(key)
	var total: int = state.get("queue", []).size()
	for entry in state.get("outbox", []):
		total += int(entry["count"])
	return total


func test_queue_survives_restart() -> void:
	var c := _setup()
	c.track("a")
	c.track("b")
	c.track("c")
	c.save_now()

	var state := _stored()
	for field in ["distinct_id", "anon_id", "super", "queue", "outbox", "dropped"]:
		t.assert_true(state.has(field), "the saved file holds " + field)

	var id := c.distinct_id()
	var again := _open("dpk_test")
	t.assert_eq(again.pending_events(), 3, "the queue survives a restart")
	t.assert_eq(again.distinct_id(), id, "and so does the anonymous id")


## Review focus 1: a kill mid-save must leave the batch for the next launch to send,
## under its own id, so the server counts it once.
func test_outbox_survives_restart_with_same_batch_id() -> void:
	var c := _setup()
	c.track("a")
	c.flush()
	var first := c.next_send()
	c.send_result(first["batch_id"], "retry")
	c.save_now()

	var again := _open("dpk_test")
	var second := again.next_send()
	t.assert_true(not second.is_empty(), "the pending batch is due at once")
	if second.is_empty():
		return
	t.assert_eq(second["batch_id"], first["batch_id"], "the same batch id")
	t.assert_eq(second["body"], first["body"], "and a byte-identical body")


func test_torn_write_keeps_previous_file() -> void:
	var c := _setup()
	c.track("e0")
	c.track("e1")
	c.track("e2")
	c.save_now()
	# Whatever the save does, it leaves no `<file>.tmp` next to the file once it returns.
	t.assert_true(not FileAccess.file_exists(_path("dpk_test") + ".tmp"), "a finished save leaves no temp file behind")

	# A kill while the temporary file was being written leaves half of it behind.
	var tmp := FileAccess.open(_path("dpk_test") + ".tmp", FileAccess.WRITE)
	tmp.store_string('{"distinct_id": "half')
	tmp.close()

	var again := _open("dpk_test")
	t.assert_eq(again.pending_events(), 3, "the previous file still holds the three events")


## The atomicity itself: the new state goes to `<file>.tmp` and only the rename replaces
## the file, so a save that cannot write its temp file leaves the old one whole. Godot
## hands back null when a directory is opened as a file, so a directory at the temp path
## makes exactly that write fail.
func test_save_that_cannot_write_its_temp_file_leaves_the_old_file_alone() -> void:
	var c := _setup()
	c.track("e0")
	c.save_now()
	t.assert_eq(_stored_events(), 1, "the first event is on disk")

	var tmp := _path("dpk_test") + ".tmp"
	t.assert_eq(DirAccess.make_dir_absolute(tmp), OK, "a directory now sits where the temp file would go")

	c.track("e1")
	c.save_now()
	t.assert_eq(_stored_events(), 1, "a save that cannot write its temp file leaves the old file alone")

	DirAccess.remove_absolute(tmp)


func test_corrupt_file_starts_fresh() -> void:
	var c := _setup()
	c.track("a")
	c.save_now()
	var id := c.distinct_id()

	var file := FileAccess.open(_path("dpk_test"), FileAccess.WRITE)
	file.store_string("not a saved state")
	file.close()

	var again := _open("dpk_test")
	t.assert_eq(again.pending_events(), 0, "an unparseable file starts empty")
	t.assert_true(again.distinct_id() != id, "with a fresh anonymous id")


func test_save_throttled() -> void:
	var c := _setup()
	c.track("a")
	c.save_if_dirty()
	t.assert_eq(_stored_events(), 1, "the first change is written at once")

	clock.now += 100
	c.track("b")
	c.save_if_dirty()
	t.assert_eq(_stored_events(), 1, "a second write inside the same second waits")

	clock.now += 1000
	c.save_if_dirty()
	t.assert_eq(_stored_events(), 2, "and lands once a second has passed")


func test_files_per_key() -> void:
	var a := _setup("dpk_a")
	a.track("only_a")
	a.save_now()

	var b := _open("dpk_b")
	t.assert_eq(b.pending_events(), 0, "another key keeps its own file")


## The beacon sends this text uncompressed, so it is the batch JSON as it stands.
func test_beacon_bodies_are_the_uncompressed_json() -> void:
	var c := _setup()
	c.track("a")
	var bodies := c.beacon_bodies()
	t.assert_eq(bodies.size(), 1, "the queued event is beaconed with the outbox")
	if bodies.is_empty():
		return
	t.assert_eq(JSON.parse_string(bodies[0])["events"][0]["event"], "a", "the body is plain JSON")
	t.assert_eq(c.outbox_size(), 1, "the outbox keeps it for the normal send")
