# @duckpanel/godot

Meets duckpanel contract 1.3 ([report](https://github.com/duckpanel/duckpanel-godot/blob/main/docs/conformance/contract-1.3.txt)). Requires **Godot 4.3 or newer**.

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
Duckpanel.init(key, "", {"flush_at": 10})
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

See [Self-hosting](https://github.com/duckpanel/duckpanel-godot#self-hosting)
for path prefixes and how invalid URLs stop sending.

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

## Screenshots

Screenshots are off by default. Set `attach_screenshot: true` to capture them
and enable screenshots in your project's server settings. Duckpanel uploads
a screenshot only if the server asks for it in its response to the report.

```gdscript
Duckpanel.init(key, "", {
    "attach_screenshot": true,
    "no_screenshot_on": ["Login", "Checkout*"],
})
```

By default only unhandled or fatal errors qualify. Set `attach_on: "all"` to include
handled errors. Duckpanel captures the last drawn frame on the next SDK tick
after an engine error (up to 250 ms later), so the frame may have changed.
For `capture_error` it captures immediately. Capture attempts are limited to
one every 2 seconds and disabled in headless games and on dedicated servers.

To block screenshots on one screen, add any node to `duckpanel_no_screenshot`
in **Node → Groups** or call `add_to_group(Duckpanel.NO_SCREENSHOT_GROUP)`.
This blocks capture while the node is shown (for non-CanvasItem nodes, while
in the tree). Alternatively, `no_screenshot_on` matches whole screen names,
case-sensitive, with `*` matching zero or more characters. With a nonempty
list, no screenshot is taken while no screen is known. An invalid list disables all capture.

Duckpanel blacks out every `LineEdit` and `TextEdit` and nodes in
`duckpanel_mask` (`Duckpanel.MASK_GROUP`). **Nothing else is hidden.**
If a region cannot be mapped, for example a marked `Node3D` without a
rectangle or a field inside a `SubViewport`, Duckpanel skips the screenshot.
**Setting `mask: false` disables all masking and exposes text fields.**

An optional `before_attachment(info) -> bool` callback must return exactly
`true` to keep the attachment. After `before_send`, it receives a dictionary
with `kind` (`"screenshot"` or `"log"`), `screen_name` (or `null`), `error_type`, `handled`
and `fatal`. A `before_attachment` that is set but is not a Callable drops
every attachment.

JPEGs are limited to 1,280 pixels on the longest side and 300 KiB each.
Duckpanel holds up to 10 attachments (5 MiB total) in memory only, for up to
24 hours and 5 upload attempts. Restarting loses them. `opt_out` and `reset`
delete them.

## Device logs

Device logs are off by default. Set `attach_logs: true` in `init` and enable
device logs in your project's server settings. Duckpanel uploads a log only
when the server asks for it. Logs need Godot 4.5 or newer. On 4.3 and 4.4
the SDK warns once and records no logs.

The log includes the game's own text from `print`, `print_rich` and `printerr`,
plus the engine's errors and warnings. **The SDK sends the text of these lines unredacted**
(it only removes colour codes and applies the limits below).
If your game prints personal data or secrets, it sends them too. The SDK
does no scrubbing. The server scrubs what looks like a secret on upload.

Only output after `init` counts. Duckpanel keeps the last 500 lines, up to
2 KiB per line and 256 KiB in all before gzip compression. It records nothing
while opted out. Logs and screenshots share the same memory limit of 10
attachments and 5 MiB total. `opt_out` and `reset` clear both the recorded
lines and all held attachments.

As with screenshots, only unhandled or fatal errors qualify by default.
Set `attach_on: "all"` to include handled errors. The 2-second limit,
per-screen rules and masking do not apply to logs.

For a log, `before_attachment` receives `kind: "log"` and a `lines` array
along with the report details above. You can edit or replace `info.lines`.
Return exactly `true` to keep the log.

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
After cancelling a request made through `Duckpanel.request`, use `Duckpanel.request`
for the next request on that node too, or it may be measured as the cancelled one.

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

An event can carry its own lifetime — any mix of `months`, `weeks` and `days` — on `init`
(everything the install sends) or as the third argument to `track` (one event):

```gdscript
Duckpanel.init(key, "", {"ttl": {"months": 3}})                      # everything this install sends
Duckpanel.track("location_ping", props, {"ttl": {"weeks": 2, "days": 3}})  # one event
```

- **A `ttl` deletes data on its own, even when the project has no retention setting.** A
  shorter lifetime set on the project, an event name or the event still wins.
- **A `ttl` can only shorten.** When both `init` and `track` give one, the shorter is sent.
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
- `$identify`, every other `$` event and `$error` report get the `init` value only (they have
  no per-call option).

See the [SDK guide](https://github.com/duckpanel/duckpanel-godot#calls)
for calls, `init` options, error capture and what gets sent.
