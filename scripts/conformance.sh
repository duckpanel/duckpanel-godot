#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
contract=${DUCKPANEL_CONTRACT:-$(./scripts/contract.sh)}

# Expand the runner's per-scenario directory in the child, including on restart.
exec node "$contract/dist/cli.js" --adapter \
  'env HOME="$DUCKPANEL_CONFORMANCE_STATE_DIR" XDG_DATA_HOME="$DUCKPANEL_CONFORMANCE_STATE_DIR" godot --headless --no-header --path . --script res://conformance/adapter.gd'
