extends Logger
## A `Logger` that keeps every `push_warning` the SDK raised, so a test can count them.
##
## In a script of its own, loaded on demand: `Logger` is 4.5+, and a test file that extended it
## would not even compile on 4.3 / 4.4.

var warnings: Array[String] = []


## The engine reports `push_warning` through `_log_error`, with the text as `code`.
func _log_error(function, _file, _line, code, rationale, _editor_notify, _error_type, _script_backtraces) -> void:
	if function == "push_warning":
		warnings.append(code if not code.is_empty() else rationale)


## The warnings that mention `text`.
func count(text: String) -> int:
	return warnings.filter(func(warning: String) -> bool: return warning.contains(text)).size()
