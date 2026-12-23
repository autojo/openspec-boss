# Vendored runtime

The files in `bin/` and `lib/` are the boss runtime this repository ships.

- Source: `openspec-boss` (the standalone boss runtime)
- Snapshot commit: `279ca8e58915e0e96f727b918f16e5cbec9e27ea` (2026-10-14)
- Vendored: 2026-10-17
- Runtime version: see `BOSS_VERSION` in `bin/boss-lib.sh` (`boss --version`)

The runtime is licensed under the MIT license; see `LICENSE` in this directory.

## Current shape

The 2.0.0 rewrite replaced the multi-transport/multi-worktree runtime with one
serial autonomous loop and native Herdr worker tabs; 2.1.0 adds read-only
subscription quota monitoring:

- `bin/boss` is the dispatcher; command modules are `boss-apply.sh`,
  `boss-status.sh`, `boss-review.sh`, `boss-run.sh`, `boss-test.sh`,
  `boss-doctor.sh` and `boss-model.sh`, over shared helpers in `boss-lib.sh`.
- `lib/boss_model.py` reads Claude/Codex session records and the OpenCode API;
  `lib/boss_state.py` reads and edits the project queue and goal;
  `lib/boss_quota.py` reads Claude/Codex subscription quota sources read-only
  and evaluates stop thresholds.
- Project configuration is the gitignored `<project>/boss.toml`; there is no
  global configuration file or project registry.
- Project state is `<project>/.boss/` (`state.json`, `journal.md`, `run.lock`).
- Commands: `init`, `config-json`, `run`, `stop`, `resume`, `status`, `queue`,
  `goal`, `journal`, `dispatch`, `plan`, `session`, `review`, `test`,
  `run-locked`, `doctor`, `model` and `skills`.
- `run_with_deadline` keeps test timeouts portable on macOS. The shared suite
  lock serialises `boss test` and `boss run-locked`.

## Updating

1. Diff the new snapshot against `bin/` and carry the local changes above.
2. Run `./tests/run.sh` - the suite covers the local behaviour.
3. Run `./scripts/runtime-manifest.sh --write` and commit the new
   `MANIFEST.sha256` together with the code.
4. Bump `BOSS_VERSION` when the change is user-visible.
