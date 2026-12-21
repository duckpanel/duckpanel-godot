@tool
extends EditorPlugin
## Copying `addons/duckpanel` into a game and enabling this plugin registers the
## `Duckpanel` autoload, which is the only thing the game calls.

const AUTOLOAD := "Duckpanel"
## The autoload script's name, not its path: an install unpacks the add-on into
## `addons/<npm name>/`, so this file cannot assume the folder it sits in.
const SCRIPT := "duckpanel.gd"


func _enter_tree() -> void:
	add_autoload_singleton(AUTOLOAD, autoload_path(get_script().resource_path))


func _exit_tree() -> void:
	remove_autoload_singleton(AUTOLOAD)


## The autoload script beside this plugin, wherever the add-on was unpacked.
static func autoload_path(plugin_path: String) -> String:
	return plugin_path.get_base_dir().path_join(SCRIPT)
