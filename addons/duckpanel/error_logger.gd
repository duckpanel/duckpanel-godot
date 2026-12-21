extends Logger
## The engine's own errors, as reports (4.5+, §7.1).
##
## `OS.add_logger` calls this on whichever thread raised the error, so nothing here builds a
## report: `errors.gd` keeps the raw pieces and the main thread builds them on its next tick
## (Review Focus 3). Engine warnings and printed lines are not errors and are ignored: only
## `ERROR_TYPE_SCRIPT` becomes a report.
##
## Loaded by name from `duckpanel.gd`, and only on 4.5+: `Logger` does not exist on 4.3 / 4.4,
## so a `preload` of this file would break the SDK there.

var _errors


func _init(errors) -> void:
	_errors = errors


func _log_error(function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, script_backtraces: Array[ScriptBacktrace]) -> void:
	if error_type != ERROR_TYPE_SCRIPT:
		return
	_errors.note_engine_error(function, file, line, code, rationale, script_backtraces)
