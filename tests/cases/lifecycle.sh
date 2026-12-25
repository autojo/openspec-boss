#!/usr/bin/env bash
# Regression case: lifecycle
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 7. Full serial lifecycle: explore before apply, tests, review findings fix,
# commit, archive, merge and branch cleanup.
new_stub_state loop
P_LOOP="$TMP/proj-loop"
make_project "$P_LOOP" "" $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
printf -- '- [ ] loop-change — pending\n' >"$P_LOOP/openspec/queue.md"
LOOP_CAPTURE="$STUB/loop-review-capture"
mkdir -p "$LOOP_CAPTURE"
cat >"$STUB/loop-review-hook.sh" <<'EOF'
#!/usr/bin/env bash
text="${1:-}"
case "$text" in *"Independently review"*) ;; *) exit 0 ;; esac
[ -n "${LOOP_CAPTURE_DIR:-}" ] || exit 0
printf '%s\n' "$text" >"$LOOP_CAPTURE_DIR/review-prompt.txt"
git -C "$PWD" rev-parse HEAD >"$LOOP_CAPTURE_DIR/review-head.txt" 2>/dev/null || true
jq -r '.last_test.result // ""' "$PWD/.boss/state.json" >"$LOOP_CAPTURE_DIR/review-result.txt" 2>/dev/null || true
jq -r '.last_test.tested_sha // ""' "$PWD/.boss/state.json" >"$LOOP_CAPTURE_DIR/review-tested-sha.txt" 2>/dev/null || true
jq -r '.active.last_test.tested_sha // ""' "$PWD/.boss/state.json" >"$LOOP_CAPTURE_DIR/review-active-tested-sha.txt" 2>/dev/null || true
exit 0
EOF
chmod +x "$STUB/loop-review-hook.sh"
export HERDR_PROMPT_HOOK="$STUB/loop-review-hook.sh" LOOP_CAPTURE_DIR="$LOOP_CAPTURE"
out="$(HERDR_REVIEW_FINDINGS=1 run_boss run --project "$P_LOOP" --once --json)"
unset HERDR_PROMPT_HOOK LOOP_CAPTURE_DIR
check_eq "loop: review finding fixed and archived" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "loop: one archived change" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "loop: active cleared" "null" "$(printf '%s' "$out" | jq -r '.active_change // "null"')"
check_contains "loop: explore before apply" "explore" "$(cat "$HERDR_STUB_LOG")"
check_contains "loop: apply saw artifacts" "apply saw artifacts=yes" "$(cat "$HERDR_STUB_LOG")"
check_eq "loop: review ran twice" "2" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
check_eq "loop: test fix prompt sent" "1" "$(grep -c '^test-fix$' "$HERDR_STUB_LOG" || true)"
check_eq "loop: last review clean" "clean" "$(printf '%s' "$out" | jq -r '.last_review.result')"
check_eq "loop: last review round" "2" "$(printf '%s' "$out" | jq -r '.last_review.round')"
check_eq "loop: archived directory exists" "1" "$(ls -d "$P_LOOP"/openspec/changes/archive/*-loop-change 2>/dev/null | wc -l | tr -d ' ')"
check_eq "loop: archived branch gone" "master" "$(git -C "$P_LOOP" branch --format='%(refname:short)')"
check_eq "loop: merge commits on base" "2" "$(git -C "$P_LOOP" log --oneline --grep='apply loop-change' | wc -l | tr -d ' ')"
check_contains "loop: queue marked done" "- [x] loop-change — done" "$(cat "$P_LOOP/openspec/queue.md")"
check_contains "loop: journal archived" "archived change loop-change" "$(cat "$P_LOOP/.boss/journal.md")"
check_eq "loop: working tree clean" "" "$(git -C "$P_LOOP" status --porcelain)"
check_eq "loop: no worktree created" "1" "$(git -C "$P_LOOP" worktree list | wc -l | tr -d ' ')"
check_not_contains "loop: no vision file read" "vision" "$(cat "$P_LOOP/.boss/state.json")"
check_eq "loop: all worker tabs started" "3" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
check_eq "loop: plan tab closed exactly once" "1" "$(grep -c '^tab close tab-plan-loop-change$' "$HERDR_STUB_LOG" || true)"
check_eq "loop: apply tab closed exactly once" "1" "$(grep -c '^tab close tab-loop-change$' "$HERDR_STUB_LOG" || true)"
check_eq "loop: review tab closed exactly once" "1" "$(grep -c '^tab close tab-review-loop-change$' "$HERDR_STUB_LOG" || true)"
check_eq "loop: total worker tab closes" "3" "$(grep -c '^tab close ' "$HERDR_STUB_LOG" || true)"
check_eq "loop: last test result pass after lifecycle" "pass" "$(jq -r '.last_test.result' "$P_LOOP/.boss/state.json")"
check_eq "loop: review saw gate pass" "pass" "$(cat "$LOOP_CAPTURE/review-result.txt")"
check_eq "loop: review saw tested_sha == HEAD" \
  "$(cat "$LOOP_CAPTURE/review-head.txt")" "$(cat "$LOOP_CAPTURE/review-tested-sha.txt")"
check_eq "loop: active mirror tested_sha == HEAD" \
  "$(cat "$LOOP_CAPTURE/review-head.txt")" "$(cat "$LOOP_CAPTURE/review-active-tested-sha.txt")"
check_eq "loop: lifecycle state keeps tested_sha" \
  "$(cat "$LOOP_CAPTURE/review-head.txt")" "$(jq -r '.last_test.tested_sha' "$P_LOOP/.boss/state.json")"
check_contains "loop: review prompt carries verified evidence" \
  "Verified runtime acceptance gate evidence for this commit:" "$(cat "$LOOP_CAPTURE/review-prompt.txt")"
check_contains "loop: review prompt names reviewed sha" \
  "Reviewed SHA: $(cat "$LOOP_CAPTURE/review-head.txt")" "$(cat "$LOOP_CAPTURE/review-prompt.txt")"

# 8. Review disabled fast path.
new_stub_state noreview
P_NOREV="$TMP/proj-noreview"
make_project "$P_NOREV"
printf -- '- [ ] no-review — pending\n' >"$P_NOREV/openspec/queue.md"
out="$(run_boss run --project "$P_NOREV" --once --json)"
check_eq "no review: archived" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "no review: skipped result" "skipped" "$(printf '%s' "$out" | jq -r '.last_review.result')"
check_eq "no review: no review prompt" "0" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"

# 9. Hard test gate: zero-test, timeout and red return to worker and do not archive.
for mode in zero timeout red; do
  new_stub_state "gate-$mode"
  P_GATE="$TMP/proj-gate-$mode"
  make_project "$P_GATE"
  case "$mode" in
    zero) sed -i 's|^command = .*|command = "echo ok"|' "$P_GATE/boss.toml" ;;
    timeout) sed -i 's|^command = .*|command = "sleep 3"|' "$P_GATE/boss.toml"; sed -i 's|^timeout_s = .*|timeout_s = 1|' "$P_GATE/boss.toml" ;;
    red) sed -i 's|^command = .*|command = "echo 1 passed, 1 failed; exit 1"|' "$P_GATE/boss.toml" ;;
  esac
  printf -- '- [ ] gate-%s — pending\n' "$mode" >"$P_GATE/openspec/queue.md"
  out="$(HERDR_NEVER_FIX=1 BOSS_MAX_APPLY_FIX_ROUNDS=1 run_boss run --project "$P_GATE" --once --json)"
  case "$mode" in
    zero) expected="zero_tests" ;;
    timeout) expected="timeout" ;;
    red) expected="fail" ;;
  esac
  check_eq "gate $mode: result" "$expected" "$(printf '%s' "$out" | jq -r '.last_test.result')"
  check_eq "gate $mode: active kept" "gate-$mode" "$(printf '%s' "$out" | jq -r '.active_change')"
  check_eq "gate $mode: next_change excludes active" "null" "$(printf '%s' "$out" | jq -r '.next_change // "null"')"
  check_eq "gate $mode: not archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
  check_contains "gate $mode: returned to worker" "test-fix" "$(cat "$HERDR_STUB_LOG")"
  check_eq "gate $mode: branch kept" "boss/gate-$mode" "$(git -C "$P_GATE" branch --show-current)"
done
# boss test JSON result for passing count and zero tests
new_stub_state testcmd
P_TEST="$TMP/proj-testcmd"
make_project "$P_TEST"
sed -i 's|^command = .*|command = "if [ -f fixed ]; then echo 2 passed, 0 failed; else echo 1 passed, 1 failed; exit 1; fi"|' "$P_TEST/boss.toml"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_TEST/boss.toml"
out="$(run_boss test --project "$P_TEST" --json)"
check_eq "boss test: pass result" "pass" "$(printf '%s' "$out" | jq -r '.result')"
check_eq "boss test: positive count" "2" "$(printf '%s' "$out" | jq -r '.count')"
sed -i 's|^command = .*|command = "echo ok"|' "$P_TEST/boss.toml"
out="$(run_boss_fail test --project "$P_TEST" --json)"; rc=$?
check_eq "boss test: zero tests fails" "1" "$rc"
check_contains "boss test: zero_tests result" "zero_tests" "$out"
# BOSS_TEST_TIMEOUT_S override follows the positive-integer rule and never
# reaches jq --argjson malformed.
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_TEST/boss.toml"
out="$(env BOSS_TEST_TIMEOUT_S=7 PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" test --project "$P_TEST" --json)"
check_eq "boss test: valid timeout override result" "pass" "$(printf '%s' "$out" | jq -r '.result')"
check_eq "boss test: valid timeout override value" "7" "$(printf '%s' "$out" | jq -r '.timeout_s')"
for bad_timeout in abc 0 -5 1.5; do
  err="$(env BOSS_TEST_TIMEOUT_S="$bad_timeout" PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" test --project "$P_TEST" --json 2>&1)"; rc=$?
  check_eq "boss test: timeout override '$bad_timeout' rejected" "1" "$rc"
  check_contains "boss test: timeout override '$bad_timeout' token" "invalid_test_timeout" "$err"
  check_contains "boss test: timeout override '$bad_timeout' message" "BOSS_TEST_TIMEOUT_S" "$err"
done
# Portable test-count extraction: BSD/GNU sed formats and gate classification.
new_stub_state countfmt
count_log="$STUB/count.log"
count_for() {
  printf '%s\n' "$1" >"$count_log"
  bash -c '. "$1/runtime/bin/boss-lib.sh"; test_executed_count "$2"' _ "$ROOT" "$count_log"
}
check_eq "test count: Ran 3 tests" "3" "$(count_for 'Ran 3 tests')"
check_eq "test count: Ran 1 test" "1" "$(count_for 'Ran 1 test')"
check_eq "test count: # tests 3" "3" "$(count_for '# tests 3')"
check_eq "test count: tests 3" "3" "$(count_for 'tests 3')"
check_eq "test count: 1..4" "4" "$(count_for '1..4')"
check_eq "test count: 5 passed" "5" "$(count_for '5 passed')"
check_eq "test count: Tests: 6 passed" "6" "$(count_for 'Tests: 6 passed')"
check_eq "test count: 7 ok" "7" "$(count_for '7 ok')"
P_COUNT_RAN="$TMP/proj-testcount-ran"
make_project "$P_COUNT_RAN"
printf -- '- [ ] count-ran — pending\n' >"$P_COUNT_RAN/openspec/queue.md"
sed -i 's|^command = .*|command = "echo Ran 3 tests"|' "$P_COUNT_RAN/boss.toml"
out="$(run_boss run --project "$P_COUNT_RAN" --once --json)"
check_eq "test count gate: Ran 3 tests passes" "pass" "$(printf '%s' "$out" | jq -r '.last_test.result')"
check_eq "test count gate: Ran 3 tests count" "3" "$(printf '%s' "$out" | jq -r '.last_test.count')"
check_eq "test count gate: Ran 3 tests archived" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
P_COUNT_HASH="$TMP/proj-testcount-hash"
make_project "$P_COUNT_HASH"
sed -i "s|^command = .*|command = 'echo \"# tests 3\"'|" "$P_COUNT_HASH/boss.toml"
out="$(run_boss test --project "$P_COUNT_HASH" --json)"
check_eq "test count gate: # tests 3 passes" "pass" "$(printf '%s' "$out" | jq -r '.result')"
check_eq "test count gate: # tests 3 count" "3" "$(printf '%s' "$out" | jq -r '.count')"

# 9b. Exploration must write design.md before apply starts.
new_stub_state no-design
P_NODESIGN="$TMP/proj-no-design"
make_project "$P_NODESIGN"
printf -- '- [ ] design-one — pending\n' >"$P_NODESIGN/openspec/queue.md"
out="$(HERDR_NO_DESIGN=1 run_boss run --project "$P_NODESIGN" --once --json)"
check_eq "no design: outcome artifacts_missing" "artifacts_missing" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "no design: active kept" "design-one" "$(printf '%s' "$out" | jq -r '.active_change')"
check_eq "no design: phase explore" "explore" "$(printf '%s' "$out" | jq -r '.phase')"
check_eq "no design: ready false" "false" "$(printf '%s' "$out" | jq -r '.last_result.artifacts.ready')"
check_eq "no design: design false" "false" "$(printf '%s' "$out" | jq -r '.last_result.artifacts.design')"
check_eq "no design: apply never started" "0" "$(grep -c '^apply$' "$HERDR_STUB_LOG" || true)"
check_eq "no design: nothing archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"

# 10. One active change; second dispatch refused; goal-derived continuation.
new_stub_state serial
P_SER="$TMP/proj-serial"
make_project "$P_SER"
printf -- '- [ ] c1 — pending\n- [ ] c2 — pending\n' >"$P_SER/openspec/queue.md"
buf="$(run_boss dispatch c1 --project "$P_SER" --no-wait)"
check_eq "serial: first dispatch starts" "started" "$(printf '%s' "$buf" | jq -r '.status')"
err="$(run_boss_fail dispatch c2 --project "$P_SER")"; rc=$?
check_eq "serial: second dispatch refused" "1" "$rc"
check_contains "serial: active_change_exists" "active_change_exists" "$err"
check_eq "serial: only one branch" "boss/c1" "$(git -C "$P_SER" branch --format='%(refname:short)' | grep '^boss/' | head -n 1)"
check_eq "serial: state next_change cleared on start" "null" "$(jq -r '.next_change // "null"' "$P_SER/.boss/state.json")"
serial_status="$(run_boss status --project "$P_SER" --json)"
check_eq "serial: active change reported" "c1" "$(printf '%s' "$serial_status" | jq -r '.active_change')"
check_eq "serial: next change skips active" "c2" "$(printf '%s' "$serial_status" | jq -r '.next_change')"
check_not_contains "serial: next change never active" "c1" "$(printf '%s' "$serial_status" | jq -r '.next_change')"
# The runtime no longer derives a change from the goal (change 3): with a goal
# and an empty queue it asks the chat session once, and a change that the
# session queues with origin and scope runs like any other.
new_stub_state goal
P_GOAL="$TMP/proj-goal"
make_project "$P_GOAL"
printf '# Goal\n\nHarden startup checks\n' >"$P_GOAL/openspec/goal.md"
out="$(run_boss run --project "$P_GOAL" --once --json)"
check_eq "goal: nothing is derived by the runtime" "no_next_change" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "goal: queue stays empty" "absent" "$([ -f "$P_GOAL/openspec/queue.md" ] && grep -q 'harden-startup-checks' "$P_GOAL/openspec/queue.md" && printf present || printf absent)"
goal_msgs="$(run_boss inbox --all --project "$P_GOAL" --json)"
check_eq "goal: the chat session is asked to derive changes once" "1" "$(jq '[.messages[] | select(.kind == "derive_changes")] | length' <<<"$goal_msgs")"
run_boss run --project "$P_GOAL" --once --json >/dev/null
check_eq "goal: the request is not repeated for the same state" "1" "$(run_boss inbox --all --project "$P_GOAL" --json | jq '[.messages[] | select(.kind == "derive_changes")] | length')"
run_boss queue add harden-startup-checks --origin derived --scope "check the start-up files; serves: harden startup" --project "$P_GOAL" >/dev/null
check_contains "goal: derived entry shows origin and scope" "{derived: check the start-up files; serves: harden startup}" "$(cat "$P_GOAL/openspec/queue.md")"
out="$(run_boss run --project "$P_GOAL" --once --json)"
check_eq "goal: queued derived change archived" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "goal --once: outcome finished" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "goal --once: next_change null" "null" "$(printf '%s' "$out" | jq -r '.next_change // "null"')"
goal_status="$(run_boss status --project "$P_GOAL" --json)"
check_eq "goal: status next_change null" "null" "$(printf '%s' "$goal_status" | jq -r '.next_change // "null"')"
check_contains "goal: queue marked done with its scope" "- [x] harden-startup-checks — done {derived: check the start-up files; serves: harden startup}" "$(cat "$P_GOAL/openspec/queue.md")"

# 11. Stop at safe boundary, lock conflict, resume without duplicate and crash restart.
new_stub_state stop
P_STOP="$TMP/proj-stop"
make_project "$P_STOP"
printf -- '- [ ] stop-one — pending\n- [ ] stop-two — pending\n' >"$P_STOP/openspec/queue.md"
HERDR_APPLY_SLEEP_S=2 run_boss run --project "$P_STOP" --once >"$STUB/run1.out" 2>"$STUB/run1.err" &
runpid=$!
wait_for '[ -f "$P_STOP/.boss/run.lock" ] && [ -f "$P_STOP/.boss/state.json" ] && [ "$(jq -r ".active_change // empty" "$P_STOP/.boss/state.json")" = stop-one ]'
err="$(run_boss_fail run --project "$P_STOP" --once)"; rc=$?
check_eq "lock: second run refused" "1" "$rc"
check_contains "lock: run_locked token" "run_locked" "$err"
err="$(run_boss_fail dispatch stop-two --project "$P_STOP")"; rc=$?
check_eq "lock: dispatch refuses while loop active" "1" "$rc"
check_contains "lock: dispatch run_locked" "run_locked" "$err"
err="$(run_boss_fail review stop-one --project "$P_STOP" --json)"; rc=$?
check_eq "lock: review refuses while loop active" "1" "$rc"
check_contains "lock: review run_locked" "run_locked" "$err"
err="$(run_boss_fail test --project "$P_STOP" --json)"; rc=$?
check_eq "lock: test refuses while loop active" "1" "$rc"
check_contains "lock: test run_locked" "run_locked" "$err"
stop_out="$(run_boss stop --project "$P_STOP" --json)"
check_contains "stop: request recorded" "stop_requested" "$stop_out"
wait "$runpid" 2>/dev/null || true
state="$(cat "$P_STOP/.boss/state.json")"
check_eq "stop: paused state" "true" "$(printf '%s' "$state" | jq -r '.paused')"
check_eq "stop: no operator request" "null" "$(printf '%s' "$state" | jq -r '.pending_request // "null"')"
check_eq "stop: run json next_change skips active" "stop-two" "$(jq -r '.next_change // "null"' "$STUB/run1.out")"
check_eq "stop: active change kept" "stop-one" "$(printf '%s' "$state" | jq -r '.active_change')"
check_eq "stop: branch kept inspectable" "boss/stop-one" "$(git -C "$P_STOP" branch --show-current)"
check_eq "stop: queue still active" "1" "$(run_boss queue --project "$P_STOP" --json | jq '[.queue[] | select(.status=="active")] | length')"
status_json="$(run_boss status --project "$P_STOP" --json)"
check_eq "stop: status paused" "true" "$(printf '%s' "$status_json" | jq -r '.paused')"
check_eq "stop: status active change" "stop-one" "$(printf '%s' "$status_json" | jq -r '.active_change')"
# Resume archives the same change and does not duplicate it.
HERDR_APPLY_SLEEP_S=0 run_boss resume --project "$P_STOP" --once --json >"$STUB/resume.json"
check_eq "resume: same change archived" "1" "$(jq -r '.archived | length' "$STUB/resume.json")"
check_eq "resume: no duplicate queue entry" "1" "$(grep -c 'stop-one' "$P_STOP/openspec/queue.md" || true)"
check_eq "resume: branch cleaned" "master" "$(git -C "$P_STOP" branch --format='%(refname:short)' | head -n 1)"
# Crash: SIGKILL during a slow apply, restart resumes without duplicate.
new_stub_state crash
P_CRASH="$TMP/proj-crash"
make_project "$P_CRASH"
printf -- '- [ ] crash-one — pending\n' >"$P_CRASH/openspec/queue.md"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_APPLY_SLEEP_S=5 bash "$ROOT/runtime/bin/boss" run --project "$P_CRASH" --once >"$STUB/crash1.out" 2>"$STUB/crash1.err" &
cpid=$!
wait_for '[ -f "$P_CRASH/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_CRASH/.boss/state.json")" = apply ]'
kill -9 "$cpid" 2>/dev/null || true
wait "$cpid" 2>/dev/null || true
sleep 0.2
out="$(HERDR_APPLY_SLEEP_S=0 run_boss run --project "$P_CRASH" --once --json)"
check_eq "crash: resumed and archived same change" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "crash: active name same" "crash-one" "$(printf '%s' "$out" | jq -r '.archived[0].change')"
check_eq "crash: single queue entry" "1" "$(grep -c 'crash-one' "$P_CRASH/openspec/queue.md" || true)"
check_eq "crash: no duplicate branch" "master" "$(git -C "$P_CRASH" branch --format='%(refname:short)' | head -n 1)"

# 11b. Non-flock run-lock fallback: status sees held, stop reaches the loop,
# resume cleans up the lock directory.
new_stub_state noflock
NOFLOCK="$TMP/noflock-bin"
make_noflock_path "$NOFLOCK"
P_NF="$TMP/proj-noflock"
make_project "$P_NF"
printf -- '- [ ] nf-one — pending\n' >"$P_NF/openspec/queue.md"
env PATH="$NOFLOCK" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" \
  HERDR_ENV=1 BOSS_SUITE_LOCK=off HERDR_APPLY_SLEEP_S=2 \
  bash "$ROOT/runtime/bin/boss" run --project "$P_NF" --once >"$STUB/nf-run.out" 2>"$STUB/nf-run.err" &
nfpid=$!
wait_for '[ -f "$P_NF/.boss/run.lock.d/pid" ] && [ -f "$P_NF/.boss/state.json" ] && [ "$(jq -r ".active_change // empty" "$P_NF/.boss/state.json")" = nf-one ]'
nf_status="$(env PATH="$NOFLOCK" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_SUITE_LOCK=off BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" status --project "$P_NF" --json)"
check_eq "noflock: status lock held" "true" "$(printf '%s' "$nf_status" | jq -r '.lock.held')"
nf_stop="$(env PATH="$NOFLOCK" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_SUITE_LOCK=off BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" stop --project "$P_NF" --json)"
check_contains "noflock: stop requests boundary" "stop_requested" "$nf_stop"
check_eq "noflock: stop marker present" "present" "$([ -f "$P_NF/.boss/stop" ] && echo present || echo absent)"
wait "$nfpid" 2>/dev/null || true
nf_state="$(cat "$P_NF/.boss/state.json")"
check_eq "noflock: loop paused" "true" "$(printf '%s' "$nf_state" | jq -r '.paused')"
check_eq "noflock: active kept" "nf-one" "$(printf '%s' "$nf_state" | jq -r '.active_change')"
check_eq "noflock: lock dir released" "absent" "$([ -e "$P_NF/.boss/run.lock.d" ] && echo present || echo absent)"
env PATH="$NOFLOCK" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_SUITE_LOCK=off BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  bash "$ROOT/runtime/bin/boss" resume --project "$P_NF" --once --json >"$STUB/nf-resume.json"
check_eq "noflock: resume archives same change" "1" "$(jq -r '.archived | length' "$STUB/nf-resume.json")"
check_eq "noflock: lock dir absent after resume" "absent" "$([ -e "$P_NF/.boss/run.lock.d" ] && echo present || echo absent)"

# 11c. Failing openspec archive pauses/reports archive_failed and keeps the
# active change directory and branch.
new_stub_state archivefail
P_ARCH="$TMP/proj-archive-fail"
make_project "$P_ARCH"
printf -- '- [ ] archive-fail — pending\n' >"$P_ARCH/openspec/queue.md"
out="$(OPENSPEC_STUB_ARCHIVE_FAIL=1 run_boss run --project "$P_ARCH" --once --json)"
check_eq "archive fail: outcome" "archive_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "archive fail: paused status" "paused" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "archive fail: active kept" "archive-fail" "$(printf '%s' "$out" | jq -r '.active_change')"
check_eq "archive fail: next_change excludes active" "null" "$(printf '%s' "$out" | jq -r '.next_change // "null"')"
check_eq "archive fail: phase kept" "archive" "$(printf '%s' "$out" | jq -r '.phase')"
check_eq "archive fail: not archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "archive fail: result token" "archive_failed" "$(printf '%s' "$out" | jq -r '.last_result.status')"
check_eq "archive fail: active change dir kept" "present" "$([ -d "$P_ARCH/openspec/changes/archive-fail" ] && echo present || echo absent)"
check_eq "archive fail: no archive dir" "0" "$(ls -d "$P_ARCH"/openspec/changes/archive/*-archive-fail 2>/dev/null | wc -l | tr -d ' ')"
check_eq "archive fail: branch kept" "boss/archive-fail" "$(git -C "$P_ARCH" branch --show-current)"
check_eq "archive fail: base not merged" "0" "$(git -C "$P_ARCH" log master --oneline --grep='apply archive-fail' | wc -l | tr -d ' ')"

# A test-fix turn that changes no code runs the gate once more, because the
# cause may lie outside the change. The next one does not (the red result stays
# valid), the chat session is told; every attempt is counted.
new_stub_state fix-no-change
P_FNC="$TMP/proj-fix-no-change"
make_project "$P_FNC" $'[limits]\nmax_apply_fix_rounds = 2' $'[roles]\nplan = "opencode"\napply = "opencode"'
cat >"$STUB/fnc-gate.sh" <<'GATEEOF'
#!/usr/bin/env bash
echo "1 passed, 1 failed"
exit 1
GATEEOF
chmod +x "$STUB/fnc-gate.sh"
sed -i "s|^command = .*|command = \"$STUB/fnc-gate.sh\"|" "$P_FNC/boss.toml"
seed_change "$P_FNC" "fnc-one"
git -C "$P_FNC" add openspec/changes/fnc-one
git -C "$P_FNC" commit -qm "seed fnc-one"
seed_quota_active_state "$P_FNC" "fnc-one" apply
out="$(HERDR_NEVER_FIX=1 HERDR_FIX_NOTHING=1 run_boss run --project "$P_FNC" --once --json)"
check_eq "fix no change: budget pause after the counted attempts" "tests_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "fix no change: the gate ran once more, not three times" "2" "$(grep -c 'test gate for fnc-one: fail' "$P_FNC/.boss/journal.md" || true)"
check_contains "fix no change: reason journalled" "changed no code" "$(cat "$P_FNC/.boss/journal.md")"
check_eq "fix no change: the chat session was told" "true" "$(python3 "$ROOT/runtime/lib/boss_state.py" inbox-list "$P_FNC" | jq -e 'any(.[]; .kind == "no_effect")' >/dev/null && echo true || echo false)"
check_eq "fix no change: each fix prompt was sent" "2" "$(grep -c '^test-fix$' "$HERDR_STUB_LOG" || true)"

# The cause was outside the change and is gone: the second gate run is green
# and the change goes on without using up the budget.
new_stub_state fix-outside-cause
P_FOC="$TMP/proj-fix-outside-cause"
make_project "$P_FOC" $'[limits]\nmax_apply_fix_rounds = 3' $'[roles]\nplan = "opencode"\napply = "opencode"'
cat >"$STUB/foc-gate.sh" <<GATEEOF
#!/usr/bin/env bash
echo run >>"$STUB/foc-runs"
if [ "\$(grep -c . "$STUB/foc-runs")" -eq 1 ]; then echo "1 passed, 1 failed"; exit 1; fi
echo "2 passed, 0 failed"
GATEEOF
chmod +x "$STUB/foc-gate.sh"
sed -i "s|^command = .*|command = \"$STUB/foc-gate.sh\"|" "$P_FOC/boss.toml"
seed_change "$P_FOC" "foc-one"
git -C "$P_FOC" add openspec/changes/foc-one
git -C "$P_FOC" commit -qm "seed foc-one"
seed_quota_active_state "$P_FOC" "foc-one" apply
out="$(HERDR_NEVER_FIX=1 HERDR_FIX_NOTHING=1 run_boss run --project "$P_FOC" --once --json)"
check_eq "outside cause: change archived" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "outside cause: one fix prompt" "1" "$(grep -c '^test-fix$' "$HERDR_STUB_LOG" || true)"
check_eq "outside cause: two gate runs" "2" "$(grep -c . "$STUB/foc-runs")"

# A stored green result never replaces the gate: an answered question of a fix
# turn that was never delivered, or a stored failure older than a green manual
# run, must not carry untested code into a commit.
for green_case in answer dispatch; do
  new_stub_state "stored-green-$green_case"
  P_SG="$TMP/proj-stored-green-$green_case"
  make_project "$P_SG" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
  printf '#!/usr/bin/env bash\necho run >>"%s"\necho "2 passed, 0 failed"\n' "$STUB/sg-runs" >"$STUB/sg-gate.sh"
  chmod +x "$STUB/sg-gate.sh"
  sed -i "s|^command = .*|command = \"$STUB/sg-gate.sh\"|" "$P_SG/boss.toml"
  seed_change "$P_SG" "sg-one"
  git -C "$P_SG" add openspec/changes/sg-one
  git -C "$P_SG" commit -qm "seed sg-one"
  seed_quota_active_state "$P_SG" "sg-one" test
  jq --arg case "$green_case" '
    .last_test = {result: "pass", count: 1, command: "old", log: ""}
    | if $case == "answer" then
        .questions = [{id: "q-1", change: "sg-one", what: "test_fix", role: "apply", category: "technical", question: "x", answer: "y", delivered_at: null}]
      else .resume_dispatch = {kind: "tests_failed", source: "no_change", test: {result: "fail", count: 1, command: "old", log: ""}} end' \
    "$P_SG/.boss/state.json" >"$STUB/sg.json" && mv "$STUB/sg.json" "$P_SG/.boss/state.json"
  out="$(run_boss run --project "$P_SG" --once --json)"
  check_eq "stored green ($green_case): change archived" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
  check_eq "stored green ($green_case): the gate ran" "1" "$(grep -c . "$STUB/sg-runs" 2>/dev/null || true)"
  [ "$green_case" != answer ] || check_eq "stored green: the answer counts as delivered" "true" "$(jq -r '.questions[0].delivered_at != null' "$P_SG/.boss/state.json")"
  check_eq "stored green ($green_case): no fix prompt" "0" "$(grep -c '^test-fix$' "$HERDR_STUB_LOG" || true)"
done

finish_case
