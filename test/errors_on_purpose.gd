extends RefCounted
## The errors the tests raise on purpose, all in one file.
##
## The SDK turns a real script error into a report, so a test has to raise one, and the engine
## prints a `SCRIPT ERROR` line for each. `check.sh` allows exactly the lines whose location is
## this file and fails on any other, so every deliberate error lives here and nowhere else.

## The line `boom` errors on, recorded as it runs, so a test can assert the real line.
static var boom_line := 0

## A member variable in scope when the error happens: no report may carry its value.
var member_secret := "m3mber"

## How often `keep_or_fail` was asked: `before_send` in the re-entry test.
var calls := 0


## A script error: a method call on nothing, which the engine logs as ERROR_TYPE_SCRIPT.
func boom() -> void:
	var nothing = null
	# The statement right before the error: `get_stack` names its own line.
	boom_line = int(get_stack()[0]["line"]) + 1
	nothing.boom()


## The same error with a local and a member variable in scope: a backtrace read without its
## variables is what keeps their values out of the report (§7.4).
func with_a_secret() -> void:
	var secret := "s3cret"
	var nothing = null
	nothing.boom_with(secret, member_secret)


## `before_send` in the re-entry test: it keeps the report, and on the second report it raises
## an error *inside* the SDK's own capture path, which must be swallowed, not reported.
func keep_or_fail(report: Dictionary) -> Variant:
	calls += 1
	if calls == 2:
		var nothing = null
		nothing.boom()
	return report
