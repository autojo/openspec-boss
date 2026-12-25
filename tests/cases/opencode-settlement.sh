#!/usr/bin/env bash
# Regression case: opencode-settlement
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 36. OpenCode turn-based settlement evidence, background jobs, steered
# prompts and settle diagnostics.
new_stub_state opencode-evidence
cat >"$STUB/oc-api-idle.sh" <<'EOF'
#!/usr/bin/env bash
now="$(test_now_ms)"
printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "$OPENCODE_STUB_SESSION_ID" "$now" "$now"
EOF
chmod +x "$STUB/oc-api-idle.sh"
IDLE_API="$STUB/oc-api-idle.sh"
printf '{"data":{"ses-a":{"type":"running"}}}' >"$STUB/active-running.json"
printf '{"data":{}}' >"$STUB/active-empty.json"
printf 'not-json' >"$STUB/active-bad.json"
printf '[{"id":"m1","type":"user","time":{"created":1},"text":"x"}]' >"$STUB/messages-good.json"
printf '{"data":[]}' >"$STUB/jobs-empty.json"
printf '{"data":[{"id":"job-1","status":"running"}]}' >"$STUB/jobs-running.json"
printf 'not-json' >"$STUB/jobs-bad.json"
ev_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_ACTIVE_FILE="$STUB/active-running.json" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_is_active ses-a; printf "%s" "$?"' _ "$ROOT")"
check_eq "opencode evidence: active present" "0" "$ev_rc"
ev_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_ACTIVE_FILE="$STUB/active-empty.json" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_is_active ses-a; printf "%s" "$?"' _ "$ROOT")"
check_eq "opencode evidence: active missing" "1" "$ev_rc"
ev_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_ACTIVE_FILE="$STUB/active-bad.json" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_is_active ses-a; printf "%s" "$?"' _ "$ROOT")"
check_eq "opencode evidence: active malformed" "2" "$ev_rc"
ev_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_MESSAGES_JSON='[{"id":"m1","type":"idle","time":{"created":1}}]' \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_messages_json ses-a >/dev/null; printf "%s" "$?"' _ "$ROOT")"
check_eq "opencode evidence: messages present" "0" "$ev_rc"
ev_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_MESSAGES_JSON='{"bad":"shape"}' \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_messages_json ses-a >/dev/null; printf "%s" "$?"' _ "$ROOT")"
check_eq "opencode evidence: messages malformed" "1" "$ev_rc"
ev_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_JOBS_FILE="$STUB/jobs-running.json" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_running_job_count ses-a' _ "$ROOT")"
check_eq "opencode evidence: running job count" "1" "$ev_rc"
ev_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_JOBS_FILE="$STUB/jobs-bad.json" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_running_job_count ses-a >/dev/null; printf "%s" "$?"' _ "$ROOT")"
check_eq "opencode evidence: jobs malformed fails" "1" "$ev_rc"
ev_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_JOBS_FILE="$STUB/missing-jobs.json" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_running_job_count ses-a' _ "$ROOT")"
check_eq "opencode evidence: jobs missing uses empty stub" "0" "$ev_rc"

# Clean turn: delivered prompt plus post-delivery idle marker settles.
new_stub_state opencode-turn-clean
P_OC_CLEAN="$TMP/proj-opencode-turn-clean"
make_project "$P_OC_CLEAN" "" $'[roles]\nplan = "claude"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OC_CLEAN/boss.toml"
printf -- '- [ ] oc-clean — pending\n' >"$P_OC_CLEAN/openspec/queue.md"
cat >"$STUB/clean-hook.sh" <<EOF
#!/usr/bin/env bash
text="\${1:-}"
now="\$(test_now_ms)"
nonce="\$(printf '%s' "\$text" | sed -n 's/.*Delivery tag (ignore): //p' | head -n 1)"
jq -nc --argjson now "\$now" --arg nonce "\$nonce" '[{id:"u1",type:"user",time:{created:\$now},text:("prompt " + \$nonce)},{id:"i1",type:"idle",time:{created:\$now},outcome:"succeeded"}]' >"$STUB/messages.json"
EOF
chmod +x "$STUB/clean-hook.sh"
out="$(HERDR_PROMPT_HOOK="$STUB/clean-hook.sh" \
  OPENCODE_STUB_MESSAGES_FILE="$STUB/messages.json" \
  OPENCODE_STUB_SESSION_ID=ses-clean OPENCODE_STUB_SESSION_MARKER="$STUB/clean-started" \
  HERDR_STUB_START_MARKER="$STUB/clean-started" \
  OPENCODE_STUB_API_SCRIPT="$IDLE_API" \
  run_boss run --project "$P_OC_CLEAN" --once --json)"
check_eq "opencode turn clean: finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode turn clean: no stale diagnostic" "null" "$(jq -r '.settle_diagnostic // "null"' "$P_OC_CLEAN/.boss/state.json")"

# Steered prompt: detail busy is older than prompt start, post-delivery idle settles.
new_stub_state opencode-turn-steered
P_OC_STEER="$TMP/proj-opencode-turn-steered"
make_project "$P_OC_STEER" "" $'[roles]\nplan = "claude"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OC_STEER/boss.toml"
printf -- '- [ ] oc-steer — pending\n' >"$P_OC_STEER/openspec/queue.md"
cat >"$STUB/oc-api-steered.sh" <<'EOF'
#!/usr/bin/env bash
now="$(test_now_ms)"
printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "$OPENCODE_STUB_SESSION_ID" "$((now - 3600000))" "$now"
EOF
chmod +x "$STUB/oc-api-steered.sh"
cat >"$STUB/steer-hook.sh" <<EOF
#!/usr/bin/env bash
text="\${1:-}"
now="\$(test_now_ms)"
nonce="\$(printf '%s' "\$text" | sed -n 's/.*Delivery tag (ignore): //p' | head -n 1)"
jq -nc --argjson now "\$now" --arg nonce "\$nonce" '[{id:"u1",type:"user",time:{created:\$now},text:("prompt " + \$nonce)},{id:"i1",type:"idle",time:{created:\$now},outcome:"succeeded"}]' >"$STUB/messages.json"
EOF
chmod +x "$STUB/steer-hook.sh"
out="$(HERDR_PROMPT_HOOK="$STUB/steer-hook.sh" \
  OPENCODE_STUB_MESSAGES_FILE="$STUB/messages.json" \
  OPENCODE_STUB_SESSION_ID=ses-steer OPENCODE_STUB_SESSION_MARKER="$STUB/steer-started" \
  HERDR_STUB_START_MARKER="$STUB/steer-started" \
  OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-steered.sh" \
  BOSS_WORKERS_STANDSTILL_MS=10000 \
  run_boss run --project "$P_OC_STEER" --once --json)"
check_eq "opencode turn steered: settles on post-delivery idle" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode turn steered: test gate ran" "true" "$(grep -q 'test gate for oc-steer' "$P_OC_STEER/.boss/journal.md" && echo true || echo false)"

# Stale idle marker: old timestamps satisfy the old criterion, but no idle
# marker exists after prompt delivery, so the turn times out.
new_stub_state opencode-turn-stale
P_OC_STALE="$TMP/proj-opencode-turn-stale"
make_project "$P_OC_STALE" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OC_STALE/boss.toml"
printf -- '- [ ] oc-stale — pending\n' >"$P_OC_STALE/openspec/queue.md"
cat >"$STUB/stale-hook.sh" <<EOF
#!/usr/bin/env bash
text="\${1:-}"
now="\$(test_now_ms)"
nonce="\$(printf '%s' "\$text" | sed -n 's/.*Delivery tag (ignore): //p' | head -n 1)"
jq -nc --argjson now "\$now" --arg nonce "\$nonce" '[{id:"old",type:"idle",time:{created:(\$now - 10000)},outcome:"succeeded"},{id:"u1",type:"user",time:{created:\$now},text:("prompt " + \$nonce)}]' >"$STUB/messages.json"
EOF
chmod +x "$STUB/stale-hook.sh"
out="$(HERDR_PROMPT_HOOK="$STUB/stale-hook.sh" \
  OPENCODE_STUB_MESSAGES_FILE="$STUB/messages.json" \
  OPENCODE_STUB_SESSION_ID=ses-stale OPENCODE_STUB_SESSION_MARKER="$STUB/stale-started" \
  HERDR_STUB_START_MARKER="$STUB/stale-started" \
  OPENCODE_STUB_API_SCRIPT="$IDLE_API" \
  BOSS_WORKERS_STANDSTILL_MS=3500 \
  run_boss_decide "$P_OC_STALE" inspect run --project "$P_OC_STALE" --once --json)"
check_eq "opencode turn stale idle: standstill" "standstill" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode turn stale idle: no test result" "null" "$(jq -r '.last_test // "null"' "$P_OC_STALE/.boss/state.json")"
check_eq "opencode turn stale idle: no test gate journal" "0" "$(grep -c 'test gate for oc-stale' "$P_OC_STALE/.boss/journal.md" || true)"

# Background job outliving execution idle: timestamps look settled but the
# running job blocks settlement until it clears and a new idle marker arrives.
new_stub_state opencode-job-outlives
P_OC_JOB="$TMP/proj-opencode-job-outlives"
make_project "$P_OC_JOB" $'[limits]\nmax_apply_fix_rounds = 1' $'[roles]\nplan = "claude"\napply = "opencode"'
cat >"$STUB/job-gate.sh" <<EOF
#!/usr/bin/env bash
if [ -f "$STUB/jobs-cleared" ]; then echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"
exit 1
EOF
chmod +x "$STUB/job-gate.sh"
sed -i "s|^command = .*|command = \"$STUB/job-gate.sh\"|" "$P_OC_JOB/boss.toml"
printf -- '- [ ] oc-job — pending\n' >"$P_OC_JOB/openspec/queue.md"
printf '{"data":[]}' >"$STUB/jobs.json"
cat >"$STUB/job-hook.sh" <<EOF
#!/usr/bin/env bash
text="\${1:-}"
now="\$(test_now_ms)"
nonce="\$(printf '%s' "\$text" | sed -n 's/.*Delivery tag (ignore): //p' | head -n 1)"
jq -nc --argjson now "\$now" --arg nonce "\$nonce" '[{id:"u1",type:"user",time:{created:\$now},text:("prompt " + \$nonce)},{id:"i1",type:"idle",time:{created:\$now},outcome:"succeeded"}]' >"$STUB/messages.json"
printf '{"data":[{"id":"job-1","status":"running"}]}' >"$STUB/jobs.json"
( sleep 0.4
  printf '{"data":[]}' >"$STUB/jobs.json"
  now2="\$(test_now_ms)"
  jq -nc --argjson now "\$now" --argjson now2 "\$now2" --arg nonce "\$nonce" '[{id:"u1",type:"user",time:{created:\$now},text:("prompt " + \$nonce)},{id:"i1",type:"idle",time:{created:\$now},outcome:"succeeded"},{id:"i2",type:"idle",time:{created:\$now2},outcome:"succeeded"}]' >"$STUB/messages.json"
  : >"$STUB/jobs-cleared"
) >/dev/null 2>&1 &
EOF
chmod +x "$STUB/job-hook.sh"
out="$(HERDR_PROMPT_HOOK="$STUB/job-hook.sh" \
  OPENCODE_STUB_MESSAGES_FILE="$STUB/messages.json" \
  OPENCODE_STUB_JOBS_FILE="$STUB/jobs.json" \
  OPENCODE_STUB_SESSION_ID=ses-job OPENCODE_STUB_SESSION_MARKER="$STUB/job-started" \
  HERDR_STUB_START_MARKER="$STUB/job-started" \
  OPENCODE_STUB_API_SCRIPT="$IDLE_API" \
  BOSS_WORKERS_STANDSTILL_MS=60000 \
  run_boss run --project "$P_OC_JOB" --once --json)"
check_eq "opencode job outlives: waits then finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode job outlives: gate saw cleared job" "present" "$([ -f "$STUB/jobs-cleared" ] && echo present || echo absent)"
check_eq "opencode job outlives: first gate passed after job" "1" "$(grep -c 'test gate for oc-job: pass' "$P_OC_JOB/.boss/journal.md" || true)"
check_eq "opencode job outlives: no failed gate before job cleared" "0" "$(grep -c 'test gate for oc-job: fail' "$P_OC_JOB/.boss/journal.md" || true)"

# Deterministic regression for the running-job floor race: an idle marker
# written after the poll started must not be rejected by a floor timestamped
# after the evidence reads. The fake clock puts the idle marker between the
# poll-start timestamp and the old post-read timestamp.
new_stub_state opencode-settle-race
oc_race_out="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  now_file="$2"
  job_file="$3"
  printf "0\n" >"$now_file"
  printf "0\n" >"$job_file"
  now_ms() {
    local n
    n="$(cat "$now_file" 2>/dev/null || printf 0)"
    n=$((n + 1))
    printf "%s\n" "$n" >"$now_file"
    printf "%s\n" "$((100000 + n * 10))"
  }
  sleep() { :; }
  log() { :; }
  opencode_session_detail_json() { printf "%s\n" "{\"id\":\"ses-race\",\"time\":{\"busy\":1000,\"idle\":1000}}"; }
  opencode_session_is_active() { return 1; }
  opencode_session_running_job_count() {
    local n
    n="$(cat "$job_file" 2>/dev/null || printf 0)"
    n=$((n + 1))
    printf "%s\n" "$n" >"$job_file"
    if [ "$n" -eq 1 ]; then printf "1\n"; else printf "0\n"; fi
  }
  opencode_session_messages_collect_json() { printf "%s\n" "{\"messages\":[],\"message_count\":2,\"pages_read\":1,\"history_capped\":false}"; }
  opencode_evidence_from_collected() {
    printf "%s\n" "{\"delivered\":true,\"delivered_at\":900,\"delivered_id\":\"u1\",\"idle_at\":100035,\"idle_id\":\"i2\",\"idle_outcome\":\"succeeded\"}"
  }
  turn_herdr_probe() { T_STATE=idle; T_GONE=0; }
  sleep_ms() { :; }
  turn_files_signal() { :; }
  turn_pane_roots() { :; }
  rc=0
  wait_worker_settle agent-race "" opencode ses-race 900 "" || rc=$?
  printf "%s\n" "$rc"
' _ "$ROOT" "$STUB/race-now" "$STUB/race-job")"
check_eq "opencode settle race: idle marker after poll start accepted" "0" "$oc_race_out"

# Preflight active session and running job keep the prompt undelivered.
new_stub_state opencode-preflight-busy
P_OC_PRE="$TMP/proj-opencode-preflight-busy"
make_project "$P_OC_PRE" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
printf -- '- [ ] oc-pre — pending\n' >"$P_OC_PRE/openspec/queue.md"
printf '{"data":{"ses-pre":{"type":"running"}}}' >"$STUB/active.json"
out="$(OPENCODE_STUB_ACTIVE_FILE="$STUB/active.json" \
  OPENCODE_STUB_SESSION_ID=ses-pre OPENCODE_STUB_SESSION_MARKER="$STUB/pre-started" \
  HERDR_STUB_START_MARKER="$STUB/pre-started" \
  OPENCODE_STUB_API_SCRIPT="$IDLE_API" \
  BOSS_OPENCODE_PREPROMPT_TIMEOUT_MS=1000 \
  run_boss run --project "$P_OC_PRE" --once --json)"
check_eq "opencode preflight active: timeout outcome" "worker_settle_timeout" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode preflight active: prompt not sent" "0" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
check_eq "opencode preflight active: diagnostic reason" "preprompt_timeout" "$(jq -r '.settle_diagnostic.reason // empty' "$P_OC_PRE/.boss/state.json")"
new_stub_state opencode-preflight-job
P_OC_PREJ="$TMP/proj-opencode-preflight-job"
make_project "$P_OC_PREJ" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
printf -- '- [ ] oc-prej — pending\n' >"$P_OC_PREJ/openspec/queue.md"
printf '{"data":[{"id":"job-pre","status":"running"}]}' >"$STUB/jobs-run.json"
out="$(OPENCODE_STUB_JOBS_FILE="$STUB/jobs-run.json" \
  OPENCODE_STUB_SESSION_ID=ses-prej OPENCODE_STUB_SESSION_MARKER="$STUB/prej-started" \
  HERDR_STUB_START_MARKER="$STUB/prej-started" \
  OPENCODE_STUB_API_SCRIPT="$IDLE_API" \
  BOSS_OPENCODE_PREPROMPT_TIMEOUT_MS=1000 \
  run_boss run --project "$P_OC_PREJ" --once --json)"
check_eq "opencode preflight job: timeout outcome" "worker_settle_timeout" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode preflight job: prompt not sent" "0" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
check_eq "opencode preflight job: diagnostic jobs" "1" "$(jq -r '.settle_diagnostic.running_jobs // empty' "$P_OC_PREJ/.boss/state.json")"

# Unreadable settlement evidence fails closed and surfaces in request/status.
new_stub_state opencode-settle-unreadable
P_OC_UNREAD="$TMP/proj-opencode-settle-unreadable"
make_project "$P_OC_UNREAD" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
printf -- '- [ ] oc-unread — pending\n' >"$P_OC_UNREAD/openspec/queue.md"
printf '{"bad":"messages"}' >"$STUB/bad-messages.json"
out="$(OPENCODE_STUB_MESSAGES_FILE="$STUB/bad-messages.json" \
  OPENCODE_STUB_SESSION_ID=ses-unread OPENCODE_STUB_SESSION_MARKER="$STUB/unread-started" \
  HERDR_STUB_START_MARKER="$STUB/unread-started" \
  OPENCODE_STUB_API_SCRIPT="$IDLE_API" \
  run_boss run --project "$P_OC_UNREAD" --once --json)"
unread_req="$(jq -c '.pending_request // null' "$P_OC_UNREAD/.boss/state.json")"
check_eq "opencode unreadable: pauses unavailable" "worker_settle_unavailable" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode unreadable: state diagnostic reason" "unreadable_messages" "$(jq -r '.settle_diagnostic.reason // empty' "$P_OC_UNREAD/.boss/state.json")"
check_eq "opencode unreadable: last result diagnostic" "unreadable_messages" "$(jq -r '.last_result.settle_diagnostic.reason // empty' "$P_OC_UNREAD/.boss/state.json")"
check_eq "opencode unreadable: request context diagnostic" "unreadable_messages" "$(printf '%s' "$unread_req" | jq -r '.context.settle_diagnostic.reason // empty')"
check_contains "opencode unreadable: journal carries evidence" "evidence: reason=unreadable_messages" "$(cat "$P_OC_UNREAD/.boss/journal.md")"
unread_status="$(run_boss status --project "$P_OC_UNREAD" --json)"
check_eq "opencode unreadable: status json diagnostic" "unreadable_messages" "$(printf '%s' "$unread_status" | jq -r '.settle_diagnostic.reason // empty')"
check_contains "opencode unreadable: status text diagnostic" "worker settle evidence: reason=unreadable_messages" "$(run_boss status --project "$P_OC_UNREAD")"
unread_status2="$(run_boss status --project "$P_OC_UNREAD" --json)"
check_eq "opencode unreadable: no duplicate request id" "$(printf '%s' "$unread_req" | jq -r '.id // empty')" "$(printf '%s' "$unread_status2" | jq -r '.pending_request.id // empty')"
check_eq "opencode unreadable: one request created" "1" "$(grep -c 'operator request .* created' "$P_OC_UNREAD/.boss/journal.md" || true)"

finish_case
