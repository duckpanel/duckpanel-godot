# Changelog

## Unreleased

- Every event includes `$release` and `$update_id` when you set the corresponding `release` and `update_id` options in `init`.
- Error reports no longer use the project version as the default `$release`. Existing issues keep their recorded releases. Without `release`, new reports omit `$release` and the server falls back to `$app_version`. An issue’s release list therefore shows the same project version going forward unless you set `app_version` differently.
- Every event includes `$environment` outside production (editor runs default to `development`), the current screen as `$screen_name` when known and remembered account ids as `$groups` when set.
- The first event of each session carries `$session_start: true`.
- `Duckpanel.group(type, id, props)` remembers one account id per type across launches, up to five types. Types use 1–40 characters from `a–z`, `0–9` and `_`. Ids are strings of 1–255 characters. A null id forgets that type. Passing a properties dictionary queues `$group_set`. Reset forgets all groups and the SDK ignores group calls while opted out.
- The SDK warns and drops game-supplied `$session_start`, `$groups`, `$referrer_host` and `$utm_*` properties (source, medium, campaign, term and content). It refuses `track("$group_set")`.
- The SDK starts trimming error reports about 9 KiB earlier to leave room for account ids.

- The README says that crashes of the engine itself are not reported.
- The README explains how to scrub error messages in `before_send` and why Godot games have no symbol files to upload.
- Set `attach_logs: true` to attach up to 500 recent lines of game and engine output to error reports (Godot 4.5+).
- Opt in to error screenshots with `attach_screenshot`. Text fields are masked by default.
- Fix network statistics dropping unrelated URLs that share a prefix with the Duckpanel endpoint.
- Measure custom operations with `Duckpanel.time` and `Duckpanel.time_end`.
- Set the current screen with `Duckpanel.screen` or let scene changes set it on Godot 4.5+. Use `Duckpanel.route_name` to normalise paths.
- Error reports include `$screen_name` when set and `$mechanism: "exception"`. Stack frames omit line numbers below 1.
- `track` refuses reserved names `$error`, `$timing`, `$app_start`, `$screen_load`, `$web_vitals`, `$hang`, `$frame_stats` and `$network_stats`.
- `init` accepts `performance` and `performance_sample_rate`.
- Automatically measure app starts, scene loads, frame times and hangs. Set the hang threshold with `hang_threshold_ms`.
- Measure HTTP calls with `Duckpanel.request` and use `network_name` to group or exclude them.

## 0.1.0 (2026-12-21)

- Meets contract 1.2. Omit `endpoint` to use `https://ingest.duckpanel.io`, also available as `DEFAULT_ENDPOINT`.
- If you supply an invalid endpoint, the SDK warns and stays uninitialised. It sends no events.
- The npm package now includes the MIT licence and changelog alongside the README, with updated registry metadata.

## @duckpanel/godot 0.0.3

- Set `ttl` at startup or on a single event to shorten its lifetime.
- Events now use lowercase operating system names, separate version numbers and locales like `en-GB`. Older events keep their original values.
- The SDK checks nesting against the server limit and reserves `$error` for error reports.
- Reset clears the error trail.
- Error capture saves to disk before returning. Reports stay within 64 KiB by trimming text between characters and omitting shared properties when needed.
- Saved batches retry immediately on startup. The SDK adjusts out-of-range settings to the nearest limit and reports each drop once.
- Meets contract 1.0.
