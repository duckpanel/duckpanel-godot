#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# The Godot SDK: its unit tests run headless through a Godot 4.5+ binary, because the
# automatic-capture tests install a real `Logger` to watch it. (The addon itself still runs on
# 4.3+, with automatic capture off.) A skipped run would be a silent hole in the only gate, so a
# missing binary fails here with the install commands instead of being passed over.
GODOT_BIN="${GODOT:-godot}"
if ! command -v "$GODOT_BIN" >/dev/null 2>&1; then
  cat >&2 <<'HINT'
check.sh: godot not found. Install Godot 4.5 or newer, either as `godot` on PATH or
pointing GODOT at it:
  Linux: the official 4.x linux.arm64 or linux.x86_64 build from
         github.com/godotengine/godot-builds, in ~/.local/bin (on PATH) as `godot`
  macOS: brew install --cask godot, then
         export GODOT=/Applications/Godot.app/Contents/MacOS/Godot
HINT
  exit 1
fi
"$GODOT_BIN" --headless --quiet --path . --import
GODOT_LOG="$(mktemp)"
trap 'rm -f "$GODOT_LOG"' EXIT
if ! "$GODOT_BIN" --headless --path . --script res://test/run.gd 2>&1 | tee "$GODOT_LOG"; then
  exit 1
fi
# A run that printed a SCRIPT ERROR is not a pass even when the runner exits 0; the rule is
# in scripts/godot-strays.awk, which the renamed-folder run below shares.
stray_errors="$(awk -f scripts/godot-strays.awk "$GODOT_LOG")" || {
  printf 'check.sh: the godot tests printed SCRIPT ERROR:\n%s\n' "$stray_errors" >&2
  exit 1
}

# And the same suite with the add-on's folder renamed: the shape the run above cannot prove, and
# the one gpm installs into (`addons/@duckpanel/godot` from the CLI, `addons/godot` from the
# editor plugin). A path in the add-on that names its own folder fails here and nowhere else.
./scripts/godot-renamed.sh

# The add-on is also the npm package `@duckpanel/godot`: gpm fetches it from npm and unpacks
# the tarball into a game's `addons/@duckpanel/godot`, so the tarball must carry the add-on and
# nothing else. A stray `test/`, `project.godot` or `.tgz` would land in the game's project, and
# a `.gd` without its `.gd.uid` would make Godot re-create one there. `package.json` is npm's own
# and always rides along. The other way round matters as much: a tarball missing a script is a
# plugin whose autoload does not load, and a `files` narrowed by accident still packs cleanly,
# so every script is required by name, and so are the package's own name and version — the CLI
# package is called `duckpanel`, one character of confusion away from the wrong thing published.
# No `npm ci` here: the package has no dependencies.
(cd addons/duckpanel && npm pack --dry-run --json) | node -e '
const chunks = []
process.stdin
  .on("data", (chunk) => chunks.push(chunk))
  .on("end", () => {
    const packs = JSON.parse(Buffer.concat(chunks).toString())
    const expected = JSON.parse(require("node:fs").readFileSync("addons/duckpanel/package.json", "utf8")).version
    const files = packs.flatMap((entry) => entry.files.map((file) => file.path))
    const present = new Set(files)
    const problems = []
    const scripts = [
      "plugin.gd",
      "duckpanel.gd",
      "client.gd",
      "summaries.gd",
      "errors.gd",
      "attachments.gd",
      "wire.gd",
      "version.gd",
      "error_logger.gd",
    ]
    if (packs[0]?.name !== "@duckpanel/godot") problems.push(`${packs[0]?.name}: not @duckpanel/godot, the add-on\u2019s npm name`)
    if (packs[0]?.version !== expected) problems.push(`${packs[0]?.version}: not ${expected}, the add-on\u2019s package.json version`)
    for (const file of files) {
      if (file === "package.json") continue
      if (!/^(?:plugin\.cfg|README\.md|LICENSE|CHANGELOG\.md|[a-z_]+\.gd(?:\.uid)?)$/.test(file)) {
        problems.push(`${file}: not one of the add-on\u2019s own files`)
      }
    }
    for (const file of ["README.md", "LICENSE", "CHANGELOG.md"]) {
      if (!present.has(file)) problems.push(`${file}: missing`)
    }
    if (!present.has("plugin.cfg")) problems.push("plugin.cfg: missing, so nothing would load")
    for (const file of scripts) {
      if (!present.has(file)) problems.push(`${file}: missing, so the add-on would not work`)
    }
    for (const file of files) {
      if (file.endsWith(".gd") && !present.has(`${file}.uid`)) problems.push(`${file}: its .gd.uid is missing`)
    }
    if (problems.length > 0) {
      console.error(`check.sh: the @duckpanel/godot tarball is wrong:\n${problems.join("\n")}`)
      process.exit(1)
    }
  })
'
./scripts/conformance.sh
