#!/usr/bin/env bash
# Regression case: operator-requests
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 25. Operator requests: state shape, tailored choices, every actionable stop,
# non-actionable states and read-only status/request views.
new_stub_state operator-requests
P_OR_T="$TMP/proj-or-tests-failed"
make_project "$P_OR_T" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
sed -i 's|^command = .*|command = "echo 1 passed, 1 failed; exit 1"|' "$P_OR_T/boss.toml"
printf -- '- [ ] or-tests — pending\n' >"$P_OR_T/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_OR_T" --once --json 2>"$STUB/or-tests.err")"
or_req="$(jq -c '.pending_request // null' "$P_OR_T/.boss/state.json")"
or_req_id="$(printf '%s' "$or_req" | jq -r '.id // empty')"
check_eq "or tests: outcome" "tests_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or tests: run pending request id" "$or_req_id" "$(printf '%s' "$out" | jq -r '.pending_request.id // empty')"
check_eq "or tests: id stable prefix" "req-1-" "$(printf '%s' "$or_req_id" | cut -d- -f1-2)-"
check_eq "or tests: status pending" "pending" "$(printf '%s' "$or_req" | jq -r '.status')"
check_eq "or tests: kind" "tests_failed" "$(printf '%s' "$or_req" | jq -r '.kind')"
check_eq "or tests: change" "or-tests" "$(printf '%s' "$or_req" | jq -r '.change')"
check_eq "or tests: phase" "test" "$(printf '%s' "$or_req" | jq -r '.phase')"
check_eq "or tests: reason present" "true" "$(printf '%s' "$or_req" | jq -r '(.reason // "") | length > 0')"
check_eq "or tests: choices budget" "continue,continue-extra,inspect" "$(printf '%s' "$or_req" | jq -r '[.choices[].id] | join(",")')"
check_eq "or tests: continue-extra requires rounds" "true" "$(printf '%s' "$or_req" | jq -r '.choices[] | select(.id=="continue-extra") | .requires_extra_rounds')"
check_eq "or tests: choice descriptions present" "true" "$(printf '%s' "$or_req" | jq -r 'all(.choices[]; ((.description // "") | length > 0) and ((.command // "") | length > 0))')"
check_eq "or tests: answer command names id" "true" "$(printf '%s' "$or_req" | jq -r --arg id "$or_req_id" '.answer_command | contains("boss answer " + $id)')"
check_eq "or tests: resume command" "boss resume" "$(printf '%s' "$or_req" | jq -r '.resume_command')"
check_contains "or tests: consumes with resume" "boss resume" "$(printf '%s' "$or_req" | jq -r '.consumes_with')"
check_eq "or tests: budget context" "test_fix|1|1|1|0|tests_failed" "$(printf '%s' "$or_req" | jq -r '"\(.context.budget_kind)|\(.context.counter)|\(.context.configured_limit)|\(.context.effective_limit)|\(.context.extra_rounds)|\(.context.pending_fix_kind)"')"
check_eq "or tests: pending_fix stored" "tests_failed" "$(jq -r '.pending_fix.kind // empty' "$P_OR_T/.boss/state.json")"
check_eq "or tests: answer field null" "null" "$(jq -r '.answer // "null"' "$P_OR_T/.boss/state.json" | jq -r 'type')"
# Readable run notice on stderr.
or_err="$(cat "$STUB/or-tests.err")"
check_contains "or tests: run notice id" "$or_req_id" "$or_err"
check_contains "or tests: run notice kind" "tests_failed" "$or_err"
check_contains "or tests: run notice choices" "continue-extra --extra-rounds <n>" "$or_err"
check_contains "or tests: run notice answer" "boss answer $or_req_id" "$or_err"
check_contains "or tests: run notice resume" "boss resume" "$or_err"
check_contains "or tests: run notice base/effective" "base limits: max_apply_fix_rounds=1" "$or_err"
check_contains "or tests: run notice effective limits" "effective limits: max_apply_fix_rounds=1" "$or_err"
# Journal creation line carries all request visibility fields.
or_journal="$(cat "$P_OR_T/.boss/journal.md")"
check_contains "or tests: journal created id" "operator request $or_req_id created" "$or_journal"
check_contains "or tests: journal kind" "kind=tests_failed" "$or_journal"
check_contains "or tests: journal reason" "reason=after the test gate stayed red for or-tests" "$or_journal"
check_contains "or tests: journal choices" "choices: continue, continue-extra --extra-rounds <n>, inspect" "$or_journal"
check_contains "or tests: journal answer command" "answer: boss answer $or_req_id <choice> [--extra-rounds <n>]" "$or_journal"
check_contains "or tests: journal resume command" "resume: boss resume consumes the recorded answer" "$or_journal"
check_contains "or tests: journal base limits" "base limits max_apply_fix_rounds=1" "$or_journal"
check_contains "or tests: journal effective limits" "effective limits max_apply_fix_rounds=1" "$or_journal"
# Read-only status/request views expose the request, limits and no duplicates.
or_state_hash="$(sha256sum "$P_OR_T/.boss/state.json" | cut -d' ' -f1)"
or_journal_hash="$(sha256sum "$P_OR_T/.boss/journal.md" | cut -d' ' -f1)"
or_status="$(run_boss status --project "$P_OR_T" --json)"
or_status2="$(run_boss status --project "$P_OR_T" --json)"
or_req_view="$(run_boss request --project "$P_OR_T" --json)"
or_req_text="$(run_boss request --project "$P_OR_T")"
or_status_text="$(run_boss status --project "$P_OR_T")"
check_eq "or tests: status json pending id" "$or_req_id" "$(printf '%s' "$or_status" | jq -r '.pending_request.id')"
check_eq "or tests: status json effective limits" "1/5" "$(printf '%s' "$or_status" | jq -r '"\(.effective_limits.max_apply_fix_rounds)/\(.effective_limits.max_review_rounds)"')"
check_eq "or tests: status json budget overrides object" "true" "$(printf '%s' "$or_status" | jq -r '(.budget_overrides | type) == "object"')"
check_eq "or tests: status json repeated same id" "$or_req_id" "$(printf '%s' "$or_status2" | jq -r '.pending_request.id')"
check_eq "or tests: request json pending id" "$or_req_id" "$(printf '%s' "$or_req_view" | jq -r '.pending_request.id')"
check_eq "or tests: request json choices" "continue,continue-extra,inspect" "$(printf '%s' "$or_req_view" | jq -r '[.pending_request.choices[].id] | join(",")')"
check_contains "or tests: request text id" "operator request: $or_req_id" "$or_req_text"
check_contains "or tests: request text kind" "kind: tests_failed" "$or_req_text"
check_contains "or tests: request text reason" "reason: after the test gate stayed red for or-tests" "$or_req_text"
check_contains "or tests: request text choice continue" "command: boss answer $or_req_id continue" "$or_req_text"
check_contains "or tests: request text choice extra" "boss answer $or_req_id continue-extra --extra-rounds <n>" "$or_req_text"
check_contains "or tests: request text choice inspect" "boss answer $or_req_id inspect" "$or_req_text"
check_contains "or tests: request text resume" "resume command: boss resume" "$or_req_text"
check_contains "or tests: request text base limits" "limits: max_apply_fix_rounds=1 max_review_rounds=5" "$or_req_text"
check_contains "or tests: request text effective limits" "effective limits: max_apply_fix_rounds=1 max_review_rounds=5" "$or_req_text"
check_contains "or tests: status text request id" "operator request: $or_req_id" "$or_status_text"
check_contains "or tests: status text kinds reason" "operator request kind: tests_failed" "$or_status_text"
check_contains "or tests: status text reason" "operator request reason: after the test gate stayed red for or-tests" "$or_status_text"
check_contains "or tests: status text choices" "operator request choices: continue, continue-extra --extra-rounds <n>, inspect" "$or_status_text"
check_contains "or tests: status text answer command" "operator request answer: boss answer $or_req_id <choice> [--extra-rounds <n>]" "$or_status_text"
check_contains "or tests: status text resume command" "operator request resume: boss resume" "$or_status_text"
check_contains "or tests: status text base/effective" "effective limits: max_apply_fix_rounds=1 max_review_rounds=5" "$or_status_text"
check_eq "or tests: read-only state unchanged" "$or_state_hash" "$(sha256sum "$P_OR_T/.boss/state.json" | cut -d' ' -f1)"
check_eq "or tests: read-only journal unchanged" "$or_journal_hash" "$(sha256sum "$P_OR_T/.boss/journal.md" | cut -d' ' -f1)"
check_eq "or tests: no duplicate created lines" "1" "$(grep -c "operator request $or_req_id created" "$P_OR_T/.boss/journal.md" || true)"
or_help="$(run_boss --help 2>&1)"
check_contains "or tests: help request verb" "boss request [--project <path>] [--json]" "$or_help"
check_contains "or tests: help answer verb" "boss answer <id> <choice> [--extra-rounds <n>]" "$or_help"

# Review budget request.
P_OR_R="$TMP/proj-or-review"
make_project "$P_OR_R" $'[limits]\nmax_apply_fix_rounds = 3\nmax_review_rounds = 1' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OR_R/boss.toml"
mkdir -p "$STUB/or-claude-req"
printf '{"type":"assistant","sessionId":"ses-stub","message":{"model":"claude-opus-5-5"}}\n' >"$STUB/or-claude-req/ses-stub.jsonl"
printf -- '- [ ] or-review — pending\n' >"$P_OR_R/openspec/queue.md"
rm -f "$STUB/review-count"
out="$(HERDR_REVIEW_FINDINGS=1 BOSS_CLAUDE_PROJECTS_DIR="$STUB/or-claude-req" run_boss run --project "$P_OR_R" --once --json)"
or_r_req="$(jq -c '.pending_request // null' "$P_OR_R/.boss/state.json")"
check_eq "or review: outcome" "review_findings" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or review: request kind" "review_findings" "$(printf '%s' "$or_r_req" | jq -r '.kind')"
check_eq "or review: choices" "continue,continue-extra,inspect" "$(printf '%s' "$or_r_req" | jq -r '[.choices[].id] | join(",")')"
check_eq "or review: context" "review|1|1|1|review_findings" "$(printf '%s' "$or_r_req" | jq -r '"\(.context.budget_kind)|\(.context.counter)|\(.context.configured_limit)|\(.context.effective_limit)|\(.context.pending_fix_kind)"')"
check_eq "or review: reviewed sha in context" "true" "$(printf '%s' "$or_r_req" | jq -r '(.context.reviewed_sha // "") | length > 0')"
check_eq "or review: pending fix kind" "review_findings" "$(jq -r '.pending_fix.kind // empty' "$P_OR_R/.boss/state.json")"

# Prompt failure request.
P_OR_P="$TMP/proj-or-prompt-failed"
make_project "$P_OR_P" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OR_P/boss.toml"
seed_change "$P_OR_P" "or-prompt"
git -C "$P_OR_P" add openspec/changes/or-prompt
git -C "$P_OR_P" commit -qm "seed or-prompt"
seed_quota_active_state "$P_OR_P" "or-prompt" apply
out="$(HERDR_STUB_PROMPT_ERROR=agent_prompt_stalled HERDR_STUB_PROMPT_ERROR_FILE="$P_OR_P/partial.txt" \
  BOSS_AGENT_PROMPT_GRACE_MS=50 run_boss run --project "$P_OR_P" --once --json)"
or_p_req="$(jq -c '.pending_request // null' "$P_OR_P/.boss/state.json")"
check_eq "or prompt: outcome" "prompt_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or prompt: request kind" "prompt_failed" "$(printf '%s' "$or_p_req" | jq -r '.kind')"
check_eq "or prompt: choices" "retry,inspect" "$(printf '%s' "$or_p_req" | jq -r '[.choices[].id] | join(",")')"
check_eq "or prompt: context phase/operation" "apply|apply" "$(printf '%s' "$or_p_req" | jq -r '"\(.context.phase)|\(.context.operation)"')"
check_contains "or prompt: retry description" "prompt delivery or harness failure" "$(printf '%s' "$or_p_req" | jq -r '.choices[] | select(.id=="retry") | .description')"

# Worker settle unavailable request (OpenCode session unresolved).
P_OR_U="$TMP/proj-or-settle-unavailable"
make_project "$P_OR_U" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OR_U/boss.toml"
printf -- '- [ ] or-unres — pending\n' >"$P_OR_U/openspec/queue.md"
out="$(BOSS_OPENCODE_SESSION_WAIT_MS=0 OPENCODE_STUB_SESSION_WAIT_MARKER=1 \
  run_boss run --project "$P_OR_U" --once --json)"
or_u_req="$(jq -c '.pending_request // null' "$P_OR_U/.boss/state.json")"
check_eq "or settle unavailable: outcome" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or settle unavailable: request kind" "model_mismatch" "$(printf '%s' "$or_u_req" | jq -r '.kind')"
check_eq "or settle unavailable: choices" "retry,inspect" "$(printf '%s' "$or_u_req" | jq -r '[.choices[].id] | join(",")')"
check_eq "or settle unavailable: context" "model_mismatch|explore" "$(printf '%s' "$or_u_req" | jq -r '"\(.context.status)|\(.context.phase)"')"
check_eq "or settle unavailable: pin failed closed" "failed" "$(jq -r '.model_pin.action // empty' "$P_OR_U/.boss/state.json")"
check_eq "or settle unavailable: no prompt delivered" "0" "$(grep -c '^agent prompt .*or-unres' "$HERDR_STUB_LOG" || true)"

# Worker settle timeout request (OpenCode session stays busy past the timeout).
P_OR_WT="$TMP/proj-or-settle-timeout"
make_project "$P_OR_WT" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OR_WT/boss.toml"
printf -- '- [ ] or-wt — pending\n' >"$P_OR_WT/openspec/queue.md"
cat >"$STUB/or-busy-api.sh" <<EOF
#!/usr/bin/env bash
now="\$(date +%s%3N)"
if [ ! -f "$STUB/or-busy-prompt" ]; then
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "\$OPENCODE_STUB_SESSION_ID" "\$now" "\$now"
  exit 0
fi
printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":0}}}\n' "\$OPENCODE_STUB_SESSION_ID" "\$now"
EOF
chmod +x "$STUB/or-busy-api.sh"
out="$(BOSS_OPENCODE_SESSION_WAIT_MS=200 BOSS_AGENT_SETTLE_TIMEOUT_MS=100 \
  HERDR_STUB_LAST_PROMPT_FILE="$STUB/or-busy-prompt" \
  HERDR_STUB_START_MARKER="$STUB/or-busy-started" \
  OPENCODE_STUB_SESSION_ID=ses-or-busy OPENCODE_STUB_SESSION_MARKER="$STUB/or-busy-started" \
  OPENCODE_STUB_API_SCRIPT="$STUB/or-busy-api.sh" \
  run_boss run --project "$P_OR_WT" --once --json)"
or_wt_req="$(jq -c '.pending_request // null' "$P_OR_WT/.boss/state.json")"
check_eq "or settle timeout: outcome" "worker_settle_timeout" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or settle timeout: request kind" "worker_settle_timeout" "$(printf '%s' "$or_wt_req" | jq -r '.kind')"
check_eq "or settle timeout: choices" "retry,inspect" "$(printf '%s' "$or_wt_req" | jq -r '[.choices[].id] | join(",")')"
check_eq "or settle timeout: context" "worker_settle_timeout|explore" "$(printf '%s' "$or_wt_req" | jq -r '"\(.context.status)|\(.context.phase)"')"

# Stalled Codex prompt with a session model switch (the low-quota nudge case).
new_stub_state codex-prompt-drift
P_CD="$TMP/proj-codex-prompt-drift"
make_project "$P_CD" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "codex"\nboss = "opencode"'
seed_change "$P_CD" "drift-review"
git -C "$P_CD" add openspec/changes/drift-review
git -C "$P_CD" commit -qm "seed drift-review"
seed_quota_active_state "$P_CD" "drift-review" review
mkdir -p "$STUB/codex-drift/2026/12/20"
cat >"$STUB/codex-drift/2026/12/20/rollout-ses-drift-review.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"ses-drift-review"}}
{"type":"turn_context","payload":{"model":"gpt-6.2-sol","reasoning_effort":"high"}}
{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-6-luna","reasoning_effort":"medium"}}}
EOF
printf 'Switch to gpt-6-luna for lower credit usage?\nModel changed to gpt-6-luna high\n' >"$STUB/drift-pane.txt"
out="$(HERDR_STUB_PROMPT_ERROR=agent_prompt_stalled HERDR_STUB_SESSION_ID=ses-drift-review \
  BOSS_CODEX_SESSIONS_DIR="$STUB/codex-drift" HERDR_STUB_PANE_FILE="$STUB/drift-pane.txt" \
  BOSS_AGENT_PROMPT_GRACE_MS=50 run_boss run --project "$P_CD" --once --json)"
cd_req="$(jq -c '.pending_request // null' "$P_CD/.boss/state.json")"
check_eq "codex drift: outcome" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "codex drift: request kind" "model_mismatch" "$(printf '%s' "$cd_req" | jq -r '.kind')"
check_eq "codex drift: choices" "retry,inspect" "$(printf '%s' "$cd_req" | jq -r '[.choices[].id] | join(",")')"
check_eq "codex drift: declared model" "gpt-6.2-sol" "$(printf '%s' "$cd_req" | jq -r '.context.model.declared // empty')"
check_eq "codex drift: actual model" "gpt-6-luna" "$(printf '%s' "$cd_req" | jq -r '.context.model.actual // empty')"
check_eq "codex drift: delivery error" "agent_prompt_stalled" "$(printf '%s' "$cd_req" | jq -r '.context.prompt_failure.delivery_error // empty')"
check_contains "codex drift: pane evidence" "Switch to gpt-6-luna" "$(printf '%s' "$cd_req" | jq -r '.context.prompt_failure.pane_tail // empty')"
check_eq "codex drift: single prompt" "1" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
check_eq "codex drift: active change preserved" "drift-review" "$(jq -r '.active_change' "$P_CD/.boss/state.json")"
check_eq "codex drift: phase preserved" "review" "$(jq -r '.phase' "$P_CD/.boss/state.json")"
check_contains "codex drift: journal names declared/actual" "model changed from gpt-6.2-sol to gpt-6-luna" "$(cat "$P_CD/.boss/journal.md")"

# Stalled Codex prompt with a matching model stays prompt_failed.
new_stub_state codex-prompt-nodrift
P_CN="$TMP/proj-codex-prompt-nodrift"
make_project "$P_CN" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "codex"\nboss = "opencode"'
seed_change "$P_CN" "nodrift-review"
git -C "$P_CN" add openspec/changes/nodrift-review
git -C "$P_CN" commit -qm "seed nodrift-review"
seed_quota_active_state "$P_CN" "nodrift-review" review
mkdir -p "$STUB/codex-nodrift/2026/12/20"
cat >"$STUB/codex-nodrift/2026/12/20/rollout-ses-codex-nodrift.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"ses-codex-nodrift"}}
{"type":"turn_context","payload":{"model":"gpt-6.2-sol","reasoning_effort":"high"}}
EOF
out="$(HERDR_STUB_PROMPT_ERROR=agent_prompt_stalled HERDR_STUB_SESSION_ID=ses-codex-nodrift \
  BOSS_CODEX_SESSIONS_DIR="$STUB/codex-nodrift" BOSS_AGENT_PROMPT_GRACE_MS=50 \
  run_boss run --project "$P_CN" --once --json)"
cn_req="$(jq -c '.pending_request // null' "$P_CN/.boss/state.json")"
check_eq "codex no-drift: outcome" "prompt_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "codex no-drift: request kind" "prompt_failed" "$(printf '%s' "$cn_req" | jq -r '.kind')"
check_eq "codex no-drift: single prompt" "1" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
check_not_contains "codex no-drift: no model mismatch" "model_mismatch" "$(cat "$P_CN/.boss/journal.md")"

# Stalled Codex prompt with an unreadable session record stays prompt_failed.
new_stub_state codex-prompt-unverifiable
P_CU="$TMP/proj-codex-prompt-unverifiable"
make_project "$P_CU" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "codex"\nboss = "opencode"'
seed_change "$P_CU" "unverifiable-review"
git -C "$P_CU" add openspec/changes/unverifiable-review
git -C "$P_CU" commit -qm "seed unverifiable-review"
seed_quota_active_state "$P_CU" "unverifiable-review" review
mkdir -p "$STUB/codex-unverifiable"
out="$(HERDR_STUB_PROMPT_ERROR=timeout HERDR_STUB_SESSION_ID=ses-unknown-codex \
  BOSS_CODEX_SESSIONS_DIR="$STUB/codex-unverifiable" BOSS_AGENT_PROMPT_GRACE_MS=50 \
  run_boss run --project "$P_CU" --once --json)"
cu_req="$(jq -c '.pending_request // null' "$P_CU/.boss/state.json")"
check_eq "codex unverifiable: outcome" "prompt_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "codex unverifiable: request kind" "prompt_failed" "$(printf '%s' "$cu_req" | jq -r '.kind')"
check_eq "codex unverifiable: single prompt" "1" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
check_not_contains "codex unverifiable: no model mismatch" "model_mismatch" "$(cat "$P_CU/.boss/journal.md")"

# Model mismatch request.
P_OR_MM="$TMP/proj-or-model-mismatch"
make_project "$P_OR_MM" "" $'[roles]\nplan = "codex"\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OR_MM/boss.toml"
printf -- '- [ ] or-mm — pending\n' >"$P_OR_MM/openspec/queue.md"
mkdir -p "$STUB/codex-or/2026/12/18"
cat >"$STUB/codex-or/2026/12/18/rollout-ses-or-mm.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"ses-or-mm"}}
{"type":"turn_context","payload":{"model":"other-model","reasoning_effort":"low"}}
EOF
out="$(BOSS_CODEX_SESSIONS_DIR="$STUB/codex-or" HERDR_STUB_SESSION_ID=ses-or-mm \
  run_boss run --project "$P_OR_MM" --once --json)"
or_mm_req="$(jq -c '.pending_request // null' "$P_OR_MM/.boss/state.json")"
check_eq "or model mismatch: outcome" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or model mismatch: request kind" "model_mismatch" "$(printf '%s' "$or_mm_req" | jq -r '.kind')"
check_eq "or model mismatch: choices" "retry,inspect" "$(printf '%s' "$or_mm_req" | jq -r '[.choices[].id] | join(",")')"
check_eq "or model mismatch: context actual" "other-model" "$(printf '%s' "$or_mm_req" | jq -r '.context.model.actual // .context.model.expected // empty')"
check_contains "or model mismatch: retry description" "model or runner mismatch" "$(printf '%s' "$or_mm_req" | jq -r '.choices[] | select(.id=="retry") | .description')"

# Dirty workspace request with paths context.
P_OR_D="$TMP/proj-or-dirty"
make_project "$P_OR_D"
printf -- '- [ ] or-dirty — pending\n' >"$P_OR_D/openspec/queue.md"
printf 'dirty\n' >"$P_OR_D/dirty-file.txt"
out="$(run_boss run --project "$P_OR_D" --once --json)"
or_d_req="$(jq -c '.pending_request // null' "$P_OR_D/.boss/state.json")"
check_eq "or dirty: outcome" "dirty_workspace" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or dirty: request kind" "dirty_workspace" "$(printf '%s' "$or_d_req" | jq -r '.kind')"
check_eq "or dirty: choices" "retry,inspect" "$(printf '%s' "$or_d_req" | jq -r '[.choices[].id] | join(",")')"
check_eq "or dirty: paths context" "true" "$(printf '%s' "$or_d_req" | jq -r '(.context.paths // []) | index("dirty-file.txt") != null')"
check_contains "or dirty: retry description names path" "dirty-file.txt" "$(printf '%s' "$or_d_req" | jq -r '.choices[] | select(.id=="retry") | .description')"

# Snapshot error request.
P_OR_S="$TMP/proj-or-snapshot"
make_project "$P_OR_S"
printf -- '- [ ] or-snap — pending\n' >"$P_OR_S/openspec/queue.md"
FAILGIT_OR="$STUB/failgit-or"
mkdir -p "$FAILGIT_OR"
cat >"$FAILGIT_OR/git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = "status" ]; then
    printf 'simulated or snapshot failure\\n' >&2
    exit 1
  fi
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$FAILGIT_OR/git"
out="$(env PATH="$FAILGIT_OR:$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  bash "$ROOT/runtime/bin/boss" run --project "$P_OR_S" --once --json)"
or_s_req="$(jq -c '.pending_request // null' "$P_OR_S/.boss/state.json")"
check_eq "or snapshot: outcome" "snapshot_error" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or snapshot: request kind" "snapshot_error" "$(printf '%s' "$or_s_req" | jq -r '.kind')"
check_eq "or snapshot: error context" "true" "$(printf '%s' "$or_s_req" | jq -r '(.context.error // "") | contains("simulated or snapshot failure")')"
check_eq "or snapshot: choices" "retry,inspect" "$(printf '%s' "$or_s_req" | jq -r '[.choices[].id] | join(",")')"

# Archive failure request.
P_OR_A="$TMP/proj-or-archive"
make_project "$P_OR_A"
printf -- '- [ ] or-arch — pending\n' >"$P_OR_A/openspec/queue.md"
out="$(OPENSPEC_STUB_ARCHIVE_FAIL=1 run_boss run --project "$P_OR_A" --once --json)"
or_a_req="$(jq -c '.pending_request // null' "$P_OR_A/.boss/state.json")"
check_eq "or archive: outcome" "archive_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or archive: request kind" "archive_failed" "$(printf '%s' "$or_a_req" | jq -r '.kind')"
check_eq "or archive: error context" "true" "$(printf '%s' "$or_a_req" | jq -r '(.context.error // "") | contains("archive validation failed")')"
check_eq "or archive: choices" "retry,inspect" "$(printf '%s' "$or_a_req" | jq -r '[.choices[].id] | join(",")')"
check_contains "or archive: retry description" "archive error" "$(printf '%s' "$or_a_req" | jq -r '.choices[] | select(.id=="retry") | .description')"

# Missing artifacts request.
P_OR_AR="$TMP/proj-or-artifacts"
make_project "$P_OR_AR"
printf -- '- [ ] or-art — pending\n' >"$P_OR_AR/openspec/queue.md"
out="$(HERDR_NO_DESIGN=1 run_boss run --project "$P_OR_AR" --once --json)"
or_ar_req="$(jq -c '.pending_request // null' "$P_OR_AR/.boss/state.json")"
check_eq "or artifacts: outcome" "artifacts_missing" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or artifacts: request kind" "artifacts_missing" "$(printf '%s' "$or_ar_req" | jq -r '.kind')"
check_eq "or artifacts: design missing context" "false" "$(printf '%s' "$or_ar_req" | jq -r '.context.artifacts.design')"
check_eq "or artifacts: choices" "retry,inspect" "$(printf '%s' "$or_ar_req" | jq -r '[.choices[].id] | join(",")')"
check_contains "or artifacts: retry description" "missing change artifacts" "$(printf '%s' "$or_ar_req" | jq -r '.choices[] | select(.id=="retry") | .description')"

# Review unverifiable request.
P_OR_RU="$TMP/proj-or-review-unverifiable"
make_project "$P_OR_RU" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OR_RU/boss.toml"
mkdir -p "$STUB/or-claude-ru"
printf '{"type":"assistant","sessionId":"ses-stub","message":{"model":"claude-opus-5-5"}}\n' >"$STUB/or-claude-ru/ses-stub.jsonl"
printf -- '- [ ] or-ru — pending\n' >"$P_OR_RU/openspec/queue.md"
rm -f "$STUB/review-count"
out="$(HERDR_NO_VERDICT=1 BOSS_CLAUDE_PROJECTS_DIR="$STUB/or-claude-ru" run_boss run --project "$P_OR_RU" --once --json)"
or_ru_req="$(jq -c '.pending_request // null' "$P_OR_RU/.boss/state.json")"
check_eq "or review unverifiable: outcome" "review_unverifiable" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or review unverifiable: request kind" "review_unverifiable" "$(printf '%s' "$or_ru_req" | jq -r '.kind')"
check_eq "or review unverifiable: choices" "retry,inspect" "$(printf '%s' "$or_ru_req" | jq -r '[.choices[].id] | join(",")')"
check_eq "or review unverifiable: verdict context" "missing" "$(printf '%s' "$or_ru_req" | jq -r '.context.verdict')"
check_contains "or review unverifiable: retry description" "review verdict" "$(printf '%s' "$or_ru_req" | jq -r '.choices[] | select(.id=="retry") | .description')"

# Non-actionable no-next-change state creates no request.
P_OR_NONE="$TMP/proj-or-none"
make_project "$P_OR_NONE"
or_none_out="$(run_boss run --project "$P_OR_NONE" --once --json)"
check_eq "or none: outcome" "no_next_change" "$(printf '%s' "$or_none_out" | jq -r '.outcome')"
check_eq "or none: no pending request" "null" "$(jq -r '.pending_request // "null"' "$P_OR_NONE/.boss/state.json")"
check_eq "or none: request view null" "null" "$(run_boss request --project "$P_OR_NONE" --json | jq -r '.pending_request // "null"')"
check_eq "or none: no request journal" "0" "$(grep -c 'operator request ' "$P_OR_NONE/.boss/journal.md" || true)"

# 26. Operator request answer CLI: validation, atomic rejection, idempotency.
new_stub_state operator-answer
P_ANS_NONE="$TMP/proj-ans-none"
make_project "$P_ANS_NONE"
err="$(run_boss_fail answer req-x continue --project "$P_ANS_NONE" --json 2>&1)"; rc=$?
check_eq "or answer: no pending rejected" "1" "$rc"
check_contains "or answer: no_pending_request" "no_pending_request" "$err"
check_eq "or answer: no pending state not invented" "absent" "$([ -e "$P_ANS_NONE/.boss/state.json" ] && echo present || echo absent)"

P_ANS="$TMP/proj-ans-budget"
make_project "$P_ANS" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
cat >"$STUB/ans-gate.sh" <<EOF
#!/usr/bin/env bash
count_file="$STUB/ans-gate-count"
n=0; [ -f "\$count_file" ] && n="\$(cat "\$count_file")"
n=\$((n + 1)); printf '%s\n' "\$n" >"\$count_file"
echo "1 passed, 1 failed"; exit 1
EOF
chmod +x "$STUB/ans-gate.sh"
sed -i "s|^command = .*|command = \"$STUB/ans-gate.sh\"|" "$P_ANS/boss.toml"
printf -- '- [ ] ans-budget — pending\n' >"$P_ANS/openspec/queue.md"
ans_cfg_hash="$(sha256sum "$P_ANS/boss.toml" | cut -d' ' -f1)"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_ANS" --once --json)"
ans_id="$(jq -r '.pending_request.id // empty' "$P_ANS/.boss/state.json")"
ans_hash="$(sha256sum "$P_ANS/.boss/state.json" | cut -d' ' -f1)"
ans_gates="$(cat "$STUB/ans-gate-count")"
ans_herdr="$(wc -l <"$HERDR_STUB_LOG" | tr -d ' ')"
check_eq "or answer: request created" "tests_failed" "$(jq -r '.pending_request.kind' "$P_ANS/.boss/state.json")"
for spec in \
  "wrong:req-deadbeef continue:request_not_found" \
  "bogus:$ans_id bogus:invalid_request_choice" \
  "unsupported:$ans_id retry:invalid_request_choice" \
  "extra-on-continue:$ans_id continue --extra-rounds 2:invalid_request_choice" \
  "extra-missing:$ans_id continue-extra:invalid_extra_rounds" \
  "extra-zero:$ans_id continue-extra --extra-rounds 0:invalid_extra_rounds" \
  "extra-negative:$ans_id continue-extra --extra-rounds -2:invalid_extra_rounds" \
  "extra-alpha:$ans_id continue-extra --extra-rounds abc:invalid_extra_rounds" \
  "extra-float:$ans_id continue-extra --extra-rounds 1.5:invalid_extra_rounds"; do
  label="${spec%%:*}"; rest="${spec#*:}"; args="${rest%%:*}"; token="${rest##*:}"
  # shellcheck disable=SC2086
  err="$(run_boss_fail answer $args --project "$P_ANS" --json 2>&1)"; rc=$?
  check_eq "or answer reject $label rc" "1" "$rc"
  check_contains "or answer reject $label token" "$token" "$err"
  check_eq "or answer reject $label state unchanged" "$ans_hash" "$(sha256sum "$P_ANS/.boss/state.json" | cut -d' ' -f1)"
done
ans_out="$(run_boss answer "$ans_id" continue --project "$P_ANS" --json)"
check_eq "or answer: valid continue status" "answered" "$(printf '%s' "$ans_out" | jq -r '.status')"
check_eq "or answer: valid choice" "continue" "$(printf '%s' "$ans_out" | jq -r '.choice')"
check_eq "or answer: source answer" "answer" "$(printf '%s' "$ans_out" | jq -r '.source')"
check_eq "or answer: not already answered" "false" "$(printf '%s' "$ans_out" | jq -r '.already_answered')"
check_eq "or answer: stored status answered" "answered" "$(jq -r '.pending_request.status' "$P_ANS/.boss/state.json")"
check_eq "or answer: state answer choice" "continue" "$(jq -r '.pending_request.answer.choice' "$P_ANS/.boss/state.json")"
check_eq "or answer: did not start work gates" "$ans_gates" "$(cat "$STUB/ans-gate-count")"
check_eq "or answer: did not start work herdr" "$ans_herdr" "$(wc -l <"$HERDR_STUB_LOG" | tr -d ' ')"
check_eq "or answer: did not change counter" "1" "$(jq -r '.apply_fix_rounds' "$P_ANS/.boss/state.json")"
check_eq "or answer: did not change pending fix" "tests_failed" "$(jq -r '.pending_fix.kind' "$P_ANS/.boss/state.json")"
check_eq "or answer: stayed paused" "true" "$(jq -r '.paused' "$P_ANS/.boss/state.json")"
check_eq "or answer: boss.toml unchanged" "$ans_cfg_hash" "$(sha256sum "$P_ANS/boss.toml" | cut -d' ' -f1)"
ans_hash2="$(sha256sum "$P_ANS/.boss/state.json" | cut -d' ' -f1)"
ans_rep="$(run_boss answer "$ans_id" continue --project "$P_ANS" --json)"
check_eq "or answer: repeat succeeds" "answered" "$(printf '%s' "$ans_rep" | jq -r '.status')"
check_eq "or answer: repeat already_answered" "true" "$(printf '%s' "$ans_rep" | jq -r '.already_answered')"
check_eq "or answer: repeat state unchanged" "$ans_hash2" "$(sha256sum "$P_ANS/.boss/state.json" | cut -d' ' -f1)"
err="$(run_boss_fail answer "$ans_id" inspect --project "$P_ANS" --json 2>&1)"; rc=$?
check_eq "or answer: conflicting choice rejected" "1" "$rc"
check_contains "or answer: conflicting choice token" "request_already_answered" "$err"
check_eq "or answer: conflicting choice state unchanged" "$ans_hash2" "$(sha256sum "$P_ANS/.boss/state.json" | cut -d' ' -f1)"
err="$(run_boss_fail answer "$ans_id" continue --extra-rounds 1 --project "$P_ANS" --json 2>&1)"; rc=$?
check_eq "or answer: conflicting extra rejected" "1" "$rc"
check_contains "or answer: conflicting extra token" "request_already_answered" "$err"
check_eq "or answer: conflicting extra state unchanged" "$ans_hash2" "$(sha256sum "$P_ANS/.boss/state.json" | cut -d' ' -f1)"
check_contains "or answer: journal answered line" "operator request $ans_id answered: choice=continue source=answer" "$(cat "$P_ANS/.boss/journal.md")"

# Answer extra validation and recording only (override applied on resume).
P_ANS_X="$TMP/proj-ans-extra"
make_project "$P_ANS_X" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
sed -i "s|^command = .*|command = \"$STUB/ans-gate.sh\"|" "$P_ANS_X/boss.toml"
printf -- '- [ ] ans-extra — pending\n' >"$P_ANS_X/openspec/queue.md"
ansx_cfg_hash="$(sha256sum "$P_ANS_X/boss.toml" | cut -d' ' -f1)"
rm -f "$STUB/ans-gate-count"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_ANS_X" --once --json)"
ansx_id="$(jq -r '.pending_request.id // empty' "$P_ANS_X/.boss/state.json")"
ansx_out="$(run_boss answer "$ansx_id" continue-extra --extra-rounds 2 --project "$P_ANS_X" --json)"
check_eq "or answer extra: choice" "continue-extra" "$(printf '%s' "$ansx_out" | jq -r '.choice')"
check_eq "or answer extra: rounds reported" "2" "$(printf '%s' "$ansx_out" | jq -r '.extra_rounds')"
check_eq "or answer extra: stored rounds" "2" "$(jq -r '.pending_request.answer.extra_rounds' "$P_ANS_X/.boss/state.json")"
check_eq "or answer extra: counter preserved" "1" "$(jq -r '.apply_fix_rounds' "$P_ANS_X/.boss/state.json")"
check_eq "or answer extra: no override before resume" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_ANS_X/.boss/state.json")"
check_eq "or answer extra: boss.toml unchanged" "$ansx_cfg_hash" "$(sha256sum "$P_ANS_X/boss.toml" | cut -d' ' -f1)"
ansx_hash="$(sha256sum "$P_ANS_X/.boss/state.json" | cut -d' ' -f1)"
ansx_rep="$(run_boss answer "$ansx_id" continue-extra --extra-rounds 2 --project "$P_ANS_X" --json)"
check_eq "or answer extra: repeat idempotent" "true" "$(printf '%s' "$ansx_rep" | jq -r '.already_answered')"
err="$(run_boss_fail answer "$ansx_id" continue-extra --extra-rounds 3 --project "$P_ANS_X" --json 2>&1)"; rc=$?
check_contains "or answer extra: different rounds rejected" "request_already_answered" "$err"
check_eq "or answer extra: reject state unchanged" "$ansx_hash" "$(sha256sum "$P_ANS_X/.boss/state.json" | cut -d' ' -f1)"

# Non-budget choice validation.
P_ANS_D="$TMP/proj-ans-dirty"
make_project "$P_ANS_D"
printf -- '- [ ] ans-dirty — pending\n' >"$P_ANS_D/openspec/queue.md"
printf 'dirty\n' >"$P_ANS_D/dirty-ans.txt"
out="$(run_boss run --project "$P_ANS_D" --once --json)"
ansd_id="$(jq -r '.pending_request.id // empty' "$P_ANS_D/.boss/state.json")"
ansd_hash="$(sha256sum "$P_ANS_D/.boss/state.json" | cut -d' ' -f1)"
err="$(run_boss_fail answer "$ansd_id" continue --project "$P_ANS_D" --json 2>&1)"; rc=$?
check_eq "or answer dirty: continue rejected" "1" "$rc"
check_contains "or answer dirty: invalid choice token" "invalid_request_choice" "$err"
err="$(run_boss_fail answer "$ansd_id" retry --extra-rounds 2 --project "$P_ANS_D" --json 2>&1)"; rc=$?
check_eq "or answer dirty: extra with retry rejected" "1" "$rc"
check_contains "or answer dirty: extra with retry token" "invalid_request_choice" "$err"
check_eq "or answer dirty: state unchanged" "$ansd_hash" "$(sha256sum "$P_ANS_D/.boss/state.json" | cut -d' ' -f1)"

finish_case
