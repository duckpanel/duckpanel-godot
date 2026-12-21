extends SceneTree
## The whole test framework: load every `test/test_*.gd`, call each `test_*` method on a
## fresh instance, print PASS or FAIL, quit 1 if anything failed. Tests reach the
## assertions through the `t` field the runner injects.

const TEST_DIR := "res://test/"

var _file := ""
var _test := ""
var _failures := 0
var _dirs: Array[String] = []


## `_initialize` rather than `_init`: the tests that await need frames to run in, and the
## tree root they add their nodes to is only in the tree once a frame has passed.
func _initialize() -> void:
	await process_frame
	for file in DirAccess.get_files_at(TEST_DIR):
		if file.begins_with("test_") and file.ends_with(".gd"):
			await _run_file(file)
	print("%d failure(s)" % _failures)
	quit(1 if _failures > 0 else 0)


func _run_file(file: String) -> void:
	var script := load(TEST_DIR + file) as GDScript
	if script == null or not script.can_instantiate():
		_file = file
		_test = "(load)"
		_fail("the script does not compile")
		return
	for method in script.new().get_method_list():
		var name: String = method["name"]
		if not name.begins_with("test_"):
			continue
		_file = file
		_test = name
		var before := _failures
		var instance = script.new()
		instance.set("t", self)
		# `await` here is what lets a test drive the node: it returns at once for a plain
		# test, and waits for a coroutine's frames before the PASS or FAIL is printed.
		await instance.call(name)
		if _failures == before:
			print("PASS %s::%s" % [file, name])
		_clean_up()


## A throwaway directory for one test, removed as soon as that test returns.
func fresh_dir() -> String:
	var dir := "user://test-%d/" % Time.get_ticks_usec()
	DirAccess.make_dir_recursive_absolute(dir)
	_dirs.append(dir)
	return dir


func assert_eq(actual: Variant, expected: Variant, message: String) -> void:
	if actual != expected:
		_fail("%s: expected %s, got %s" % [message, str(expected), str(actual)])


func assert_true(value: bool, message: String) -> void:
	if not value:
		_fail(message)


func _fail(message: String) -> void:
	_failures += 1
	print("FAIL %s::%s: %s" % [_file, _test, message])


func _clean_up() -> void:
	for dir in _dirs:
		for file in DirAccess.get_files_at(dir):
			DirAccess.remove_absolute(dir + file)
		DirAccess.remove_absolute(dir)
	_dirs.clear()
