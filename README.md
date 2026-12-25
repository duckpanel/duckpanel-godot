# The duckpanel Godot SDK

Meets duckpanel contract 1.3 ([report](docs/conformance/contract-1.3.txt)). Requires **Godot 4.3 or newer**.

## Quick start

Install `@duckpanel/godot` from npm with [gpm](https://github.com/godot-package-manager).
Add this entry to the `packages` block in your project's `godot.package` file
and run `gpm update` from the project directory.

```text
packages: {
  "@duckpanel/godot": "0.1.0"
}
```

```bash
gpm update
```

The gpm CLI installs the add-on in `addons/@duckpanel/godot/`. The editor plugin
uses `addons/godot/`. A Godot Asset Store install is planned for later.

Enable **duckpanel** under **Project → Project Settings → Plugins** to add the
`Duckpanel` autoload. Call `init` once at startup with your project's ingest key.

```gdscript
func _ready() -> void:
    Duckpanel.init("<your ingest key>")
    Duckpanel.track("battle_start", {"level": 3})
```

This sends events to `Duckpanel.DEFAULT_ENDPOINT` (`https://ingest.duckpanel.io`).
To pass options, keep the second argument empty and put the options third.

```gdscript
Duckpanel.init(key, "", {
    "opt_out_by_default": false, # true waits for consent unless the player already chose
    "flush_at": 50,              # events per batch, 1..500
    "flush_interval_ms": 10_000, # …or this long after the first one queued
    "max_queued_events": 10_000, # queue plus unsent batches, oldest dropped first
    "app_version": "1.4.2",      # else ProjectSettings' application/config/version
    "capture_errors": true,      # the engine's own script errors too (Godot 4.5+)
})
```

## Self-hosting

Pass your base URL as the second argument, for example
`Duckpanel.init(key, "https://x.example/duckpanel/")`. To configure it from
the environment, read the variable in your game.

```gdscript
Duckpanel.init(key, OS.get_environment("DUCKPANEL_ENDPOINT"))
```

The SDK never reads the environment itself. An unset, empty or whitespace-only
value selects the hosted default.

Use an absolute HTTP or HTTPS URL without a query or fragment. The SDK removes
trailing slashes and keeps the path, so `https://x.example/duckpanel/` sends
batches to `https://x.example/duckpanel/v1/batch`.

An invalid explicit endpoint produces this warning:

```text
duckpanel: invalid endpoint; expected an http(s) base URL without query or fragment
```

The client stays uninitialised, ignores calls and sends nothing. It never falls
back to the hosted default on this error. Call `init` again with a valid URL
to start sending.

## Calls

The SDK batches events in pure GDScript, with no C# or native library.
If you use Mixpanel, initialise both at startup and track the same events in
both until you trust the numbers.

```gdscript
Duckpanel.track("battle_start", {"level": 3})       # an event; props are optional
Duckpanel.identify("player-123")                    # links this device to a user id
Duckpanel.set_user_properties({"level": 5, "coins": 40})
Duckpanel.set_user_properties_once({"first_seen": "2026-11-15"})
Duckpanel.increment_user_property("coins", 5)
Duckpanel.register({"build": "beta"})               # super props, on every later event
Duckpanel.flush()                                   # send what is queued now
Duckpanel.reset()                                   # logout: new anonymous id
Duckpanel.opt_out()                                 # the player turned analytics off
Duckpanel.opt_in()                                  # …and back on
Duckpanel.is_opted_out()                            # which of the two it is
Duckpanel.distinct_id()                             # what identifies this install
Duckpanel.capture_error("the save did not open", {"slot": 3})  # an error you caught
```

- `track` sits beside every Mixpanel call, with the same event name and props:
  `Mixpanel.track("battle_start", props)` then `Duckpanel.track("battle_start", props)`.
  Wrap both in your own helper if you have one.
- **Explicit props win over super props**, and both are sent with the automatic ones.
- `identify` is the same idea as Mixpanel's: until it is called, `distinct_id` is a random
  id stored on the device. After it, events carry your user id, and one `$identify` event
  links the anonymous id to it, so the install's earlier and later events count as **one
  person** — in Insights' uniques, in DAU/WAU/MAU, in funnels and in retention, and for the
  events already sent. With no `identify` call at all, every count is what it was. On
  logout, `reset()`.
- `set_user_properties` and friends send `$set`, `$set_once` and `$add` events, which add up
  to the player's profile: the dashboard's Users page shows the folded properties beside
  their first and last seen.
- Call `opt_out()` when the player turns analytics off. It clears queued events and unsent
  batches from memory and disk, along with error breadcrumbs and pending reports. The choice
  survives a restart and overrides `opt_out_by_default`. While opted out, the SDK silently
  drops events, error reports and profile changes. Nothing comes back when you call `opt_in()`.
  Call `identify()` and `register()` again if you tried them while opted out.

## Sessions and releases

The first event of each session carries `$session_start: true`. To include
`$release` and `$update_id` on every event, set either or both options at startup.
There is no default release.

```gdscript
Duckpanel.init(key, "", {"release": "1.2.0", "update_id": "patch-3"})
```

Every event includes `$environment` unless the environment is `production`.
Editor runs use `development` by default.

The SDK warns and drops these properties if you supply them yourself:
`$session_start`, `$groups`, `$referrer_host` and the five `$utm_*` properties
(`source`, `medium`, `campaign`, `term` and `content`).

## Groups

Use `Duckpanel.group(type, id, props)` to associate a player with an account.

```gdscript
Duckpanel.group("guild", "42")
Duckpanel.group("guild", "42", {"name": "Mallards"})
Duckpanel.group("guild", null)  # forget the guild
```

Use 1–40 characters from `a–z`, `0–9` and `_` for the type and a string of
1–255 characters for the id. The SDK remembers one id per type across launches,
up to five types. Every event includes the remembered ids by type in `$groups`
when there are any.

Passing a properties dictionary queues a `$group_set` event. The SDK refuses
`Duckpanel.track("$group_set")`. `Duckpanel.reset()` forgets all groups.
The SDK ignores `group()` calls while opted out.

## Custom timings

Start a timer before an operation and end it when the work finishes.

```gdscript
Duckpanel.time("load_level")
await load_level(3)
Duckpanel.time_end("load_level", {"level": 3})
```

`time_end` sends a `$timing` event with the elapsed milliseconds and any optional
properties. Starting the same name again restarts the timer. Opting out cancels all timers.

## Screens

Call `Duckpanel.screen("Inventory")` when a menu opens. The SDK adds a breadcrumb
and includes the current screen as `$screen_name` on every event, including error reports.

On Godot 4.5 and newer, scene changes set the screen automatically from the
scene file path or, for an unsaved scene, the root node name. For your own
menus, `Duckpanel.route_name("/players/123?tab=stats")` returns `"/players/*"`.
It strips the query and fragment and replaces ID-like path segments with `*`.

## Performance

Duckpanel automatically measures cold starts from engine startup to the first
frame, frame times and hangs. Warm starts measure time from resume to the next
frame on Android and iOS only. On Godot 4.5+, Duckpanel times scene changes
from the previous frame to the first frame of the new scene. Calling
`Duckpanel.screen()` manually does not record a load.

For starts and scene loads, a drawn frame ends at `RenderingServer.frame_post_draw`.
In headless games and on dedicated servers, Duckpanel uses the start of the
next process phase (the autoload's next `_process`).

A hang is a completed frame lasting at least `hang_threshold_ms` (default 500,
minimum 250). Duckpanel reports the duration without a stack at most once every
10 seconds. A freeze that never ends cannot be detected. Frame and hang counts
skip pauses, time out of focus, the first frame after resume and low-processor
mode. With a debugger attached, frames at or above the threshold are skipped
because a breakpoint looks like a hang.

Only requests made through `Duckpanel.request` contribute to network statistics.
Use your existing `HTTPRequest` node and keep its signal handlers and return code.

```gdscript
$HTTPRequest.request_completed.connect(_on_request_completed)
var result := Duckpanel.request($HTTPRequest, url)
```

The default endpoint name omits credentials, query and fragment and replaces
ID-like path segments with `*`. Headers and bodies are never recorded. To group
or exclude requests, pass a `network_name` callable to `init`. It receives
`(url, method, default_name)`. Return a non-empty string to name the endpoint,
`default_name` to keep it or `null` to skip the measurement.

`Duckpanel.init` accepts a
`performance` dictionary with `app_start`, `screen_load`, `hangs`, `frames` and
`network` switches (all default to `true`). It ignores `web_vitals` and unknown
switches. The separate `performance_sample_rate` option (0 to 1, default 1)
controls sampling for screen loads, frames and network calls. These options
leave custom timings unchanged.

## Lifetime of an event

An event can carry its own lifetime, either on `init` (everything the install sends) or as the
third argument to `track` (one event). It is any mix of `months`, `weeks` and `days`:

```gdscript
# everything this install sends, including $ events and errors
Duckpanel.init(key, "", {"ttl": {"months": 3}})

# one event
Duckpanel.track("location_ping", props, {"ttl": {"weeks": 2, "days": 3}})
```

- **A `ttl` deletes data on its own, even when the project has no retention setting.** A
  shorter lifetime set on the project, an event name or the event still wins: the shortest
  lifetime is the one that applies.
- **A `ttl` can only shorten.** When both `init` and `track` give one, the shorter is sent, so
  nothing an install sends outlives its init value.
- **It cannot be changed after sending.** The lifetime is fixed in the event when the server
  stores it.
- **Months are calendar months**, counted from the event's own time in UTC: an event on
  15 January with `{"months": 1}` expires on 15 February, and one on 31 January on the last
  day of February. The months come first, then the weeks and days. The SDK sends the result as
  whole days (`ttl_days` on the wire).
- Each part is a whole number from 0, at least one is given, and they must add up to 1 to 3650
  days. Anything else is ignored with one `push_warning` —
  `duckpanel: ttl must be { months, weeks, days } in whole numbers, adding up to 1 to 3650 days; ignored`
  — and the event is sent without one.
- `$identify` gets the `init` value only, never a `track` option. Every other `$` event and
  `$error` report gets the `init` value (they have no per-call option).

## Running beside an existing Mixpanel wrapper

Most games do not call Mixpanel at their call sites: they call one wrapper function that
builds the event and sends it. Forward from that function, so both tools see the same
events and the game keeps calling the wrapper it already has.

```gdscript
const MIXPANEL_ONLY := ["token", "$insert_id", "time", "distinct_id"]

# The one place the game's events are built, so both tools get the same name and props.
func track(event_name: String, props: Dictionary = {}) -> void:
    var merged := super_props.duplicate()   # Mixpanel adds super props itself, so
    merged.merge(props, true)               # hand them over as explicit props, the
                                            # game's own winning over them
    for field in MIXPANEL_ONLY:             # and drop what is Mixpanel's alone
        merged.erase(field)
    Mixpanel.track(event_name, merged)
    Duckpanel.track(event_name, merged)
```

- **Forward where events are built, not where they are called.** One or two functions in
  the wrapper build and send an event; the game's call sites stay untouched, so there is
  no second call to remember.
- **The same event name and the same props**, and super props passed explicitly: Mixpanel
  attaches its own, duckpanel attaches `register`ed ones plus its automatic props.
- **Leave out what is Mixpanel's.** `token` picks the Mixpanel project, and `$insert_id`,
  `time` and `distinct_id` are Mixpanel's own de-duplication and identity. duckpanel sets
  its own time and id, so passing them only adds noise to the event.
- **User properties map one to one**: `$set` → `set_user_properties`, `$set_once` →
  `set_user_properties_once`, and one `increment_user_property` per counter in `$add`,
  because duckpanel counts one counter per event.
- **`identify` once after `init`**, with the same user id you give Mixpanel's `identify`, so
  unique users can be compared across the two.
- **One consent check in front of both**, at the same place the wrapper already asks the
  player. When consent is withdrawn, `Duckpanel.opt_out()`; when it is given again,
  `opt_in()`.
- **The SDK's `push_warning`s are for the player's log, not for telemetry.** A refused
  event, a missing saved state: none of them becomes an event (with `attach_logs` they appear
  in the device log, like any other engine warning). Do not forward them into your
  error-reporting event, or the game reports its own warnings forever.

## What is automatic

- **Batching**: an event waits for 50 of them or 10 seconds, then goes as one gzipped
  request. Nothing to tune unless you want to.
- **Offline**: the queue lives in `user://duckpanel/<key>.json` (browser storage on the
  web) and survives a restart. Sends retry with exponential backoff, up to 5 minutes apart,
  each retry carrying the same batch id, so a batch the server already has is counted once.
  Over 10,000 queued events the oldest are dropped, and the next successful batch reports
  how many (`sdk.dropped`).
- **Lifecycle**: closing the window, going to the background and losing focus flush and
  save. On the web a hidden tab also fires `navigator.sendBeacon`, which is the only thing
  that gets an event out of a tab that is being closed.
- **Automatic props on every event**: `$platform`, `$os`, `$app_version`, `$screen`,
  `$locale` and `$session_id` (a session ends after 30 minutes without an event).
- **Bad events are refused at `track`**, with a `push_warning`, instead of being sent: one
  event over the server's limits (name over 255 characters, over 255 props, a value over
  8 KiB, nesting deeper than 3) would get its whole batch rejected, taking 49 good events
  with it.

## Errors

The game's errors go to the same project as its events, on the **Errors** page, one row per
bug: the stack with your own `res://` file and line, the events and screens the player left
before it, the devices, the releases, and a **Reports** count. Nothing to upload — GDScript
already names its own files and lines.

**What the game reports itself**, on every version from 4.3:

```gdscript
Duckpanel.capture_error("the save file did not open", {"slot": 3, "level": 12})
```

That is a **handled** report (`$handled: true`): the game carried on. The second argument is the
context that rides along. Use it where you already catch something the player can survive. A
context nested deeper than about 31 containers arrives as `null` past that depth.

**The engine's own script errors**, on **Godot 4.5 and newer**: a method on `null`, a bad cast,
an index past the end — each one becomes an unhandled report with `$error_type: ScriptError`,
the engine's message, and the file and line that failed, without a line of code from you. It is
`capture_errors` in `init` (on by default); turn it off and only what the game reports arrives.
Engine warnings and SDK failures do not create error reports.

`before_send` is the last look at every report, uncaught ones included — return it, edit it, or
`null` to drop it:

```gdscript
Duckpanel.init(key, "", {
    "before_send": func(report: Dictionary) -> Variant:
        return null if str(report.get("$error_message", "")).contains("paused") else report,
})
```

The SDK sends the error message exactly as the engine or game gives it, so to scrub it,
edit `report["$error_message"]` in `before_send` before returning the report.

**What 4.3 and 4.4 lose:** automatic capture (the engine has no `Logger` to hand its errors
over, and the SDK prints one line at startup saying so), the report's stack (there is no
`ScriptBacktrace` to read before 4.5, so `capture_error()` sends its message and `$context` and no
frames), and automatic scene breadcrumbs. The message and the
context still arrive.

**One Project Setting a release build needs.** An exported release build keeps no GDScript call
stacks unless **Project → Project Settings → Debug → GDScript → Always Track Call Stacks** is
ticked — it is off by default. Without it `capture_error()` sends no frames at all, and an
automatic script error keeps only the line that failed with nothing above it. In `project.godot`
that is:

```ini
[debug]

settings/gdscript/always_track_call_stacks=true
```

The SDK prints one line at startup when a **release** export starts with it off, so you find out
from the log rather than from a stack with no frames. The editor and a debug export are debug
builds: they keep their stacks whatever the setting says, so they never print it.

**Backtraces omit game variables.** A backtrace can read local, member and global
values; the SDK reads a frame's function, file and line only, and asks the engine for a backtrace
without variables. Console output and engine warnings are included only if you enable
[device logs](addons/duckpanel/README.md#device-logs). A game running
from the editor reports as `development`, an export as `production`, and the Errors page shows
`production` by default.

**Crashes of the engine itself.** The add-on reports script errors but does not report native
crashes of the engine. Godot prints crash details only in the editor and in debug exports.
Godot's official release export templates have no crash handler, so a crash in a release build
leaves nothing for the add-on to report.

### Symbol files

A Godot game has no symbol files to upload. Script errors already arrive with the file and
line, and Godot's stock export templates contain no symbols. No Godot report includes a
build ID to match it to a symbol file. The add-on ships no export plugin for symbols.

## Web export

Nothing extra. HTTP goes through the browser, `user://` is browser storage, and the
ingestion endpoint already answers CORS with `*`, so the preflight passes. Export and run:
the events arrive like they do on desktop.

## The numbers

Insights' **Table** view shows one row per event and group, its total over the range, and a
column per bucket. Buckets are your project's timezone, and `$`-prefixed events (the SDK's
own) never count. Unique users are counted per person: installs linked by `identify` count
once, and with no `identify` call every count is exactly what it was.

## Development

To test a local checkout in a game, copy the entire `addons/duckpanel` folder
into the game's `addons/` directory and enable the plugin as above.

Run `./scripts/check.sh` from the repository root with Godot 4.5 or newer.
The automatic error capture tests need the engine's `Logger`.

The full guide, including `beforeSend`, what is never sent and the MCP tools your coding agent
reads the issues with, is `docs/errors.md` §13 in the duckpanel repository.
