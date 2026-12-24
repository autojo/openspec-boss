#!/usr/bin/env bash
# Regression case: parallel-state
# The optional [parallel] table of boss.toml and lane state.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

P="$TMP/proj"
mkdir -p "$P"
make_project "$P"

# 1. [parallel] in boss.toml.
Q="$TMP/proj2"
mkdir -p "$Q"
make_project "$Q"
cp "$Q/boss.toml" "$TMP/base.toml"
cat "$TMP/base.toml" >"$Q/boss.toml"
printf '\n[parallel]\nmax_changes = 2\nsetup = "npm ci"\nworktree_dir = "wt"\n' >>"$Q/boss.toml"
check_eq "valid parallel" "2" "$(run_boss config-json --project "$Q" 2>/dev/null | jq -r '.parallel.max_changes')"
check_eq "no parallel table by default" "null" "$(cp "$TMP/base.toml" "$Q/boss.toml"; run_boss config-json --project "$Q" 2>/dev/null | jq -c '.parallel')"
for bad_toml in 'max_changes = 0' 'max_changes = "2"' 'max_changes = 1.5' 'setup = ""' 'worktree_dir = 3' 'colour = 1'; do
  { cat "$TMP/base.toml"; printf '\n[parallel]\n%s\n' "$bad_toml"; } >"$Q/boss.toml"
  out="$(run_boss config-json --project "$Q" 2>&1 || true)"
  check_contains "invalid [$bad_toml]" "invalid_parallel_config" "$out"
done
# 2. The number of changes: the machine limit, lowered by max_changes.
mkdir -p "$(dirname "$BOSS_MACHINE_FILE")"
limit_for() { env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-machine.sh"; parallel_max_changes "$2"' _ "$ROOT" "$Q"; }
printf 'changes_per_project = 3\n' >"$BOSS_MACHINE_FILE"
cp "$TMP/base.toml" "$Q/boss.toml"
check_eq "no max_changes: machine limit" "3" "$(limit_for)"
{ cat "$TMP/base.toml"; printf '\n[parallel]\nmax_changes = 2\n'; } >"$Q/boss.toml"
check_eq "max_changes lowers" "2" "$(limit_for)"
{ cat "$TMP/base.toml"; printf '\n[parallel]\nmax_changes = 9\n'; } >"$Q/boss.toml"
check_eq "max_changes above the machine limit" "3" "$(limit_for)"

rm -f "$BOSS_MACHINE_FILE"

# 3. State files of every phase from before the update continue unchanged: no
# lane, no conversion, the same status fields, and a serial change finishes
# in the checkout.
for phase in explore apply test review archive; do
  new_stub_state "old-$phase"
  O="$TMP/proj-old-$phase"
  make_project "$O"
  OBASE="$(git -C "$O" branch --show-current)"
  seed_change "$O" alpha
  git -C "$O" checkout -q -b boss/alpha
  mkdir -p "$O/.boss"
  jq -nc --arg ph "$phase" --arg base "$OBASE" '{
    version: 1, active_change: "alpha", phase: $ph, branch: "boss/alpha", base_branch: $base,
    status: "running", paused: false, apply_fix_rounds: 0, worker: null,
    active: {change: "alpha", phase: $ph, branch: "boss/alpha", base_branch: $base, owned_paths: [], owned_fingerprints: {}}}' >"$O/.boss/state.json"
  before="$(cksum <"$O/.boss/state.json")"
  st="$(run_boss status --project "$O" --json)"
  check_eq "$phase: status phase" "$phase" "$(jq -r .phase <<<"$st")"
  check_eq "$phase: status active change" "alpha" "$(jq -r .active_change <<<"$st")"
  check_eq "$phase: status has no lane fields" "false" "$(jq 'has("lanes") or has("active_changes") or has("parallel") or has("lane")' <<<"$st")"
  check_eq "$phase: status leaves the state file" "$before" "$(cksum <"$O/.boss/state.json")"
  check_eq "$phase: no lane directory" "absent" "$([ -e "$O/.boss/changes" ] && echo present || echo absent)"
done
printf -- '- [ ] alpha — active\n' >"$O/openspec/queue.md"
out="$(run_boss run --project "$O" --once --json)"
check_eq "archive phase: finishes in the checkout" "finished" "$(jq -r .outcome <<<"$out")"
check_eq "archive phase: merged into the base" "1" "$(git -C "$O" ls-tree -r --name-only "$OBASE" | grep -c 'archive/.*-alpha/proposal.md')"
check_eq "archive phase: no worktree and no lane" "1 absent" "$(git -C "$O" worktree list | wc -l | tr -d ' ') $([ -e "$O/.boss/changes" ] && echo present || echo absent)"
finish_case
