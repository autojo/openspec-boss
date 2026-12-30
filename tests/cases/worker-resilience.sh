#!/usr/bin/env bash
# Regression case: worker-resilience
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 34. Runner configuration fingerprint restart and bounded worker-start retry.
new_stub_state worker-resilience
cat >"$STUB/oc-api-now.sh" <<'EOF'
#!/usr/bin/env bash
now="$(test_now_ms)"
printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "$OPENCODE_STUB_SESSION_ID" "$now" "$now"
EOF
chmod +x "$STUB/oc-api-now.sh"
P_FP="$TMP/proj-worker-fp"
make_project "$P_FP" "" $'[roles]\napply = "opencode"'
sed -i 's|^command = .*|command = "sleep 2; echo 2 passed, 0 failed"|' "$P_FP/boss.toml"
seed_change "$P_FP" "fp-one"
git -C "$P_FP" add openspec/changes/fp-one
git -C "$P_FP" commit -qm "seed fp-one"
seed_quota_active_state "$P_FP" "fp-one" apply
fp_now="$(date '+%Y-%m-%dT%H:%M:%S%z')"
fp_now_ms=$(( $(test_now_ms) - 60000 ))
fp_new="$(runner_fp "$P_FP" opencode)"
jq --arg fp "stale-fingerprint" --arg at "$fp_now" --argjson ms "$fp_now_ms" '
  .workers.apply = {role:"apply", agent:"apply-fp-one", kind:"opencode", runner:"opencode",
    tab_id:"tab-old-fp", pane_id:"pane-old-fp", started_at:$at, started_ms:$ms,
    config_fingerprint:$fp, session_id:null, session_source:null} | .worker = null' \
  "$P_FP/.boss/state.json" >"$P_FP/.boss/state.json.tmp" && mv "$P_FP/.boss/state.json.tmp" "$P_FP/.boss/state.json"
printf '%s\n' "$P_FP" >"$HERDR_STUB_CWD_FILE"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_OPENCODE_SESSION_WAIT_MS=100 HERDR_STUB_START_MARKER="$STUB/fp-started" \
  OPENCODE_STUB_SESSION_ID=ses-fp OPENCODE_STUB_SESSION_MARKER="$STUB/fp-started" \
  OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-now.sh" \
  bash "$ROOT/runtime/bin/boss" run --project "$P_FP" --once --json >"$STUB/fp.out" 2>"$STUB/fp.err" &
fp_pid=$!
wait_for_bg "worker fp: changed config restarts tab" '[ -f "$P_FP/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_FP/.boss/state.json")" = "test" ]' "$fp_pid"
run_boss stop --project "$P_FP" --json >/dev/null
wait_bounded "$fp_pid" 10 >/dev/null || true
check_eq "worker fp: old tab closed" "1" "$(grep -c '^tab close tab-old-fp$' "$HERDR_STUB_LOG" || true)"
check_eq "worker fp: fresh tab created" "1" "$(grep -c '^tab create .*--label fp-one' "$HERDR_STUB_LOG" || true)"
check_eq "worker fp: new fingerprint stored" "$fp_new" "$(jq -r '.workers.apply.config_fingerprint' "$P_FP/.boss/state.json")"

# Missing-fingerprint legacy worker is restarted once.
P_FP_OLD="$TMP/proj-worker-fp-legacy"
make_project "$P_FP_OLD" "" $'[roles]\napply = "opencode"'
sed -i 's|^command = .*|command = "sleep 2; echo 2 passed, 0 failed"|' "$P_FP_OLD/boss.toml"
seed_change "$P_FP_OLD" "fp-old"
git -C "$P_FP_OLD" add openspec/changes/fp-old
git -C "$P_FP_OLD" commit -qm "seed fp-old"
seed_quota_active_state "$P_FP_OLD" "fp-old" apply
jq --arg at "$fp_now" --argjson ms "$fp_now_ms" '
  .workers.apply = {role:"apply", agent:"apply-fp-old", kind:"opencode", runner:"opencode",
    tab_id:"tab-old-legacy", pane_id:"pane-old-legacy", started_at:$at, started_ms:$ms,
    session_id:null, session_source:null} | .worker = null' \
  "$P_FP_OLD/.boss/state.json" >"$P_FP_OLD/.boss/state.json.tmp" && mv "$P_FP_OLD/.boss/state.json.tmp" "$P_FP_OLD/.boss/state.json"
printf '%s\n' "$P_FP_OLD" >"$HERDR_STUB_CWD_FILE"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_OPENCODE_SESSION_WAIT_MS=100 HERDR_STUB_START_MARKER="$STUB/fp-old-started" \
  OPENCODE_STUB_SESSION_ID=ses-fp-old OPENCODE_STUB_SESSION_MARKER="$STUB/fp-old-started" \
  OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-now.sh" \
  bash "$ROOT/runtime/bin/boss" run --project "$P_FP_OLD" --once --json >"$STUB/fpold.out" 2>"$STUB/fpold.err" &
fp_old_pid=$!
wait_for_bg "worker fp: missing fingerprint restarts" '[ -f "$P_FP_OLD/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_FP_OLD/.boss/state.json")" = "test" ]' "$fp_old_pid"
run_boss stop --project "$P_FP_OLD" --json >/dev/null
wait_bounded "$fp_old_pid" 10 >/dev/null || true
check_eq "worker fp legacy: old tab closed" "1" "$(grep -c '^tab close tab-old-legacy$' "$HERDR_STUB_LOG" || true)"
check_eq "worker fp legacy: fresh tab created" "1" "$(grep -c '^tab create .*--label fp-old' "$HERDR_STUB_LOG" || true)"

# Unchanged runner fingerprint reuses the live tab without tab create.
P_FP_SAME="$TMP/proj-worker-fp-same"
make_project "$P_FP_SAME" "" $'[roles]\napply = "opencode"'
sed -i 's|^command = .*|command = "sleep 2; echo 2 passed, 0 failed"|' "$P_FP_SAME/boss.toml"
seed_change "$P_FP_SAME" "fp-same"
git -C "$P_FP_SAME" add openspec/changes/fp-same
git -C "$P_FP_SAME" commit -qm "seed fp-same"
seed_quota_active_state "$P_FP_SAME" "fp-same" apply
fp_same="$(runner_fp "$P_FP_SAME" opencode)"
jq --arg fp "$fp_same" --arg at "$fp_now" --argjson ms "$fp_now_ms" '
  .workers.apply = {role:"apply", agent:"apply-fp-same", kind:"opencode", runner:"opencode",
    tab_id:"tab-same", pane_id:"pane-same", started_at:$at, started_ms:$ms,
    config_fingerprint:$fp, session_id:"ses-fp-same", session_source:"opencode"} | .worker = null' \
  "$P_FP_SAME/.boss/state.json" >"$P_FP_SAME/.boss/state.json.tmp" && mv "$P_FP_SAME/.boss/state.json.tmp" "$P_FP_SAME/.boss/state.json"
printf '%s\n' "$P_FP_SAME" >"$HERDR_STUB_CWD_FILE"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_OPENCODE_SESSION_WAIT_MS=100 HERDR_STUB_START_MARKER="$STUB/fp-same-started" \
  OPENCODE_STUB_SESSION_ID=ses-fp-same OPENCODE_STUB_SESSION_MARKER="$STUB/fp-same-started" \
  OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-now.sh" \
  bash "$ROOT/runtime/bin/boss" run --project "$P_FP_SAME" --once --json >"$STUB/fpsame.out" 2>"$STUB/fpsame.err" &
fp_same_pid=$!
wait_for_bg "worker fp: unchanged reuses tab" '[ -f "$P_FP_SAME/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_FP_SAME/.boss/state.json")" = "test" ]' "$fp_same_pid"
run_boss stop --project "$P_FP_SAME" --json >/dev/null
wait_bounded "$fp_same_pid" 10 >/dev/null || true
check_eq "worker fp same: no new tab created" "0" "$(grep -c '^tab create .*--label fp-same' "$HERDR_STUB_LOG" || true)"
check_eq "worker fp same: fingerprint kept" "$fp_same" "$(jq -r '.workers.apply.config_fingerprint' "$P_FP_SAME/.boss/state.json")"

# Worker startup readiness timeout retries once and prompts only the ready tab.
new_stub_state worker-start-retry
P_WS_OK="$TMP/proj-worker-start-retry"
make_project "$P_WS_OK" "" $'[roles]\nplan = "codex"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_WS_OK/boss.toml"
printf -- '- [ ] ws-ok — pending\n' >"$P_WS_OK/openspec/queue.md"
out="$(HERDR_STUB_WAIT_FAIL_COUNT=1 HERDR_STUB_WAIT_COUNT_FILE="$STUB/ws-wait-count" \
  BOSS_WORKER_START_RETRIES=1 BOSS_WORKER_START_RETRY_MS=10 \
  run_boss run --project "$P_WS_OK" --once --json)"
check_eq "worker start retry: finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "worker start retry: two plan tab attempts plus apply" "3" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
# The plan worker gets two prompts (explore, propose), the apply worker one.
check_eq "worker start retry: prompts sent only to the ready tab" "3" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
check_contains "worker start retry: log records attempt" "worker start for plan-ws-ok failed (attempt 1/2); retrying in 10ms" "$(cat "$TMP/boss.log")"
check_contains "worker start retry: failed tab closed" "tab close tab-plan-ws-ok" "$(cat "$HERDR_STUB_LOG")"

new_stub_state worker-start-all-fail
P_WS_FAIL="$TMP/proj-worker-start-fail"
make_project "$P_WS_FAIL" "" $'[roles]\nplan = "codex"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_WS_FAIL/boss.toml"
printf -- '- [ ] ws-fail — pending\n' >"$P_WS_FAIL/openspec/queue.md"
out="$(HERDR_STUB_WAIT_FAIL_COUNT=99 HERDR_STUB_WAIT_COUNT_FILE="$STUB/ws-fail-wait-count" \
  BOSS_WORKER_START_RETRIES=1 BOSS_WORKER_START_RETRY_MS=10 \
  run_boss run --project "$P_WS_FAIL" --once --json 2>"$STUB/ws-fail.err")"
check_eq "worker start fail: outcome prompt_failed" "prompt_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "worker start fail: request kind" "prompt_failed" "$(jq -r '.pending_request.kind // empty' "$P_WS_FAIL/.boss/state.json")"
check_eq "worker start fail: no prompt sent" "0" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
check_eq "worker start fail: retry attempts tab creates" "2" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
check_contains "worker start fail: named error" "agent_not_ready" "$(cat "$STUB/ws-fail.err")"

# Herdr agent names count for the whole machine: another project with a change of
# the same name does not stop this one, a worker in the same project does.
new_stub_state worker-name-other
P_NAME="$TMP/proj-worker-name-other"
make_project "$P_NAME" "" $'[roles]\nplan = "codex"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_NAME/boss.toml"
printf -- '- [ ] same-name — pending\n' >"$P_NAME/openspec/queue.md"
mkdir -p "$TMP/other-project"
out="$(HERDR_STUB_TAKEN_NAME=apply-same-name HERDR_STUB_TAKEN_CWD="$TMP/other-project" \
  HERDR_AGENT_START_LOG="$STUB/name-starts" BOSS_WORKER_START_RETRIES=0 \
  run_boss run --project "$P_NAME" --once --json)"
check_eq "worker name elsewhere: finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
name_used="$(sed -n 's/^agent prompt \(apply-same-name[^ ]*\) .*/\1/p' "$HERDR_STUB_LOG" | sort -u)"
check_eq "worker name elsewhere: the prompt goes to the own name only" "true" \
  "$(printf '%s' "$name_used" | grep -qE '^apply-same-name-[0-9a-f]{6}$' && echo true || echo "false: $name_used")"
check_contains "worker name elsewhere: log" "agent name apply-same-name is used in another directory" "$(cat "$TMP/boss.log")"

new_stub_state worker-name-own
P_NAME_OWN="$TMP/proj-worker-name-own"
make_project "$P_NAME_OWN" "" $'[roles]\nplan = "codex"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_NAME_OWN/boss.toml"
printf -- '- [ ] same-name — pending\n' >"$P_NAME_OWN/openspec/queue.md"
out="$(HERDR_STUB_TAKEN_NAME=apply-same-name HERDR_STUB_TAKEN_CWD="$P_NAME_OWN" BOSS_WORKER_START_RETRIES=0 \
  run_boss run --project "$P_NAME_OWN" --once --json 2>/dev/null)"
check_eq "worker name in the same project: no second worker" "prompt_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "worker name in the same project: no apply prompt" "0" "$(grep -c '^agent prompt apply-' "$HERDR_STUB_LOG" || true)"

# Dispatch output marks manual/unsupervised operation.
new_stub_state dispatch-manual
P_DISP="$TMP/proj-dispatch-manual"
make_project "$P_DISP"
seed_change "$P_DISP" "disp-one"
git -C "$P_DISP" add openspec/changes/disp-one
git -C "$P_DISP" commit -qm "seed disp-one"
out="$(run_boss dispatch disp-one --project "$P_DISP" --no-wait)"
check_eq "dispatch manual: manual flag" "true" "$(printf '%s' "$out" | jq -r '.manual')"
check_eq "dispatch manual: supervised false" "false" "$(printf '%s' "$out" | jq -r '.supervised')"
check_contains "dispatch manual: hint names supervise" "boss supervise" "$(printf '%s' "$out" | jq -r '.hint')"

# A fresh worker may rest in "done" instead of "idle" (Codex); a dialog
# ("blocked") is still no ready worker.
for ready in "done" blocked; do
  new_stub_state "ready-$ready"
  P_READY="$TMP/proj-ready-$ready"
  make_project "$P_READY"
  seed_change "$P_READY" "ready-one"
  git -C "$P_READY" add openspec/changes/ready-one
  git -C "$P_READY" commit -qm "seed ready-one"
  out="$(HERDR_STUB_READY_STATUS="$ready" BOSS_WORKER_START_RETRIES=0 run_boss dispatch ready-one --project "$P_READY" --no-wait 2>&1 || true)"
  if [ "$ready" = "done" ]; then
    check_not_contains "worker ready ($ready): start succeeds" "agent_not_ready" "$out"
    check_eq "worker ready ($ready): prompt sent" "1" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
  else
    check_contains "worker ready ($ready): start refused" "agent_not_ready" "$out"
    check_eq "worker ready ($ready): no prompt" "0" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
  fi
done

finish_case
