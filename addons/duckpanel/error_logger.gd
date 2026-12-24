extends Logger
## Engine output for device logs and script error reports (4.5+, §7.1).
##
## `OS.add_logger` calls this on whichever thread raised the error, so nothing here builds a
## report: `errors.gd` keeps the raw pieces and the main thread builds them on its next tick
## (Review Focus 3). Only `ERROR_TYPE_SCRIPT` becomes a report.
##
## Loaded by name from `duckpanel.gd`, and only on 4.5+: `Logger` does not exist on 4.3 / 4.4,
## so a `preload` of this file would break the SDK there.

var _errors
var _attachments


func _init(errors, attachments) -> void:
	_errors = errors
	_attachments = attachments


func _log_message(message: String, _error: bool) -> void:
	if _attachments != null:
		_attachments.add_output(message)


func _log_error(function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, script_backtraces: Array[ScriptBacktrace]) -> void:
	if _attachments != null:
		_attachments.add_engine_error(function, file, line, code, rationale, error_type)
	if _errors == null or error_type != ERROR_TYPE_SCRIPT:
		return
	_errors.note_engine_error(function, file, line, code, rationale, script_backtraces)
