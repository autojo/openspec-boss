#!/usr/bin/env bash
# Regression case: surfaces-archive
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 12. Two changes through archive and continuation, stop after two.
new_stub_state two
P_TWO="$TMP/proj-two"
make_project "$P_TWO"
printf -- '- [ ] two-a — pending\n- [ ] two-b — pending\n' >"$P_TWO/openspec/queue.md"
out="$(run_boss run --project "$P_TWO" --json)"
check_eq "two: both archived" "2" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "two: outcome no_next_change" "no_next_change" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "two: archived both dirs" "2" "$(ls -d "$P_TWO"/openspec/changes/archive/*-two-* 2>/dev/null | wc -l | tr -d ' ')"
check_eq "two: base branch restored" "master" "$(git -C "$P_TWO" branch --show-current)"
check_eq "two: queue done" "2" "$(grep -c '^- \[x\]' "$P_TWO/openspec/queue.md" || true)"
check_eq "two: journal mentions both" "2" "$(grep -c 'archived change two-' "$P_TWO/.boss/journal.md" || true)"
check_eq "two: state idle" "idle" "$(jq -r '.status' "$P_TWO/.boss/state.json")"
check_eq "two: normal transitions create no request" "null" "$(jq -r '.pending_request // "null"' "$P_TWO/.boss/state.json")"
check_eq "two: normal transitions request journal absent" "0" "$(grep -c 'operator request ' "$P_TWO/.boss/journal.md" || true)"

# 13. Removed surfaces, single skill, specs and wrappers.
err="$(run_boss_fail mission status x 2>&1)"
check_contains "removed: mission command" "command_removed" "$err"
for cmd in mission job finish park retarget retrigger interrupt reconcile wait recover claim; do
  err="$(run_boss_fail "$cmd" x 2>&1)"
  check_contains "removed $cmd fails cleanly" "command_removed" "$err"
done
check_eq "removed: boss-mission file" "absent" "$([ -e "$ROOT/runtime/bin/boss-mission.sh" ] && echo present || echo absent)"
check_eq "removed: boss-jobs file" "absent" "$([ -e "$ROOT/runtime/bin/boss-jobs.sh" ] && echo present || echo absent)"
check_eq "removed: boss-waiter file" "absent" "$([ -e "$ROOT/runtime/bin/boss-waiter" ] && echo present || echo absent)"
check_eq "skill: only boss" "present" "$([ -d "$ROOT/boss" ] && [ ! -e "$ROOT/vision" ] && echo present || echo absent)"
check_eq "skill: vision absent" "absent" "$([ -e "$ROOT/vision/SKILL.md" ] && echo present || echo absent)"
skill_text="$(cat "$ROOT/boss/SKILL.md")"
check_not_contains "skill: no shared run markers" "shared:run:begin" "$skill_text"
check_not_contains "skill: no second skill reference" "vision/SKILL.md" "$skill_text"
check_contains "skill: goal and queue" "openspec/goal.md" "$skill_text"
check_contains "skill: stop and recovery" "boss stop" "$skill_text"
check_contains "skill: evidence rule" "zero executed tests" "$skill_text"
check_contains "skill: reporting rule" "Separate measured proof from inference" "$skill_text"
check_contains "skill: native workers" "--kind codex" "$skill_text"
check_contains "skill: unverifiable" "unverifiable" "$skill_text"
check_contains "skill: codex explore spelling" '$openspec-explore' "$skill_text"
check_contains "skill: codex propose spelling" '$openspec-propose' "$skill_text"
check_contains "skill: claude explore spelling" '/openspec-explore' "$skill_text"
check_contains "skill: claude propose spelling" '/openspec-propose' "$skill_text"
check_contains "skill: claude apply spelling" '/openspec-apply-change {change}' "$skill_text"
check_not_contains "skill: no claude legacy apply" '/opsx:apply' "$skill_text"
check_contains "skill: codex quota billing" 'billing = "quota"' "$skill_text"
check_contains "docs: README codex spellings" '$openspec-explore' "$(cat "$ROOT/README.md")"
check_contains "docs: README claude apply spelling" '/openspec-apply-change {change}' "$(cat "$ROOT/README.md")"
check_not_contains "docs: README no claude legacy apply" '/opsx:apply' "$(cat "$ROOT/README.md")"
check_contains "docs: CHANGELOG codex parity" "Codex engine spellings" "$(cat "$ROOT/CHANGELOG.md")"
boss_version="$(sed -n 's/^BOSS_VERSION="\([^"]*\)"$/\1/p' "$ROOT/runtime/bin/boss-lib.sh")"
skill_version="$(sed -n 's/^  version: "\([^"]*\)"$/\1/p' "$ROOT/boss/SKILL.md" | head -n 1)"
check_eq "skill: BOSS_VERSION parsed" "true" "$([ -n "$boss_version" ] && echo true || echo false)"
check_eq "skill: metadata version parsed" "true" "$([ -n "$skill_version" ] && echo true || echo false)"
check_eq "skill: metadata version matches BOSS_VERSION" "$boss_version" "$skill_version"
check_contains "skill: metadata version in CHANGELOG" "## $boss_version" "$(cat "$ROOT/CHANGELOG.md")"
help_text="$(run_boss --help 2>&1)"
for documented in run stop resume status request answer queue journal doctor test review start attach inbox ask summary; do
  check_contains "skill/help: $documented documented" "boss $documented" "$help_text"
done
if [ -d "$ROOT/openspec/changes/boss-autonomous-loop" ]; then
# Archive compatibility: main specs stay at their pre-change state until the
# change is archived, and the deltas apply cleanly (real archive check when the
# CLI is present; structural delta check always).
arch_out="$(archive_delta_check 2>&1)"; arc=$?
check_eq "archive compat: delta check passes" "0" "$arc"
check_contains "archive compat: delta check message" "delta specs apply cleanly" "$arch_out"
check_contains "archive compat: retire_capabilities declared" "retire_capabilities: true" "$(cat "$ROOT/openspec/changes/boss-autonomous-loop/.openspec.yaml")"
check_eq "archive compat: pre-archive acp spec present" "present" "$([ -f "$ROOT/openspec/specs/acp-runner/spec.md" ] && echo present || echo absent)"
check_eq "archive compat: pre-archive new loop spec absent" "absent" "$([ -e "$ROOT/openspec/specs/boss-autonomous-loop" ] && echo present || echo absent)"
codex_delta="$(cat "$ROOT/openspec/changes/boss-autonomous-loop/specs/codex-native-runner/spec.md")"
check_contains "archive compat: codex delta adds metadata requirement" "### Requirement: Codex model pinning and metadata" "$codex_delta"
check_contains "archive compat: codex delta adds doctor requirement" "### Requirement: Codex doctor diagnostics" "$codex_delta"
check_not_contains "archive compat: codex delta removes stale policy scenario" "Policy reports bypass boundary" "$codex_delta"
if [ -n "$REAL_OPENSPEC" ]; then
  validation="$("$REAL_OPENSPEC" validate --all --strict 2>&1)"
  check_eq "specs: openspec validate --all --strict" "0" "$?"
  check_contains "specs: validate passes" "0 failed" "$validation"
  ARCH_TMP="$TMP/archive-check-copy"
  rm -rf "$ARCH_TMP"
  mkdir -p "$ARCH_TMP"
  cp -r "$ROOT/openspec" "$ARCH_TMP/openspec"
  archive_out="$(cd "$ARCH_TMP" && "$REAL_OPENSPEC" archive boss-autonomous-loop --yes --json 2>&1)"; arc=$?
  check_eq "archive dry-run: succeeds" "0" "$arc"
  check_eq "archive dry-run: archived change named" "boss-autonomous-loop" "$(printf '%s' "$archive_out" | jq -r '.archive.change // empty' 2>/dev/null || true)"
  specs_after="$(ls "$ARCH_TMP/openspec/specs" | sort | tr '\n' ' ' | sed 's/ $//')"
  check_eq "archive dry-run: final spec set" "boss-autonomous-loop boss-project-config boss-skill codex-native-runner" "$specs_after"
  skill_purpose="$(awk '/^## Purpose/{flag=1;next}/^## /{flag=0}flag' "$ARCH_TMP/openspec/specs/boss-skill/spec.md")"
  check_contains "archive dry-run: boss-skill purpose updated" "single self-contained" "$skill_purpose"
  check_not_contains "archive dry-run: boss-skill purpose no missions" "missions" "$skill_purpose"
  check_not_contains "archive dry-run: boss-skill purpose no vision" "vision" "$skill_purpose"
  check_not_contains "archive dry-run: boss-skill purpose no shared run" "shared run" "$skill_purpose"
  codex_after="$(cat "$ARCH_TMP/openspec/specs/codex-native-runner/spec.md")"
  check_contains "archive dry-run: codex metadata req present" "### Requirement: Codex model pinning and metadata" "$codex_after"
  check_contains "archive dry-run: codex doctor req present" "### Requirement: Codex doctor diagnostics" "$codex_after"
  check_not_contains "archive dry-run: no provider gate scenario" "Provider gate applies" "$codex_after"
  check_not_contains "archive dry-run: no policy_check scenario" "policy_check" "$codex_after"
  check_not_contains "archive dry-run: no metered refusal scenario" "Metered native Codex refused" "$codex_after"
  check_not_contains "archive dry-run: no shared block scenario" "Shared block stays identical" "$codex_after"
  check_eq "archive dry-run: change archived on disk" "1" "$(ls -d "$ARCH_TMP"/openspec/changes/archive/*-boss-autonomous-loop 2>/dev/null | wc -l | tr -d ' ')"
else
  # Even without the openspec CLI, assert the delta shape that archive will
  # apply: removed target requirements exist today, added requirements do not,
  # and the retired capabilities are declared.
  check_eq "archive compat: structural check without CLI" "0" "$arc"
fi
fi

finish_case
