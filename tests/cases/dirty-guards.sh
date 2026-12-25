#!/usr/bin/env bash
# Regression case: dirty-guards
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 11d. Dirty checkout guard: unrelated uncommitted work is not swept into a
# change commit and is not discarded.
new_stub_state dirty
P_DIRTY="$TMP/proj-dirty"
make_project "$P_DIRTY"
printf 'original\n' >"$P_DIRTY/notes.txt"
git -C "$P_DIRTY" add notes.txt
git -C "$P_DIRTY" commit -qm "add notes"
printf 'operator edit\n' >"$P_DIRTY/notes.txt"
printf -- '- [ ] dirty-one — pending\n' >"$P_DIRTY/openspec/queue.md"
out="$(run_boss run --project "$P_DIRTY" --once --json)"
check_eq "dirty: outcome dirty_workspace" "dirty_workspace" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "dirty: paused" "true" "$(printf '%s' "$out" | jq -r '.paused')"
check_eq "dirty: no active change" "null" "$(printf '%s' "$out" | jq -r '.active_change // "null"')"
check_eq "dirty: nothing archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_contains "dirty: operator edit preserved" "operator edit" "$(cat "$P_DIRTY/notes.txt")"
check_eq "dirty: no change branch" "0" "$(git -C "$P_DIRTY" branch --format='%(refname:short)' | grep -c '^boss/' || true)"
err="$(run_boss_fail dispatch dirty-one --project "$P_DIRTY")"; rc=$?
check_eq "dirty: dispatch refused" "1" "$rc"
check_contains "dirty: dispatch token" "dirty_workspace" "$err"

# 11e. Dirty guard before a second new change branch.
new_stub_state dirty-second
P_D2="$TMP/proj-dirty-second"
make_project "$P_D2"
printf -- '- [ ] two-a — pending\n- [ ] two-b — pending\n' >"$P_D2/openspec/queue.md"
out="$(run_boss run --project "$P_D2" --max-changes 1 --json)"
check_eq "dirty second: first archived" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
printf 'mid-run edit\n' >"$P_D2/operator-midrun.txt"
out="$(run_boss run --project "$P_D2" --once --json)"
check_eq "dirty second: guard outcome" "dirty_workspace" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "dirty second: nothing archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "dirty second: active stays null" "null" "$(printf '%s' "$out" | jq -r '.active_change // "null"')"
check_contains "dirty second: operator file kept" "mid-run edit" "$(cat "$P_D2/operator-midrun.txt")"
check_eq "dirty second: no second branch" "0" "$(git -C "$P_D2" branch --format='%(refname:short)' | grep -c '^boss/two-b$' || true)"
check_contains "dirty second: second item still pending" "two-b" "$(cat "$P_D2/openspec/queue.md")"

# 11f. Resumed active change allows its own recorded work but rejects unrelated
# operator edits.
new_stub_state resumed-dirty
P_RESUME="$TMP/proj-resumed-dirty"
make_project "$P_RESUME"
sed -i 's|^command = .*|command = "sleep 3; echo 2 passed, 0 failed"|' "$P_RESUME/boss.toml"
printf 'base\n' >"$P_RESUME/src.txt"
git -C "$P_RESUME" add src.txt
git -C "$P_RESUME" commit -qm "add src"
printf -- '- [ ] resume-one — pending\n' >"$P_RESUME/openspec/queue.md"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_APPLY_EDIT_FILE=src.txt bash "$ROOT/runtime/bin/boss" run --project "$P_RESUME" --once \
  >"$STUB/resume-run.out" 2>"$STUB/resume-run.err" &
rpid=$!
wait_for '[ -f "$P_RESUME/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_RESUME/.boss/state.json")" = test ]'
printf 'operator edit\n' >"$P_RESUME/operator.txt"
run_boss stop --project "$P_RESUME" --json >"$STUB/resume-stop.json"
wait "$rpid" 2>/dev/null || true
resume_state="$(cat "$P_RESUME/.boss/state.json")"
check_eq "resumed dirty: stop paused" "true" "$(printf '%s' "$resume_state" | jq -r '.paused')"
check_eq "resumed dirty: owned path recorded" "1" "$(printf '%s' "$resume_state" | jq -r '(.active.owned_paths // []) | index("src.txt") != null | if . then "1" else "0" end')"
check_eq "resumed dirty: pre-stop operator file not adopted" "0" "$(printf '%s' "$resume_state" | jq -r '(.active.owned_paths // []) | index("operator.txt") != null | if . then "1" else "0" end')"
out="$(run_boss run --project "$P_RESUME" --once --json)"
check_eq "resumed dirty: unrelated edit pauses" "dirty_workspace" "$(printf '%s' "$out" | jq -r '.outcome')"
check_contains "resumed dirty: journal wording" "paused on resume: unrelated uncommitted files in the checkout" "$(cat "$P_RESUME/.boss/journal.md")"
check_not_contains "resumed dirty: no duplicate paused wording" "paused paused" "$(cat "$P_RESUME/.boss/journal.md")"
check_eq "resumed dirty: active kept" "resume-one" "$(printf '%s' "$out" | jq -r '.active_change')"
check_eq "resumed dirty: nothing archived yet" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_contains "resumed dirty: operator edit kept" "operator edit" "$(cat "$P_RESUME/operator.txt")"
check_contains "resumed dirty: own work still uncommitted" "worker-edit" "$(cat "$P_RESUME/src.txt")"
rm -f "$P_RESUME/operator.txt"
out="$(run_boss resume --project "$P_RESUME" --once --json)"
check_eq "resumed dirty: own work resumes and archives" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "resumed dirty: archived one" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
resume_base="$(git -C "$P_RESUME" branch --show-current)"
check_contains "resumed dirty: own work merged" "worker-edit" "$(git -C "$P_RESUME" show "$resume_base:src.txt")"

# 11g. Crash after a tracked worker edit: resume adopts that turn's edit
# instead of pausing dirty_workspace.
new_stub_state crash-dirty
P_CRASH_DIRTY="$TMP/proj-crash-dirty"
make_project "$P_CRASH_DIRTY"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_CRASH_DIRTY/boss.toml"
printf 'base\n' >"$P_CRASH_DIRTY/src.txt"
git -C "$P_CRASH_DIRTY" add src.txt
git -C "$P_CRASH_DIRTY" commit -qm "add src"
printf -- '- [ ] crash-dirty — pending\n' >"$P_CRASH_DIRTY/openspec/queue.md"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_APPLY_EDIT_FILE=src.txt HERDR_APPLY_SLEEP_S=5 \
  bash "$ROOT/runtime/bin/boss" run --project "$P_CRASH_DIRTY" --once >"$STUB/crashd.out" 2>"$STUB/crashd.err" &
cdpid=$!
wait_for '[ -f "$P_CRASH_DIRTY/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_CRASH_DIRTY/.boss/state.json")" = apply ] && grep -q worker-edit "$P_CRASH_DIRTY/src.txt"'
kill -9 "$cdpid" 2>/dev/null || true
wait "$cdpid" 2>/dev/null || true
sleep 0.2
check_eq "crash dirty: turn baseline persisted" "true" "$(jq -r '(.active.turn_baseline // null) != null' "$P_CRASH_DIRTY/.boss/state.json")"
out="$(HERDR_APPLY_EDIT_FILE=src.txt HERDR_APPLY_SLEEP_S=0 run_boss run --project "$P_CRASH_DIRTY" --once --json)"
check_eq "crash dirty: resumed not dirty_workspace" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "crash dirty: archived one" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_contains "crash dirty: worker edit merged" "worker-edit" "$(git -C "$P_CRASH_DIRTY" show "$(git -C "$P_CRASH_DIRTY" branch --show-current):src.txt")"

# 11h. Operator edit during a multi-change run pauses before the commit and
# leaves the next change pending.
new_stub_state multi-dirty
P_MULTI="$TMP/proj-multi-dirty"
make_project "$P_MULTI"
sed -i 's|^command = .*|command = "sleep 3; echo 2 passed, 0 failed"|' "$P_MULTI/boss.toml"
printf -- '- [ ] multi-a — pending\n- [ ] multi-b — pending\n' >"$P_MULTI/openspec/queue.md"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  bash "$ROOT/runtime/bin/boss" run --project "$P_MULTI" --json >"$STUB/multi.out" 2>"$STUB/multi.err" &
mpid=$!
wait_for '[ -f "$P_MULTI/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_MULTI/.boss/state.json")" = test ]'
printf 'operator mid-run edit\n' >"$P_MULTI/operator-midrun.txt"
wait "$mpid" 2>/dev/null || true
multi_out="$(cat "$STUB/multi.out")"
check_eq "multi dirty: outcome dirty_workspace" "dirty_workspace" "$(printf '%s' "$multi_out" | jq -r '.outcome')"
check_eq "multi dirty: active kept" "multi-a" "$(printf '%s' "$multi_out" | jq -r '.active_change')"
check_eq "multi dirty: not archived" "0" "$(printf '%s' "$multi_out" | jq -r '.archived | length')"
check_contains "multi dirty: operator file kept" "operator mid-run edit" "$(cat "$P_MULTI/operator-midrun.txt")"
check_eq "multi dirty: no second branch" "0" "$(git -C "$P_MULTI" branch --format='%(refname:short)' | grep -c '^boss/multi-b$' || true)"
check_contains "multi dirty: second change pending" "multi-b" "$(cat "$P_MULTI/openspec/queue.md")"

# 11i. Stale ownership after commit: an operator edit to a previously
# worker-owned file is not exempt on the next gate/archive check.
new_stub_state stale-ownership
P_STALE="$TMP/proj-stale-ownership"
make_project "$P_STALE" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_STALE/boss.toml"
printf 'base\n' >"$P_STALE/src.txt"
git -C "$P_STALE" add src.txt
git -C "$P_STALE" commit -qm "add src"
printf -- '- [ ] stale-one — pending\n' >"$P_STALE/openspec/queue.md"
out="$(HERDR_APPLY_EDIT_FILE=src.txt HERDR_REVIEW_OPERATOR_EDIT=src.txt run_boss run --project "$P_STALE" --once --json)"
check_eq "stale ownership: outcome dirty_workspace" "dirty_workspace" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "stale ownership: active kept" "stale-one" "$(printf '%s' "$out" | jq -r '.active_change')"
check_eq "stale ownership: phase archive" "archive" "$(printf '%s' "$out" | jq -r '.phase')"
check_eq "stale ownership: not archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_contains "stale ownership: operator edit kept" "operator late edit" "$(cat "$P_STALE/src.txt")"
stale_base="$(git -C "$P_STALE" rev-parse --verify --quiet master 2>/dev/null || git -C "$P_STALE" rev-parse --verify HEAD~1)"
check_not_contains "stale ownership: operator edit not on base" "operator late edit" "$(git -C "$P_STALE" show "$stale_base:src.txt")"

# 10a. Operator edit to a worker-owned file during the test gate is not swept
# into the apply commit.
new_stub_state owned-edit
P_OWNED="$TMP/proj-owned-edit"
make_project "$P_OWNED"
sed -i 's|^command = .*|command = "sleep 3; echo 2 passed, 0 failed"|' "$P_OWNED/boss.toml"
printf 'base\n' >"$P_OWNED/src.txt"
git -C "$P_OWNED" add src.txt
git -C "$P_OWNED" commit -qm "add src"
printf -- '- [ ] owned-edit — pending\n' >"$P_OWNED/openspec/queue.md"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_APPLY_EDIT_FILE=src.txt \
  bash "$ROOT/runtime/bin/boss" run --project "$P_OWNED" --once >"$STUB/owned.out" 2>"$STUB/owned.err" &
opid=$!
wait_for '[ -f "$P_OWNED/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_OWNED/.boss/state.json")" = test ]'
check_eq "owned edit: fingerprint recorded" "40" "$(jq -r '.active.owned_fingerprints["src.txt"] // "" | length' "$P_OWNED/.boss/state.json")"
printf 'operator mid test edit\n' >>"$P_OWNED/src.txt"
wait "$opid" 2>/dev/null || true
owned_out="$(cat "$STUB/owned.out")"
check_eq "owned edit: outcome dirty_workspace" "dirty_workspace" "$(printf '%s' "$owned_out" | jq -r '.outcome')"
check_eq "owned edit: active kept" "owned-edit" "$(printf '%s' "$owned_out" | jq -r '.active_change')"
check_eq "owned edit: phase commit" "commit" "$(printf '%s' "$owned_out" | jq -r '.phase')"
check_eq "owned edit: not archived" "0" "$(printf '%s' "$owned_out" | jq -r '.archived | length')"
check_contains "owned edit: worker edit kept" "worker-edit" "$(cat "$P_OWNED/src.txt")"
check_contains "owned edit: operator edit kept" "operator mid test edit" "$(cat "$P_OWNED/src.txt")"
owned_base="$(git -C "$P_OWNED" rev-parse --verify --quiet master 2>/dev/null || git -C "$P_OWNED" rev-parse HEAD)"
check_not_contains "owned edit: operator edit not on base" "operator mid test edit" "$(git -C "$P_OWNED" show "$owned_base:src.txt")"

# 10b. Dispatch after an archive resets all previous change state without
# deleting .boss.
new_stub_state dispatch-reset
P_DRESET="$TMP/proj-dispatch-reset"
make_project "$P_DRESET" "" $'[roles]\nplan = "codex"\napply = "codex"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_DRESET/boss.toml"
mkdir -p "$STUB/codex/2026/12/18"
cat >"$STUB/codex/2026/12/18/rollout-ses-stub.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"ses-stub"}}
{"type":"turn_context","payload":{"model":"gpt-6.2-sol","reasoning_effort":"high"}}
EOF
printf -- '- [ ] m1 — pending\n' >"$P_DRESET/openspec/queue.md"
out="$(BOSS_CODEX_SESSIONS_DIR="$STUB/codex" run_boss run --project "$P_DRESET" --once --json)"
check_eq "dispatch reset: first change archived" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "dispatch reset: previous model confirmed" "confirmed" "$(jq -r '.model.status' "$P_DRESET/.boss/state.json")"
check_eq "dispatch reset: previous test recorded" "pass" "$(jq -r '.last_test.result' "$P_DRESET/.boss/state.json")"
seed_change "$P_DRESET" "m2"
printf -- '- [ ] m2 — pending\n' >>"$P_DRESET/openspec/queue.md"
out="$(BOSS_CODEX_SESSIONS_DIR="$STUB/codex" run_boss dispatch m2 --project "$P_DRESET" --runner codex --no-wait)"
check_eq "dispatch reset: output model pending" "pending" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "dispatch reset: output model confirmed null" "null" "$(printf '%s' "$out" | jq -r '.model.confirmed // "null"')"
check_eq "dispatch reset: output worker model pending" "pending" "$(printf '%s' "$out" | jq -r '.worker_model.status')"
check_eq "dispatch reset: no stale model verification" "null" "$(printf '%s' "$out" | jq -r '.model_verification // "null"')"
check_eq "dispatch reset: state model cleared" "null" "$(jq -r '.model // "null"' "$P_DRESET/.boss/state.json")"
check_eq "dispatch reset: state last_test cleared" "null" "$(jq -r '.last_test // "null"' "$P_DRESET/.boss/state.json")"
check_eq "dispatch reset: state last_review cleared" "null" "$(jq -r '.last_review // "null"' "$P_DRESET/.boss/state.json")"
check_eq "dispatch reset: state fix rounds cleared" "0" "$(jq -r '.apply_fix_rounds' "$P_DRESET/.boss/state.json")"
check_eq "dispatch reset: state derived flag cleared" "false" "$(jq -r '.derived_from_goal' "$P_DRESET/.boss/state.json")"
check_eq "dispatch reset: state plan worker cleared" "null" "$(jq -r '.plan_worker // "null"' "$P_DRESET/.boss/state.json")"
check_eq "dispatch reset: state review worker cleared" "null" "$(jq -r '.review_worker // "null"' "$P_DRESET/.boss/state.json")"
out="$(run_boss status --project "$P_DRESET" --json)"
check_eq "dispatch reset: status model pending" "pending" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "dispatch reset: status last_test cleared" "null" "$(printf '%s' "$out" | jq -r '.last_test // "null"')"
check_eq "dispatch reset: status last_review cleared" "null" "$(printf '%s' "$out" | jq -r '.last_review // "null"')"

# 11j. Dirty guard fails closed on a non-UTF-8 dirty path and on a working-tree
# snapshot failure.
new_stub_state nonutf8
P_NU="$TMP/proj-nonutf8"
make_project "$P_NU"
printf -- '- [ ] nu-one — pending\n' >"$P_NU/openspec/queue.md"
nu_name=$'\xff.txt'
if ! { printf 'operator bytes\n' >"$P_NU/$nu_name"; } 2>/dev/null; then
  # APFS refuses such a name; the same path in the index is just as dirty.
  git -C "$P_NU" update-index --add --cacheinfo "100644,$(printf 'operator bytes\n' | git -C "$P_NU" hash-object -w --stdin),$nu_name"
fi
out="$(run_boss run --project "$P_NU" --once --json)"
check_eq "nonutf8: outcome dirty_workspace" "dirty_workspace" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "nonutf8: active null" "null" "$(printf '%s' "$out" | jq -r '.active_change // "null"')"
check_eq "nonutf8: not archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "nonutf8: dirty path reported" "1" "$(printf '%s' "$out" | jq -r '(.last_result.paths // []) | if length > 0 then "1" else "0" end')"
check_contains "nonutf8: operator bytes kept" "operator bytes" "$(cat "$P_NU/$nu_name" 2>/dev/null || git -C "$P_NU" show ":$nu_name")"

new_stub_state snaperr
P_SE="$TMP/proj-snapshot-error"
make_project "$P_SE"
printf -- '- [ ] snap-err — pending\n' >"$P_SE/openspec/queue.md"
FAILGIT="$TMP/failgit"
mkdir -p "$FAILGIT"
cat >"$FAILGIT/git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = "status" ]; then
    printf 'simulated git status failure\\n' >&2
    exit 1
  fi
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$FAILGIT/git"
env PATH="$FAILGIT:$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  bash "$ROOT/runtime/bin/boss" run --project "$P_SE" --once --json >"$STUB/snaperr.out" 2>"$STUB/snaperr.err"
snap_out="$(cat "$STUB/snaperr.out")"
check_eq "snapshot failure: outcome snapshot_error" "snapshot_error" "$(printf '%s' "$snap_out" | jq -r '.outcome')"
check_eq "snapshot failure: status paused" "paused" "$(printf '%s' "$snap_out" | jq -r '.status')"
check_eq "snapshot failure: paused true" "true" "$(printf '%s' "$snap_out" | jq -r '.paused')"
check_eq "snapshot failure: no active change" "null" "$(printf '%s' "$snap_out" | jq -r '.active_change // "null"')"
check_eq "snapshot failure: nothing archived" "0" "$(printf '%s' "$snap_out" | jq -r '.archived | length')"
check_eq "snapshot failure: result status diagnostic" "snapshot_error" "$(printf '%s' "$snap_out" | jq -r '.last_result.status')"
check_contains "snapshot failure: diagnostic text" "simulated git status failure" "$(printf '%s' "$snap_out" | jq -r '.last_result.error')"
check_contains "snapshot failure: journal diagnostic" "working-tree snapshot failed" "$(cat "$P_SE/.boss/journal.md")"
check_eq "snapshot failure: no change branch" "0" "$(git -C "$P_SE" branch --format='%(refname:short)' | grep -c '^boss/' || true)"
check_contains "snapshot failure: queue still pending" "snap-err" "$(cat "$P_SE/openspec/queue.md")"
err="$(env PATH="$FAILGIT:$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" dispatch snap-err --project "$P_SE" 2>&1)"; rc=$?
check_eq "snapshot failure: dispatch fails closed" "1" "$rc"
check_contains "snapshot failure: dispatch token" "snapshot_error" "$err"
check_contains "snapshot failure: dispatch diagnostic" "simulated git status failure" "$err"

# 12a. A legitimate dirty file named __snapshot_error__ is a path, not an
# error sentinel.
new_stub_state snapshot-name
P_SN="$TMP/proj-snapshot-name"
make_project "$P_SN"
printf -- '- [ ] sn-one — pending\n' >"$P_SN/openspec/queue.md"
printf 'legit file\n' >"$P_SN/__snapshot_error__"
out="$(run_boss run --project "$P_SN" --once --json)"
check_eq "snapshot name: outcome dirty_workspace" "dirty_workspace" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "snapshot name: not snapshot_error" "null" "$(printf '%s' "$out" | jq -r '.last_result.error // "null"')"
check_eq "snapshot name: active null" "null" "$(printf '%s' "$out" | jq -r '.active_change // "null"')"
check_eq "snapshot name: not archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "snapshot name: path reported" "true" "$(printf '%s' "$out" | jq -r '(.last_result.paths // []) | index("__snapshot_error__") != null')"
check_contains "snapshot name: file kept" "legit file" "$(cat "$P_SN/__snapshot_error__")"

# 12b. Snapshot failure during a worker turn leaves an ownership-unknown
# marker; a later resume with an operator edit does not adopt or commit it.
new_stub_state finish-snap
P_FS="$TMP/proj-finish-snap"
make_project "$P_FS"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_FS/boss.toml"
printf 'base\n' >"$P_FS/src.txt"
git -C "$P_FS" add src.txt
git -C "$P_FS" commit -qm "add src"
printf -- '- [ ] fs-one — pending\n' >"$P_FS/openspec/queue.md"
FAILGIT2="$STUB/failgit"
mkdir -p "$FAILGIT2"
cat >"$FAILGIT2/git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = "status" ] && [ -f "$STUB/finish-fail-flag" ]; then
    printf 'simulated finish snapshot failure\\n' >&2
    exit 1
  fi
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$FAILGIT2/git"
env PATH="$FAILGIT2:$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_APPLY_EDIT_FILE=src.txt HERDR_APPLY_TOUCH_FILE="$STUB/finish-fail-flag" \
  bash "$ROOT/runtime/bin/boss" run --project "$P_FS" --once --json >"$STUB/finsnap.out" 2>"$STUB/finsnap.err"
finsnap_out="$(cat "$STUB/finsnap.out")"
check_eq "finish snapshot: outcome snapshot_error" "snapshot_error" "$(printf '%s' "$finsnap_out" | jq -r '.outcome')"
check_eq "finish snapshot: active kept" "fs-one" "$(printf '%s' "$finsnap_out" | jq -r '.active_change')"
check_eq "finish snapshot: not archived" "0" "$(printf '%s' "$finsnap_out" | jq -r '.archived | length')"
check_contains "finish snapshot: baseline error marker" "simulated finish snapshot failure" "$(jq -r '.active.turn_baseline.error // ""' "$P_FS/.boss/state.json")"
check_eq "finish snapshot: ownership unknown marker" "true" "$(jq -r '.active.turn_baseline.ownership_unknown // false' "$P_FS/.boss/state.json")"
check_eq "finish snapshot: worker edit not adopted" "0" "$(jq -r '(.active.owned_paths // []) | index("src.txt") != null | if . then "1" else "0" end' "$P_FS/.boss/state.json")"
rm -f "$STUB/finish-fail-flag"
printf 'operator edit\n' >"$P_FS/op.txt"
fs_req_before="$(jq -r '.pending_request.id // empty' "$P_FS/.boss/state.json")"
out="$(run_boss resume --project "$P_FS" --once --json)"
check_eq "finish snapshot resume: pauses snapshot_error" "snapshot_error" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "finish snapshot resume: new request id" "true" "$([ -n "$fs_req_before" ] && [ "$(jq -r '.pending_request.id // empty' "$P_FS/.boss/state.json")" != "$fs_req_before" ] && echo true || echo false)"
check_eq "finish snapshot resume: active kept" "fs-one" "$(printf '%s' "$out" | jq -r '.active_change')"
check_eq "finish snapshot resume: not archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_contains "finish snapshot resume: diagnostic" "ownership unknown" "$(printf '%s' "$out" | jq -r '.last_result.error')"
check_contains "finish snapshot resume: operator edit kept" "operator edit" "$(cat "$P_FS/op.txt")"
check_eq "finish snapshot resume: operator not adopted" "0" "$(jq -r '(.active.owned_paths // []) | index("op.txt") != null | if . then "1" else "0" end' "$P_FS/.boss/state.json")"
check_eq "finish snapshot resume: no apply commit merged" "0" "$(git -C "$P_FS" log master --oneline --grep='apply fs-one' | wc -l | tr -d ' ')"
check_eq "finish snapshot resume: operator not on branch" "0" "$(git -C "$P_FS" cat-file -e boss/fs-one:op.txt 2>/dev/null && echo 1 || echo 0)"

# Late files: files a worker writes after its turn was recorded as ended belong
# to it when its session record names them and nothing else started; a path the
# worker did not write still blocks as foreign.
new_stub_state dirty-late
P_LATE="$TMP/proj-dirty-late"
make_project "$P_LATE"
seed_change "$P_LATE" "late-one"
git -C "$P_LATE" add openspec/changes/late-one && git -C "$P_LATE" commit -qm "seed late-one"
seed_quota_active_state "$P_LATE" "late-one" apply
mkdir -p "$STUB/claude-late" "$P_LATE/src"
jq -c '.workers.apply = {kind: "claude", session_id: "ses-late", role: "apply"} | .worker_turn = {role: "apply", what: "apply"}' \
  "$P_LATE/.boss/state.json" >"$P_LATE/.boss/s.tmp" && mv "$P_LATE/.boss/s.tmp" "$P_LATE/.boss/state.json"
late_run() {
  env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-late" bash -c '
    . "$1/runtime/bin/boss-lib.sh"; for m in chat request apply run; do . "$1/runtime/bin/boss-$m.sh"; done
    shift; eval "$*"' _ "$ROOT" "$@"
}
late_run "state_begin_worker_turn $P_LATE"
printf 'x\n' >"$P_LATE/src/early.py"
late_run "state_finish_worker_turn $P_LATE"
check_eq "late files: the turn's own file is owned" "src/early.py" "$(jq -r '.active.owned_paths | join(",")' "$P_LATE/.boss/state.json")"
printf 'late\n' >"$P_LATE/src/late.py"
printf 'foreign\n' >"$P_LATE/src/foreign.py"
now_iso_z="$(python3 -c 'import datetime;print(datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"))')"
jq -nc --arg t "$now_iso_z" --arg f "$P_LATE/src/late.py" '{type:"assistant",timestamp:$t,message:{role:"assistant",content:[{type:"tool_use",name:"Write",input:{file_path:$f,content:"late"}}],stop_reason:"tool_use"}}' >"$STUB/claude-late/ses-late.jsonl"
late_run "late_files_adopt $P_LATE"
check_contains "late files: named late file adopted" "src/late.py" "$(jq -r '.active.owned_paths | join(",")' "$P_LATE/.boss/state.json")"
check_not_contains "late files: foreign file not adopted" "src/foreign.py" "$(jq -r '.active.owned_paths | join(",")' "$P_LATE/.boss/state.json")"
guard="$(late_run "dirty_guard_result_json $P_LATE")"
check_eq "late files: the foreign file still blocks" "src/foreign.py" "$(printf '%s' "$guard" | jq -r '.paths | join(",")')"
check_contains "late files: adoption journalled" "late files of the late-one worker adopted" "$(cat "$P_LATE/.boss/journal.md")"
# a new worker turn ends the adoption window
late_run "state_begin_worker_turn $P_LATE"
check_eq "late files: next worker closes the window" "null" "$(jq -r '.active.last_turn' "$P_LATE/.boss/state.json")"

# 11f. The operator's own change under openspec/changes/ may be written (new) or
# edited (tracked) while another change runs: the run goes on, the commits take
# only the running change, and the files stay as the operator left them.
new_stub_state op-change
P_OPC="$TMP/proj-op-change"
make_project "$P_OPC"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OPC/boss.toml"
mkdir -p "$P_OPC/openspec/changes/op-tracked"
printf '# Proposal op-tracked\n' >"$P_OPC/openspec/changes/op-tracked/proposal.md"
git -C "$P_OPC" add openspec/changes
git -C "$P_OPC" commit -qm "operator change"
printf -- '- [ ] run-one — pending\n' >"$P_OPC/openspec/queue.md"
cat >"$STUB/op-hook.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  *"OpenSpec apply workflow"*)
    mkdir -p "$2/openspec/changes/op-new/specs/core"
    printf '# Proposal op-new\n' >"$2/openspec/changes/op-new/proposal.md"
    printf 'operator edit\n' >>"$2/openspec/changes/op-tracked/proposal.md"
    ;;
esac
exit 0
EOF
chmod +x "$STUB/op-hook.sh"
out="$(HERDR_PROMPT_HOOK="$STUB/op-hook.sh" run_boss run --project "$P_OPC" --once --json)"
check_eq "operator change: the run is not stopped" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "operator change: the running change is archived" "run-one" "$(printf '%s' "$out" | jq -r '.archived[0].change')"
check_eq "operator change: new files stay uncommitted" "?? openspec/changes/op-new/" "$(git -C "$P_OPC" status --porcelain | grep 'op-new')"
check_eq "operator change: the edit stays uncommitted" " M openspec/changes/op-tracked/proposal.md" "$(git -C "$P_OPC" status --porcelain | grep 'op-tracked')"
check_eq "operator change: no commit names it" "0" "$(git -C "$P_OPC" log --name-only --format= | grep -c 'op-new' || true)"
check_eq "operator change: tracked file only has the operator's edit" "1" "$(git -C "$P_OPC" log --name-only --format= | grep -c 'op-tracked' | awk '{print ($1 == 1) ? 1 : 0}')"
check_contains "operator change: the edit is kept" "operator edit" "$(cat "$P_OPC/openspec/changes/op-tracked/proposal.md")"
check_eq "operator change: the archive commit holds the running change" "1" "$(git -C "$P_OPC" log --name-only --format= | grep -c 'archive/.*run-one' | awk '{print ($1 >= 1) ? 1 : 0}')"

finish_case
