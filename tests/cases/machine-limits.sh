#!/usr/bin/env bash
# Regression case: machine-limits
# Reading and validating machine.toml, doctor and status output, and the
# commands boss machine and boss machine set.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

SLOTS_PY="$ROOT/runtime/lib/boss_slots.py"
MFILE="$BOSS_MACHINE_FILE"

limits() { python3 "$SLOTS_PY" limits; }
# slots <args> -- the slot tool on the same host state as run_boss.
slots() { BOSS_STATE_DIR="$STATE" python3 "$SLOTS_PY" "$@"; }
hold_cmd() { exec env BOSS_STATE_DIR="$STATE" python3 "$SLOTS_PY" "$@"; }

# 0. Isolation: every machine path points into the test directory.
case "$MFILE:$HOME:$XDG_CONFIG_HOME:$XDG_STATE_HOME" in
  "$TMP"/*:"$TMP"/*:"$TMP"/*:"$TMP"/*) ok ;;
  *) bad "isolation: machine paths leave the test directory ($MFILE)" ;;
esac
check_eq "isolation: machine file is absent at the start" "absent" "$([ -e "$MFILE" ] && echo present || echo absent)"
# Without the explicit override the file is where the specification puts it,
# below the (test) home.
check_eq "default location" "$HOME/.config/openspec-boss/machine.toml" \
  "$(env -u BOSS_MACHINE_FILE -u XDG_CONFIG_HOME python3 "$SLOTS_PY" limits | jq -r '.file')"

# 1. Defaults without a file.
out="$(limits)"
check_eq "no file: status" "missing" "$(jq -r '.status' <<<"$out")"
check_eq "no file: defaults" "2 1 1" "$(jq -r '[.limits.workers, .limits.changes_per_project, .limits.test_runs] | join(" ")' <<<"$out")"
check_eq "no file: no error" "null" "$(jq -r '.error' <<<"$out")"
check_eq "no file: source default" "default" "$(jq -r '.sources.workers' <<<"$out")"

# 2. Valid values, also partial files and comments.
mkdir -p "$(dirname "$MFILE")"
printf '# operator notes\nworkers = 4\nchanges_per_project = 2\ntest_runs = 1\n' >"$MFILE"
out="$(limits)"
check_eq "valid: status" "ok" "$(jq -r '.status' <<<"$out")"
check_eq "valid: values" "4 2 1" "$(jq -r '[.limits.workers, .limits.changes_per_project, .limits.test_runs] | join(" ")' <<<"$out")"
printf 'workers = 3\n' >"$MFILE"
out="$(limits)"
check_eq "partial: file value" "3" "$(jq -r '.limits.workers' <<<"$out")"
check_eq "partial: default for the rest" "1" "$(jq -r '.limits.changes_per_project' <<<"$out")"
check_eq "partial: sources" "file default" "$(jq -r '[.sources.workers, .sources.changes_per_project] | join(" ")' <<<"$out")"

# 3. Invalid files: defaults for everything, a named error, no crash.
check_invalid() {
  local name="$1" content="$2" needle="$3" out
  printf '%s\n' "$content" >"$MFILE"
  out="$(limits)"
  check_eq "invalid $name: status" "invalid" "$(jq -r '.status' <<<"$out")"
  check_eq "invalid $name: error code" "invalid_machine_config" "$(jq -r '.error.code' <<<"$out")"
  check_contains "invalid $name: error names the problem" "$needle" "$(jq -r '.error.message' <<<"$out")"
  check_eq "invalid $name: defaults apply" "2 1 1" "$(jq -r '[.limits.workers, .limits.changes_per_project, .limits.test_runs] | join(" ")' <<<"$out")"
}
check_invalid zero 'workers = 0' 'workers must be a positive integer'
check_invalid negative $'workers = 4\ntest_runs = -1' 'test_runs must be a positive integer'
check_invalid text 'workers = "many"' 'workers must be a positive integer'
check_invalid float 'workers = 2.5' 'workers must be a positive integer'
check_invalid boolean 'workers = true' 'workers must be a positive integer'
check_invalid syntax 'workers = = 3' 'cannot read'
check_invalid unknown-key 'parallel = 3' "unknown key 'parallel'"
check_invalid runners $'workers = 2\n[runners.codex]\ncommand = "codex"' "unknown key 'runners'"
check_invalid roles 'roles = "x"' "belong in the project boss.toml"
check_eq "invalid: the file was left alone" "roles = \"x\"" "$(cat "$MFILE")"

# 4. Doctor and status name the error and the work goes on.
new_stub_state machine
P_M="$TMP/proj-machine"
make_project "$P_M"
printf 'workers = 0\n' >"$MFILE"
doctor="$(run_boss doctor --project "$P_M" --json 2>/dev/null || true)"
check_eq "doctor: warns on invalid limits" "warn" "$(jq -r '.checks[] | select(.id == "machine_limits") | .status' <<<"$doctor")"
check_contains "doctor: names the error" "workers must be a positive integer" "$(jq -r '.checks[] | select(.id == "machine_limits") | .hint' <<<"$doctor")"
check_contains "doctor: says defaults apply" "default limits apply" "$(jq -r '.checks[] | select(.id == "machine_limits") | .hint' <<<"$doctor")"
st="$(run_boss status --project "$P_M" --json)"
check_eq "status: machine error code" "invalid_machine_config" "$(jq -r '.machine.error.code' <<<"$st")"
check_eq "status: machine defaults" "2" "$(jq -r '.machine.limits.workers' <<<"$st")"
check_contains "status text: names the error" "machine limits: " "$(run_boss status --project "$P_M")"
rm -f "$MFILE"
doctor="$(run_boss doctor --project "$P_M" --json 2>/dev/null || true)"
check_eq "doctor: ok without a file" "ok" "$(jq -r '.checks[] | select(.id == "machine_limits") | .status' <<<"$doctor")"
check_contains "doctor: says no file" "no machine file" "$(jq -r '.checks[] | select(.id == "machine_limits") | .hint' <<<"$doctor")"
printf 'workers = 6\n' >"$MFILE"
doctor="$(run_boss doctor --project "$P_M" --json 2>/dev/null || true)"
check_contains "doctor: shows limits and file" "workers 6" "$(jq -r '.checks[] | select(.id == "machine_limits") | .hint' <<<"$doctor")"
check_contains "doctor: shows where they come from" "$MFILE" "$(jq -r '.checks[] | select(.id == "machine_limits") | .hint' <<<"$doctor")"
rm -f "$MFILE"

# 5. boss machine (no project needed).
out="$(cd "$TMP" && run_boss machine --json)"
check_eq "machine: json defaults" "2 1 1" "$(jq -r '[.machine.limits.workers, .machine.limits.changes_per_project, .machine.limits.test_runs] | join(" ")' <<<"$out")"
check_eq "machine: nothing running" "0" "$(jq -r '.slots.worker.used' <<<"$out")"
text="$(cd "$TMP" && run_boss machine)"
check_contains "machine text: workers" "workers: 2 (default), 0 running, 0 waiting" "$text"
check_contains "machine text: changes" "changes per project: 1 (default)" "$text"
check_contains "machine text: test runs" "test runs: 1 (default), 0 running, 0 waiting" "$text"

# 6. boss machine set.
out="$(cd "$TMP" && run_boss machine set workers 4 --json)"
check_eq "set: new limit shown" "4" "$(jq -r '.machine.limits.workers' <<<"$out")"
check_eq "set: file written" "workers = 4" "$(cat "$MFILE")"
out="$(cd "$TMP" && run_boss machine set changes_per_project=2 test_runs=1 --json)"
check_eq "set: several keys" "4 2 1" "$(jq -r '[.machine.limits.workers, .machine.limits.changes_per_project, .machine.limits.test_runs] | join(" ")' <<<"$out")"
check_contains "set: text shows the file source" "workers: 4 (file)" "$(cd "$TMP" && run_boss machine)"
printf '# mine\nworkers = 4   \n# keep\n' >"$MFILE"
(cd "$TMP" && run_boss machine set workers 3 >/dev/null)
check_eq "set: comments of the operator stay" $'# mine\nworkers = 3\n# keep' "$(cat "$MFILE")"
check_contains "set: zero rejected" "positive integer" "$(cd "$TMP" && run_boss_fail machine set workers 0)"
check_contains "set: text rejected" "positive integer" "$(cd "$TMP" && run_boss_fail machine set workers many)"
check_contains "set: unknown limit rejected" "unknown limit" "$(cd "$TMP" && run_boss_fail machine set runners 2)"
check_contains "set: missing value rejected" "usage: boss machine set" "$(cd "$TMP" && run_boss_fail machine set workers)"
check_eq "set: rejected values change nothing" $'# mine\nworkers = 3\n# keep' "$(cat "$MFILE")"
printf 'runners = 1\n' >"$MFILE"
check_contains "set: an invalid file is not overwritten" "unknown key" "$(cd "$TMP" && run_boss_fail machine set workers 2)"
check_eq "set: invalid file untouched" "runners = 1" "$(cat "$MFILE")"
rm -f "$MFILE"

# 7. Raising and lowering during a run: the limit applies to the next start.
printf 'workers = 1\n' >"$MFILE"
hold_cmd hold --type worker --project "$P_M" --label first --wait 0 --ready "$TMP/h1.ready" &
h1=$!
wait_for_bg "limit 1: first holder ready" '[ -s "$TMP/h1.ready" ]' "$h1"
check_eq "limit 1: first holder acquired" "acquired" "$(jq -r .status "$TMP/h1.ready")"
hold_cmd hold --type worker --project "$P_M" --label second --wait 0 --ready "$TMP/h2.ready" &
h2=$!
wait_for_bg "limit 1: second answer" '[ -s "$TMP/h2.ready" ]' "$h2"
check_eq "limit 1: second is refused" "busy" "$(jq -r .status "$TMP/h2.ready")"
(cd "$TMP" && run_boss machine set workers 2 >/dev/null)
hold_cmd hold --type worker --project "$P_M" --label third --wait 0 --ready "$TMP/h3.ready" &
h3=$!
wait_for_bg "raised: third answer" '[ -s "$TMP/h3.ready" ]' "$h3"
check_eq "raised: applies without a restart" "acquired" "$(jq -r .status "$TMP/h3.ready")"
check_eq "machine shows usage" "2" "$(cd "$TMP" && run_boss machine --json | jq -r '.slots.worker.used')"
# Lowering below the usage stops nothing and only delays new starts.
(cd "$TMP" && run_boss machine set workers 1 >/dev/null)
check_eq "lowered: usage above the limit is shown" "2" "$(cd "$TMP" && run_boss machine --json | jq -r '.slots.worker.used')"
kill -0 "$h1" 2>/dev/null && ok || bad "lowered: first holder was stopped"
kill -0 "$h3" 2>/dev/null && ok || bad "lowered: third holder was stopped"
hold_cmd hold --type worker --project "$P_M" --label fourth --wait 0 --ready "$TMP/h4.ready" &
h4=$!
wait_for_bg "lowered: fourth answer" '[ -s "$TMP/h4.ready" ]' "$h4"
check_eq "lowered: new start waits" "busy" "$(jq -r .status "$TMP/h4.ready")"
kill "$h1"; wait "$h1" 2>/dev/null || true
hold_cmd hold --type worker --project "$P_M" --label fifth --wait 0 --ready "$TMP/h5.ready" &
h5=$!
wait_for_bg "lowered: fifth answer" '[ -s "$TMP/h5.ready" ]' "$h5"
check_eq "lowered: one running is still the limit" "busy" "$(jq -r .status "$TMP/h5.ready")"
kill "$h3"; wait "$h3" 2>/dev/null || true
hold_cmd hold --type worker --project "$P_M" --label sixth --wait 0 --ready "$TMP/h6.ready" &
h6=$!
wait_for_bg "lowered: sixth answer" '[ -s "$TMP/h6.ready" ]' "$h6"
check_eq "lowered: starts again below the limit" "acquired" "$(jq -r .status "$TMP/h6.ready")"
kill "$h6"; wait "$h6" 2>/dev/null || true
wait 2>/dev/null || true

# 8. The real home stays untouched: everything above ran below the test dir.
check_eq "slots written below the test state" "yes" "$([ -d "$STATE/slots/worker" ] && echo yes || echo no)"
check_eq "nothing written below the real default state" "no" "$([ -d "$XDG_STATE_HOME/openspec-boss/slots" ] && echo yes || echo no)"

finish_case
