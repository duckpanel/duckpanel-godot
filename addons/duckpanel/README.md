# @duckpanel/godot

Meets duckpanel contract 1.2. Requires **Godot 4.3 or newer**.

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
