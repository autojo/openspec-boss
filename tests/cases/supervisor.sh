#!/usr/bin/env bash
# Regression case: supervisor
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 30. Foreground supervisor lifecycle, lock/status and stop.
new_stub_state supervisor-lifecycle
P_SUP="$TMP/proj-supervisor"
make_project "$P_SUP"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_SUP" >"$STUB/sup.out" 2>"$STUB/sup.err" &
sup_pid=$!
wait_for_bg "supervisor: reaches idle" '[ -f "$P_SUP/.boss/supervisor.json" ] && [ "$(jq -r ".status // empty" "$P_SUP/.boss/supervisor.json")" = "idle" ]' "$sup_pid"
check_eq "supervisor: pid recorded" "$sup_pid" "$(jq -r '.pid' "$P_SUP/.boss/supervisor.json")"
sup_hash_before="$(sha256sum "$P_SUP/.boss/supervisor.json" | cut -d' ' -f1)"
err="$(run_boss_fail supervise --project "$P_SUP" 2>&1)"; rc=$?
check_eq "supervisor: second refused rc" "1" "$rc"
check_contains "supervisor: second refused token" "supervisor_locked" "$err"
check_eq "supervisor: second leaves state unchanged" "$sup_hash_before" "$(sha256sum "$P_SUP/.boss/supervisor.json" | cut -d' ' -f1)"
sup_status="$(run_boss status --project "$P_SUP" --json)"
check_eq "supervisor status: live true" "true" "$(printf '%s' "$sup_status" | jq -r '.supervisor.live')"
check_eq "supervisor status: idle" "idle" "$(printf '%s' "$sup_status" | jq -r '.supervisor.status')"
check_eq "supervisor status: pid" "$sup_pid" "$(printf '%s' "$sup_status" | jq -r '.supervisor.pid')"
sup_text="$(run_boss status --project "$P_SUP")"
check_contains "supervisor status text: live line" "supervisor: idle (pid $sup_pid) live" "$sup_text"
sup_help="$(run_boss --help 2>&1)"
check_contains "supervisor help: supervise verb" "boss supervise [--project <path>]" "$sup_help"
check_contains "supervisor journal: started" "supervisor started (pid $sup_pid)" "$(cat "$P_SUP/.boss/journal.md")"
check_contains "supervisor log: started" "supervisor started pid=$sup_pid" "$(cat "$P_SUP/.boss/supervisor.log")"
sup_stop="$(run_boss stop --project "$P_SUP" --json)"
check_eq "supervisor stop: marker requested" "true" "$(printf '%s' "$sup_stop" | jq -r '.supervisor_stop_requested')"
wait_bounded "$sup_pid" 10; sup_rc=$?
check_eq "supervisor stop: exits zero" "0" "$sup_rc"
check_eq "supervisor stop: state stopped" "stopped" "$(jq -r '.status' "$P_SUP/.boss/supervisor.json")"
check_eq "supervisor stop: stop reason" "operator_stop" "$(jq -r '.stop_reason' "$P_SUP/.boss/supervisor.json")"
check_eq "supervisor stop: status not live" "false" "$(run_boss status --project "$P_SUP" --json | jq -r '.supervisor.live')"
check_eq "supervisor stop: marker present until next start" "present" "$([ -f "$P_SUP/.boss/supervisor.stop" ] && echo present || echo absent)"
# Stale supervisor state is reported truthfully and a fresh start recovers it.
jq -n '{status: "running", pid: 999999, started_at: "2026-01-01T00:00:00+0000", updated_at: "2026-01-01T00:00:00+0000"}' >"$P_SUP/.boss/supervisor.json"
sup_stale="$(run_boss status --project "$P_SUP" --json)"
check_eq "supervisor stale: status" "stale" "$(printf '%s' "$sup_stale" | jq -r '.supervisor.status')"
check_eq "supervisor stale: flagged" "true" "$(printf '%s' "$sup_stale" | jq -r '.supervisor.stale')"
check_eq "supervisor stale: not live" "false" "$(printf '%s' "$sup_stale" | jq -r '.supervisor.live')"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_SUP" >"$STUB/sup2.out" 2>"$STUB/sup2.err" &
sup_pid2=$!
wait_for_bg "supervisor: stale recovery starts" '[ -f "$P_SUP/.boss/supervisor.json" ] && [ "$(jq -r ".pid // 0" "$P_SUP/.boss/supervisor.json")" = "'"$sup_pid2"'" ] && [ "$(jq -r ".status // empty" "$P_SUP/.boss/supervisor.json")" = "idle" ]' "$sup_pid2"
check_eq "supervisor stale recovery: old stop token ignored" "$(cat "$P_SUP/.boss/supervisor.stop")" "$(jq -r '.stop_baseline' "$P_SUP/.boss/supervisor.json")"
run_boss stop --project "$P_SUP" --json >/dev/null
wait_bounded "$sup_pid2" 10 >/dev/null || true

# 31. Supervisor stop while waiting for an answer and while a child runs.
new_stub_state supervisor-stop-wait
P_SUP_SW="$TMP/proj-supervisor-stop-wait"
make_project "$P_SUP_SW" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
sed -i "s|^command = .*|command = \"$SUP_GATE\"|" "$P_SUP_SW/boss.toml"
printf -- '- [ ] sup-sw — pending\n' >"$P_SUP_SW/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_SUP_SW" --once --json)"
sw_id="$(jq -r '.pending_request.id // empty' "$P_SUP_SW/.boss/state.json")"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_SUP_SW" >"$STUB/sw.out" 2>"$STUB/sw.err" &
sw_pid=$!
wait_for_bg "supervisor stop-wait: waiting request" '[ -f "$P_SUP_SW/.boss/supervisor.json" ] && [ "$(jq -r ".status // empty" "$P_SUP_SW/.boss/supervisor.json")" = "waiting_request" ] && [ "$(jq -r ".waiting_request_id // empty" "$P_SUP_SW/.boss/supervisor.json")" = "'"$sw_id"'" ]' "$sw_pid"
sup_sw_status="$(run_boss status --project "$P_SUP_SW" --json)"
check_eq "supervisor waiting status: status" "waiting_request" "$(printf '%s' "$sup_sw_status" | jq -r '.supervisor.status')"
check_eq "supervisor waiting status: request id" "$sw_id" "$(printf '%s' "$sup_sw_status" | jq -r '.supervisor.waiting_request_id')"
check_contains "supervisor waiting status text: request id" "waiting_request=$sw_id" "$(run_boss status --project "$P_SUP_SW")"
run_boss stop --project "$P_SUP_SW" --json >/dev/null
wait_bounded "$sw_pid" 10 >/dev/null || true
check_eq "supervisor stop-wait: request cancelled" "null" "$(jq -r '.pending_request // "null"' "$P_SUP_SW/.boss/state.json")"
check_eq "supervisor stop-wait: supervisor stopped" "stopped" "$(jq -r '.status' "$P_SUP_SW/.boss/supervisor.json")"
check_eq "supervisor stop-wait: paused state" "true" "$(jq -r '.paused' "$P_SUP_SW/.boss/state.json")"

new_stub_state supervisor-stop-child
P_SUP_SC="$TMP/proj-supervisor-stop-child"
make_project "$P_SUP_SC"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_SUP_SC/boss.toml"
printf -- '- [ ] sup-sc — pending\n' >"$P_SUP_SC/openspec/queue.md"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 HERDR_APPLY_SLEEP_S=2 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_SUP_SC" >"$STUB/sc.out" 2>"$STUB/sc.err" &
sc_pid=$!
wait_for_bg "supervisor stop-child: apply phase reached" '[ -f "$P_SUP_SC/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_SUP_SC/.boss/state.json")" = "apply" ]' "$sc_pid"
kill -TERM "$sc_pid"
wait_for_bg "supervisor stop-child: stop through signal" '[ -f "$P_SUP_SC/.boss/supervisor.stop" ]' "$sc_pid"
check_eq "supervisor stop-child: status while waiting" "stopping" "$(run_boss status --project "$P_SUP_SC" --json | jq -r '.supervisor.status')"
check_eq "supervisor stop-child: run lock still held" "true" "$(run_boss status --project "$P_SUP_SC" --json | jq -r '.lock.held')"
wait_bounded "$sc_pid" 15; sc_rc=$?
check_eq "supervisor stop-child: exits zero" "0" "$sc_rc"
check_eq "supervisor stop-child: supervisor stopped" "stopped" "$(jq -r '.status' "$P_SUP_SC/.boss/supervisor.json")"
check_eq "supervisor stop-child: no archive" "0" "$(git -C "$P_SUP_SC" log --oneline --grep='archive sup-sc' | wc -l | tr -d ' ')"
check_eq "supervisor stop-child: paused" "true" "$(jq -r '.paused' "$P_SUP_SC/.boss/state.json")"
check_eq "supervisor stop-child: one child only" "1" "$(grep -c 'child mode=' "$P_SUP_SC/.boss/supervisor.log" || true)"
check_eq "supervisor stop-child: branch remains inspectable" "boss/sup-sc" "$(git -C "$P_SUP_SC" branch --show-current)"

# 32. Supervisor waits without auto-answer, then auto-resumes after boss answer;
# operator inspect exits cleanly.
new_stub_state supervisor-answer
P_SUP_ANS="$TMP/proj-supervisor-answer"
make_project "$P_SUP_ANS" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
sed -i "s|^command = .*|command = \"$SUP_GATE\"|" "$P_SUP_ANS/boss.toml"
printf -- '- [ ] sup-ans — pending\n' >"$P_SUP_ANS/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_SUP_ANS" --once --json)"
ans_sup_id="$(jq -r '.pending_request.id // empty' "$P_SUP_ANS/.boss/state.json")"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 HERDR_NEVER_FIX=0 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_SUP_ANS" >"$STUB/ans.out" 2>"$STUB/ans.err" &
ans_pid=$!
wait_for_bg "supervisor answer: waiting request" '[ -f "$P_SUP_ANS/.boss/supervisor.json" ] && [ "$(jq -r ".status // empty" "$P_SUP_ANS/.boss/supervisor.json")" = "waiting_request" ] && [ "$(jq -r ".waiting_request_id // empty" "$P_SUP_ANS/.boss/supervisor.json")" = "'"$ans_sup_id"'" ]' "$ans_pid"
sleep 0.2
check_eq "supervisor answer: no auto answer" "pending" "$(jq -r '.pending_request.status' "$P_SUP_ANS/.boss/state.json")"
check_eq "supervisor answer: no work before answer" "0" "$(grep -c 'detected answer' "$P_SUP_ANS/.boss/journal.md" || true)"
run_boss answer "$ans_sup_id" continue --project "$P_SUP_ANS" --json >/dev/null
wait_for_bg "supervisor answer: auto-resume archives" '[ -f "$P_SUP_ANS/.boss/state.json" ] && [ "$(jq -r ".active_change // empty" "$P_SUP_ANS/.boss/state.json")" = "" ] && [ "$(jq -r ".status // empty" "$P_SUP_ANS/.boss/state.json")" = "idle" ] && [ "$(jq -r ".status // empty" "$P_SUP_ANS/.boss/supervisor.json")" = "idle" ]' "$ans_pid"
check_eq "supervisor answer: resume journal once" "1" "$(grep -c 'detected answer for operator request' "$P_SUP_ANS/.boss/journal.md" || true)"
check_eq "supervisor answer: resume child finished" "1" "$(grep -c 'supervisor child (resume) exited code 0 outcome no_next_change' "$P_SUP_ANS/.boss/journal.md" || true)"
check_eq "supervisor answer: archived change" "1" "$(ls -d "$P_SUP_ANS"/openspec/changes/archive/*-sup-ans 2>/dev/null | wc -l | tr -d ' ')"
check_eq "supervisor answer: fix dispatched and gate green" "present" "$([ -f "$P_SUP_ANS/fixed" ] && echo present || echo absent)"
run_boss stop --project "$P_SUP_ANS" --json >/dev/null
wait_bounded "$ans_pid" 10 >/dev/null || true

new_stub_state supervisor-inspect
P_SUP_INSP="$TMP/proj-supervisor-inspect"
make_project "$P_SUP_INSP" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
sed -i "s|^command = .*|command = \"$SUP_GATE\"|" "$P_SUP_INSP/boss.toml"
printf -- '- [ ] sup-insp — pending\n' >"$P_SUP_INSP/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_SUP_INSP" --once --json)"
insp_id="$(jq -r '.pending_request.id // empty' "$P_SUP_INSP/.boss/state.json")"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_SUP_INSP" >"$STUB/insp.out" 2>"$STUB/insp.err" &
insp_pid=$!
wait_for_bg "supervisor inspect: waiting request" '[ -f "$P_SUP_INSP/.boss/supervisor.json" ] && [ "$(jq -r ".status // empty" "$P_SUP_INSP/.boss/supervisor.json")" = "waiting_request" ]' "$insp_pid"
run_boss answer "$insp_id" inspect --project "$P_SUP_INSP" --json >/dev/null
wait_bounded "$insp_pid" 10; insp_rc=$?
check_eq "supervisor inspect: exits zero" "0" "$insp_rc"
check_eq "supervisor inspect: stopped state" "stopped" "$(jq -r '.status' "$P_SUP_INSP/.boss/supervisor.json")"
check_eq "supervisor inspect: stop reason" "operator_inspect" "$(jq -r '.stop_reason' "$P_SUP_INSP/.boss/supervisor.json")"
check_eq "supervisor inspect: child outcome" "operator_inspect" "$(jq -r '.child_outcome' "$P_SUP_INSP/.boss/supervisor.json")"
check_eq "supervisor inspect: request consumed" "null" "$(jq -r '.pending_request // "null"' "$P_SUP_INSP/.boss/state.json")"
check_eq "supervisor inspect: stays paused" "true" "$(jq -r '.paused' "$P_SUP_INSP/.boss/state.json")"

# 33. Idle queue watching, crash retry/backoff and run-lock wait.
new_stub_state supervisor-idle
P_SUP_IDLE="$TMP/proj-supervisor-idle"
make_project "$P_SUP_IDLE"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_SUP_IDLE" >"$STUB/idle.out" 2>"$STUB/idle.err" &
idle_pid=$!
wait_for_bg "supervisor idle: idle state" '[ -f "$P_SUP_IDLE/.boss/supervisor.json" ] && [ "$(jq -r ".status // empty" "$P_SUP_IDLE/.boss/supervisor.json")" = "idle" ] && grep -q "supervisor idle" "$P_SUP_IDLE/.boss/journal.md"' "$idle_pid"
idle_journal_lines="$(wc -l <"$P_SUP_IDLE/.boss/journal.md" | tr -d ' ')"
sleep 0.25
check_eq "supervisor idle: journal quiet" "$idle_journal_lines" "$(wc -l <"$P_SUP_IDLE/.boss/journal.md" | tr -d ' ')"
check_eq "supervisor idle: one idle line" "1" "$(grep -c 'supervisor idle' "$P_SUP_IDLE/.boss/journal.md" || true)"
printf -- '- [ ] sup-idle — pending\n' >"$P_SUP_IDLE/openspec/queue.md"
wait_for_bg "supervisor idle: picks up new queue work" 'ls -d "$P_SUP_IDLE"/openspec/changes/archive/*-sup-idle >/dev/null 2>&1' "$idle_pid"
check_eq "supervisor idle: archived new work" "1" "$(ls -d "$P_SUP_IDLE"/openspec/changes/archive/*-sup-idle 2>/dev/null | wc -l | tr -d ' ')"
run_boss stop --project "$P_SUP_IDLE" --json >/dev/null
wait_bounded "$idle_pid" 10 >/dev/null || true

new_stub_state supervisor-retry
P_SUP_FAIL="$TMP/proj-supervisor-fail"
make_project "$P_SUP_FAIL"
sed -i 's|^timeout_s = .*|timeout_s = 0|' "$P_SUP_FAIL/boss.toml"
printf -- '- [ ] sup-fail — pending\n' >"$P_SUP_FAIL/openspec/queue.md"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=20 BOSS_SUPERVISOR_RETRY_BASE_MS=10 BOSS_SUPERVISOR_RETRY_MAX_MS=20 BOSS_SUPERVISOR_MAX_RETRIES=2 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_SUP_FAIL" >"$STUB/fail.out" 2>"$STUB/fail.err" &
fail_pid=$!
wait_bounded "$fail_pid" 10; fail_rc=$?
check_eq "supervisor retry: exits nonzero after cap" "1" "$fail_rc"
check_eq "supervisor retry: failed state" "failed" "$(jq -r '.status' "$P_SUP_FAIL/.boss/supervisor.json")"
check_eq "supervisor retry: one run_failed message" "1" \
  "$(run_boss inbox --all --project "$P_SUP_FAIL" --json | jq '[.messages[] | select(.kind == "run_failed")] | length')"
check_eq "supervisor retry: attempt count" "3" "$(jq -r '.retry_attempt' "$P_SUP_FAIL/.boss/supervisor.json")"
check_eq "supervisor retry: last error recorded" "true" "$(jq -r '(.last_error // "") | length > 0' "$P_SUP_FAIL/.boss/supervisor.json")"
check_eq "supervisor retry: three child attempts" "3" "$(grep -c 'supervisor child (run) exited code 1' "$P_SUP_FAIL/.boss/journal.md" || true)"
check_contains "supervisor retry: retry journal 1" "supervisor retry 1/2 scheduled" "$(cat "$P_SUP_FAIL/.boss/journal.md")"
check_contains "supervisor retry: retry journal 2" "supervisor retry 2/2 scheduled" "$(cat "$P_SUP_FAIL/.boss/journal.md")"
check_contains "supervisor retry: failed journal" "supervisor failed after 3 failed child attempt" "$(cat "$P_SUP_FAIL/.boss/journal.md")"

new_stub_state supervisor-runlock
P_SUP_LOCK="$TMP/proj-supervisor-runlock"
make_project "$P_SUP_LOCK"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_SUP_LOCK/boss.toml"
printf -- '- [ ] sup-lock — pending\n' >"$P_SUP_LOCK/openspec/queue.md"
mkdir -p "$P_SUP_LOCK/.boss"
(
  flock -x 8
  printf '%s\n' "$(self_pid)" >"$P_SUP_LOCK/.boss/run.lock"
  touch "$STUB/lock-ready"
  wait_for '[ -f "$STUB/lock-release" ]'
) 8<>"$P_SUP_LOCK/.boss/run.lock" &
lock_pid=$!
wait_for_bg "supervisor run-locked: holder ready" '[ -f "$STUB/lock-ready" ]' "$lock_pid"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 BOSS_SUPERVISOR_RETRY_BASE_MS=10 BOSS_SUPERVISOR_MAX_RETRIES=2 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_SUP_LOCK" >"$STUB/lock.out" 2>"$STUB/lock.err" &
lock_sup_pid=$!
wait_for_bg "supervisor run-locked: waits without retry cap" '[ -f "$P_SUP_LOCK/.boss/supervisor.json" ] && [ "$(jq -r ".last_error // empty" "$P_SUP_LOCK/.boss/supervisor.json")" = "run_locked" ] && [ "$(jq -r ".retry_attempt // 0" "$P_SUP_LOCK/.boss/supervisor.json")" = "0" ]' "$lock_sup_pid"
sleep 0.3
check_eq "supervisor run-locked: holder shown" "$lock_pid" "$(jq -r '.lock_owner_pid' "$P_SUP_LOCK/.boss/supervisor.json")"
check_eq "supervisor run-locked: JSON holder shown" "$lock_pid" "$(run_boss status --project "$P_SUP_LOCK" --json | jq -r '.lock.owner_pid')"
check_contains "supervisor run-locked: text holder shown" "owner_pid=$lock_pid" "$(run_boss status --project "$P_SUP_LOCK")"
check_eq "supervisor run-locked: no child starts while held" "0" "$(grep -c 'child mode=' "$P_SUP_LOCK/.boss/supervisor.log" || true)"
check_eq "supervisor run-locked: no active child while held" "null" "$(jq -r '.child_pid' "$P_SUP_LOCK/.boss/supervisor.json")"
touch "$STUB/lock-release"
wait "$lock_pid" 2>/dev/null || true
wait_for_bg "supervisor run-locked: advances after lock release" 'ls -d "$P_SUP_LOCK"/openspec/changes/archive/*-sup-lock >/dev/null 2>&1 && grep -q "outcome=no_next_change" "$P_SUP_LOCK/.boss/supervisor.log"' "$lock_sup_pid"
check_eq "supervisor run-locked: one child completed" "1" "$(grep -c 'child mode=' "$P_SUP_LOCK/.boss/supervisor.log" || true)"
check_eq "supervisor run-locked: retry cap untouched" "0" "$(jq -r '.retry_attempt' "$P_SUP_LOCK/.boss/supervisor.json")"
check_eq "supervisor run-locked: one wait journal line" "1" "$(grep -c 'waiting for the project run lock (run_locked)' "$P_SUP_LOCK/.boss/journal.md" || true)"
run_boss stop --project "$P_SUP_LOCK" --json >/dev/null
wait_bounded "$lock_sup_pid" 10 >/dev/null || true

# A live suite owns both locks through its process group's shutdown.
new_stub_state supervisor-live-suite
P_LIVE="$TMP/proj-live-suite"
make_project "$P_LIVE"
seed_change "$P_LIVE" live-suite
git -C "$P_LIVE" add openspec/changes/live-suite
git -C "$P_LIVE" commit -qm "seed live suite"
seed_quota_active_state "$P_LIVE" live-suite test
cat >"$STUB/long-suite" <<'EOF'
#!/usr/bin/env bash
trap '' TERM
sleep 120 &
printf '%s\n' "$!" >"$PWD/.boss/test-descendant"
wait
EOF
chmod +x "$STUB/long-suite"
sed -i "s|^command = .*|command = \"$STUB/long-suite\"|; s|^timeout_s = .*|timeout_s = 120|" "$P_LIVE/boss.toml"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 bash "$ROOT/runtime/bin/boss" supervise --project "$P_LIVE" >"$STUB/out" 2>"$STUB/err" &
live_pid=$!
wait_for_bg "live suite: descendant started" '[ -s "$P_LIVE/.boss/test-descendant" ]' "$live_pid"
live_descendant="$(cat "$P_LIVE/.boss/test-descendant")"
kill -TERM "$live_pid"
wait_for_bg "live suite: still stopping" '[ -f "$P_LIVE/.boss/supervisor.stop" ] && [ "$(jq -r .status "$P_LIVE/.boss/test-operation.json")" = stopping ]' "$live_pid"
check_eq "live suite: CLI reports stopping" "stopping" "$(run_boss stop --project "$P_LIVE" --json | jq -r .status)"
check_contains "live suite: text reports stopping" "status: stopping" "$(run_boss status --project "$P_LIVE")"
check_contains "live suite: overlapping start refused" "run_locked" "$(run_boss_fail run --project "$P_LIVE" --once)"
wait_bounded "$live_pid" 15; live_rc=$?
check_eq "live suite: supervisor clean stop" "0" "$live_rc"
check_eq "live suite: cancelled operation" "interrupted" "$(jq -r .status "$P_LIVE/.boss/test-operation.json")"
check_eq "live suite: descendant cannot execute" "0" "$(ps -o stat= -p "$live_descendant" | awk 'NF && $1 !~ /^Z/ { n++ } END {print n+0}')"
check_eq "live suite: no previous interrupted pass" "null" "$(jq -r .last_test "$P_LIVE/.boss/state.json")"
check_eq "live suite: locks released" "true" "$(if flock -n "$P_LIVE/.boss/run.lock" -c : && flock -n "$STATE/locks/suite.lock" -c :; then echo true; fi)"
# Simulate stale recorded activity after the process group has exited.
jq '.status = "running"' "$P_LIVE/.boss/test-operation.json" >"$STUB/stale.json"
mv "$STUB/stale.json" "$P_LIVE/.boss/test-operation.json"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_LIVE/boss.toml"
out="$(run_boss run --project "$P_LIVE" --once --json)"
check_eq "live suite: restart runs a fresh gate" "pass" "$(jq -r '.last_result.status // "" | if . == "archived" then "pass" else . end' <<<"$out")"
check_eq "live suite: restart archives change" "live-suite" "$(jq -r '.archived[0].change' <<<"$out")"

# Stop while a separate project's suite has ownership.
new_stub_state supervisor-foreign-suite-lock
P_FOREIGN="$TMP/proj-foreign-suite-wait"
make_project "$P_FOREIGN"
seed_quota_active_state "$P_FOREIGN" foreign-suite test
mkdir -p "$STATE/locks"
(
  flock -x 9
  printf '{"project":"other-project","pid":%s}\n' "$(self_pid)" >"$STATE/locks/suite.lock"
  touch "$STUB/foreign-ready"
  wait_for '[ -f "$STUB/foreign-release" ]'
) 9<>"$STATE/locks/suite.lock" &
foreign_pid=$!
wait_for_bg "foreign suite: holder ready" '[ -f "$STUB/foreign-ready" ]' "$foreign_pid"
run_boss_bg supervise --project "$P_FOREIGN" >"$STUB/out" 2>"$STUB/err" &
foreign_sup=$!
wait_for_bg "foreign suite: acceptance waits" '[ -f "$P_FOREIGN/.boss/test-operation.json" ] && [ "$(jq -r .status "$P_FOREIGN/.boss/test-operation.json")" = waiting_suite_lock ]' "$foreign_sup"
check_eq "foreign suite: start time absent while waiting" "null" "$(jq -r .started_at "$P_FOREIGN/.boss/test-operation.json")"
check_eq "foreign suite: live holder shown" "other-project" "$(run_boss status --project "$P_FOREIGN" --json | jq -r '.current_test.holder.project')"
check_contains "foreign suite: text describes the wait" "test: waiting for suite lock" "$(run_boss status --project "$P_FOREIGN")"
run_boss stop --project "$P_FOREIGN" --json >/dev/null
wait_bounded "$foreign_sup" 5; foreign_rc=$?
check_eq "foreign suite: supervisor exits before holder releases" "0" "$foreign_rc"
check_eq "foreign suite: only wait cancelled" "interrupted" "$(jq -r .status "$P_FOREIGN/.boss/test-operation.json")"
check_eq "foreign suite: unrelated lock still held" "true" "$(if ! flock -n "$STATE/locks/suite.lock" -c :; then echo true; fi)"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|; s|^timeout_s = .*|timeout_s = 1|' "$P_FOREIGN/boss.toml"
run_boss_bg run --project "$P_FOREIGN" --once --json >"$STUB/wait-budget" 2>"$STUB/wait-budget.err" &
test_budget_pid=$!
wait_for_bg "foreign suite: second attempt waits again" '[ "$(jq -r .status "$P_FOREIGN/.boss/test-operation.json")" = waiting_suite_lock ]' "$test_budget_pid"
sleep 1.2
touch "$STUB/foreign-release"
wait "$foreign_pid" 2>/dev/null || true
wait_bounded "$test_budget_pid" 12
check_eq "foreign suite: lock wait does not spend test timeout" "pass" "$(jq -r .last_test.result "$STUB/wait-budget")"

# The queue mode keeps archive progress across replacement children.
new_stub_state queue-drain
P_DRAIN="$TMP/proj-queue-drain"
make_project "$P_DRAIN"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_DRAIN/boss.toml"
printf 'Keep improving the project.\n' >"$P_DRAIN/openspec/goal.md"
printf -- '- [ ] drain-one — pending\n- [ ] drain-two — pending\n' >"$P_DRAIN/openspec/queue.md"
seed_change "$P_DRAIN" drain-one
git -C "$P_DRAIN" add openspec
git -C "$P_DRAIN" commit -qm "seed queue"
seed_quota_active_state "$P_DRAIN" drain-one test
run_id="fixture-queue"
jq --arg id "$run_id" '.queue_run = {id:$id, archived:[{change:"previous-child"}]}' \
  "$P_DRAIN/.boss/state.json" >"$STUB/state"
mv "$STUB/state" "$P_DRAIN/.boss/state.json"
BOSS_QUEUE_LAUNCH_ID="$run_id" BOSS_SUPERVISOR_POLL_MS=50 run_boss_bg supervise --project "$P_DRAIN" >"$STUB/out" 2>"$STUB/err" &
drain_pid=$!
wait_bounded "$drain_pid" 60; drain_rc=$?
check_eq "queue drain: supervisor exits" "0" "$drain_rc"
check_eq "queue drain: terminal outcome" "queue_drained" "$(jq -r .status "$P_DRAIN/.boss/supervisor.json")"
check_eq "queue drain: persisted progress and order" "previous-child,drain-one,drain-two" "$(jq -r '.queue_run.archived | map(.change) | join(",")' "$P_DRAIN/.boss/state.json")"
check_eq "queue drain: no goal-derived change" "2" "$(grep -c ' — done$' "$P_DRAIN/openspec/queue.md")"
check_eq "queue drain: archive count belongs to run" "3" "$(jq -r .archived_count "$P_DRAIN/.boss/supervisor.json")"
BOSS_QUEUE_LAUNCH_ID="empty-queue" run_boss supervise --project "$P_DRAIN" >/dev/null
check_eq "queue drain: empty queue completes" "0" "$(jq -r .archived_count "$P_DRAIN/.boss/supervisor.json")"

new_stub_state queue-launch
P_LAUNCH="$TMP/proj-queue-launch"
make_project "$P_LAUNCH"
seed_change "$P_LAUNCH" launch-one
git -C "$P_LAUNCH" add openspec
git -C "$P_LAUNCH" commit -qm "seed launch"
seed_quota_active_state "$P_LAUNCH" launch-one test
jq '.last_test = {result:"pass", log:"historical.log"}' "$P_LAUNCH/.boss/state.json" >"$STUB/historical"
mv "$STUB/historical" "$P_LAUNCH/.boss/state.json"
write_wait_suite_stub "$STUB/wait-suite"
sed -i "s|^command = .*|command = \"$STUB/wait-suite\"|; s|^timeout_s = .*|timeout_s = 30|" "$P_LAUNCH/boss.toml"
run_boss_bg queue run --project "$P_LAUNCH" --json >"$STUB/start-one" &
launch_one=$!
run_boss_bg queue run --project "$P_LAUNCH" --json >"$STUB/start-two" &
launch_two=$!
wait_bounded "$launch_one" 12; one_rc=$?
wait_bounded "$launch_two" 12; two_rc=$?
check_eq "queue launch: both callers return" "0/0" "$one_rc/$two_rc"
check_eq "queue launch: same owner" "$(jq -r .run_id "$STUB/start-one")" "$(jq -r .run_id "$STUB/start-two")"
check_eq "queue launch: one supervised start" "1" "$(grep -c 'supervisor started' "$P_LAUNCH/.boss/supervisor.log" || true)"
wait_for_bg "queue launch: test proceeds after both callers exit" '[ -f "$P_LAUNCH/.boss/test-operation.json" ] && [ "$(jq -r .status "$P_LAUNCH/.boss/test-operation.json")" = running ]'
live_status="$(run_boss status --project "$P_LAUNCH" --json)"
check_eq "live status: tests running" "tests_running" "$(jq -r .activity <<<"$live_status")"
check_eq "live status: log is different from last test" "true" "$(jq -r '.current_test.log != .last_test.log' <<<"$live_status")"
wait_for_bg "live status: elapsed time increases" '[ "$(run_boss status --project "$P_LAUNCH" --json | jq -r .current_test.elapsed_s)" -gt "$(jq -r .current_test.elapsed_s <<<"$live_status")" ]'
view_run="$(jq -er .run_id "$STUB/start-one")"
view_tab="$(jq -er .status_tab.tab_id "$STUB/start-one")"
check_eq "queue view: both calls reuse tab" "$view_tab" "$(jq -r .status_tab.tab_id "$STUB/start-two")"
check_eq "queue view: just one no-focus tab" "1" "$(grep -c -- '--label Boss queue --no-focus' "$HERDR_STUB_LOG" || true)"
run_boss_bg __queue-view-watch "$P_LAUNCH" "$view_run" "$view_tab" >"$STUB/watch-text" &
view_pid=$!
wait_for_bg "queue view: active test output shown" 'grep -q "fixture test progress" "$STUB/watch-text"' "$view_pid"
rm "$STUB/queue-tab"
run_boss queue run --project "$P_LAUNCH" --json >"$STUB/reopen"
check_eq "queue view: reopened for the same run" "$view_run" "$(jq -r '.status_tab.run_id' "$STUB/reopen")"
check_eq "queue view: missing tab recreated once" "2" "$(grep -c -- '--label Boss queue --no-focus' "$HERDR_STUB_LOG" || true)"
touch "$P_LAUNCH/.boss/allow-suite"
wait_for_bg "queue launch: detached run drains" '[ "$(jq -r .status "$P_LAUNCH/.boss/supervisor.json")" = queue_drained ]'
check_eq "live status: queue drained" "queue_drained" "$(run_boss status --project "$P_LAUNCH" --json | jq -r .activity)"
wait_bounded "$view_pid" 10
check_contains "queue view: terminal count shown" "Queue drained · 1 archived" "$(cat "$STUB/watch-text")"
P_NO_VIEW="$TMP/proj-queue-no-view"
make_project "$P_NO_VIEW"
view_result="$(HERDR_STUB_PANE_RUN_FAIL=1 run_boss queue run --project "$P_NO_VIEW" --json)"
check_eq "queue view: pane failure reported separately" "unavailable" "$(jq -r .status_tab.status <<<"$view_result")"
wait_for_bg "queue view: CLI works without tab" '[ "$(run_boss status --project "$P_NO_VIEW" --json | jq -r .activity)" = queue_drained ]'

new_stub_state queue-existing-owners
write_wait_suite_stub "$STUB/wait-suite"
P_OWNER="$TMP/proj-queue-owner"
make_project "$P_OWNER"
seed_quota_active_state "$P_OWNER" foreground-one test
sed -i "s|^command = .*|command = \"$STUB/wait-suite\"|; s|^timeout_s = .*|timeout_s = 30|" "$P_OWNER/boss.toml"
run_boss_bg run --project "$P_OWNER" --once --json >"$STUB/foreground" &
owner_pid=$!
wait_for_bg "queue launch: standalone gate runs" '[ -f "$P_OWNER/.boss/test-operation.json" ] && [ "$(jq -r .status "$P_OWNER/.boss/test-operation.json")" = running ]' "$owner_pid"
check_eq "queue launch: keep existing foreground owner" "existing/foreground" "$(run_boss queue run --project "$P_OWNER" --json | jq -r '.action + "/" + .mode')"
run_boss stop --project "$P_OWNER" >/dev/null
wait_bounded "$owner_pid" 10
P_WATCH="$TMP/proj-existing-watch"
make_project "$P_WATCH"
run_boss_bg supervise --project "$P_WATCH" >"$STUB/watch" 2>&1 &
watch_pid=$!
wait_for_bg "queue launch: continuous owner ready" '[ -f "$P_WATCH/.boss/supervisor.json" ] && [ "$(jq -r .status "$P_WATCH/.boss/supervisor.json")" = idle ]' "$watch_pid"
check_eq "queue launch: keep existing continuous owner" "existing/continuous" "$(run_boss queue run --project "$P_WATCH" --json | jq -r '.action + "/" + .mode')"
run_boss stop --project "$P_WATCH" >/dev/null
wait_bounded "$watch_pid" 10

new_stub_state queue-startup-race
P_RACE="$TMP/proj-queue-startup-race"
make_project "$P_RACE"
printf -- '- [ ] race-one — pending\n' >"$P_RACE/openspec/queue.md"
mkdir -p "$P_RACE/.boss"
cat >"$STUB/delayed-supervisor" <<'EOF'
#!/usr/bin/env bash
touch .boss/launcher-entered
while [ ! -f .boss/launcher-release ]; do sleep 0.05; done
exec bash "$QUEUE_TEST_RUNTIME" "$@"
EOF
QUEUE_TEST_RUNTIME="$ROOT/runtime/bin/boss" PATH="$BIN:$PATH" HOME="$HOMEDIR" \
  BOSS_STATE_DIR="$STATE" HERDR_ENV=1 python3 "$ROOT/runtime/lib/boss_process.py" start-queue "$P_RACE" "$STUB/delayed-supervisor" 8 >"$STUB/race" &
race_pid=$!
wait_for_bg "queue launch: start in flight before supervisor lock" '[ -f "$P_RACE/.boss/launcher-entered" ]' "$race_pid"
run_boss stop --project "$P_RACE" >/dev/null
touch "$P_RACE/.boss/launcher-release"
wait_bounded "$race_pid" 10
wait_for_bg "queue launch: newer stop honored" '[ -f "$P_RACE/.boss/supervisor.json" ] && [ "$(jq -r .status "$P_RACE/.boss/supervisor.json")" = stopped ]'
check_eq "queue launch: newer stop prevents child" "0" "$(grep -c 'child mode=' "$P_RACE/.boss/supervisor.log" || true)"

P_FAILED_START="$TMP/proj-queue-start-failure"
make_project "$P_FAILED_START"
printf 'exit 42\n' >"$STUB/fails"
start_failure="$(python3 "$ROOT/runtime/lib/boss_process.py" start-queue "$P_FAILED_START" "$STUB/fails" 3)"
check_eq "queue launch: failure has explicit status" "startup_failed" "$(jq -r .status <<<"$start_failure")"
check_eq "queue launch: no fabricated supervisor state" "false" "$(if [ -f "$P_FAILED_START/.boss/supervisor.json" ]; then echo true; else echo false; fi)"

mkdir -p "$P_FAILED_START/.boss"
printf '{"pid":999999,"mode":"queue","status":"running","run_id":"stale-fixture"}\n' >"$P_FAILED_START/.boss/supervisor.json"
check_eq "queue launch: recover stale run identity" "stale-fixture" "$(run_boss queue run --project "$P_FAILED_START" --json | jq -r .run_id)"
wait_for_bg "queue launch: recovered empty queue drains" '[ "$(jq -r .status "$P_FAILED_START/.boss/supervisor.json")" = queue_drained ]'

new_stub_state queue-request
P_QUEUE_REQUEST="$TMP/proj-queue-request"
make_project "$P_QUEUE_REQUEST" $'[limits]\nmax_apply_fix_rounds = 1'
printf -- '- [ ] queue-request — pending\n' >"$P_QUEUE_REQUEST/openspec/queue.md"
printf 'Keep improving the project.\n' >"$P_QUEUE_REQUEST/openspec/goal.md"
git -C "$P_QUEUE_REQUEST" add openspec
git -C "$P_QUEUE_REQUEST" commit -qm "seed queue and goal"
HERDR_NEVER_FIX=1 run_boss run --project "$P_QUEUE_REQUEST" --once --json >/dev/null 2>"$STUB/pause"
queue_request_id="$(jq -er .pending_request.id "$P_QUEUE_REQUEST/.boss/state.json")"
request_start="$(HERDR_NEVER_FIX=0 BOSS_SUPERVISOR_POLL_MS=50 run_boss queue run --project "$P_QUEUE_REQUEST" --json)"
wait_for_bg "queue request: existing request is visible" '[ "$(jq -r .status "$P_QUEUE_REQUEST/.boss/supervisor.json")" = waiting_request ]'
request_repeat="$(run_boss queue run --project "$P_QUEUE_REQUEST" --json)"
check_eq "queue request: still the same run" "$(jq -r .run_id <<<"$request_start")" "$(jq -r .run_id <<<"$request_repeat")"
check_eq "queue request: still the same request" "$queue_request_id" "$(jq -r .waiting_request_id <<<"$request_repeat")"
check_eq "queue request: no child while unanswered" "0" "$(grep -c 'child mode=' "$P_QUEUE_REQUEST/.boss/supervisor.log" || true)"
run_boss answer "$queue_request_id" continue --project "$P_QUEUE_REQUEST" --json >/dev/null
wait_for_bg "queue request: stays in queue mode after answer" '[ "$(jq -r .status "$P_QUEUE_REQUEST/.boss/supervisor.json")" = queue_drained ]'
check_eq "queue request: one child resumes the answer" "1" "$(grep -c 'child mode=resume .*outcome=queue_drained' "$P_QUEUE_REQUEST/.boss/supervisor.log" || true)"
check_eq "queue request: one change completed" "1" "$(jq -r .archived_count "$P_QUEUE_REQUEST/.boss/supervisor.json")"

new_stub_state unattended-config
P_UNATT_CFG="$TMP/proj-unattended-config"
make_project "$P_UNATT_CFG"
check_eq "unattended config: missing values default to zero" "0/0" "$(run_boss config-json --project "$P_UNATT_CFG" | jq -r '.unattended | "\(.extra_test_fix_windows)/\(.extra_review_windows)"')"
write_config "$P_UNATT_CFG" $'[unattended]\nextra_test_fix_windows = 2'
check_eq "unattended config: keys resolve independently" "2/0" "$(run_boss config-json --project "$P_UNATT_CFG" | jq -r '.unattended | "\(.extra_test_fix_windows)/\(.extra_review_windows)"')"
for invalid_allowance in -1 0.5 1.0 true; do
  write_config "$P_UNATT_CFG" "$(printf '[unattended]\nextra_review_windows = %s' "$invalid_allowance")"
  err="$(run_boss_fail queue run --project "$P_UNATT_CFG")"; rc=$?
  check_eq "unattended config: $invalid_allowance rejected at startup" "1" "$rc"
  check_contains "unattended config: $invalid_allowance names the key" "unattended.extra_review_windows" "$err"
done
check_eq "unattended config: invalid startup creates no supervisor" "absent" "$([ -f "$P_UNATT_CFG/.boss/supervisor.json" ] && echo present || echo absent)"

# Run budgets are pre-authorized per change and never recorded as user answers.
new_stub_state unattended-windows
P_UNATT="$TMP/proj-unattended-windows"
make_project "$P_UNATT" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 2\n[unattended]\nextra_test_fix_windows = 1' \
  $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "opencode"'
cat >"$STUB/budget-gate" <<'EOF'
#!/usr/bin/env bash
n="$(grep -c '^test-fix$' "$HERDR_STUB_LOG" || true)"
if [ "$n" = "2" ] && ! grep -q '^review-fix$' "$HERDR_STUB_LOG"; then
  echo "2 passed, 0 failed"
  exit 0
fi
echo "1 passed, 1 failed"
exit 1
EOF
chmod +x "$STUB/budget-gate"
sed -i "s|^command = .*|command = \"$STUB/budget-gate\"|" "$P_UNATT/boss.toml"
cp "$P_UNATT/boss.toml" "$STUB/config-before"
printf -- '- [ ] policy-one — pending\n' >"$P_UNATT/openspec/queue.md"
HERDR_NEVER_FIX=1 HERDR_REVIEW_FINDINGS=1 BOSS_QUEUE_RUN_ID="policy-test" \
  run_boss run --project "$P_UNATT" --json >"$STUB/first" 2>"$STUB/first.err"
check_eq "unattended test: single grant persists after green gate" "1" "$(jq -r '.unattended_budget.used.extra_test_fix_windows' "$P_UNATT/.boss/state.json")"
check_eq "unattended test: budget exhaustion creates actionable pause" "tests_failed" "$(jq -r '.pending_request.kind' "$STUB/first")"
check_eq "unattended test: grant dispatches stored test once" "3" "$(grep -c '^test-fix$' "$HERDR_STUB_LOG" || true)"
check_eq "unattended test: no fabricated operator answer" "null" "$(jq -r '.last_request' "$STUB/first")"
check_eq "unattended test: one request after the bounded grant" "1" "$(grep -c 'operator request .* created:' "$P_UNATT/.boss/journal.md" || true)"
check_eq "unattended test: config remains identical" "yes" "$(cmp -s "$P_UNATT/boss.toml" "$STUB/config-before" && echo yes)"
before_restart_grants="$(grep -c 'unattended policy granted' "$P_UNATT/.boss/journal.md" || true)"
run_boss stop --project "$P_UNATT" >/dev/null
HERDR_NEVER_FIX=1 BOSS_QUEUE_RUN_ID="policy-restarted" run_boss run --project "$P_UNATT" --json >"$STUB/restarted" 2>"$STUB/restarted.err"
check_eq "unattended test: restart does not grant again" "$before_restart_grants" "$(grep -c 'unattended policy granted' "$P_UNATT/.boss/journal.md" || true)"
check_eq "unattended test: restart still exhausted" "tests_failed" "$(jq -r .outcome "$STUB/restarted")"

new_stub_state unattended-review-window
P_UNATT_REV="$TMP/proj-unattended-review"
make_project "$P_UNATT_REV" $'[limits]\nmax_review_rounds = 1\n[unattended]\nextra_review_windows = 1' \
  $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_UNATT_REV/boss.toml"
printf -- '- [ ] review-policy — pending\n' >"$P_UNATT_REV/openspec/queue.md"
HERDR_REVIEW_FINDINGS=1 HERDR_REVIEW_FINDINGS_ALWAYS=1 BOSS_QUEUE_RUN_ID="policy-review" \
  run_boss run --project "$P_UNATT_REV" --json >"$STUB/result" 2>"$STUB/err"
check_eq "unattended review: grant starts a fix without re-review" "review,review-fix,review" "$(grep -E '^(review|review-fix)$' "$HERDR_STUB_LOG" | paste -sd ',' -)"
check_eq "unattended review: hard limit blocks after one grant" "review_findings" "$(jq -r '.pending_request.kind' "$STUB/result")"
check_eq "unattended review: recorded project allowance, no answer" "project_policy/null" "$(jq -r '"\(.unattended_budget.last_grant.source)/\(.last_request)"' "$P_UNATT_REV/.boss/state.json")"

new_stub_state unattended-per-change
P_PER_CHANGE="$TMP/proj-unattended-per-change"
make_project "$P_PER_CHANGE" $'[limits]\nmax_apply_fix_rounds = 1\n[unattended]\nextra_test_fix_windows = 1'
cat >"$STUB/per-change-gate" <<'EOF'
#!/usr/bin/env bash
branch="$(git branch --show-current)"
key=".boss/attempt-${branch#boss/}"
n=0
if [ -f "$key" ]; then read -r n <"$key"; fi
printf '%s\n' "$((n + 1))" >"$key"
if [ "$n" -eq 2 ]; then echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"
exit 1
EOF
chmod +x "$STUB/per-change-gate"
sed -i "s|^command = .*|command = \"$STUB/per-change-gate\"|" "$P_PER_CHANGE/boss.toml"
printf -- '- [ ] allowance-one — pending\n- [ ] allowance-two — pending\n' >"$P_PER_CHANGE/openspec/queue.md"
HERDR_NEVER_FIX=1 BOSS_QUEUE_RUN_ID="policy-per-change" run_boss run --project "$P_PER_CHANGE" --json >"$STUB/result" 2>"$STUB/err"
check_eq "unattended per-change: both archive with independent allowances" "allowance-one,allowance-two" "$(jq -r '.archived | map(.change) | join(",")' "$STUB/result")"
check_eq "unattended per-change: each grants exactly once" "2" "$(grep -c 'unattended policy granted' "$P_PER_CHANGE/.boss/journal.md" || true)"

# Run the cross-project stop/restart scenario through the public queue CLI.
new_stub_state queue-cross-project
P_CROSS="$TMP/proj-cross-queue"
P_OTHER="$TMP/proj-other-suite"
make_project "$P_CROSS"
make_project "$P_OTHER"
seed_change "$P_CROSS" cross-one
git -C "$P_CROSS" add openspec
git -C "$P_CROSS" commit -qm "seed cross-project queue"
seed_quota_active_state "$P_CROSS" cross-one test
mkdir -p "$P_OTHER/.boss"
cat >"$STUB/cross-suite" <<'EOF'
#!/usr/bin/env bash
printf 'started\n' >>.boss/test-attempts
while [ ! -f .boss/finish-suite ]; do sleep 0.05; done
echo "2 passed, 0 failed"
EOF
chmod +x "$STUB/cross-suite"
sed -i "s|^command = .*|command = \"$STUB/cross-suite\"|; s|^timeout_s = .*|timeout_s = 120|" "$P_CROSS/boss.toml"
run_boss_bg run-locked --project "$P_OTHER" --json -- bash -c '
  touch .boss/holder-ready
  for ((i=0;i<12000;i++)); do
    [ ! -f .boss/release ] || exit 0
    sleep 0.05
  done
  exit 1' >"$STUB/other" &
cross_holder=$!
wait_for_bg "cross project: other project takes suite lock" '[ -f "$P_OTHER/.boss/holder-ready" ]' "$cross_holder"
first_cross="$(run_boss queue run --project "$P_CROSS" --json)"
wait_for_bg "cross project: queue waiting on another suite" '[ "$(jq -r .status "$P_CROSS/.boss/test-operation.json")" = waiting_suite_lock ]'
check_eq "cross project: visible holder has the real project path" "$P_OTHER" "$(run_boss status --project "$P_CROSS" --json | jq -r '.current_test.holder.project')"
run_boss stop --project "$P_CROSS" >/dev/null
wait_for_bg "cross project: waiting queue stops" '[ "$(jq -r .status "$P_CROSS/.boss/supervisor.json")" = stopped ]'
check_eq "cross project: no test starts behind the foreign lock" "absent" "$([ -f "$P_CROSS/.boss/test-attempts" ] && echo present || echo absent)"
second_cross="$(run_boss queue run --project "$P_CROSS" --json)"
check_eq "cross project: explicit restart uses a new run" "true" "$(jq -nr --arg a "$(jq -r .run_id <<<"$first_cross")" --arg b "$(jq -r .run_id <<<"$second_cross")" '$a != $b')"
wait_for_bg "cross project: resumed queue still waits" '[ "$(jq -r .status "$P_CROSS/.boss/test-operation.json")" = waiting_suite_lock ]'
touch "$P_OTHER/.boss/release"
wait_bounded "$cross_holder" 10
wait_for_bg "cross project: suite starts once after release" '[ -s "$P_CROSS/.boss/test-attempts" ]'
check_eq "cross project: CLI shows the running test" "tests_running" "$(run_boss status --project "$P_CROSS" --json | jq -r .activity)"
repeat_cross="$(run_boss queue run --project "$P_CROSS" --json)"
check_eq "cross project: repeat during test uses same run" "$(jq -r .run_id <<<"$second_cross")" "$(jq -r .run_id <<<"$repeat_cross")"
touch "$P_CROSS/.boss/finish-suite"
wait_for_bg "cross project: one accepted gate drains queue" '[ "$(jq -r .status "$P_CROSS/.boss/supervisor.json")" = queue_drained ]'
check_eq "cross project: only one suite launched" "1" "$(wc -l <"$P_CROSS/.boss/test-attempts" | tr -d ' ')"
check_eq "cross project: no failed child hot loop" "0" "$(grep -c 'exited=1' "$P_CROSS/.boss/supervisor.log" || true)"
check_eq "cross project: accepted gate has a positive test count" "2" "$(jq -r .last_test.count "$P_CROSS/.boss/state.json")"

finish_case
