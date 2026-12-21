# duckpanel-godot

**Before doing anything else, read `PREFERENCES.md` in the repo root if it exists.** It holds the local working rules and where plans and specs live. It is gitignored and never committed.

This MIT repository contains the duckpanel Godot SDK.

Use one branch per plan named `planN-<slug>` from `main`.
Write a failing test first, make it pass and commit once per task.
Run `./scripts/check.sh` locally before merging. There is no CI.
Open a PR into `main`. The owner merges after a demo.
