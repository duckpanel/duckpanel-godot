extends Logger
## A `Logger` that keeps every line the engine prints, so a test can count them. It exists
## because a print cannot be observed from inside a script any other way.
##
## In a script of its own, loaded on demand: `Logger` is 4.5+, and a test file that extended it
## would not even compile on 4.3 / 4.4.

var messages: Array[String] = []


func _log_message(message: String, _error: bool) -> void:
	messages.append(message)


## The lines that mention `text`, both of them when one was printed twice.
func count(text: String) -> int:
	return messages.filter(func(message: String) -> bool: return message.contains(text)).size()
