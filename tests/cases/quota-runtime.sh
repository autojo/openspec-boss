#!/usr/bin/env bash
# Regression case: quota-runtime
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 15d. Blocked queued start waits inside boss run, creates nothing while
# waiting, then starts that same queue item after reset.
new_stub_state quota-queued
P_QQ="$TMP/proj-quota-queued"
make_project "$P_QQ" $'[quota]\npoll_s = 1' $'[roles]\nplan = "claude"\napply = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QQ/boss.toml"
printf -- '- [ ] quota-queued — pending\n' >"$P_QQ/openspec/queue.md"
QQ_CODEX="$QSTUB/no-codex-queued"
QQ_CLAUDE="$QSTUB/queued-claude.json"
QNOW_Q="$(date +%s)"
QRESET_Q=$((QNOW_Q + 3600))
write_claude_quota_file "$QQ_CLAUDE" 95 20 "$QRESET_Q" "$((QNOW_Q + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
quota_boss_bg "$QQ_CODEX" "$QQ_CLAUDE" "" run --project "$P_QQ" --once --json >"$STUB/queued.out" 2>"$STUB/queued.err" &
qpid=$!
wait_for_bg "quota queued: waiting state" '[ -f "$P_QQ/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_QQ/.boss/state.json")" = waiting_quota ]' "$qpid"
qq_state="$(cat "$P_QQ/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota queued: waiting status" "waiting_quota" "$(printf '%s' "$qq_state" | jq -r '.status // empty')"
check_eq "quota queued: active null while waiting" "null" "$(printf '%s' "$qq_state" | jq -r '.active_change // "null"')"
check_eq "quota queued: no phase while waiting" "null" "$(printf '%s' "$qq_state" | jq -r '.phase // "null"')"
check_eq "quota queued: pause reason" "quota_exhausted" "$(printf '%s' "$qq_state" | jq -r '.pause_reason // empty')"
check_eq "quota queued: wait context" "pre_start" "$(printf '%s' "$qq_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota queued: wait change" "quota-queued" "$(printf '%s' "$qq_state" | jq -r '.quota_wait.change // empty')"
check_eq "quota queued: wait phase" "explore" "$(printf '%s' "$qq_state" | jq -r '.quota_wait.phase // empty')"
check_eq "quota queued: wait provider" "claude" "$(printf '%s' "$qq_state" | jq -r '.quota_wait.provider // empty')"
check_eq "quota queued: wait window" "five_hour/95/90" "$(printf '%s' "$qq_state" | jq -r '.quota_wait.blocking_windows[0] | "\(.window)/\(.used_percent)/\(.threshold_percent)"')"
check_eq "quota queued: wait resume_at" "$QRESET_Q" "$(printf '%s' "$qq_state" | jq -r '.quota_wait.resume_at')"
check_eq "quota queued: queue stays pending" "pending" "$(run_boss queue --project "$P_QQ" --json | jq -r '.queue[] | select(.change=="quota-queued") | .status')"
check_eq "quota queued: no branch while waiting" "0" "$(git -C "$P_QQ" branch --format='%(refname:short)' | grep -c '^boss/' || true)"
check_eq "quota queued: no tab while waiting" "0" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
check_eq "quota queued: no worker while waiting" "0" "$([ -s "$HERDR_AGENT_START_LOG" ] && echo 1 || echo 0)"
check_contains "quota queued: pause journal" "quota pause waiting_quota (pre_start)" "$(cat "$P_QQ/.boss/journal.md")"
check_contains "quota queued: pause window detail" "provider=claude window=five_hour used=95% threshold=90%" "$(cat "$P_QQ/.boss/journal.md")"
: >"$TMP/quota-pause-order.log"
quota_order="$(QUOTA_ORDER_LOG="$TMP/quota-pause-order.log" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  . "$1/runtime/bin/boss-run.sh"
  quota_runner_kind() { printf "codex\n"; }
  quota_evaluate_kinds_json() { printf "%s" "{\"eligibility\":\"blocked\",\"provider\":\"codex\",\"blocking_windows\":[],\"resume_at\":null}"; }
  quota_record_state() { :; }
  quota_clear_manual_wait() { :; }
  quota_journal_warnings() { :; }
  journal_append() { printf "journal\n" >>"$QUOTA_ORDER_LOG"; }
  state_update() { printf "state\n" >>"$QUOTA_ORDER_LOG"; }
  quota_manual_block /p "{\"kind\":\"codex\"}" pre_start change phase
  cat "$QUOTA_ORDER_LOG"
' _ "$ROOT")"
check_eq "quota pause: journal written before waiting state" "$(printf 'journal\nstate')" "$quota_order"
# Simulate the reset arriving: the stale window's reset time is now past.
write_claude_quota_file "$QQ_CLAUDE" 10 20 "$((QNOW_Q - 1))" "$((QNOW_Q + 3600))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
wait_bounded "$qpid" 20; qrc=$?
check_eq "quota queued: run exits zero" "0" "$qrc"
qout="$(cat "$STUB/queued.out")"
check_eq "quota queued: archived after reset" "finished" "$(printf '%s' "$qout" | jq -r '.outcome')"
check_eq "quota queued: one archived" "1" "$(printf '%s' "$qout" | jq -r '.archived | length')"
check_eq "quota queued: same change archived" "quota-queued" "$(printf '%s' "$qout" | jq -r '.archived[0].change')"
check_eq "quota queued: run quota provider" "claude" "$(printf '%s' "$qout" | jq -r '.quota.provider')"
check_eq "quota queued: run quota windows" "0" "$(printf '%s' "$qout" | jq -r '.quota.windows.five_hour.used_percent')"
check_eq "quota queued: run quota thresholds" "90/97/1" "$(printf '%s' "$qout" | jq -r '"\(.quota.thresholds.five_hour_stop_percent)/\(.quota.thresholds.week_stop_percent)/\(.quota.thresholds.poll_s)"')"
check_eq "quota queued: run quota observed" "present" "$([ -n "$(printf '%s' "$qout" | jq -r '.quota.observed_at // empty')" ] && echo present || echo absent)"
check_eq "quota queued: run quota source" "$QQ_CLAUDE" "$(printf '%s' "$qout" | jq -r '.quota.source')"
check_eq "quota queued: run not blocked" "false" "$(printf '%s' "$qout" | jq -r '.quota.blocked')"
check_eq "quota queued: run not unknown" "false" "$(printf '%s' "$qout" | jq -r '.quota.unknown')"
check_eq "quota queued: run not waiting" "false" "$(printf '%s' "$qout" | jq -r '.waiting_quota')"
check_eq "quota queued: run resume_at null" "null" "$(printf '%s' "$qout" | jq -r '.resume_at // "null"')"
check_eq "quota queued: branch cleaned" "master" "$(git -C "$P_QQ" branch --show-current)"
check_eq "quota queued: single queue entry" "1" "$(grep -c 'quota-queued' "$P_QQ/openspec/queue.md" || true)"
check_contains "quota queued: queue done" "- [x] quota-queued — done" "$(cat "$P_QQ/openspec/queue.md")"
check_contains "quota queued: resume journal" "quota resume: provider claude reset $QRESET_Q resumed change quota-queued phase explore (context pre_start;" "$(cat "$P_QQ/.boss/journal.md")"

# 15e. A worker turn that exhausts quota keeps the phase, runs no tests or
# commit, waits for the short reset and re-prompts with the resume note.
new_stub_state quota-active
P_QA="$TMP/proj-quota-active"
make_project "$P_QA" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QA/boss.toml"
printf -- '- [ ] quota-active — pending\n' >"$P_QA/openspec/queue.md"
seed_quota_active_state "$P_QA" "quota-active" apply
QA_CODEX="$QSTUB/no-codex-active"
QA_CLAUDE="$QSTUB/active-claude.json"
QNOW_A="$(date +%s)"
write_claude_quota_file "$QA_CLAUDE" 10 10 "$((QNOW_A + 3600))" "$((QNOW_A + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
QA_PROMPTS="$STUB/active-prompts.log"
QA_MARKER="$STUB/active-exhausted-once"
: >"$QA_PROMPTS"
export HERDR_PROMPT_TEXT_LOG="$QA_PROMPTS" HERDR_CLAUDE_EXHAUST_FILE="$QA_CLAUDE" \
  HERDR_CLAUDE_EXHAUST_MARKER="$QA_MARKER" HERDR_CLAUDE_EXHAUST_RESET_S=3600
quota_boss_bg "$QA_CODEX" "$QA_CLAUDE" "" run --project "$P_QA" --once --json >"$STUB/active.out" 2>"$STUB/active.err" &
apid=$!
unset HERDR_PROMPT_TEXT_LOG HERDR_CLAUDE_EXHAUST_FILE HERDR_CLAUDE_EXHAUST_MARKER HERDR_CLAUDE_EXHAUST_RESET_S
wait_for_bg "quota active: waiting state" '[ -f "$P_QA/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_QA/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".phase // empty" "$P_QA/.boss/state.json")" = apply ]' "$apid"
qa_state="$(cat "$P_QA/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota active: waiting status" "waiting_quota" "$(printf '%s' "$qa_state" | jq -r '.status // empty')"
check_eq "quota active: waiting creates no operator request" "null" "$(printf '%s' "$qa_state" | jq -r '.pending_request // "null"')"
check_eq "quota active: waiting request journal absent" "0" "$(grep -c 'operator request ' "$P_QA/.boss/journal.md" || true)"
check_eq "quota active: phase stays apply" "apply" "$(printf '%s' "$qa_state" | jq -r '.phase // empty')"
check_eq "quota active: active change kept" "quota-active" "$(printf '%s' "$qa_state" | jq -r '.active_change // empty')"
check_eq "quota active: branch kept" "boss/quota-active" "$(git -C "$P_QA" branch --show-current)"
check_eq "quota active: wait context" "post_turn" "$(printf '%s' "$qa_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota active: wait phase" "apply" "$(printf '%s' "$qa_state" | jq -r '.quota_wait.phase // empty')"
check_eq "quota active: wait change" "quota-active" "$(printf '%s' "$qa_state" | jq -r '.quota_wait.change // empty')"
check_eq "quota active: wait window" "five_hour/95/90" "$(printf '%s' "$qa_state" | jq -r '.quota_wait.blocking_windows[0] | "\(.window)/\(.used_percent)/\(.threshold_percent)"')"
check_eq "quota active: no test before resume" "null" "$(printf '%s' "$qa_state" | jq -r '.last_test // "null"')"
check_contains "quota active: pause journal" "quota pause waiting_quota (post_turn)" "$(cat "$P_QA/.boss/journal.md")"
check_not_contains "quota active: no test gate journal" "test gate for quota-active" "$(cat "$P_QA/.boss/journal.md")"
qa_status="$(quota_boss "$QA_CODEX" "$QA_CLAUDE" "" status --project "$P_QA" --json)"
check_eq "quota status: waiting status" "waiting_quota" "$(printf '%s' "$qa_status" | jq -r '.status')"
check_eq "quota status: provider" "claude" "$(printf '%s' "$qa_status" | jq -r '.quota.provider')"
check_eq "quota status: window used" "95" "$(printf '%s' "$qa_status" | jq -r '.quota.windows.five_hour.used_percent')"
check_eq "quota status: thresholds" "90/97/1" "$(printf '%s' "$qa_status" | jq -r '"\(.quota.thresholds.five_hour_stop_percent)/\(.quota.thresholds.week_stop_percent)/\(.quota.thresholds.poll_s)"')"
check_eq "quota status: observed" "present" "$([ -n "$(printf '%s' "$qa_status" | jq -r '.quota.observed_at // empty')" ] && echo present || echo absent)"
check_eq "quota status: source" "$QA_CLAUDE" "$(printf '%s' "$qa_status" | jq -r '.quota.source')"
check_eq "quota status: blocked" "true" "$(printf '%s' "$qa_status" | jq -r '.quota.blocked')"
check_eq "quota status: unknown" "false" "$(printf '%s' "$qa_status" | jq -r '.quota.unknown')"
check_eq "quota status: waiting_quota" "true" "$(printf '%s' "$qa_status" | jq -r '.quota.waiting_quota')"
check_eq "quota status: resume_at present" "true" "$(printf '%s' "$qa_status" | jq -r '(.quota.resume_at // null) != null')"
check_eq "quota status: blocking window" "five_hour" "$(printf '%s' "$qa_status" | jq -r '.quota.blocking_windows[0].window')"
check_eq "quota status: top-level waiting" "true" "$(printf '%s' "$qa_status" | jq -r '.waiting_quota')"
check_eq "quota status: top-level resume" "true" "$(printf '%s' "$qa_status" | jq -r '(.resume_at // null) != null')"
# Simulate the reset arriving and let the active phase resume automatically.
write_claude_quota_file "$QA_CLAUDE" 10 20 "$((QNOW_A - 1))" "$((QNOW_A + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
wait_bounded "$apid" 20; arc=$?
check_eq "quota active: run exits zero" "0" "$arc"
aout="$(cat "$STUB/active.out")"
check_eq "quota active: resumed and finished" "finished" "$(printf '%s' "$aout" | jq -r '.outcome')"
check_eq "quota active: one archived" "1" "$(printf '%s' "$aout" | jq -r '.archived | length')"
check_eq "quota active: same change archived" "quota-active" "$(printf '%s' "$aout" | jq -r '.archived[0].change')"
check_eq "quota active: branch cleaned" "master" "$(git -C "$P_QA" branch --show-current)"
check_eq "quota active: no duplicate queue entry" "1" "$(grep -c 'quota-active' "$P_QA/openspec/queue.md" || true)"
check_contains "quota active: resume journal" "resumed change quota-active phase apply" "$(cat "$P_QA/.boss/journal.md")"
check_contains "quota active: resume note sent" "previous worker turn ended because provider quota was exhausted" "$(cat "$QA_PROMPTS")"
check_contains "quota active: resume note says continue" "Continue the existing change and phase" "$(cat "$QA_PROMPTS")"
check_eq "quota active: apply re-prompted after reset" "2" "$(grep -c '^apply$' "$HERDR_STUB_LOG" || true)"

# 15f. Post-turn quota exhaustion with operator stop during wait: state stays
# inspectable, no test/fix/commit runs, and stopped output remains truthful.
new_stub_state quota-stop
P_QS="$TMP/proj-quota-stop"
make_project "$P_QS" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QS/boss.toml"
printf -- '- [ ] quota-stop — pending\n' >"$P_QS/openspec/queue.md"
seed_quota_active_state "$P_QS" "quota-stop" apply
QS_CODEX="$QSTUB/no-codex-stop"
QS_CLAUDE="$QSTUB/stop-claude.json"
QNOW_S="$(date +%s)"
write_claude_quota_file "$QS_CLAUDE" 10 10 "$((QNOW_S + 3600))" "$((QNOW_S + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
QS_MARKER="$STUB/stop-exhausted-once"
export HERDR_CLAUDE_EXHAUST_FILE="$QS_CLAUDE" HERDR_CLAUDE_EXHAUST_MARKER="$QS_MARKER" HERDR_CLAUDE_EXHAUST_RESET_S=3600
quota_boss_bg "$QS_CODEX" "$QS_CLAUDE" "" run --project "$P_QS" --once --json >"$STUB/stop.out" 2>"$STUB/stop.err" &
spid=$!
unset HERDR_CLAUDE_EXHAUST_FILE HERDR_CLAUDE_EXHAUST_MARKER HERDR_CLAUDE_EXHAUST_RESET_S
wait_for_bg "quota stop: waiting state" '[ -f "$P_QS/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_QS/.boss/state.json")" = waiting_quota ]' "$spid"
qs_state="$(cat "$P_QS/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota stop: waiting before stop" "waiting_quota" "$(printf '%s' "$qs_state" | jq -r '.status // empty')"
qs_resume="$(printf '%s' "$qs_state" | jq -r '.quota_wait.resume_at // empty')"
check_eq "quota stop: resume_at present" "present" "$([ -n "$qs_resume" ] && echo present || echo absent)"
qstop_out="$(quota_boss "$QS_CODEX" "$QS_CLAUDE" "" stop --project "$P_QS" --json)"
check_contains "quota stop: request accepted" "stop_requested" "$qstop_out"
wait_bounded "$spid" 15; src=$?
check_eq "quota stop: run exits zero" "0" "$src"
sout="$(cat "$STUB/stop.out")"
check_eq "quota stop: outcome stopped" "stopped" "$(printf '%s' "$sout" | jq -r '.outcome')"
check_eq "quota stop: status paused" "paused" "$(printf '%s' "$sout" | jq -r '.status')"
check_eq "quota stop: paused flag" "true" "$(printf '%s' "$sout" | jq -r '.paused')"
check_eq "quota stop: active kept" "quota-stop" "$(printf '%s' "$sout" | jq -r '.active_change')"
check_eq "quota stop: phase kept" "apply" "$(printf '%s' "$sout" | jq -r '.phase')"
check_eq "quota stop: branch kept" "boss/quota-stop" "$(printf '%s' "$sout" | jq -r '.branch')"
check_eq "quota stop: not archived" "0" "$(printf '%s' "$sout" | jq -r '.archived | length')"
check_eq "quota stop: last result stopped" "stopped" "$(printf '%s' "$sout" | jq -r '.last_result.status')"
check_eq "quota stop: last reason" "operator_stop" "$(printf '%s' "$sout" | jq -r '.last_result.reason')"
check_eq "quota stop: last waiting flag" "true" "$(printf '%s' "$sout" | jq -r '.last_result.waiting_quota')"
check_eq "quota stop: run quota waiting true" "true" "$(printf '%s' "$sout" | jq -r '.quota.waiting_quota')"
check_eq "quota stop: run quota resume_at" "$qs_resume" "$(printf '%s' "$sout" | jq -r '.quota.resume_at')"
check_eq "quota stop: run top waiting true" "true" "$(printf '%s' "$sout" | jq -r '.waiting_quota')"
check_eq "quota stop: run top resume_at" "$qs_resume" "$(printf '%s' "$sout" | jq -r '.resume_at')"
check_eq "quota stop: run wait context" "post_turn" "$(printf '%s' "$sout" | jq -r '.quota.quota_wait.context')"
check_eq "quota stop: no test in state" "null" "$(jq -r '.last_test // "null"' "$P_QS/.boss/state.json")"
check_eq "quota stop: no archive" "0" "$(ls -d "$P_QS"/openspec/changes/archive/*-quota-stop 2>/dev/null | wc -l | tr -d ' ')"
check_contains "quota stop: stop journal" "stop honoured while waiting for quota" "$(cat "$P_QS/.boss/journal.md")"
qs_after="$(quota_boss "$QS_CODEX" "$QS_CLAUDE" "" status --project "$P_QS" --json)"
check_eq "quota stop: status paused" "paused" "$(printf '%s' "$qs_after" | jq -r '.status')"
check_eq "quota stop: status paused flag" "true" "$(printf '%s' "$qs_after" | jq -r '.paused')"
check_eq "quota stop: status active kept" "quota-stop" "$(printf '%s' "$qs_after" | jq -r '.active_change')"
check_eq "quota stop: status phase kept" "apply" "$(printf '%s' "$qs_after" | jq -r '.phase')"
check_eq "quota stop: status waiting true" "true" "$(printf '%s' "$qs_after" | jq -r '.quota.waiting_quota')"
check_eq "quota stop: status wait preserved" "true" "$(printf '%s' "$qs_after" | jq -r '(.quota.quota_wait // null) != null')"
check_eq "quota stop: status resume_at" "$qs_resume" "$(printf '%s' "$qs_after" | jq -r '.quota.resume_at')"
check_eq "quota stop: lock released" "false" "$(printf '%s' "$qs_after" | jq -r '.lock.held')"
qs_text="$(quota_boss "$QS_CODEX" "$QS_CLAUDE" "" status --project "$P_QS")"
check_contains "quota stop: text paused" "status: paused (paused)" "$qs_text"
check_contains "quota stop: text wait line" "quota wait: claude five_hour 95%" "$qs_text"
# Restart while the source is still blocked after the stop: the wait state
# contract (status waiting_quota, paused true, active_wait true) must be kept.
quota_boss_bg "$QS_CODEX" "$QS_CLAUDE" "" run --project "$P_QS" --once --json >"$STUB/stop-restart.out" 2>"$STUB/stop-restart.err" &
srpid=$!
wait_for_bg "quota stop restart: waiting state" '[ -f "$P_QS/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_QS/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".paused // false" "$P_QS/.boss/state.json")" = true ]' "$srpid"
qs_restart="$(quota_boss "$QS_CODEX" "$QS_CLAUDE" "" status --project "$P_QS" --json)"
check_eq "quota stop restart: status waiting_quota" "waiting_quota" "$(printf '%s' "$qs_restart" | jq -r '.status')"
check_eq "quota stop restart: paused true" "true" "$(printf '%s' "$qs_restart" | jq -r '.paused')"
check_eq "quota stop restart: quota wait active" "true" "$(printf '%s' "$qs_restart" | jq -r '.quota.waiting_quota and .quota.active_wait')"
check_eq "quota stop restart: lock held" "true" "$(printf '%s' "$qs_restart" | jq -r '.lock.held')"
# Editing boss.toml while the process waits must refresh the config cache and
# allow the changed threshold to resume the same active phase.
sed -i 's|^poll_s = 1$|poll_s = 1\nfive_hour_stop_percent = 99|' "$P_QS/boss.toml"
wait_bounded "$srpid" 25; srrc=$?
check_eq "quota stop restart: config refresh resumes" "0" "$srrc"
srout="$(cat "$STUB/stop-restart.out")"
check_eq "quota stop restart: finished" "finished" "$(printf '%s' "$srout" | jq -r '.outcome')"
check_eq "quota stop restart: same change archived" "quota-stop" "$(printf '%s' "$srout" | jq -r '.archived[0].change // empty')"

# 15g. Manual dispatch start is gated without creating a branch, tab or worker.
new_stub_state quota-manual
P_QM="$TMP/proj-quota-manual"
make_project "$P_QM" "" $'[roles]\napply = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QM/boss.toml"
seed_change "$P_QM" "q-manual"
git -C "$P_QM" add openspec/changes/q-manual
git -C "$P_QM" commit -qm "seed q-manual"
printf -- '- [ ] q-manual — pending\n' >"$P_QM/openspec/queue.md"
QM_CLAUDE="$QSTUB/manual-claude.json"
QNOW_M="$(date +%s)"
write_claude_quota_file "$QM_CLAUDE" 96 10 "$((QNOW_M + 3600))" "$((QNOW_M + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
qman_out="$(quota_boss "$QSTUB/no-codex-manual" "$QM_CLAUDE" "" dispatch q-manual --project "$P_QM" --runner claude)"
check_eq "quota manual: dispatch status" "waiting_quota" "$(printf '%s' "$qman_out" | jq -r '.status')"
check_eq "quota manual: dispatch waiting" "true" "$(printf '%s' "$qman_out" | jq -r '.waiting_quota')"
check_eq "quota manual: dispatch provider" "claude" "$(printf '%s' "$qman_out" | jq -r '.provider')"
check_eq "quota manual: dispatch window" "five_hour" "$(printf '%s' "$qman_out" | jq -r '.blocking_windows[0].window')"
check_eq "quota manual: dispatch resume_at" "present" "$([ -n "$(printf '%s' "$qman_out" | jq -r '.resume_at // empty')" ] && echo present || echo absent)"
check_eq "quota manual: no branch" "0" "$(git -C "$P_QM" branch --format='%(refname:short)' | grep -c '^boss/' || true)"
check_eq "quota manual: no tab" "0" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
check_eq "quota manual: no worker" "0" "$([ -s "$HERDR_AGENT_START_LOG" ] && echo 1 || echo 0)"
check_eq "quota manual: state waiting" "waiting_quota" "$(jq -r '.status' "$P_QM/.boss/state.json")"
check_eq "quota manual: state active null" "null" "$(jq -r '.active_change // "null"' "$P_QM/.boss/state.json")"
check_eq "quota manual: state resume_at" "present" "$([ -n "$(jq -r '.quota_wait.resume_at // empty' "$P_QM/.boss/state.json")" ] && echo present || echo absent)"
check_eq "quota manual: queue pending" "pending" "$(run_boss queue --project "$P_QM" --json | jq -r '.queue[] | select(.change=="q-manual") | .status')"
write_claude_quota_file "$QM_CLAUDE" 10 10 "$((QNOW_M + 7200))" "$((QNOW_M + 9000))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
qman_retry="$(quota_boss "$QSTUB/no-codex-manual" "$QM_CLAUDE" "" dispatch q-manual --project "$P_QM" --runner claude)"
check_eq "quota manual: retry succeeds" "started" "$(printf '%s' "$qman_retry" | jq -r '.status')"
check_eq "quota manual: retry clears waiting" "null" "$(jq -r '.quota_wait // "null"' "$P_QM/.boss/state.json")"
check_eq "quota manual: retry paused false" "false" "$(jq -r '.paused' "$P_QM/.boss/state.json")"
check_eq "quota manual: retry status running" "running" "$(jq -r '.status' "$P_QM/.boss/state.json")"
qman_status="$(quota_boss "$QSTUB/no-codex-manual" "$QM_CLAUDE" "" status --project "$P_QM" --json)"
check_eq "quota manual: retry status quota waiting false" "false" "$(printf '%s' "$qman_status" | jq -r '.quota.waiting_quota')"
check_eq "quota manual: retry status quota blocked false" "false" "$(printf '%s' "$qman_status" | jq -r '.quota.blocked')"
check_not_contains "quota manual: retry text no wait line" "quota wait:" "$(quota_boss "$QSTUB/no-codex-manual" "$QM_CLAUDE" "" status --project "$P_QM")"

# Manual plan and review starts clear a previous manual waiting state too.
new_stub_state quota-manual-plan
P_QMP="$TMP/proj-quota-manual-plan"
make_project "$P_QMP" "" $'[roles]\nplan = "claude"\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QMP/boss.toml"
QMP_CLAUDE="$QSTUB/manual-plan-claude.json"
QNOW_MP="$(date +%s)"
write_claude_quota_file "$QMP_CLAUDE" 96 10 "$((QNOW_MP + 3600))" "$((QNOW_MP + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
qmp_block="$(quota_boss "$QSTUB/no-codex-mp" "$QMP_CLAUDE" "" plan start scope-m --project "$P_QMP")"
check_eq "quota manual plan: blocked" "waiting_quota" "$(printf '%s' "$qmp_block" | jq -r '.status')"
check_eq "quota manual plan: no tab while blocked" "0" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
write_claude_quota_file "$QMP_CLAUDE" 10 10 "$((QNOW_MP + 7200))" "$((QNOW_MP + 9000))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
qmp_retry="$(quota_boss "$QSTUB/no-codex-mp" "$QMP_CLAUDE" "" plan start scope-m --project "$P_QMP")"
check_eq "quota manual plan: retry succeeds" "started" "$(printf '%s' "$qmp_retry" | jq -r '.status')"
check_eq "quota manual plan: retry clears waiting" "null" "$(jq -r '.quota_wait // "null"' "$P_QMP/.boss/state.json")"
check_eq "quota manual plan: retry paused false" "false" "$(jq -r '.paused' "$P_QMP/.boss/state.json")"
check_eq "quota manual plan: retry status not waiting" "false" "$(jq -r '.status == "waiting_quota"' "$P_QMP/.boss/state.json")"
check_eq "quota manual plan: retry status quota waiting false" "false" "$(quota_boss "$QSTUB/no-codex-mp" "$QMP_CLAUDE" "" status --project "$P_QMP" --json | jq -r '.quota.waiting_quota')"
check_eq "quota manual plan: tab started" "1" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"

new_stub_state quota-manual-review
P_QMR="$TMP/proj-quota-manual-review"
make_project "$P_QMR" "" $'[roles]\napply = "opencode"\nreview = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QMR/boss.toml"
QMR_CLAUDE="$QSTUB/manual-review-claude.json"
QNOW_MR="$(date +%s)"
write_claude_quota_file "$QMR_CLAUDE" 96 10 "$((QNOW_MR + 3600))" "$((QNOW_MR + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
qmr_block="$(quota_boss "$QSTUB/no-codex-mr" "$QMR_CLAUDE" "" review start q-review --project "$P_QMR" --runner claude)"
check_eq "quota manual review: blocked" "waiting_quota" "$(printf '%s' "$qmr_block" | jq -r '.status')"
check_eq "quota manual review: no tab while blocked" "0" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
write_claude_quota_file "$QMR_CLAUDE" 10 10 "$((QNOW_MR + 7200))" "$((QNOW_MR + 9000))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
qmr_retry="$(quota_boss "$QSTUB/no-codex-mr" "$QMR_CLAUDE" "" review start q-review --project "$P_QMR" --runner claude)"
check_eq "quota manual review: retry succeeds" "started" "$(printf '%s' "$qmr_retry" | jq -r '.status')"
check_eq "quota manual review: retry clears waiting" "null" "$(jq -r '.quota_wait // "null"' "$P_QMR/.boss/state.json")"
check_eq "quota manual review: retry paused false" "false" "$(jq -r '.paused' "$P_QMR/.boss/state.json")"
check_eq "quota manual review: retry status not waiting" "false" "$(jq -r '.status == "waiting_quota"' "$P_QMR/.boss/state.json")"
check_eq "quota manual review: retry status quota waiting false" "false" "$(quota_boss "$QSTUB/no-codex-mr" "$QMR_CLAUDE" "" status --project "$P_QMR" --json | jq -r '.quota.waiting_quota')"

# 15h. Crash/kill during a quota wait keeps the run lock while waiting and the
# next boss run resumes the same queued position without duplicating work.
new_stub_state quota-restart
P_QK="$TMP/proj-quota-restart"
make_project "$P_QK" $'[quota]\npoll_s = 1' $'[roles]\nplan = "claude"\napply = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QK/boss.toml"
printf -- '- [ ] quota-first — pending\n- [ ] quota-second — pending\n' >"$P_QK/openspec/queue.md"
seed_quota_active_state "$P_QK" "quota-first" apply
QK_CLAUDE="$QSTUB/restart-claude.json"
QNOW_K="$(date +%s)"
QRESET_K=$((QNOW_K + 3600))
write_claude_quota_file "$QK_CLAUDE" 95 10 "$QRESET_K" "$((QNOW_K + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
quota_boss_bg "$QSTUB/no-codex-restart" "$QK_CLAUDE" "" run --project "$P_QK" --once --json >"$STUB/restart1.out" 2>"$STUB/restart1.err" &
kpid=$!
wait_for_bg "quota restart: waiting state" '[ -f "$P_QK/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_QK/.boss/state.json")" = waiting_quota ]' "$kpid"
qk_state="$(cat "$P_QK/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota restart: waiting status" "waiting_quota" "$(printf '%s' "$qk_state" | jq -r '.status // empty')"
check_eq "quota restart: wait change" "quota-first" "$(printf '%s' "$qk_state" | jq -r '.quota_wait.change // empty')"
check_eq "quota restart: wait phase" "apply" "$(printf '%s' "$qk_state" | jq -r '.quota_wait.phase // empty')"
check_eq "quota restart: wait resume_at" "$QRESET_K" "$(printf '%s' "$qk_state" | jq -r '.quota_wait.resume_at')"
qk_lock="$(quota_boss "$QSTUB/no-codex-restart" "$QK_CLAUDE" "" status --project "$P_QK" --json | jq -r '.lock.held')"
check_eq "quota restart: run lock held while waiting" "true" "$qk_lock"
kill -9 "$kpid" 2>/dev/null || true
wait_bounded "$kpid" 5 >/dev/null 2>&1 || true
sleep 0.2
qk_after_kill="$(cat "$P_QK/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota restart: wait persisted after kill" "waiting_quota" "$(printf '%s' "$qk_after_kill" | jq -r '.status // empty')"
check_eq "quota restart: wait record preserved" "quota-first" "$(printf '%s' "$qk_after_kill" | jq -r '.quota_wait.change // empty')"
check_eq "quota restart: resume_at preserved" "$QRESET_K" "$(printf '%s' "$qk_after_kill" | jq -r '.quota_wait.resume_at')"
check_eq "quota restart: active change preserved" "quota-first" "$(printf '%s' "$qk_after_kill" | jq -r '.active_change // empty')"
check_eq "quota restart: branch preserved" "boss/quota-first" "$(git -C "$P_QK" branch --show-current)"
# Restarting while the source is still blocked keeps status waiting_quota and
# paused=true (no silent paused/running mismatch while the process waits).
quota_boss_bg "$QSTUB/no-codex-restart" "$QK_CLAUDE" "" run --project "$P_QK" --once --json >"$STUB/restart-blocked.out" 2>"$STUB/restart-blocked.err" &
bkpid=$!
wait_for_bg "quota restart: still blocked waiting state" '[ -f "$P_QK/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_QK/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".paused // false" "$P_QK/.boss/state.json")" = true ]' "$bkpid"
qk_blocked="$(quota_boss "$QSTUB/no-codex-restart" "$QK_CLAUDE" "" status --project "$P_QK" --json)"
check_eq "quota restart blocked: status waiting_quota" "waiting_quota" "$(printf '%s' "$qk_blocked" | jq -r '.status')"
check_eq "quota restart blocked: paused true" "true" "$(printf '%s' "$qk_blocked" | jq -r '.paused')"
check_eq "quota restart blocked: quota wait active" "true" "$(printf '%s' "$qk_blocked" | jq -r '.quota.waiting_quota and .quota.active_wait')"
check_eq "quota restart blocked: wait preserved" "quota-first" "$(printf '%s' "$qk_blocked" | jq -r '.quota.quota_wait.change // empty')"
kill -9 "$bkpid" 2>/dev/null || true
wait_bounded "$bkpid" 5 >/dev/null 2>&1 || true
sleep 0.2
write_claude_quota_file "$QK_CLAUDE" 10 10 "$((QNOW_K + 7200))" "$((QNOW_K + 9000))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
quota_boss_bg "$QSTUB/no-codex-restart" "$QK_CLAUDE" "" run --project "$P_QK" --once --json >"$STUB/restart2.out" 2>"$STUB/restart2.err" &
r2pid=$!
wait_bounded "$r2pid" 30; krc=$?
check_eq "quota restart: restart exits zero" "0" "$krc"
kout="$(cat "$STUB/restart2.out")"
check_eq "quota restart: restarted run finished" "finished" "$(printf '%s' "$kout" | jq -r '.outcome')"
check_eq "quota restart: one archived" "1" "$(printf '%s' "$kout" | jq -r '.archived | length')"
check_eq "quota restart: same queue position" "quota-first" "$(printf '%s' "$kout" | jq -r '.archived[0].change')"
check_eq "quota restart: first done" "- [x] quota-first — done" "$(grep 'quota-first' "$P_QK/openspec/queue.md")"
check_contains "quota restart: second untouched" "- [ ] quota-second — pending" "$(cat "$P_QK/openspec/queue.md")"
check_eq "quota restart: no duplicate queue entry" "1" "$(grep -c 'quota-first' "$P_QK/openspec/queue.md" || true)"
check_eq "quota restart: branch cleaned" "master" "$(git -C "$P_QK" branch --show-current)"
check_contains "quota restart: resume journal" "resumed change quota-first phase apply (context pre_start;" "$(cat "$P_QK/.boss/journal.md")"

# 15i. Seeded status/run output fixture and unknown visibility.
new_stub_state quota-seeded
P_QSEED="$TMP/proj-quota-seeded"
make_project "$P_QSEED" $'[quota]\npoll_s = 15' $'[roles]\napply = "claude"\nboss = "opencode"'
mkdir -p "$P_QSEED/.boss"
QSEED_SRC="$TMP/boss-quota-seed-unused.json"
jq -n --arg src "$QSEED_SRC" --arg at "$QOBS" --argjson r "$((QNOW + 7200))" --argjson r5 "$((QNOW + 3600))" '
  {
    status: "waiting_quota", paused: true, pause_reason: "quota_exhausted",
    active_change: "q-seeded", phase: "review", branch: "boss/q-seeded",
    quota: {
      provider: "claude", kind: "claude", kinds: ["claude"], status: "blocked",
      eligibility: "blocked", blocked: true, unknown: false, enabled: true,
      windows: {
        five_hour: {used_percent: 41, resets_at: $r5},
        week: {used_percent: 98, resets_at: $r}
      },
      thresholds: {enabled: true, poll_s: 15, five_hour_stop_percent: 90, week_stop_percent: 97},
      source: $src, observed_at: $at, observed_epoch: 2000000000, stale: false,
      blocking_windows: [{provider: "claude", window: "week", used_percent: 98,
        threshold_percent: 97, resets_at: $r, source: $src, observed_at: $at, reached: false}],
      resume_at: $r, resume_at_iso: "2033-05-18T05:33:20Z", warnings: [],
      providers: {claude: {provider: "claude", status: "blocked", source: $src,
        observed_at: $at, observed_epoch: 2000000000, stale: false,
        windows: {five_hour: {used_percent: 41, resets_at: $r5}, week: {used_percent: 98, resets_at: $r}},
        blocking_windows: [{provider: "claude", window: "week", used_percent: 98,
          threshold_percent: 97, resets_at: $r, source: $src, observed_at: $at, reached: false}],
        resume_at: $r, thresholds: {five_hour_stop_percent: 90, week_stop_percent: 97},
        unknown_windows: [], warnings: []}}
    },
    quota_wait: {
      provider: "claude", providers: ["claude"], kinds: ["claude"],
      blocking_windows: [{provider: "claude", window: "week", used_percent: 98,
        threshold_percent: 97, resets_at: $r, source: $src, observed_at: $at, reached: false}],
      windows: {five_hour: {used_percent: 41, resets_at: $r5}, week: {used_percent: 98, resets_at: $r}},
      thresholds: {enabled: true, poll_s: 15, five_hour_stop_percent: 90, week_stop_percent: 97},
      source: $src, observed_at: $at, observed_epoch: 2000000000,
      resume_at: $r, resume_at_iso: "2033-05-18T05:33:20Z",
      started_at: $at, updated_at: $at, context: "pre_start",
      change: "q-seeded", active_change: "q-seeded", phase: "review", next_change: null
    },
    last_result: {status: "waiting_quota", provider: "claude", resume_at: $r, change: "q-seeded", phase: "review"}
  }' >"$P_QSEED/.boss/state.json"
qseed_out="$(quota_boss "$QSTUB/no-codex-seed" "$QSTUB/no-claude-seed" "" status --project "$P_QSEED" --json)"
check_eq "quota seeded status: status" "waiting_quota" "$(printf '%s' "$qseed_out" | jq -r '.status')"
check_eq "quota seeded status: provider" "claude" "$(printf '%s' "$qseed_out" | jq -r '.quota.provider')"
check_eq "quota seeded status: windows" "41/98" "$(printf '%s' "$qseed_out" | jq -r '"\(.quota.windows.five_hour.used_percent)/\(.quota.windows.week.used_percent)"')"
check_eq "quota seeded status: thresholds" "90/97/15" "$(printf '%s' "$qseed_out" | jq -r '"\(.quota.thresholds.five_hour_stop_percent)/\(.quota.thresholds.week_stop_percent)/\(.quota.thresholds.poll_s)"')"
check_eq "quota seeded status: observed" "$QOBS" "$(printf '%s' "$qseed_out" | jq -r '.quota.observed_at')"
check_eq "quota seeded status: source" "$QSEED_SRC" "$(printf '%s' "$qseed_out" | jq -r '.quota.source')"
check_eq "quota seeded status: blocked" "true" "$(printf '%s' "$qseed_out" | jq -r '.quota.blocked')"
check_eq "quota seeded status: unknown" "false" "$(printf '%s' "$qseed_out" | jq -r '.quota.unknown')"
check_eq "quota seeded status: waiting" "true" "$(printf '%s' "$qseed_out" | jq -r '.quota.waiting_quota')"
check_eq "quota seeded status: resume_at" "$((QNOW + 7200))" "$(printf '%s' "$qseed_out" | jq -r '.quota.resume_at')"
check_eq "quota seeded status: top waiting" "true" "$(printf '%s' "$qseed_out" | jq -r '.waiting_quota')"
qseed_text="$(quota_boss "$QSTUB/no-codex-seed" "$QSTUB/no-claude-seed" "" status --project "$P_QSEED")"
check_contains "quota seeded text: provider" "quota claude: blocked (5h 41%, week 98%)" "$qseed_text"
check_contains "quota seeded text: wait" "quota wait: claude week 98% (threshold 97%) until 2033-05-18T05:33:20Z" "$qseed_text"
check_eq "quota seeded status: seed source not created" "absent" "$([ -e "$QSEED_SRC" ] && echo present || echo absent)"
P_QUNK="$TMP/proj-quota-unknown-status"
make_project "$P_QUNK" "" $'[roles]\napply = "claude"\nboss = "opencode"'
qunknown_out="$(quota_boss "$QSTUB/no-codex-missing" "$QSTUB/no-claude-missing" "" status --project "$P_QUNK" --json)"
check_eq "quota unknown status: eligibility" "unknown" "$(printf '%s' "$qunknown_out" | jq -r '.quota.eligibility')"
check_eq "quota unknown status: unknown flag" "true" "$(printf '%s' "$qunknown_out" | jq -r '.quota.unknown')"
check_contains "quota unknown status: warning" "unknown" "$(printf '%s' "$qunknown_out" | jq -r '.quota.warnings | join(" ")')"
qunknown_text="$(quota_boss "$QSTUB/no-codex-missing" "$QSTUB/no-claude-missing" "" status --project "$P_QUNK")"
check_contains "quota unknown text: provider" "quota claude: unknown" "$qunknown_text"
check_contains "quota unknown text: warning" "quota warning:" "$qunknown_text"

# 15j. Doctor read-only quota checks for configured Claude/Codex runners,
# freshness/missing warnings, legacy usage-guard status and untouched files.
new_stub_state quota-doctor
make_quota_doc_project
QDOC_CODEX="$QSTUB/doctor-codex"
QDOC_CLAUDE="$QSTUB/doctor-claude.json"
QNOW_D="$(date +%s)"
QOBS_D="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
write_codex_quota_file "$QDOC_CODEX/2026/12/18/rollout.jsonl" 41 30 "$((QNOW_D + 3600))" "$((QNOW_D + 7200))" "$QOBS_D"
write_claude_quota_file "$QDOC_CLAUDE" 45 30 "$((QNOW_D + 3600))" "$((QNOW_D + 7200))" "$QOBS_D"
mkdir -p "$HOMEDIR/.claude/hooks"
printf '#!/bin/sh\n# legacy usage guard fixture\n' >"$HOMEDIR/.claude/hooks/usage-guard.sh"
QDOC_HOOK_BEFORE="$(sha256sum "$HOMEDIR/.claude/hooks/usage-guard.sh")"
QDOC_PROV_BEFORE="$(quota_tree_state "$QSTUB/doctor-codex"; sha256sum "$QDOC_CLAUDE")"
qdoc_out="$(quota_boss "$QDOC_CODEX" "$QDOC_CLAUDE" "" doctor --project "$P_QDOC" --json)"
check_eq "quota doctor: claude fresh ok" "ok" "$(printf '%s' "$qdoc_out" | jq -r '.checks[] | select(.id=="quota_claude") | .status')"
check_eq "quota doctor: codex fresh ok" "ok" "$(printf '%s' "$qdoc_out" | jq -r '.checks[] | select(.id=="quota_codex") | .status')"
check_contains "quota doctor: claude hint source" "$QDOC_CLAUDE" "$(printf '%s' "$qdoc_out" | jq -r '.checks[] | select(.id=="quota_claude") | .hint')"
check_contains "quota doctor: claude hint usage" "5h 45%" "$(printf '%s' "$qdoc_out" | jq -r '.checks[] | select(.id=="quota_claude") | .hint')"
check_contains "quota doctor: codex hint usage" "week 30%" "$(printf '%s' "$qdoc_out" | jq -r '.checks[] | select(.id=="quota_codex") | .hint')"
check_eq "quota doctor: legacy hook ok" "ok" "$(printf '%s' "$qdoc_out" | jq -r '.checks[] | select(.id=="usage_guard") | .status')"
check_contains "quota doctor: legacy hook hint" "usage-guard.sh" "$(printf '%s' "$qdoc_out" | jq -r '.checks[] | select(.id=="usage_guard") | .hint')"
check_contains "quota doctor: legacy hint informational" "informational" "$(printf '%s' "$qdoc_out" | jq -r '.checks[] | select(.id=="usage_guard") | .hint')"
check_eq "quota doctor: provider files untouched" "$QDOC_PROV_BEFORE" "$(quota_tree_state "$QSTUB/doctor-codex"; sha256sum "$QDOC_CLAUDE")"
check_eq "quota doctor: legacy hook untouched" "$QDOC_HOOK_BEFORE" "$(sha256sum "$HOMEDIR/.claude/hooks/usage-guard.sh")"
QDOC_MISS="$QSTUB/doctor-missing"
qdoc_miss="$(quota_boss "$QDOC_MISS/codex" "$QDOC_MISS/claude.json" "" doctor --project "$P_QDOC" --json)"
check_eq "quota doctor: missing claude warns" "warn" "$(printf '%s' "$qdoc_miss" | jq -r '.checks[] | select(.id=="quota_claude") | .status')"
check_eq "quota doctor: missing codex warns" "warn" "$(printf '%s' "$qdoc_miss" | jq -r '.checks[] | select(.id=="quota_codex") | .status')"
check_contains "quota doctor: missing claude hint" "missing" "$(printf '%s' "$qdoc_miss" | jq -r '.checks[] | select(.id=="quota_claude") | .hint')"
check_contains "quota doctor: missing codex hint" "missing" "$(printf '%s' "$qdoc_miss" | jq -r '.checks[] | select(.id=="quota_codex") | .hint')"
check_eq "quota doctor: overall warn" "warn" "$(printf '%s' "$qdoc_miss" | jq -r '.status')"
check_eq "quota doctor: missing paths not created" "absent" "$([ -e "$QDOC_MISS/codex" ] || [ -e "$QDOC_MISS/claude.json" ] && echo present || echo absent)"
QDOC_STALE="$QSTUB/doctor-stale"
write_codex_quota_file "$QDOC_STALE/codex/2026/rollout.jsonl" 41 30 "$((QNOW_D + 3600))" "$((QNOW_D + 7200))" "2020-01-01T00:00:00Z"
write_claude_quota_file "$QDOC_STALE/claude.json" 45 30 "$((QNOW_D + 3600))" "$((QNOW_D + 7200))" "2020-01-01T00:00:00Z"
qdoc_stale="$(quota_boss "$QDOC_STALE/codex" "$QDOC_STALE/claude.json" "" doctor --project "$P_QDOC" --json)"
check_eq "quota doctor: stale claude warns" "warn" "$(printf '%s' "$qdoc_stale" | jq -r '.checks[] | select(.id=="quota_claude") | .status')"
check_contains "quota doctor: stale claude hint" "stale" "$(printf '%s' "$qdoc_stale" | jq -r '.checks[] | select(.id=="quota_claude") | .hint')"
check_eq "quota doctor: stale codex warns" "warn" "$(printf '%s' "$qdoc_stale" | jq -r '.checks[] | select(.id=="quota_codex") | .status')"
check_contains "quota doctor: stale codex hint" "stale" "$(printf '%s' "$qdoc_stale" | jq -r '.checks[] | select(.id=="quota_codex") | .hint')"
QDOC_MAL="$QSTUB/doctor-malformed.json"
printf '{bad\n' >"$QDOC_MAL"
qdoc_mal="$(quota_boss "$QSTUB/no-codex-doc" "$QDOC_MAL" "" doctor --project "$P_QDOC" --json)"
check_eq "quota doctor: malformed claude warns" "warn" "$(printf '%s' "$qdoc_mal" | jq -r '.checks[] | select(.id=="quota_claude") | .status')"
check_contains "quota doctor: malformed claude hint" "malformed" "$(printf '%s' "$qdoc_mal" | jq -r '.checks[] | select(.id=="quota_claude") | .hint')"
QDOC_BLK="$QSTUB/doctor-blocked.json"
write_claude_quota_file "$QDOC_BLK" 10 98 "$((QNOW_D + 3600))" "$((QNOW_D + 7200))" "$QOBS_D"
qdoc_blk="$(quota_boss "$QSTUB/no-codex-doc" "$QDOC_BLK" "" doctor --project "$P_QDOC" --json)"
check_eq "quota doctor: blocked claude warns" "warn" "$(printf '%s' "$qdoc_blk" | jq -r '.checks[] | select(.id=="quota_claude") | .status')"
check_contains "quota doctor: blocked claude hint" "blocked" "$(printf '%s' "$qdoc_blk" | jq -r '.checks[] | select(.id=="quota_claude") | .hint')"
qdoc_partial="$(quota_boss "$QDOC_CODEX" "$QONE" "" doctor --project "$P_QDOC" --json)"
check_eq "quota doctor: partial window warns" "warn" "$(printf '%s' "$qdoc_partial" | jq -r '.checks[] | select(.id=="quota_claude") | .status')"
check_contains "quota doctor: partial window hint" "window(s) unknown" "$(printf '%s' "$qdoc_partial" | jq -r '.checks[] | select(.id=="quota_claude") | .hint')"
qdoc_text="$(quota_boss "$QDOC_CODEX" "$QDOC_CLAUDE" "" doctor --project "$P_QDOC")"
check_contains "quota doctor text: claude check" "quota_claude: ok" "$qdoc_text"
check_contains "quota doctor text: codex check" "quota_codex: ok" "$qdoc_text"
# A partial-window source is visible in the journal on a manual start too.
quota_boss "$QDOC_CODEX" "$QONE" "" plan start partial-window --project "$P_QDOC" >"$QSTUB/partial-plan.out" 2>"$QSTUB/partial-plan.err"
check_contains "quota journal: partial window warning" "claude quota window(s) unknown: week" "$(cat "$P_QDOC/.boss/journal.md")"
rm -f "$HOMEDIR/.claude/hooks/usage-guard.sh"

finish_case
