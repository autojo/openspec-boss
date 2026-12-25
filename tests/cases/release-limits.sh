#!/usr/bin/env bash
# Regression case: release-limits
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 16. Version, manifest, generated wrappers and installer in a temporary HOME.
new_stub_state install
version_out="$(run_boss --version)"
check_contains "version: names 3.0.2" "3.0.2" "$version_out"
manifest_out="$("$ROOT/scripts/runtime-manifest.sh" --verify 2>&1)"; rc=$?
check_eq "manifest: verify passes" "0" "$rc"
check_contains "manifest: verify output" "runtime matches the manifest" "$manifest_out"
wrap_out="$("$ROOT/scripts/gen-commands.sh" --check 2>&1)"; rc=$?
check_eq "wrappers: generated check passes" "0" "$rc"
check_contains "wrappers: current" "command wrappers are current" "$wrap_out"
check_contains "docs: README project-local config" "no global \`boss.toml\` is created or read" "$(cat "$ROOT/README.md")"
check_contains "docs: CHANGELOG 2.0.0" "## 2.0.0" "$(cat "$ROOT/CHANGELOG.md")"
# installer in a temporary HOME
IHOME="$TMP/install-home"
mkdir -p "$IHOME"
inst_out="$(env PATH="$BIN:$PATH" HOME="$IHOME" "$REAL_SHELL" "$ROOT/install.sh" 2>&1)"; rc=$?
check_eq "installer: succeeds" "0" "$rc"
check_contains "installer: installed boss skill" "installed $IHOME/.config/opencode/skills/boss" "$inst_out"
check_eq "installer: boss skill installed" "present" "$([ -f "$IHOME/.config/opencode/skills/boss/SKILL.md" ] && echo present || echo absent)"
check_eq "installer: Codex boss skill installed" "present" "$([ -f "$IHOME/.agents/skills/boss/SKILL.md" ] && echo present || echo absent)"
check_eq "installer: no vision skill" "absent" "$([ -e "$IHOME/.config/opencode/skills/vision" ] && echo present || echo absent)"
check_eq "installer: runtime installed" "present" "$([ -x "$IHOME/.local/bin/boss" ] && echo present || echo absent)"
check_eq "installer: no global config created" "absent" "$([ -e "$IHOME/.config/openspec-boss/boss.toml" ] && echo present || echo absent)"
check_eq "installer: no retired ACP binary" "absent" "$([ -e "$IHOME/.local/bin/boss-acp" ] && echo present || echo absent)"
installed_version="$(env HOME="$IHOME" "$IHOME/.local/bin/boss" --version 2>&1)"
check_contains "installer: installed version" "3.0.2" "$installed_version"
check_eq "installer: request runtime installed" "present" "$([ -f "$IHOME/.local/bin/boss-request.sh" ] && echo present || echo absent)"
uninst_out="$(env PATH="$BIN:$PATH" HOME="$IHOME" "$REAL_SHELL" "$ROOT/install.sh" --uninstall 2>&1)"; rc=$?
check_eq "installer: uninstall succeeds" "0" "$rc"
check_contains "installer: uninstall reports wrappers removed" "removed the boss command wrappers" "$uninst_out"
check_eq "installer: skill removed" "absent" "$([ -e "$IHOME/.config/opencode/skills/boss" ] && echo present || echo absent)"
check_eq "installer: runtime removed" "absent" "$([ -e "$IHOME/.local/bin/boss" ] && echo present || echo absent)"

# 17. Prompt delivery failure keeps worker-turn ownership consistent and
# apply/fix prompts leave the acceptance suite to the runtime.
new_stub_state prompt-cleanup
locked_apply="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; compose_apply_prompt "/p" "c" "{\"kind\":\"opencode\",\"apply\":\"/openspec-apply-change {change}\"}" "branch" "TMPDIR=/x npm test"' _ "$ROOT")"
check_contains "prompt suite: apply runtime owns acceptance" "boss runtime owns the acceptance test gate" "$locked_apply"
check_contains "prompt suite: apply allows focused diagnostics" "focused diagnostics" "$locked_apply"
check_not_contains "prompt suite: apply omits full suite command" "TMPDIR=/x npm test" "$locked_apply"
check_not_contains "prompt suite: apply omits run-locked" "boss run-locked" "$locked_apply"
locked_fix="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; compose_test_fix_prompt "/p" "c" "fail" "2" "tail" "npm test"' _ "$ROOT")"
check_contains "prompt suite: test fix runtime owns acceptance" "boss runtime owns the acceptance test gate" "$locked_fix"
check_contains "prompt suite: test fix allows focused diagnostics" "focused diagnostics" "$locked_fix"
check_not_contains "prompt suite: test fix omits run-locked" "boss run-locked" "$locked_fix"
check_not_contains "prompt suite: test fix omits configured suite" "Configured test command" "$locked_fix"
locked_review="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; compose_review_fix_prompt "/p" "c" "finding" "npm test"' _ "$ROOT")"
check_contains "prompt suite: review fix runtime owns acceptance" "boss runtime owns the acceptance test gate" "$locked_review"
check_contains "prompt suite: review fix allows focused diagnostics" "focused diagnostics" "$locked_review"
check_not_contains "prompt suite: review fix omits run-locked" "boss run-locked" "$locked_review"
# 17b. Verified gate evidence binding, review prompt scope and no-evidence variant.
GE_PROJ="$TMP/proj-gate-evidence"
mkdir -p "$GE_PROJ/.boss"
jq -n '
  {active_change: "gate-change",
   last_test: {result: "pass", count: 7, command: "npm test", log: "/tmp/gate.log",
              failed: 0, change: "gate-change", tested_sha: "sha-match",
              tested_at: "2026-12-22T12:00:00+0000", ok: true, exit_code: 0}}
' >"$GE_PROJ/.boss/state.json"
gate_evidence_for() {
  bash -c '. "$1/runtime/bin/boss-lib.sh"; review_gate_evidence_for "$2" "$3"' _ "$ROOT" "$1" "$2"
}
ge_out="$(gate_evidence_for "$GE_PROJ" "sha-match")"
check_eq "gate evidence: result preserved" "pass" "$(printf '%s' "$ge_out" | jq -r '.result')"
check_eq "gate evidence: count preserved" "7" "$(printf '%s' "$ge_out" | jq -r '.count')"
check_eq "gate evidence: command preserved" "npm test" "$(printf '%s' "$ge_out" | jq -r '.command')"
check_eq "gate evidence: log preserved" "/tmp/gate.log" "$(printf '%s' "$ge_out" | jq -r '.log')"
check_eq "gate evidence: failed preserved" "0" "$(printf '%s' "$ge_out" | jq -r '.failed')"
check_eq "gate evidence: tested sha" "sha-match" "$(printf '%s' "$ge_out" | jq -r '.tested_sha')"
check_eq "gate evidence: shape has gate fields" "true" \
  "$(printf '%s' "$ge_out" | jq -r 'has("result") and has("count") and has("command") and has("log") and has("failed") and has("tested_sha")')"
check_eq "gate evidence: wrong sha emits nothing" "" "$(gate_evidence_for "$GE_PROJ" "sha-other")"
jq '.last_test.tested_sha = "sha-old"' "$GE_PROJ/.boss/state.json" >"$GE_PROJ/.boss/state.tmp" &&
  mv "$GE_PROJ/.boss/state.tmp" "$GE_PROJ/.boss/state.json"
check_eq "gate evidence: stale sha emits nothing" "" "$(gate_evidence_for "$GE_PROJ" "sha-match")"
jq '.last_test.tested_sha = "sha-match" | .last_test.result = "fail"' "$GE_PROJ/.boss/state.json" >"$GE_PROJ/.boss/state.tmp" &&
  mv "$GE_PROJ/.boss/state.tmp" "$GE_PROJ/.boss/state.json"
check_eq "gate evidence: non-pass emits nothing" "" "$(gate_evidence_for "$GE_PROJ" "sha-match")"
jq '.last_test.result = "pass" | .last_test.change = "other-change"' "$GE_PROJ/.boss/state.json" >"$GE_PROJ/.boss/state.tmp" &&
  mv "$GE_PROJ/.boss/state.tmp" "$GE_PROJ/.boss/state.json"
check_eq "gate evidence: change mismatch emits nothing" "" "$(gate_evidence_for "$GE_PROJ" "sha-match")"
jq '.last_test.change = null' "$GE_PROJ/.boss/state.json" >"$GE_PROJ/.boss/state.tmp" &&
  mv "$GE_PROJ/.boss/state.tmp" "$GE_PROJ/.boss/state.json"
check_contains "gate evidence: absent recorded change still matches" '"tested_sha":"sha-match"' \
  "$(gate_evidence_for "$GE_PROJ" "sha-match")"
jq '.last_test = null' "$GE_PROJ/.boss/state.json" >"$GE_PROJ/.boss/state.tmp" &&
  mv "$GE_PROJ/.boss/state.tmp" "$GE_PROJ/.boss/state.json"
check_eq "gate evidence: missing result emits nothing" "" "$(gate_evidence_for "$GE_PROJ" "sha-match")"
gate_evidence_json='{"result":"pass","count":7,"command":"npm test","log":"/tmp/gate.log","failed":0,"tested_sha":"sha-abc","tested_at":"2026-12-22T12:00:00+0000","change":"gate-change"}'
review_prompt_verified="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; review_prompt_for "gate-change" "/p" "sha-abc" "reviews/sha-abc-independent.json" "reviews/sha-abc-independent.md" "$2"' _ "$ROOT" "$gate_evidence_json")"
check_contains "review prompt: opening line preserved" \
  "Independently review the committed OpenSpec change gate-change in /p at sha-abc." "$review_prompt_verified"
check_contains "review prompt: evidence result" "Result: pass" "$review_prompt_verified"
check_contains "review prompt: evidence count" "Executed test count: 7" "$review_prompt_verified"
check_contains "review prompt: evidence command" "Configured command: npm test" "$review_prompt_verified"
check_contains "review prompt: evidence log" "Gate log: /tmp/gate.log" "$review_prompt_verified"
check_contains "review prompt: evidence sha" "Reviewed SHA: sha-abc" "$review_prompt_verified"
check_contains "review prompt: evidence single runtime gate" \
  "single authoritative full acceptance-suite run" "$review_prompt_verified"
check_contains "review prompt: forbids full suite" \
  "Do not rerun the full configured acceptance suite" "$review_prompt_verified"
check_contains "review prompt: overrides project instructions" \
  "even if project AGENTS.md or task lists demand it" "$review_prompt_verified"
check_contains "review prompt: no code edits" "do not edit code" "$review_prompt_verified"
check_contains "review prompt: targeted diagnostics" "targeted diagnostics" "$review_prompt_verified"
check_contains "review prompt: mutations" "mutations" "$review_prompt_verified"
check_contains "review prompt: typecheck lint build" "typecheck, lint and build" "$review_prompt_verified"
check_contains "review prompt: evidence plausibility" \
  "Assess the plausibility of the supplied gate evidence" "$review_prompt_verified"
check_contains "review prompt: implausible evidence finding" \
  "report implausible, zero-count, truncated or mismatched evidence as a finding" "$review_prompt_verified"
check_not_contains "review prompt: verified omits no-evidence wording" \
  "No verified passing runtime acceptance gate evidence" "$review_prompt_verified"
review_prompt_missing="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; review_prompt_for "gate-change" "/p" "sha-abc" "reviews/sha-abc-independent.json" "reviews/sha-abc-independent.md"' _ "$ROOT")"
check_contains "review prompt: missing evidence names sha" \
  "No verified passing runtime acceptance gate evidence exists for reviewed SHA sha-abc." "$review_prompt_missing"
check_contains "review prompt: missing evidence asks for finding" \
  "Report the missing verified gate evidence as a finding" "$review_prompt_missing"
check_contains "review prompt: missing evidence forbids full suite" \
  "Do not rerun the full configured acceptance suite" "$review_prompt_missing"
check_contains "review prompt: missing evidence carries plausibility scope" \
  "Assess the plausibility of the supplied gate evidence" "$review_prompt_missing"
check_not_contains "review prompt: missing omits verified evidence" \
  "Verified runtime acceptance gate evidence for this commit" "$review_prompt_missing"
stale_evidence_json='{"result":"pass","count":7,"command":"npm test","log":"/tmp/gate.log","failed":0,"tested_sha":"sha-old","tested_at":"2026-12-22T12:00:00+0000","change":"gate-change"}'
review_prompt_stale="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; review_prompt_for "gate-change" "/p" "sha-abc" "reviews/sha-abc-independent.json" "reviews/sha-abc-independent.md" "$2"' _ "$ROOT" "$stale_evidence_json")"
check_contains "review prompt: stale evidence falls back to no-evidence" \
  "No verified passing runtime acceptance gate evidence exists for reviewed SHA sha-abc." "$review_prompt_stale"
check_not_contains "review prompt: stale omits verified evidence" "Reviewed SHA: sha-old" "$review_prompt_stale"
P_PCF="$TMP/proj-prompt-cleanup"
make_project "$P_PCF" "" $'[roles]\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PCF/boss.toml"
seed_change "$P_PCF" "pcf"
git -C "$P_PCF" add openspec/changes/pcf
git -C "$P_PCF" commit -qm "seed pcf"
err="$(HERDR_STUB_PROMPT_ERROR=agent_prompt_stalled HERDR_STUB_PROMPT_ERROR_FILE="$P_PCF/partial.txt" \
  BOSS_AGENT_PROMPT_GRACE_MS=50 run_boss_fail dispatch pcf --project "$P_PCF" --runner opencode 2>&1)"; rc=$?
check_eq "prompt failure: dispatch exits nonzero" "1" "$rc"
check_contains "prompt failure: error token" "prompt_failed" "$err"
check_eq "prompt failure: baseline finished" "null" "$(jq -r '.active.turn_baseline // "null"' "$P_PCF/.boss/state.json")"
check_contains "prompt failure: worker edit owned" "partial.txt" "$(jq -r '.active.owned_paths // [] | join(",")' "$P_PCF/.boss/state.json")"
out="$(run_boss run --project "$P_PCF" --once --json)"
check_eq "prompt failure: resume finishes change" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "prompt failure: resume archived change" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"

# 18. Optional [limits] project config, validation, environment overrides and
# resolved reporting.
new_stub_state limits-config
P_LIM="$TMP/proj-limits"
make_project "$P_LIM"
out="$(run_boss config-json --project "$P_LIM")"
check_eq "limits config: default apply fix rounds" "3" "$(printf '%s' "$out" | jq -r '.limits.max_apply_fix_rounds')"
check_eq "limits config: default review rounds" "10" "$(printf '%s' "$out" | jq -r '.limits.max_review_rounds')"
P_LIM2="$TMP/proj-limits-values"
make_project "$P_LIM2" $'[limits]\nmax_apply_fix_rounds = 6\nmax_review_rounds = 20'
out="$(run_boss config-json --project "$P_LIM2")"
check_eq "limits config: project apply fix rounds" "6" "$(printf '%s' "$out" | jq -r '.limits.max_apply_fix_rounds')"
check_eq "limits config: project review rounds" "20" "$(printf '%s' "$out" | jq -r '.limits.max_review_rounds')"
out="$(BOSS_MAX_APPLY_FIX_ROUNDS=7 BOSS_MAX_REVIEW_ROUNDS=9 run_boss config-json --project "$P_LIM2")"
check_eq "limits config: env override apply fix rounds" "7" "$(printf '%s' "$out" | jq -r '.limits.max_apply_fix_rounds')"
check_eq "limits config: env override review rounds" "9" "$(printf '%s' "$out" | jq -r '.limits.max_review_rounds')"
P_INIT="$TMP/proj-limits-init"
mkdir -p "$P_INIT/openspec"
run_boss init --project "$P_INIT" >/dev/null 2>&1
check_contains "limits init: template has limits comment" "# max_review_rounds = 10" "$(cat "$P_INIT/boss.toml")"
P_BADLIM="$TMP/proj-limits-bad"
make_project "$P_BADLIM"
for lim_case in \
  $'max_apply_fix_rounds = 0' \
  $'max_review_rounds = "5"' \
  $'max_review_rounds = 1.5' \
  $'unknown_limit = 2'; do
  cat >"$P_BADLIM/boss.toml" <<EOF
[roles]
apply = "opencode"
[runners.opencode]
kind = "opencode"
model = "deepseek/deepseek-flash"
[limits]
$lim_case
EOF
  err="$(run_boss_fail config-json --project "$P_BADLIM")"; rc=$?
  check_eq "limits config: invalid $(printf '%s' "$lim_case" | tr ' ' '_') rejected" "1" "$rc"
  check_contains "limits config: invalid $(printf '%s' "$lim_case" | tr ' ' '_') token" "invalid_limits_config" "$err"
done
cat >"$P_BADLIM/boss.toml" <<'EOF'
[roles]
apply = "x"
[runners.x]
kind = "codex"
limits = "bad"
EOF
# limits as a runner field is still an unknown runner-related table? Use a
# top-level non-table limits value instead.
cat >"$P_BADLIM/boss.toml" <<'EOF'
limits = "bad"
[roles]
apply = "x"
[runners.x]
kind = "codex"
EOF
err="$(run_boss_fail config-json --project "$P_BADLIM")"; rc=$?
check_eq "limits config: non-table rejected" "1" "$rc"
check_contains "limits config: non-table token" "invalid_limits_config" "$err"
err="$(BOSS_MAX_APPLY_FIX_ROUNDS=0 run_boss_fail config-json --project "$P_LIM2")"; rc=$?
check_eq "limits config: invalid env rejected" "1" "$rc"
check_contains "limits config: invalid env token" "invalid_limits_config" "$err"
lim_doc="$(run_boss doctor --project "$P_LIM2" --json)"
check_eq "limits doctor: ok" "ok" "$(printf '%s' "$lim_doc" | jq -r '.checks[] | select(.id=="limits") | .status')"
check_contains "limits doctor: names values" "max_apply_fix_rounds=6; max_review_rounds=20" "$(printf '%s' "$lim_doc" | jq -r '.checks[] | select(.id=="limits") | .hint')"
lim_status="$(run_boss status --project "$P_LIM2" --json)"
check_eq "limits status: effective apply" "6" "$(printf '%s' "$lim_status" | jq -r '.limits.max_apply_fix_rounds')"
check_eq "limits status: effective review" "20" "$(printf '%s' "$lim_status" | jq -r '.limits.max_review_rounds')"
check_eq "limits status: budget apply" "0/6" "$(printf '%s' "$lim_status" | jq -r '"\(.budgets.apply_fix_rounds)/\(.budgets.max_apply_fix_rounds)"')"
lim_text="$(run_boss status --project "$P_LIM2")"
check_contains "limits status text: limits line" "limits: max_apply_fix_rounds=6 max_review_rounds=20" "$lim_text"
check_contains "limits status text: budget line" "budget window: test-fix 0/6, review 0/20" "$lim_text"

# Ten simulated stuck rounds over a ladder of three steps (effort first): two
# normal rounds, a raise, a pause of rounds_per_step, a handover, a pause, and
# the question at the end of the ladder.
LADDER_RL='[{"runner":"a","effort":"high"},{"runner":"a","effort":"max"},{"runner":"b","effort":"high"}]'
rl_step=0; rl_from=0; rl_seq=""
for rl_round in 1 2 3 4 5 6 7 8 9 10; do
  rl_j="stuck"; [ "$rl_round" -lt 3 ] && rl_j="normal"
  rl_d="$(jq -nc --argjson l "$LADDER_RL" --argjson s "$rl_step" --argjson f "$rl_from" --argjson r "$rl_round" --arg j "$rl_j" \
    '{ladder: $l, step: $s, step_round: $f, round: $r, judgement: $j, rounds_per_step: 2, max_review_rounds: 10}' |
    python3 "$ROOT/runtime/lib/boss_escalation.py" decide)"
  rl_a="$(printf '%s' "$rl_d" | jq -r '.action')"
  rl_seq="$rl_seq$rl_round:$rl_a "
  case "$rl_a" in raise|handover) rl_step="$(printf '%s' "$rl_d" | jq -r '.to_step')"; rl_from="$rl_round" ;; ask) break ;; esac
done
check_eq "ten rounds: the sequence of the ladder" "1:continue 2:continue 3:raise 4:continue 5:handover 6:continue 7:ask " "$rl_seq"
check_eq "ten rounds: the round limit asks even when progressing" "round_limit" \
  "$(jq -nc --argjson l "$LADDER_RL" '{ladder: $l, step: 1, step_round: 9, round: 10, judgement: "progressing", rounds_per_step: 2, max_review_rounds: 10}' | python3 "$ROOT/runtime/lib/boss_escalation.py" decide | jq -r '.why')"

# The gate finds a script that a shell runs, without an execute bit.
CMDROOT="$TMP/cmd-available"
mkdir -p "$CMDROOT/scripts"
printf 'echo "1 passed"\n' >"$CMDROOT/check.sh"
printf 'echo "1 passed"\n' >"$CMDROOT/scripts/check.sh"
chmod 644 "$CMDROOT/check.sh" "$CMDROOT/scripts/check.sh"
cmd_available() {
  bash -c '. "$1/runtime/bin/boss-lib.sh"; test_command_available "$2" "$3" && echo yes || echo no' _ "$ROOT" "$CMDROOT" "$1" 2>/dev/null
}
for c in "bash check.sh" "bash scripts/check.sh --fast" "nice -n 5 bash -e check.sh" "sh $CMDROOT/check.sh" "bash -lc 'echo ok'"; do
  check_eq "test command available: $c" "yes" "$(cmd_available "$c")"
done
for c in "bash missing.sh" "bash scripts/missing.sh" "bash" "check.sh" "scripts/check.sh"; do
  check_eq "test command missing: $c" "no" "$(cmd_available "$c")"
done

finish_case
