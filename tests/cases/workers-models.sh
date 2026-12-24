#!/usr/bin/env bash
# Regression case: workers-models
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 5. Native workers for all three harnesses and no ACP.
new_stub_state workers
P_WORK="$TMP/proj-workers"
make_project "$P_WORK" "" $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
seed_change "$P_WORK" "c1"
git -C "$P_WORK" add openspec/changes/c1
git -C "$P_WORK" commit -qm "seed c1"
out="$(run_boss plan start c1 --project "$P_WORK" --runner claude)"
check_eq "workers: plan claude kind" "claude" "$(printf '%s' "$out" | jq -r '.kind')"
out="$(run_boss plan start c1 --project "$P_WORK")"
check_eq "workers: plan codex kind" "codex" "$(printf '%s' "$out" | jq -r '.kind')"
out="$(HERDR_AGENT_START_LOG="$STUB/start-oc-plan.log" run_boss plan start c1 --project "$P_WORK" --runner opencode)"
check_eq "workers: plan opencode kind" "opencode" "$(printf '%s' "$out" | jq -r '.kind')"
oc_plan_starts="$(cat "$STUB/start-oc-plan.log")"
check_contains "workers: plan opencode --kind" "--kind opencode" "$oc_plan_starts"
check_contains "workers: plan opencode mini subcommand" "mini --model deepseek/deepseek-flash#max" "$oc_plan_starts"
check_not_contains "workers: plan opencode no unsupported --auto" "--auto" "$oc_plan_starts"
out="$(run_boss review start c1 --project "$P_WORK")"
check_eq "workers: review claude kind" "claude" "$(printf '%s' "$out" | jq -r '.kind')"
out="$(HERDR_AGENT_START_LOG="$STUB/start-oc-review.log" run_boss review start c1 --project "$P_WORK" --runner opencode)"
check_eq "workers: review opencode kind" "opencode" "$(printf '%s' "$out" | jq -r '.kind')"
oc_review_starts="$(cat "$STUB/start-oc-review.log")"
check_contains "workers: review opencode --kind" "--kind opencode" "$oc_review_starts"
check_contains "workers: review opencode exact effort" "--model deepseek/deepseek-flash#max" "$oc_review_starts"
out="$(run_boss review start c1 --project "$P_WORK" --runner codex)"
check_eq "workers: review codex kind" "codex" "$(printf '%s' "$out" | jq -r '.kind')"
out="$(run_boss dispatch c1 --project "$P_WORK" --runner codex)"
check_eq "workers: apply codex kind" "codex" "$(printf '%s' "$out" | jq -r '.kind')"
P_OC_APPLY="$TMP/proj-workers-oc-apply"
make_project "$P_OC_APPLY"
seed_change "$P_OC_APPLY" "oc1"
git -C "$P_OC_APPLY" add openspec/changes/oc1
git -C "$P_OC_APPLY" commit -qm "seed oc1"
out="$(HERDR_AGENT_START_LOG="$STUB/start-oc-apply.log" run_boss dispatch oc1 --project "$P_OC_APPLY" --runner opencode)"
check_eq "workers: apply opencode kind" "opencode" "$(printf '%s' "$out" | jq -r '.kind')"
oc_apply_starts="$(cat "$STUB/start-oc-apply.log")"
check_contains "workers: apply opencode --kind" "--kind opencode" "$oc_apply_starts"
check_contains "workers: apply opencode mini subcommand" "mini --model deepseek/deepseek-flash#max" "$oc_apply_starts"
check_not_contains "workers: apply opencode no unsupported --auto" "--auto" "$oc_apply_starts"
# OpenCode mini reports Herdr agent status idle during a turn; verify the
# session timing wait and no-wait prompt submission path.
SAVE_STUB_KIND="$STUB"; SAVE_HERDR_LOG="$HERDR_STUB_LOG"; SAVE_HERDR_CWD="$HERDR_STUB_CWD_FILE"
SAVE_HERDR_ROUND="$HERDR_STUB_ROUND_DIR"; SAVE_HERDR_STARTS="$HERDR_AGENT_START_LOG"
new_stub_state opencode-settle
P_OC_SETTLE="$TMP/proj-opencode-settle"
make_project "$P_OC_SETTLE" "" $'[roles]\napply = "opencode"'
seed_change "$P_OC_SETTLE" "oc-settle"
git -C "$P_OC_SETTLE" add openspec/changes/oc-settle
git -C "$P_OC_SETTLE" commit -qm "seed oc-settle"
cat >"$STUB/opencode-api.sh" <<'EOF'
#!/usr/bin/env bash
count_file="$OPENCODE_STUB_API_COUNT"
n=0
[ -f "$count_file" ] && n="$(cat "$count_file" 2>/dev/null || printf 0)"
n=$((n + 1))
printf '%s\n' "$n" >"$count_file"
now="$(date +%s%3N)"
if [ "$n" -le 1 ]; then
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "$OPENCODE_STUB_SESSION_ID" "$now" "$((now - 10000))"
else
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "$OPENCODE_STUB_SESSION_ID" "$now" "$now"
fi
EOF
chmod +x "$STUB/opencode-api.sh"
out="$(HERDR_STUB_START_MARKER="$STUB/opencode-started" \
  OPENCODE_STUB_SESSION_ID=ses-oc-settle OPENCODE_STUB_SESSION_MARKER="$STUB/opencode-started" \
  OPENCODE_STUB_API_SCRIPT="$STUB/opencode-api.sh" OPENCODE_STUB_API_COUNT="$STUB/opencode-api.count" \
  run_boss dispatch oc-settle --project "$P_OC_SETTLE" --runner opencode)"
check_eq "workers: opencode settle status" "started" "$(printf '%s' "$out" | jq -r '.status')"
check_contains "workers: opencode apply completed" "applied" "$(cat "$P_OC_SETTLE/.boss/stub-applied.log" 2>/dev/null || true)"
check_eq "workers: opencode session id stored" "ses-oc-settle" \
  "$(run_boss status --project "$P_OC_SETTLE" --json | jq -r '.worker.session_id // .workers.apply.session_id // empty')"
prompt_log="$(cat "$HERDR_STUB_LOG")"
check_contains "workers: opencode prompt submitted without wait" "agent prompt apply-oc-settle" "$prompt_log"
check_eq "workers: opencode prompt omits --wait" "0" \
  "$(grep -c 'agent prompt apply-oc-settle.*--wait' "$HERDR_STUB_LOG" || true)"
STUB="$SAVE_STUB_KIND"
export HERDR_STUB_LOG="$SAVE_HERDR_LOG" HERDR_STUB_CWD_FILE="$SAVE_HERDR_CWD" \
  HERDR_STUB_ROUND_DIR="$SAVE_HERDR_ROUND" HERDR_AGENT_START_LOG="$SAVE_HERDR_STARTS"
P_CL_APPLY="$TMP/proj-workers-cl-apply"
make_project "$P_CL_APPLY"
seed_change "$P_CL_APPLY" "cl1"
git -C "$P_CL_APPLY" add openspec/changes/cl1
git -C "$P_CL_APPLY" commit -qm "seed cl1"
out="$(HERDR_AGENT_START_LOG="$STUB/start-cl-apply.log" run_boss dispatch cl1 --project "$P_CL_APPLY" --runner claude)"
check_eq "workers: apply claude kind" "claude" "$(printf '%s' "$out" | jq -r '.kind')"
cl_apply_starts="$(cat "$STUB/start-cl-apply.log")"
check_contains "workers: apply claude --kind" "--kind claude" "$cl_apply_starts"
check_contains "workers: apply claude model arg" "--model claude-opus-5-5" "$cl_apply_starts"
starts="$(cat "$HERDR_AGENT_START_LOG")"
check_contains "workers: herdr start --kind codex" "--kind codex" "$starts"
check_contains "workers: herdr start --kind claude" "--kind claude" "$starts"
check_contains "workers: codex model arg" "--model gpt-6.2-sol" "$starts"
check_contains "workers: codex effort arg" "model_reasoning_effort=high" "$starts"
check_contains "workers: codex profile arg" "--profile work" "$starts"
check_contains "workers: codex nudge suppressed" "--config notice.hide_rate_limit_model_nudge=true" "$starts"
check_contains "workers: codex default bypass" "--dangerously-bypass-approvals-and-sandbox" "$starts"
check_contains "workers: claude model arg" "--model claude-opus-5-5" "$starts"
# Prompt/template spellings per engine.
claude_plan="$(run_boss plan start c1 --project "$P_WORK" --runner claude)"
claude_plan_prompt="$(printf '%s' "$claude_plan" | jq -r '.prompt')"
check_contains "claude plan: explore spelling" '/openspec-explore c1' "$claude_plan_prompt"
check_contains "claude plan: propose spelling" '/openspec-propose c1' "$claude_plan_prompt"
check_not_contains "claude plan: no legacy explore spelling" '/opsx:explore' "$claude_plan_prompt"
opencode_plan="$(run_boss plan start c1 --project "$P_WORK" --runner opencode)"
opencode_plan_prompt="$(printf '%s' "$opencode_plan" | jq -r '.prompt')"
check_contains "opencode plan: explore spelling" '/openspec-explore c1' "$opencode_plan_prompt"
check_contains "opencode plan: propose spelling" '/openspec-propose c1' "$opencode_plan_prompt"
check_not_contains "opencode plan: no legacy explore spelling" '/opsx-explore' "$opencode_plan_prompt"
claude_explore="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; explore_prompt_for claude "spell-cl"' _ "$ROOT")"
check_contains "claude explore: explore spelling" '/openspec-explore spell-cl' "$claude_explore"
# Planning has two turns: the explore prompt does not carry propose any more.
check_not_contains "claude explore: no propose in the explore turn" '/openspec-propose' "$claude_explore"
claude_propose="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; propose_prompt_for claude "spell-cl"' _ "$ROOT")"
check_contains "claude propose: propose spelling" '/openspec-propose spell-cl' "$claude_propose"
check_eq "claude propose: starts with the skill" '/openspec-propose spell-cl' "$(printf '%s' "$claude_propose" | head -n 1)"
codex_explore="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; explore_prompt_for codex "spell-cx"' _ "$ROOT")"
check_contains "codex explore: explore spelling" '$openspec-explore spell-cx' "$codex_explore"
# Planning has two turns: the explore prompt does not carry propose any more.
check_not_contains "codex explore: no propose in the explore turn" '$openspec-propose' "$codex_explore"
codex_propose="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; propose_prompt_for codex "spell-cx"' _ "$ROOT")"
check_contains "codex propose: propose spelling" '$openspec-propose spell-cx' "$codex_propose"
check_eq "codex propose: starts with the skill" '$openspec-propose spell-cx' "$(printf '%s' "$codex_propose" | head -n 1)"
opencode_explore="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; explore_prompt_for opencode "spell-oc"' _ "$ROOT")"
check_contains "opencode explore: explore spelling" '/openspec-explore spell-oc' "$opencode_explore"
# Planning has two turns: the explore prompt does not carry propose any more.
check_not_contains "opencode explore: no propose in the explore turn" '/openspec-propose' "$opencode_explore"
opencode_propose="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; propose_prompt_for opencode "spell-oc"' _ "$ROOT")"
check_contains "opencode propose: propose spelling" '/openspec-propose spell-oc' "$opencode_propose"
check_eq "opencode propose: starts with the skill" '/openspec-propose spell-oc' "$(printf '%s' "$opencode_propose" | head -n 1)"
claude_template="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; apply_template_for claude' _ "$ROOT")"
check_eq "claude template: default apply" '/openspec-apply-change {change}' "$claude_template"
codex_template="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; apply_template_for codex' _ "$ROOT")"
check_eq "codex template: default apply unchanged" '$openspec-apply-change {change}' "$codex_template"
opencode_template="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; apply_template_for opencode' _ "$ROOT")"
check_eq "opencode template: default apply" '/openspec-apply-change {change}' "$opencode_template"
claude_cmd_apply="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; engine_command claude apply' _ "$ROOT")"
check_eq "claude command: apply template from table" '/openspec-apply-change {change}' "$claude_cmd_apply"
codex_cmd_apply="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; engine_command codex apply' _ "$ROOT")"
check_eq "codex command: apply template from table" '$openspec-apply-change {change}' "$codex_cmd_apply"
opencode_cmd_apply="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; engine_command opencode apply' _ "$ROOT")"
check_eq "opencode command: apply template from table" '/openspec-apply-change {change}' "$opencode_cmd_apply"
opencode_cmd_archive="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; engine_command opencode archive' _ "$ROOT")"
check_eq "opencode command: arbitrary fallback unchanged" '/opsx-archive' "$opencode_cmd_archive"
for wrong_prompt in "/opsx:explore c1" "/opsx:propose c1" "/opsx-apply c1" "/opsx-explore c1" "/opsx-propose c1"; do
  : >"$STUB/claude-plan-wrong.log"
  err="$(HERDR_AGENT_START_LOG="$STUB/claude-plan-wrong.log" run_boss_fail plan start c1 --project "$P_WORK" --runner claude --prompt "$wrong_prompt")"; rc=$?
  check_eq "claude plan: wrong spelling rejected ($wrong_prompt)" "1" "$rc"
  check_contains "claude plan: wrong spelling token ($wrong_prompt)" "plan_prompt_engine" "$err"
  check_contains "claude plan: wrong spelling expected ($wrong_prompt)" '/openspec-explore' "$err"
  check_eq "claude plan: no worker started ($wrong_prompt)" "0" \
    "$(wc -l <"$STUB/claude-plan-wrong.log" | tr -d ' ')"
done
for wrong_body in "/openspec-explore c1 /opsx:apply extra" "/openspec-explore c1 /opsx-propose extra"; do
  : >"$STUB/claude-plan-wrong-body.log"
  err="$(HERDR_AGENT_START_LOG="$STUB/claude-plan-wrong-body.log" run_boss_fail plan start c1 --project "$P_WORK" --runner claude --prompt "$wrong_body")"; rc=$?
  check_eq "claude plan: embedded legacy rejected ($wrong_body)" "1" "$rc"
  check_contains "claude plan: embedded legacy token ($wrong_body)" "plan_prompt_engine" "$err"
  check_eq "claude plan: embedded legacy no worker ($wrong_body)" "0" \
    "$(wc -l <"$STUB/claude-plan-wrong-body.log" | tr -d ' ')"
done
: >"$STUB/claude-plan-propose-first.log"
err="$(HERDR_AGENT_START_LOG="$STUB/claude-plan-propose-first.log" run_boss_fail plan start c1 --project "$P_WORK" --runner claude --prompt "/openspec-propose c1")"; rc=$?
check_eq "claude plan: correct propose-first rejected" "1" "$rc"
check_contains "claude plan: propose-first token" "plan_prompt_propose" "$err"
check_eq "claude plan: propose-first no worker" "0" \
  "$(wc -l <"$STUB/claude-plan-propose-first.log" | tr -d ' ')"
for wrong_prompt in "/opsx:explore c1" "/opsx:propose c1" "/opsx-apply c1" "/opsx-explore c1" "/opsx-propose c1"; do
  : >"$STUB/opencode-plan-wrong.log"
  err="$(HERDR_AGENT_START_LOG="$STUB/opencode-plan-wrong.log" run_boss_fail plan start c1 --project "$P_WORK" --runner opencode --prompt "$wrong_prompt")"; rc=$?
  check_eq "opencode plan: wrong spelling rejected ($wrong_prompt)" "1" "$rc"
  check_contains "opencode plan: wrong spelling token ($wrong_prompt)" "plan_prompt_engine" "$err"
  check_contains "opencode plan: wrong spelling expected ($wrong_prompt)" '/openspec-explore' "$err"
  check_eq "opencode plan: no worker started ($wrong_prompt)" "0" \
    "$(wc -l <"$STUB/opencode-plan-wrong.log" | tr -d ' ')"
done
for wrong_body in "/openspec-explore c1 /opsx:apply extra" "/openspec-explore c1 /opsx-propose extra"; do
  : >"$STUB/opencode-plan-wrong-body.log"
  err="$(HERDR_AGENT_START_LOG="$STUB/opencode-plan-wrong-body.log" run_boss_fail plan start c1 --project "$P_WORK" --runner opencode --prompt "$wrong_body")"; rc=$?
  check_eq "opencode plan: embedded legacy rejected ($wrong_body)" "1" "$rc"
  check_contains "opencode plan: embedded legacy token ($wrong_body)" "plan_prompt_engine" "$err"
  check_contains "opencode plan: embedded legacy expected ($wrong_body)" '/openspec-explore' "$err"
  check_eq "opencode plan: embedded legacy no worker ($wrong_body)" "0" \
    "$(wc -l <"$STUB/opencode-plan-wrong-body.log" | tr -d ' ')"
done
: >"$STUB/opencode-plan-propose-first.log"
err="$(HERDR_AGENT_START_LOG="$STUB/opencode-plan-propose-first.log" run_boss_fail plan start c1 --project "$P_WORK" --runner opencode --prompt "/openspec-propose c1")"; rc=$?
check_eq "opencode plan: propose-first rejected" "1" "$rc"
check_contains "opencode plan: propose-first token" "plan_prompt_propose" "$err"
check_eq "opencode plan: propose-first no worker" "0" \
  "$(wc -l <"$STUB/opencode-plan-propose-first.log" | tr -d ' ')"
# Codex plan prompt spelling gate.
plan_out="$(run_boss plan start c1 --project "$P_WORK")"
plan_prompt="$(printf '%s' "$plan_out" | jq -r '.prompt')"
check_contains "codex plan: explore spelling" '$openspec-explore c1' "$plan_prompt"
check_contains "codex plan: propose spelling" '$openspec-propose c1' "$plan_prompt"
err="$(run_boss_fail plan start c1 --project "$P_WORK" --prompt "/opsx-explore c1")"; rc=$?
check_eq "codex plan: wrong spelling rejected" "1" "$rc"
check_contains "codex plan: wrong spelling token" "plan_prompt_engine" "$err"
# Codex doctor diagnostics read-only.
mkdir -p "$HOMEDIR/.codex"
printf 'sentinel = true\n' >"$HOMEDIR/.codex/config.toml"
codex_cfg_before="$(cat "$HOMEDIR/.codex/config.toml")"
doc_out="$(run_boss doctor --project "$P_WORK" --json)"
check_eq "codex doctor: CLI ok" "ok" "$(printf '%s' "$doc_out" | jq -r '.checks[] | select(.id=="codex_runner:codex") | .status')"
check_eq "codex doctor: integration ok" "ok" "$(printf '%s' "$doc_out" | jq -r '.checks[] | select(.id=="codex_integration:codex") | .status')"
check_eq "codex doctor: bypass warn" "warn" "$(printf '%s' "$doc_out" | jq -r '.checks[] | select(.id=="codex_bypass:codex") | .status')"
check_contains "codex doctor: bypass hint" "bypass mode" "$(printf '%s' "$doc_out" | jq -r '.checks[] | select(.id=="codex_bypass:codex") | .hint')"
check_contains "codex doctor: deny list hint" "command-pattern deny list" "$(printf '%s' "$doc_out" | jq -r '.checks[] | select(.id=="codex_bypass:codex") | .hint')"
codex_tilde='~'
check_contains "codex doctor: config.toml read-only hint" "$codex_tilde/.codex/config.toml" "$(printf '%s' "$doc_out" | jq -r '.checks[] | select(.id=="codex_bypass:codex") | .hint')"
check_eq "codex doctor: config.toml untouched" "$codex_cfg_before" "$(cat "$HOMEDIR/.codex/config.toml")"
doc_stale="$(HERDR_INTEGRATION_STATUS=$'opencode: current (v13)\nclaude: current (v11)\ncodex: stale (v1)' run_boss doctor --project "$P_WORK" --json)"
check_eq "codex doctor: stale integration fails" "fail" "$(printf '%s' "$doc_stale" | jq -r '.checks[] | select(.id=="codex_integration:codex") | .status')"
check_contains "codex doctor: stale hint" "not current" "$(printf '%s' "$doc_stale" | jq -r '.checks[] | select(.id=="codex_integration:codex") | .hint')"
doc_unknown="$(HERDR_INTEGRATION_STATUS=$'opencode: current (v13)\nclaude: current (v11)' run_boss doctor --project "$P_WORK" --json)"
check_eq "codex doctor: unknown integration fails" "fail" "$(printf '%s' "$doc_unknown" | jq -r '.checks[] | select(.id=="codex_integration:codex") | .status')"
check_contains "codex doctor: unknown hint" "no codex integration (unknown)" "$(printf '%s' "$doc_unknown" | jq -r '.checks[] | select(.id=="codex_integration:codex") | .hint')"
# Explicit sandbox / bypass precedence.
sed -i '/^profile = "work"/a args = ["--sandbox", "workspace-write"]' "$P_WORK/boss.toml"
: >"$STUB/starts-explicit.log"
HERDR_AGENT_START_LOG="$STUB/starts-explicit.log" run_boss plan start c1 --project "$P_WORK" --runner codex >/dev/null
explicit_starts="$(cat "$STUB/starts-explicit.log")"
check_contains "codex explicit: sandbox kept" "--sandbox workspace-write" "$explicit_starts"
check_not_contains "codex explicit: no default bypass" "--dangerously-bypass-approvals-and-sandbox" "$explicit_starts"
doc_explicit="$(run_boss doctor --project "$P_WORK" --json)"
check_eq "codex doctor: explicit sandbox ok" "ok" "$(printf '%s' "$doc_explicit" | jq -r '.checks[] | select(.id=="codex_bypass:codex") | .status')"
check_contains "codex doctor: explicit sandbox hint" "explicit sandbox/approval flag" "$(printf '%s' "$doc_explicit" | jq -r '.checks[] | select(.id=="codex_bypass:codex") | .hint')"
# No duplicate bypass flag when args already carry it.
sed -i 's|^args = \["--sandbox", "workspace-write"\]|args = ["--dangerously-bypass-approvals-and-sandbox"]|' "$P_WORK/boss.toml"
: >"$STUB/starts-duplicate.log"
HERDR_AGENT_START_LOG="$STUB/starts-duplicate.log" run_boss plan start c1 --project "$P_WORK" --runner codex >/dev/null
dup_starts="$(cat "$STUB/starts-duplicate.log")"
check_eq "codex duplicate bypass: exactly once" "1" "$(printf '%s' "$dup_starts" | grep -o -- '--dangerously-bypass-approvals-and-sandbox' | wc -l | tr -d ' ')"
# Explicit rate-limit nudge setting precedence for -c/--config spellings.
while IFS='|' read -r nudge_label nudge_args_json nudge_token; do
  [ -n "$nudge_label" ] || continue
  sed -i "s|^args = .*|args = $nudge_args_json|" "$P_WORK/boss.toml"
  : >"$STUB/starts-nudge.log"
  HERDR_AGENT_START_LOG="$STUB/starts-nudge.log" run_boss plan start c1 --project "$P_WORK" --runner codex >/dev/null
  nudge_starts="$(cat "$STUB/starts-nudge.log")"
  check_eq "codex nudge explicit: exactly once ($nudge_label)" "1" \
    "$(printf '%s' "$nudge_starts" | grep -o 'notice.hide_rate_limit_model_nudge' | wc -l | tr -d ' ')"
  check_contains "codex nudge explicit: kept ($nudge_label)" "$nudge_token" "$nudge_starts"
done <<'EOF'
long-false|["--config", "notice.hide_rate_limit_model_nudge=false"]|--config notice.hide_rate_limit_model_nudge=false
short-false|["-c", "notice.hide_rate_limit_model_nudge=false"]|-c notice.hide_rate_limit_model_nudge=false
long-eq-true|["--config=notice.hide_rate_limit_model_nudge=true"]|--config=notice.hide_rate_limit_model_nudge=true
short-eq-true|["-cnotice.hide_rate_limit_model_nudge=true"]|-cnotice.hide_rate_limit_model_nudge=true
EOF
check_eq "codex nudge: config.toml untouched by start args" "$codex_cfg_before" "$(cat "$HOMEDIR/.codex/config.toml")"
sed -i 's|^args = .*|args = ["--dangerously-bypass-approvals-and-sandbox"]|' "$P_WORK/boss.toml"
NOCODEX="$TMP/nocodex-bin"
make_noflock_path "$NOCODEX"
doc_nocodex="$(env PATH="$NOCODEX" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" bash "$ROOT/runtime/bin/boss" doctor --project "$P_WORK" --json)"
check_eq "codex doctor: missing CLI fails" "fail" "$(printf '%s' "$doc_nocodex" | jq -r '.checks[] | select(.id=="codex_runner:codex") | .status')"
check_contains "codex doctor: missing CLI hint" "codex CLI on PATH" "$(printf '%s' "$doc_nocodex" | jq -r '.checks[] | select(.id=="codex_runner:codex") | .hint')"
check_eq "runtime: no ACP wrapper" "absent" "$([ -e "$ROOT/runtime/bin/boss-acp" ] && echo present || echo absent)"
check_eq "runtime: no ACP python" "absent" "$([ -e "$ROOT/runtime/lib/boss_acp.py" ] && echo present || echo absent)"
check_eq "runtime: no ACP process start" "0" "$(grep -R -l 'boss-acp\|boss_acp' "$ROOT/runtime/bin" "$ROOT/runtime/lib" 2>/dev/null | wc -l | tr -d ' ')"
for removed in acp-event agent process session; do
  check_contains "removed $removed command fails cleanly" "command_removed" "$(run_boss_fail "$removed" x 2>&1)"
done

# 6. Model verification fixtures for all three harnesses.
new_stub_state model
P_MODEL="$TMP/proj-model"
make_project "$P_MODEL"
seed_change "$P_MODEL" "m1"
git -C "$P_MODEL" add openspec/changes/m1
git -C "$P_MODEL" commit -qm "seed m1"
mkdir -p "$STUB/codex/2026/12/18" "$STUB/claude"
cat >"$STUB/codex/2026/12/18/rollout-ses-stub.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"ses-stub"}}
{"type":"turn_context","payload":{"model":"gpt-6.2-sol","reasoning_effort":"high"}}
EOF
cat >"$STUB/claude/ses-stub.jsonl" <<'EOF'
{"type":"assistant","message":{"model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":2}}}
EOF
cat >"$STUB/opencode-api.json" <<'EOF'
{"id":"ses-default","model":{"id":"deepseek/deepseek-flash"},"variant":"max","cost":0.01,"tokens":{"input":1,"output":2}}
EOF
out="$(run_dispatch_model codex "BOSS_CODEX_SESSIONS_DIR=$STUB/codex")"
check_eq "model codex: confirmed" "confirmed" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "model codex: source" "codex_session" "$(printf '%s' "$out" | jq -r '.model.source')"
check_eq "model codex: effort confirmed" "confirmed" "$(printf '%s' "$out" | jq -r '.model.effort_status')"
check_eq "model codex: effort value" "high" "$(printf '%s' "$out" | jq -r '.model.effort_confirmed')"
out="$(run_dispatch_model claude "BOSS_CLAUDE_PROJECTS_DIR=$STUB/claude")"
check_eq "model claude: confirmed" "confirmed" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "model claude: source" "claude_transcript" "$(printf '%s' "$out" | jq -r '.model.source')"
check_eq "model claude: missing effort unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model.effort_status')"
check_eq "model claude: effort_confirmed null" "null" "$(printf '%s' "$out" | jq -r '.model.effort_confirmed // "null"')"
out="$(run_dispatch_model opencode "OPENCODE_STUB_API_FILE=$STUB/opencode-api.json")"
check_eq "model opencode: confirmed" "confirmed" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "model opencode: source" "opencode_session" "$(printf '%s' "$out" | jq -r '.model.source')"
check_eq "model opencode: effort confirmed" "confirmed" "$(printf '%s' "$out" | jq -r '.model.effort_status')"
check_eq "model opencode: effort_confirmed value" "max" "$(printf '%s' "$out" | jq -r '.model.effort_confirmed')"
out="$(run_dispatch_model codex "BOSS_CODEX_SESSIONS_DIR=$STUB/empty-codex")"
check_eq "model codex: missing record unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "model codex: missing confirmed null" "null" "$(printf '%s' "$out" | jq -r '.model.confirmed // "null"')"
check_eq "model codex: quota apply continues unverifiable" "started" "$(printf '%s' "$out" | jq -r '.status')"
mkdir -p "$STUB/unknown-codex"
printf '{"type":"session_meta","payload":{"id":"ses-stub"}}\n{"type":"weird","payload":{"foo":"bar"}}\n' >"$STUB/unknown-codex/rollout-ses-stub.jsonl"
out="$(run_dispatch_model codex "BOSS_CODEX_SESSIONS_DIR=$STUB/unknown-codex")"
check_eq "model codex: unknown record unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model.status')"
mkdir -p "$STUB/claude-unknown"
printf '{"type":"weird","sessionId":"ses-stub"}\n' >"$STUB/claude-unknown/ses-stub.jsonl"
out="$(run_dispatch_model claude "BOSS_CLAUDE_PROJECTS_DIR=$STUB/claude-unknown")"
check_eq "model claude: unknown transcript unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model.status')"
out="$(run_dispatch_model claude "BOSS_CLAUDE_PROJECTS_DIR=$STUB/no-claude")"
check_eq "model claude: missing transcript unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model.status')"
prompts_before_missing="$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
err="$(run_dispatch_model opencode "OPENCODE_STUB_API_FILE=$STUB/no-opencode.json" 2>&1)"; rc=$?
check_eq "model opencode: missing api fails closed" "2" "$rc"
check_contains "model opencode: missing api error" '"error":"worker_settle_unavailable"' "$err"
check_eq "model opencode: missing api no prompt delivered" "$prompts_before_missing" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
printf '{"id":"ses-default","foo":"bar"}\n' >"$STUB/opencode-unknown.json"
err="$(run_dispatch_model opencode "OPENCODE_STUB_API_FILE=$STUB/opencode-unknown.json" 2>&1)"; rc=$?
check_eq "model opencode: unknown api fails closed" "4" "$rc"
check_contains "model opencode: unknown api error" '"error":"model_mismatch"' "$err"
check_eq "model opencode: unknown api unverifiable" "unverifiable" "$(printf '%s' "$err" | jq -r '.model.status // empty' 2>/dev/null || true)"
check_eq "model opencode: unknown api confirmed null" "true" "$(printf '%s' "$err" | jq -r '.model.confirmed == null' 2>/dev/null || true)"
# Codex missing-effort fixture: matching model, no effort in the record.
cat >"$STUB/codex/2026/12/18/rollout-ses-noeffort.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"ses-noeffort"}}
{"type":"turn_context","payload":{"model":"gpt-6.2-sol"}}
EOF
reset_project_branch m1
out="$(env BOSS_CODEX_SESSIONS_DIR="$STUB/codex" HERDR_STUB_SESSION_ID=ses-noeffort PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" dispatch m1 --project "$P_MODEL" --runner codex)"
check_eq "model codex: missing effort status" "confirmed" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "model codex: missing effort unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model.effort_status')"
check_eq "model codex: missing effort_confirmed null" "null" "$(printf '%s' "$out" | jq -r '.model.effort_confirmed // "null"')"
# mismatch fixtures
cat >"$STUB/codex/2026/12/18/rollout-ses-mismatch.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"ses-mismatch"}}
{"type":"turn_context","payload":{"model":"other-model","reasoning_effort":"low"}}
EOF
reset_project_branch m1
out="$(env BOSS_CODEX_SESSIONS_DIR="$STUB/codex" HERDR_STUB_SESSION_ID=ses-mismatch PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" dispatch m1 --project "$P_MODEL" --runner codex)"
check_eq "model codex: mismatch" "mismatch" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "model codex: mismatch confirmed null" "null" "$(printf '%s' "$out" | jq -r '.model.confirmed // "null"')"
check_eq "model codex: mismatch actual" "other-model" "$(printf '%s' "$out" | jq -r '.model.actual')"
check_eq "model codex: mismatch effort_status independent" "mismatch" "$(printf '%s' "$out" | jq -r '.model.effort_status')"
check_eq "model codex: raw mismatch effort_status independent" "mismatch" "$(printf '%s' "$out" | jq -r '.model_verification.effort_status')"
cat >"$STUB/codex/2026/12/18/rollout-ses-drift.jsonl" <<'EOF'
{"type":"session_meta","payload":{"id":"ses-drift"}}
{"type":"turn_context","payload":{"model":"gpt-6.2-sol","reasoning_effort":"high"}}
{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-6-luna","reasoning_effort":"medium"}}}
EOF
reset_project_branch m1
out="$(env BOSS_CODEX_SESSIONS_DIR="$STUB/codex" HERDR_STUB_SESSION_ID=ses-drift PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" dispatch m1 --project "$P_MODEL" --runner codex)"
check_eq "model codex: latest settings drift status" "mismatch" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "model codex: latest settings drift actual" "gpt-6-luna" "$(printf '%s' "$out" | jq -r '.model.actual')"
mkdir -p "$STUB/claude-mismatch"
printf '{"type":"assistant","sessionId":"ses-mismatch","message":{"model":"other-claude"}}\n' >"$STUB/claude-mismatch/ses-mismatch.jsonl"
reset_project_branch m1
out="$(env BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-mismatch" HERDR_STUB_SESSION_ID=ses-mismatch PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" dispatch m1 --project "$P_MODEL" --runner claude)"
check_eq "model claude: mismatch" "mismatch" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "model claude: mismatch actual" "other-claude" "$(printf '%s' "$out" | jq -r '.model.actual')"
check_eq "model claude: mismatch missing effort unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model_verification.effort_status')"
check_eq "model claude: mismatch state effort unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model.effort_status')"
printf '{"id":"ses-default","model":{"id":"other/model"},"variant":"max"}\n' >"$STUB/opencode-mismatch.json"
reset_project_branch m1
err="$(env OPENCODE_STUB_API_FILE="$STUB/opencode-mismatch.json" PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" dispatch m1 --project "$P_MODEL" --runner opencode 2>&1)"; rc=$?
check_eq "model opencode: mismatch fails closed" "4" "$rc"
check_contains "model opencode: mismatch error" '"error":"model_mismatch"' "$err"
check_eq "model opencode: mismatch" "mismatch" "$(printf '%s' "$err" | jq -r '.model.status // empty' 2>/dev/null || true)"
check_eq "model opencode: mismatch actual" "other/model" "$(printf '%s' "$err" | jq -r '.model.actual // empty' 2>/dev/null || true)"
check_eq "model opencode: mismatch effort stays confirmed" "confirmed" "$(printf '%s' "$err" | jq -r '.model.effort_status // empty' 2>/dev/null || true)"
check_eq "model opencode: mismatch effort_actual set" "max" "$(printf '%s' "$err" | jq -r '.model.effort_actual // empty' 2>/dev/null || true)"
check_eq "model opencode: mismatch pin status" "mismatch" "$(printf '%s' "$err" | jq -r '.model_pin.status // empty' 2>/dev/null || true)"
check_eq "model opencode: mismatch pin effort status" "confirmed" "$(printf '%s' "$err" | jq -r '.model_pin.effort_status // empty' 2>/dev/null || true)"
# model list reports pinned + provider/vendor/billing metadata for Codex.
out="$(run_boss model list --project "$P_MODEL" --json)"
check_eq "model list: codex pinned" "true" "$(printf '%s' "$out" | jq -r '.runners[] | select(.runner=="codex") | .pinned')"
check_eq "model list: codex provider" "openai" "$(printf '%s' "$out" | jq -r '.runners[] | select(.runner=="codex") | .provider')"
check_eq "model list: codex vendor" "openai" "$(printf '%s' "$out" | jq -r '.runners[] | select(.runner=="codex") | .vendor')"
check_eq "model list: codex billing" "quota" "$(printf '%s' "$out" | jq -r '.runners[] | select(.runner=="codex") | .billing')"
out="$(run_boss model check codex --project "$P_MODEL" --json)"
check_eq "model check: codex ok" "ok" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "model check: codex vendor" "openai" "$(printf '%s' "$out" | jq -r '.vendor')"
check_eq "model check: codex billing" "quota" "$(printf '%s' "$out" | jq -r '.billing')"
text="$(run_boss model check codex --project "$P_MODEL")"
check_contains "model check text: provider" "provider=openai" "$text"
check_contains "model check text: vendor" "vendor=openai" "$text"
check_contains "model check text: billing" "billing=quota" "$text"
# Unpinned runner: never fabricate confirmed.
P_UNPIN="$TMP/proj-unpinned"
make_project "$P_UNPIN"
cat >"$P_UNPIN/boss.toml" <<'EOF'
[roles]
plan = "opencode"
apply = "opencode"
[runners.opencode]
kind = "opencode"
apply = "/openspec-apply-change {change}"
[tests]
command = "echo 1 passed, 0 failed"
timeout_s = 5
EOF
seed_change "$P_UNPIN" "u1"
git -C "$P_UNPIN" add openspec/changes/u1
git -C "$P_UNPIN" commit -qm "unpinned fixture"
out="$(run_boss dispatch u1 --project "$P_UNPIN")"
check_eq "unpinned: status unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model.status')"
check_eq "unpinned: flagged" "true" "$(printf '%s' "$out" | jq -r '.model.unpinned')"
check_eq "unpinned: confirmed null" "null" "$(printf '%s' "$out" | jq -r '.model.confirmed // "null"')"
check_eq "unpinned: state effort_status unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model.effort_status')"
check_eq "unpinned: raw effort_status unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.model_verification.effort_status')"
check_eq "unpinned: effort_confirmed null" "null" "$(printf '%s' "$out" | jq -r '.model.effort_confirmed // "null"')"
out="$(run_boss model list --project "$P_UNPIN" --json)"
check_eq "unpinned: model list pinned false" "false" "$(printf '%s' "$out" | jq -r '.runners[] | select(.runner=="opencode") | .pinned')"

finish_case
