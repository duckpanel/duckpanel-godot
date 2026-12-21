# Changelog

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
