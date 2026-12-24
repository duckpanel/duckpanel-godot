# Changelog

## Unreleased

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
- Reset clears the error trail. Set `release` to override the project version.
- Error capture saves to disk before returning. Reports stay within 64 KiB by trimming text between characters and omitting shared properties when needed.
- Saved batches retry immediately on startup. The SDK adjusts out-of-range settings to the nearest limit and reports each drop once.
- Meets contract 1.0.
