#!/usr/bin/env bash
# Regression case: worker-turns
# The wait loop of a worker turn with a fake clock and scripted signals:
# standstill and its withdrawal, silent CPU-bound test runs, the notice for a
# long turn, failed reads, dialog, question and limit outcomes, leftover
# processes and the [workers] configuration.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

new_stub_state worker-turns
P_WT="$TMP/proj-worker-turns"
make_project "$P_WT" "" $'[roles]\nplan = "claude"\napply = "opencode"'
seed_change "$P_WT" "wt-one"
git -C "$P_WT" add openspec/changes/wt-one
git -C "$P_WT" commit -qm "seed wt-one"
seed_quota_active_state "$P_WT" "wt-one" apply

# drive <body> -- run <body> in a shell with the runtime library, a fake clock
# (sleep_ms advances it and calls tick) and a scripted Herdr state.
drive() {
  timeout 90 env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    BOSS_RUN_PROJECT="$P_WT" BOSS_WORKERS_READ_FAILURE_MS=300000 BOSS_TURN_POLL_MS=10000 BOSS_TURN_SAMPLE_MS=10000 P_WT="$P_WT" STUB="$STUB" TMP="$TMP" \
    bash -c '
    RT="$1"
    . "$1/runtime/bin/boss-lib.sh"
    for m in chat request apply run; do . "$1/runtime/bin/boss-$m.sh"; done
    FAKE=1798000000000
    now_ms() { printf "%s\n" "$FAKE"; }
    sleep() { :; }
    sleep_ms() { FAKE=$((FAKE + $1)); tick; }
    log() { :; }
    tick() { :; }
    T_STATE=working
    turn_herdr_probe() { T_GONE=0; [ -n "$T_STATE" ] || T_STATE=working; }
    turn_pane_roots() { :; }
    turn_worker_tail() { printf "%s\n" "worker tail"; }
    agent_session_of() { printf "%s\n" "${SESSION:-}"; }
    SIGV=0 SEEN="" ANS=""
    turn_files_signal() { printf "f%s" "$SIGV"; }
    minutes() { printf "%s" "$((FAKE - 1798000000000))" | awk "{printf \"%d\", \$1/60000}"; }
    '"$1" _ "$ROOT"
}
reset_wt() {
  jq 'del(.pending_request) | .last_request = null | .questions = []' "$P_WT/.boss/state.json" >"$P_WT/.boss/s.tmp" && mv "$P_WT/.boss/s.tmp" "$P_WT/.boss/state.json"
  rm -f "$P_WT/.boss/inbox.jsonl"
  : >"$P_WT/.boss/journal.md"
}

# 3.2 / 3.4 standstill after 20 minutes without progress, withdrawn on progress.
reset_wt
out="$(drive '
tick() {
  m="$(minutes)"
  [ "$m" -lt 25 ] || SIGV=$m          # progress from minute 25 on
  [ "$m" -lt 27 ] || T_STATE=idle      # the turn ends at minute 27
  if [ "$m" -ge 21 ] && [ "$m" -lt 22 ] && [ -z "$SEEN" ]; then
    SEEN=1; printf "open:%s\n" "$(jq -r ".pending_request.kind // \"none\"" "$P_WT/.boss/state.json")"
    printf "msgs:%s\n" "$(inbox_py inbox-list "$P_WT" | jq -r "[.[] | select(.kind == \"decision_needed\")] | length")"
  fi
}
rc=0; wait_worker_settle agent-x "" claude "" 1798000000000 "$P_WT" || rc=$?
printf "rc:%s\n" "$rc"
printf "after:%s\n" "$(jq -r ".pending_request.kind // \"none\"" "$P_WT/.boss/state.json")"
printf "closed:%s\n" "$(jq -r ".last_request.status // \"none\"" "$P_WT/.boss/state.json")"
printf "open-msgs:%s\n" "$(inbox_py inbox-list "$P_WT" | jq -r "[.[] | select(.kind == \"decision_needed\" and .handled_at == null)] | length")"
printf "journal:%s\n" "$(wc -l <"$P_WT/.boss/journal.md" | tr -d " ")"
')"
check_contains "standstill: request opens after 20 minutes" "open:standstill" "$out"
check_contains "standstill: the chat session gets one message" "msgs:1" "$out"
check_contains "standstill: the turn finishes after the worker resumed" "rc:0" "$out"
check_contains "standstill: request withdrawn on progress" "after:none" "$out"
check_contains "standstill: request closed as resolved" "closed:resolved" "$out"
check_contains "standstill: message handled" "open-msgs:0" "$out"
check_not_contains "standstill: no journal line per poll" "journal:1" "$(printf '%s' "$out" | grep -E '^journal:[0-9]{2,}' || true)x"
jn="$(printf '%s' "$out" | sed -n 's/^journal://p')"
check_eq "journal: a 27 minute wait writes few lines (state changes only)" "true" "$([ "${jn:-99}" -le 6 ] && echo true || echo false)"

# Decision "inspect" stops the turn but keeps the worker.
reset_wt
out="$(drive '
tick() {
  id="$(jq -r "select(.pending_request.kind? == \"standstill\" and .pending_request.answer == null) | .pending_request.id" "$P_WT/.boss/state.json")"
  if [ -n "$id" ] && [ -z "$ANS" ]; then ANS=1; run_boss answer "$id" inspect --project "$P_WT" >/dev/null 2>&1; fi
}
run_boss() { bash "$RT/runtime/bin/boss" "$@"; }
rc=0; wait_worker_settle agent-x "" claude "" 1798000000000 "$P_WT" || rc=$?
printf "rc:%s outcome:%s\n" "$rc" "$BOSS_TURN_OUTCOME"
')"
check_contains "standstill decision inspect: wait ends with standstill" "rc:1 outcome:standstill" "$out"

# 3.1 a silent test run that uses CPU counts as progress, an idle one does not.
cat >"$STUB/ps-gen.sh" <<'PSEOF'
#!/usr/bin/env bash
# ps-gen.sh <cpu-seconds> -- worker (100) with a test process (101) below it
printf '100 1 0:05.00 10:00 harness\n101 100 %s 05:00 npm test\n' "$(printf '%d:%02d' $(($1 / 60)) $(($1 % 60)))"
PSEOF
chmod +x "$STUB/ps-gen.sh"
reset_wt
out="$(BOSS_WORKERS_STANDSTILL_MS=600000 drive '
turn_pane_roots() { printf "100"; }
turn_ps_table() { "$STUB/ps-gen.sh" "$(( $(minutes) * 40 ))"; }
tick() { [ "$(minutes)" -lt 30 ] || T_STATE=idle; }
rc=0; wait_worker_settle agent-x "" claude "" 1798000000000 "$P_WT" || rc=$?
printf "rc:%s req:%s\n" "$rc" "$(jq -r ".pending_request.kind // \"none\"" "$P_WT/.boss/state.json")"
')"
check_contains "silent test with CPU time: no standstill in an hour" "rc:0 req:none" "$out"
reset_wt
out="$(BOSS_WORKERS_STANDSTILL_MS=600000 drive '
turn_pane_roots() { printf "100"; }
turn_ps_table() { "$STUB/ps-gen.sh" 30; }
tick() { [ "$(minutes)" -lt 15 ] || T_STATE=idle; }
rc=0; wait_worker_settle agent-x "" claude "" 1798000000000 "$P_WT" || rc=$?
printf "rc:%s req:%s\n" "$rc" "$(jq -r ".pending_request.kind // \"none\"" "$P_WT/.boss/state.json")"
')"
check_contains "idle child process: standstill is reported" "req:standstill" "$out"

# 3.3 one notice for a long turn that still progresses; the worker is not stopped.
reset_wt
out="$(BOSS_WORKERS_LONG_TURN_NOTICE_MS=600000 drive '
tick() { m="$(minutes)"; SIGV="$m"; [ "$m" -lt 15 ] || T_STATE=idle; }
rc=0; wait_worker_settle agent-x "" claude "" 1798000000000 "$P_WT" || rc=$?
printf "rc:%s notices:%s req:%s\n" "$rc" "$(inbox_py inbox-list "$P_WT" | jq -r "[.[] | select(.kind == \"long_turn\")] | length")" "$(jq -r ".pending_request.kind // \"none\"" "$P_WT/.boss/state.json")"
')"
check_contains "long turn: exactly one notice, no stop, no request" "rc:0 notices:1 req:none" "$out"

# 4.3 failed reads: retried with growing intervals, a stop only when they last.
out="$(drive '
TURN_READ_FAIL_MS=300000
turn_read_fail src "e"; a=$?; b1=$TURN_BACKOFF_MS
FAKE=$((FAKE + 60000)); turn_read_fail src "e"; b=$?; b2=$TURN_BACKOFF_MS
turn_read_ok src
FAKE=$((FAKE + 400000)); turn_read_fail src "e"; c=$?
FAKE=$((FAKE + 310000)); turn_read_fail src "e"; d=$?
printf "first:%s second:%s grows:%s after-success:%s lasting:%s\n" "$a" "$b" "$([ "$b2" -gt "$b1" ] && echo y || echo n)" "$c" "$d"
')"
check_contains "failed reads: one failure is retried, growing, reset by a success, lasting stops" "first:0 second:0 grows:y after-success:0 lasting:1" "$out"

# 2.4 dialog, crash, question and limit outcomes.
reset_wt
out="$(drive '
tick() { :; }
T_STATE=blocked
turn_herdr_probe() { T_GONE=0; T_STATE=blocked; }
turn_worker_tail() { printf "Edit file\n Do you want to proceed?\n 1. Yes\n 2. No\n"; }
rc=0; wait_worker_settle agent-x "" claude "" 1798000000000 "$P_WT" || rc=$?
printf "rc:%s outcome:%s\n" "$rc" "$BOSS_TURN_OUTCOME"
pause_worker_turn_failure "$P_WT" wt-one apply "$rc" apply
printf "failure:%s\n" "$WORKER_FAILURE_OUTCOME"
inbox_py inbox-list "$P_WT" | jq -r ".[] | .text"
')"
check_contains "dialog: outcome" "rc:6 outcome:dialog_open" "$out"
check_contains "dialog: message carries the dialog text" "Do you want to proceed" "$out"
check_contains "dialog: message carries the remedy" "permission dialog" "$out"
reset_wt
out="$(drive '
tick() { :; }
turn_herdr_probe() { T_GONE=1; T_STATE=""; }
rc=0; wait_worker_settle agent-x "" claude "" 1798000000000 "$P_WT" || rc=$?
printf "rc:%s outcome:%s\n" "$rc" "$BOSS_TURN_OUTCOME"
pause_worker_turn_failure "$P_WT" wt-one apply "$rc" apply
printf "failure:%s\n" "$WORKER_FAILURE_OUTCOME"
inbox_py inbox-list "$P_WT" | jq -r ".[] | .text"
')"
check_contains "crash: outcome" "rc:7 outcome:crashed" "$out"
check_contains "crash: request raised" "failure:crashed" "$out"
check_contains "crash: message names the last output" "worker tail" "$out"

# question: a plan worker ends with a plain question
reset_wt
mkdir -p "$STUB/claude-q"
jq -c '.' /dev/null 2>/dev/null
cp "$ROOT/tests/samples/turn/claude-question-constructed.jsonl" "$STUB/claude-q/ses-q.jsonl"
jq -c '.worker_turn = {change: "wt-one", what: "explore", role: "plan", at: "x"} | .phase = "explore"' "$P_WT/.boss/state.json" >"$P_WT/.boss/s.tmp" && mv "$P_WT/.boss/s.tmp" "$P_WT/.boss/state.json"
rm -rf "$P_WT/openspec/changes/wt-one/design.md"
out="$(BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-q" SESSION=ses-q drive '
turn_herdr_probe() { T_GONE=0; T_STATE=idle; }
rc=0; wait_worker_settle agent-x "" claude "" 1798065000000 "$P_WT" || rc=$?
printf "rc:%s outcome:%s\n" "$rc" "$BOSS_TURN_OUTCOME"
jq -r ".questions[0].question" "$P_WT/.boss/state.json"
')"
check_contains "question: outcome" "outcome:question" "$out"
check_contains "question: the last answer is the question text" "cache be per project or global" "$out"
git -C "$P_WT" checkout -q -- openspec 2>/dev/null || true

# a Claude turn whose answer waits for its own background command goes on, even
# though Herdr shows the worker idle; it ends with the answer after the command
reset_wt
mkdir -p "$STUB/claude-bg"
head -n 4 "$ROOT/tests/samples/turn/claude-background-constructed.jsonl" >"$STUB/claude-bg/ses-bg.jsonl"
out="$(BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-bg" SESSION=ses-bg drive '
turn_herdr_probe() { T_GONE=0; T_STATE=idle; }
tick() {
  m="$(minutes)"
  if [ "$m" -ge 5 ] && [ -z "$SEEN" ]; then
    SEEN=1; cp "$RT/tests/samples/turn/claude-background-constructed.jsonl" "$STUB/claude-bg/ses-bg.jsonl"
  fi
}
rc=0; wait_worker_settle agent-x "" claude "" 1798065000000 "$P_WT" || rc=$?
printf "rc:%s outcome:%s waited:%s\n" "$rc" "$BOSS_TURN_OUTCOME" "$([ "$(minutes)" -ge 5 ] && echo yes || echo no)"
')"
check_contains "background command: the turn ends only after it" "rc:0 outcome:finished waited:yes" "$out"

# limit: the outcome carries the reset time; the quota wait holds until it
reset_wt
mkdir -p "$STUB/claude-l"
cp "$ROOT/tests/samples/turn/claude-limit-constructed.jsonl" "$STUB/claude-l/ses-l.jsonl"
out="$(BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-l" SESSION=ses-l drive '
turn_herdr_probe() { T_GONE=0; T_STATE=idle; }
rc=0; wait_worker_settle agent-x "" claude "" 1798065000000 "$P_WT" || rc=$?
printf "rc:%s outcome:%s limit:%s\n" "$rc" "$BOSS_TURN_OUTCOME" "$(printf "%s" "$BOSS_TURN_LIMIT_JSON" | jq -r .reset_epoch)"
')"
check_contains "limit: outcome with reset time and no gate" "rc:5 outcome:limit_reached limit:1798070000" "$out"
out="$(drive '
printf 1798069995 >"$STUB/qn"
quota_now_epoch() { n="$(cat "$STUB/qn")"; n=$((n + 1)); printf "%s" "$n" >"$STUB/qn"; printf "%s\n" "$n"; }
BOSS_TURN_LIMIT_JSON="{\"message\":\"limit\",\"reset_epoch\":1798070000,\"reset_text\":null}"
rc=0; quota_limit_gate "$P_WT" claude wt-one apply || rc=$?
printf "gate:%s status:%s resume:%s\n" "$rc" "$(jq -r .status "$P_WT/.boss/state.json")" "$(jq -r ".quota_resume.context // \"none\"" "$P_WT/.boss/state.json")"
printf "waitreset:%s\n" "$(jq -r ".last_result.resume_at // \"none\"" "$P_WT/.boss/state.json")"
' 2>&1)"
check_contains "limit: waits for the reset and resumes the same phase after it" "gate:0" "$out"
check_contains "limit: resume note for the same session" "resume:post_turn" "$out"
reset_wt
out="$(drive '
quota_now_epoch() { printf "%s\n" "1798069000"; }
BOSS_TURN_LIMIT_JSON="{\"message\":\"limit\",\"reset_epoch\":null,\"reset_text\":null}"
( sleep 2; : ) &
rc=0; BOSS_QUOTA_POLL_S=1 quota_limit_gate "$P_WT" opencode wt-one apply & lp=$!
i=0; while [ $i -lt 30 ]; do [ "$(jq -r "(.quota_wait.limit_reset_known | tostring)" "$P_WT/.boss/state.json")" = "false" ] && break; i=$((i+1)); command sleep 0.1; done
printf "known:%s resume_at:%s\n" "$(jq -r "(.quota_wait.limit_reset_known | tostring)" "$P_WT/.boss/state.json")" "$(jq -r ".quota_wait.resume_at // \"unknown\"" "$P_WT/.boss/state.json")"
touch "$P_WT/.boss/stop"; wait $lp 2>/dev/null; rm -f "$P_WT/.boss/stop"
')"
check_contains "limit: unknown reset time is shown as unknown" "known:false resume_at:unknown" "$out"

# 4.1 leftover processes of a finished worker: own, foreign, TERM-resistant.
reset_wt
mkdir -p "$TMP/elsewhere"
cat >"$STUB/lo-root.sh" <<'LOEOF'
#!/usr/bin/env bash
# lo-root.sh <project> <elsewhere> <pidfile> -- a worker pane with three children
cd "$1" || exit 1
sleep 300 & echo "own:$!" >"$3"
( cd "$1" && trap '' TERM && while :; do sleep 1; done ) & echo "resistant:$!" >>"$3"
( cd "$2" && sleep 300 ) & echo "foreign:$!" >>"$3"
wait
LOEOF
chmod +x "$STUB/lo-root.sh"
"$STUB/lo-root.sh" "$P_WT" "$TMP/elsewhere" "$STUB/lo.pids" >/dev/null 2>&1 &
LO_ROOT=$!
sleep 1
out="$(LO_ROOT="$LO_ROOT" BOSS_LEFTOVER_TERM_WAIT_MS=700 drive '
turn_pane_roots() { printf "%s" "$LO_ROOT"; }
rc=0; worker_leftovers_clear "$P_WT" agent-x "blocks the next prompt" || rc=$?
command sleep 0.5
own="$(sed -n "s/^own://p" "$STUB/lo.pids")"; res="$(sed -n "s/^resistant://p" "$STUB/lo.pids")"; forn="$(sed -n "s/^foreign://p" "$STUB/lo.pids")"
alive() { ps -o stat= -p "$1" 2>/dev/null | grep -qv Z; }
printf "rc:%s own-alive:%s resistant-alive:%s foreign-alive:%s\n" "$rc" \
  "$(alive "$own" && echo y || echo n)" "$(alive "$res" && echo y || echo n)" "$(alive "$forn" && echo y || echo n)"
printf "ended:%s\n" "$(jq -r "if ([.leftovers_ended[].pid] | length) >= 2 then 2 else 0 end" "$P_WT/.boss/state.json")"
')"
kill "$(sed -n 's/^foreign://p' "$STUB/lo.pids")" "$LO_ROOT" 2>/dev/null || true
kill -9 "$(sed -n 's/^resistant://p' "$STUB/lo.pids")" "$(sed -n 's/^own://p' "$STUB/lo.pids")" 2>/dev/null || true
check_contains "leftovers: own ended, TERM-resistant killed, foreign kept" "rc:0 own-alive:n resistant-alive:n foreign-alive:y" "$out"
check_contains "leftovers: both own processes recorded" "ended:2" "$out"
check_contains "leftovers: the TERM-resistant one needed KILL" "with KILL after TERM was ignored" "$(cat "$P_WT/.boss/journal.md")"
check_contains "leftovers: a process that obeys TERM is ended with TERM" "with TERM (it ran" "$(cat "$P_WT/.boss/journal.md")"
check_contains "leftovers: recorded with command and duration" "it ran" "$(cat "$P_WT/.boss/journal.md")"

# 4.1 leftover jobs of an OpenCode worker run below the shared OpenCode service:
# the job list of the session decides, a job that stays is reported.
reset_wt
rm -f "$STUB/oc-cancelled"
out="$(drive '
opencode_session_running_jobs_json() {
  jq -nc --arg gone "$(cat "$STUB/oc-cancelled" 2>/dev/null)" "[
    {id: \"sh_own\", sessionID: \"ses-w\", command: \"sleep 2000\", time: {started: (1798000000000 - 720000)}},
    {id: \"sh_stuck\", sessionID: \"ses-w\", command: \"make stuck\", time: {started: 1798000000000}},
    {id: \"sh_other\", sessionID: \"ses-other\", command: \"keep me\", time: {started: 1798000000000}}]
    | map(select(.id as \$i | (\$gone | split(\"\n\") | index(\$i)) == null))"
}
opencode_api_post_json() {
  printf "post:%s\n" "$1" >>"$STUB/oc-posts"
  case "$1" in *sh_own*) printf "sh_own\n" >>"$STUB/oc-cancelled" ;; esac
}
rc=0; opencode_leftover_jobs_clear "$P_WT" ses-w "blocks the next prompt" || rc=$?
printf "rc:%s\n" "$rc"
jq -c "[.leftovers_ended[] | select(.job != null) | [.job, .command, .duration_s]]" "$P_WT/.boss/state.json"
inbox_py inbox-list "$P_WT" | jq -r ".[] | select(.kind == \"standstill\") | .text"
rc=0; opencode_leftover_jobs_clear "$P_WT" "" "x" || rc=$?; printf "no-session:%s\n" "$rc"
')"
check_contains "opencode leftovers: something was ended" "rc:0" "$out"
check_contains "opencode leftovers: recorded with command and duration" '["sh_own","sleep 2000",720]' "$out"
check_contains "opencode leftovers: only the own job that stays is reported" "could not be ended: make stuck
rc" "${out/no-session/rc}"
check_not_contains "opencode leftovers: no job of another session is cancelled" "sh_other" "$(cat "$STUB/oc-posts")"
check_contains "opencode leftovers: cancelled without a notice to the worker" "sh_own/cancel?quiet=true" "$(cat "$STUB/oc-posts")"
check_contains "opencode leftovers: journalled" "ended leftover job sh_own of the worker session (it ran 12 min): sleep 2000" "$(cat "$P_WT/.boss/journal.md")"
check_contains "opencode leftovers: nothing without a session" "no-session:1" "$out"

# 3.1 commands of an OpenCode worker are found by the session in their
# environment, so their CPU time counts as progress.
env OPENCODE_SESSION_ID=ses-env-test python3 -c 'import time; time.sleep(60)' &
ENV_PID=$!
env OPENCODE_SESSION_ID=ses-env-test2 python3 -c 'import time; time.sleep(60)' &
ENV_OTHER=$!
sleep 1
out="$(drive 'turn_children_json "" ses-env-test | jq -c .pids; turn_children_json "" "" | jq -c .pids')"
kill "$ENV_PID" "$ENV_OTHER" 2>/dev/null || true
wait "$ENV_PID" "$ENV_OTHER" 2>/dev/null || true
check_eq "opencode children: found by session, others not" "[$ENV_PID]
[]" "$out"

# 3.4 configuration and the doctor warning.
P_WC="$TMP/proj-workers-config"
make_project "$P_WC" "" $'[roles]\napply = "opencode"'
cfg="$(run_boss config-json --project "$P_WC")"
check_eq "workers config: defaults" "20/120/10/5" "$(printf '%s' "$cfg" | jq -r '"\(.workers.standstill_min)/\(.workers.long_turn_notice_min)/\(.workers.leftover_job_grace_min)/\(.workers.read_failure_min)"')"
printf '\n[workers]\nstandstill_min = 40\n' >>"$P_WC/boss.toml"
check_eq "workers config: slow machine" "40" "$(run_boss config-json --project "$P_WC" | jq -r '.workers.standstill_min')"
for bad in 'standstill_min = 0' 'standstill_min = -3' 'standstill_min = 2.5' 'standstill_min = "20"' 'bogus_min = 3'; do
  sed -i '/^\[workers\]/,$d' "$P_WC/boss.toml"
  printf '[workers]\n%s\n' "$bad" >>"$P_WC/boss.toml"
  err="$(run_boss_fail config-json --project "$P_WC")"
  check_contains "workers config: invalid '$bad' names the setting" "invalid_workers_config" "$err"
done
sed -i '/^\[workers\]/,$d' "$P_WC/boss.toml"
doc="$(BOSS_AGENT_SETTLE_TIMEOUT_MS=7200000 run_boss doctor --project "$P_WC" --json 2>/dev/null || true)"
check_contains "doctor: old timeout variable is reported as without effect" "settle_timeout_variable" "$doc"
check_not_contains "doctor: no warning without the variable" "settle_timeout_variable" "$(run_boss doctor --project "$P_WC" --json 2>/dev/null || true)"

# 5 A standstill outside the run loop (boss dispatch) neither ends nor orphans
# the worker, and the error says what to do.
new_stub_state dispatch-standstill
P_DS="$TMP/proj-dispatch-standstill"
make_project "$P_DS" "" $'[roles]\napply = "claude"'
seed_change "$P_DS" "ds-one"
git -C "$P_DS" add openspec/changes/ds-one && git -C "$P_DS" commit -qm "seed ds-one"
cat >"$STUB/ds-hook.sh" <<'DSEOF'
#!/usr/bin/env bash
printf 'working' >"$HERDR_STUB_AGENT_STATUS_FILE"
DSEOF
chmod +x "$STUB/ds-hook.sh"
err="$(HERDR_PROMPT_HOOK="$STUB/ds-hook.sh" HERDR_STUB_AGENT_STATUS_FILE="$STUB/ds.status" BOSS_WORKERS_STANDSTILL_MS=1500 \
  BOSS_CLAUDE_PROJECTS_DIR="$STUB/none" run_boss_fail dispatch ds-one --project "$P_DS")"
check_contains "dispatch standstill: named error" '"error":"standstill"' "$err"
check_contains "dispatch standstill: the error says what to do" "wait for it, prompt it again in its pane, or stop the change with boss stop" "$err"
check_eq "dispatch standstill: worker tab not closed" "0" "$(grep -c '^tab close ' "$HERDR_STUB_LOG" || true)"
check_eq "dispatch standstill: worker stays recorded" "ds-one" "$(jq -r '.active_change' "$P_DS/.boss/state.json")"
check_contains "dispatch standstill: worker tab in state" "tab" "$(jq -r '.workers.apply.tab_id // empty' "$P_DS/.boss/state.json")"

# 6 The wait runs in a subshell: what it learned about a dialog or a crash
# reaches the pause through the state, not through a variable.
for fail_case in "6 dialog_open" "7 crashed"; do
  fail_rc="${fail_case%% *}" fail_status="${fail_case#* }"
  P_FD="$TMP/proj-failure-detail-$fail_status"
  make_project "$P_FD"
  seed_quota_active_state "$P_FD" "fd-one" apply
  out="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" HERDR_ENV=1 bash -c '
    . "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-run.sh"
    (turn_outcome_record "$2" "$4" false "{\"text\":\"Allow this command?\",\"reason\":\"the pane is gone\"}")
    pause_worker_turn_failure "$2" fd-one apply "$3" apply
    turn_outcome_record "$2" finished false' _ "$ROOT" "$P_FD" "$fail_rc" "$fail_status" 2>&1)"
  if [ "$fail_status" = dialog_open ]; then fail_text="Allow this command?"; else fail_text="the pane is gone"; fi
  check_contains "failure detail ($fail_status): named in the pause" "$fail_text" "$(jq -r '.last_result.reason' "$P_FD/.boss/state.json")"
  check_not_contains "failure detail ($fail_status): no jq error" "invalid JSON" "$out"
  check_eq "failure detail ($fail_status): an omitted detail is an empty object" "finished|{}" "$(jq -r '"\(.last_turn.outcome)|\(.last_turn.detail)"' "$P_FD/.boss/state.json")"
done

finish_case
