#!/usr/bin/env bash
# The add-on must work from whatever folder it lands in: gpm unpacks the npm package into
# `addons/@duckpanel/godot` and the editor plugin into `addons/godot`. So the suite is run here
# from a copy of this project whose add-on folder has been renamed. Only the tests' own
# `res://addons/duckpanel` paths are rewritten (one of them has no trailing slash); the add-on's
# files are left alone, which is the point: any path in them that names their own folder fails.
set -euo pipefail
cd "$(dirname "$0")/.."
GODOT_BIN="${GODOT:-godot}"
work="$(mktemp -d)"
log="$(mktemp)"
trap 'rm -rf "$work" "$log"' EXIT
cp -r ./. "$work"/
rm -rf "$work/.git" "$work/.godot"
mv "$work/addons/duckpanel" "$work/addons/duckpanel-x"
for file in "$work"/test/*.gd; do
  sed 's|res://addons/duckpanel|res://addons/duckpanel-x|g' "$file" >"$file.new"
  mv "$file.new" "$file"
done
run_with_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 300 "$@"
  else
    /usr/bin/perl -e 'alarm shift; exec @ARGV' 300 "$@"
  fi
}
run_with_timeout "$GODOT_BIN" --headless --quiet --path "$work" --import
status=0
run_with_timeout "$GODOT_BIN" --headless --path "$work" --script res://test/run.gd 2>&1 | tee "$log" ||
  status=$?
if [ "$status" -ne 0 ] || ! grep -qx '0 failure(s)' "$log"; then
  printf 'check.sh: the suite does not pass with the add-on in addons/duckpanel-x\n' >&2
  exit 1
fi
if ! awk -f scripts/godot-strays.awk "$log"; then
  printf 'check.sh: the renamed-folder run printed SCRIPT ERROR\n' >&2
  exit 1
fi
