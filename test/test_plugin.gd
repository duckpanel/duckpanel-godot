extends RefCounted
## The add-on's files are found from whatever folder it was installed into: a `godot.package`
## install unpacks it into `addons/<npm name>/`, and `godot-package-manager` rewrites load
## paths and ext_resource paths, never a plain string constant (plan 13).

const Plugin = preload("res://addons/duckpanel/plugin.gd")
const Duckpanel = preload("res://addons/duckpanel/duckpanel.gd")

var t


## The autoload `_enter_tree` registers: a script beside `plugin.gd`, so the folder's name
## never matters.
func test_the_autoload_target_sits_beside_the_plugin() -> void:
	# A bare name, not a `res://` path: a path that names the folder the add-on was written in
	# still resolves to the right file in this repo, so it is checked for what it is, not for
	# where it points.
	t.assert_true(
		not Plugin.SCRIPT.contains("res://") and not Plugin.SCRIPT.contains("/"),
		"the autoload script is named, never pathed: %s" % Plugin.SCRIPT
	)
	# As a `Resource`, so the analyzer knows the file's own path: a script type has no
	# `resource_path` of its own.
	var plugin_file: Resource = Plugin
	var target: String = Plugin.autoload_path(plugin_file.resource_path)
	t.assert_eq(target.get_base_dir(), plugin_file.resource_path.get_base_dir(), "the autoload script is beside the plugin")
	t.assert_true(ResourceLoader.exists(target), "the script the plugin registers exists: %s" % target)
	var script = load(target)
	t.assert_true(script != null and script.can_instantiate(), "and it loads as a script")


## The engine logger's path, built the same way and for the same reason.
func test_the_error_logger_sits_beside_duckpanel() -> void:
	t.assert_true(
		not Duckpanel.LOGGER_PATH.contains("res://") and not Duckpanel.LOGGER_PATH.contains("/"),
		"the engine logger is named, never pathed: %s" % Duckpanel.LOGGER_PATH
	)
	var node = Duckpanel.new()
	var target: String = node._own_dir().path_join(Duckpanel.LOGGER_PATH)
	t.assert_true(FileAccess.file_exists(target), "the engine logger exists beside duckpanel.gd: %s" % target)
