#!/usr/bin/env bash
# Regression case: docs-contracts
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 29. Skill, docs and release metadata contracts.
skill_op="$(cat "$ROOT/boss/SKILL.md")"
check_contains "or skill: section" "## Operator requests" "$skill_op"
check_contains "or skill: pending request" "pending operator request" "$skill_op"
check_contains "or skill: stop kind" "stop kind" "$skill_op"
check_contains "or skill: reason" "reason" "$skill_op"
check_contains "or skill: tailored choices" "all tailored choices" "$skill_op"
check_contains "or skill: answer command" "boss answer <id> <choice>" "$skill_op"
check_contains "or skill: resume command" "boss resume" "$skill_op"
check_contains "or skill: wait for operator" "Wait for the operator's own decision" "$skill_op"
check_contains "or skill: never answer" "Never answer" "$skill_op"
check_contains "or skill: never modify limits" "Never modify \`[limits]\`" "$skill_op"
check_contains "or skill: continue-extra" "continue-extra" "$skill_op"
check_contains "or skill: current window" "only for the current window" "$skill_op"
check_not_contains "or skill: no automatic answer instruction" "automatically answer" "$skill_op"
check_not_contains "or skill: no automatic resume instruction" "automatically resume the paused loop" "$skill_op"
check_not_contains "or skill: no config edit instruction" "edit \`[limits]\` in \`boss.toml\` to unblock" "$skill_op"
readme_op="$(cat "$ROOT/README.md")"
check_contains "or docs: README request command" "boss request [--project <path>] [--json]" "$readme_op"
check_contains "or docs: README answer command" "boss answer <id> <choice> [--extra-rounds <n>]" "$readme_op"
check_contains "or docs: README pending_request" "pending_request" "$readme_op"
check_contains "or docs: README budget_overrides" "budget_overrides" "$readme_op"
check_contains "or docs: README continue-extra" "continue-extra" "$readme_op"
check_contains "or docs: README current window only" "only for the current window" "$readme_op"
check_contains "or docs: README request lifecycle" "pending_operator_request" "$readme_op"
check_contains "or docs: README stop cancels" "cancels an open request" "$readme_op"
check_contains "or docs: README runtime file" "boss-request.sh" "$readme_op"
changelog_op="$(cat "$ROOT/CHANGELOG.md")"
check_contains "or changelog: release heading" "## 2.3.0" "$changelog_op"
check_contains "or changelog: operator requests" "operator request" "$changelog_op"
check_contains "or changelog: continue-extra" "continue-extra" "$changelog_op"
check_contains "or changelog: budget_overrides" "budget_overrides" "$changelog_op"
check_contains "or changelog: version" "\`BOSS_VERSION\` is \`2.3.0\`" "$changelog_op"


# 35. Supervisor skill/docs/wrapper/installer contracts.
skill_sup="$(cat "$ROOT/boss/SKILL.md")"
check_contains "queue skill: natural-language entry" "Nutze den Boss-Skill und arbeite die Queue ab" "$skill_sup"
check_contains "queue skill: direct queue command" 'boss queue run --json' "$skill_sup"
check_contains "queue skill: reports status tab" "Herdr status tab" "$skill_sup"
check_contains "queue wrapper: reports existing run or tab error" "actual run state" "$(cat "$ROOT/commands/opencode/boss-queue.md")"
check_contains "sup skill: foreground command" "boss supervise --project <path>" "$skill_sup"
check_contains "chat skill: start entry point" "Run \`boss start\` once" "$skill_sup"
check_contains "chat skill: attach" "boss attach" "$skill_sup"
check_contains "chat skill: background wait" "run \`boss inbox --wait\` as a background" "$skill_sup"
check_contains "chat skill: never blocks the chat" "Never wait in the foreground" "$skill_sup"
check_contains "chat skill: own decision with reason" "--source chat-boss --reason <why>" "$skill_sup"
check_contains "chat skill: irreversible stays with the operator" "always ask the operator" "$skill_sup"
check_contains "chat skill: own changes first" "Queued changes always run before changes derived" "$skill_sup"
for chat_cmd in start attach inbox ask summary; do
  check_contains "chat docs: README $chat_cmd command" "
boss $chat_cmd " "$(cat "$ROOT/README.md")"
  check_eq "chat wrapper: $chat_cmd" "present" \
    "$([ -f "$ROOT/commands/opencode/boss-$chat_cmd.md" ] && [ -f "$ROOT/commands/claude/boss/$chat_cmd.md" ] && echo present || echo absent)"
done
for chat_key in unanswered deadline_min technical_decisions; do
  check_contains "chat docs: README $chat_key" "| \`$chat_key\` |" "$(cat "$ROOT/README.md")"
done
for doc in README.md boss/SKILL.md; do
  check_not_contains "chat docs: $doc has no boss agent command" "boss agent handle" "$(cat "$ROOT/$doc")"
  check_not_contains "chat docs: $doc has no agent policy" "agent_policy" "$(cat "$ROOT/$doc")"
done
check_contains "sup skill: persistent Herdr tab" "persistent Herdr tab" "$skill_sup"
check_contains "sup skill: automatic answer continuation" "automatically" "$skill_sup"
check_contains "sup skill: stop both" "boss stop" "$skill_sup"
check_contains "sup skill: dispatch boundary" "one-shot manual" "$skill_sup"
readme_sup="$(cat "$ROOT/README.md")"
check_contains "sup docs: README supervise command" "boss supervise [--project <path>]" "$readme_sup"
check_contains "sup docs: README auto resume" "without a manual \`boss resume\`" "$readme_sup"
check_contains "sup docs: README supervisor state" ".boss/supervisor.json" "$readme_sup"
check_contains "sup docs: README boss-supervisor.sh" "boss-supervisor.sh" "$readme_sup"
check_contains "sup docs: README manual dispatch" "one-shot manual" "$readme_sup"
changelog_sup="$(cat "$ROOT/CHANGELOG.md")"
check_contains "sup changelog: 2.4.0 heading" "## 2.4.0" "$changelog_sup"
check_contains "sup changelog: supervisor" "boss supervise" "$changelog_sup"
check_contains "sup changelog: version" "\`BOSS_VERSION\` is \`2.4.0\`" "$changelog_sup"
check_eq "sup wrapper: opencode supervise" "present" "$([ -f "$ROOT/commands/opencode/boss-supervise.md" ] && echo present || echo absent)"
check_eq "sup wrapper: claude supervise" "present" "$([ -f "$ROOT/commands/claude/boss/supervise.md" ] && echo present || echo absent)"
check_contains "sup installer: includes supervisor module" "boss-supervisor.sh" "$(cat "$ROOT/install.sh")"

# 36. Gate evidence and reviewer scope contracts.
skill_gate="$(cat "$ROOT/boss/SKILL.md")"
check_contains "gate skill: single full suite per tested commit" \
  "single full acceptance-suite run" "$skill_gate"
check_contains "gate skill: runtime owns gate" \
  "runtime gate is the" "$skill_gate"
check_contains "gate skill: reviewer consumes gate evidence" \
  "the reviewer consumes that evidence plus" "$skill_gate"
check_contains "gate skill: reviewer targeted checks and mutations" \
  "targeted checks and mutations" "$skill_gate"
check_contains "gate skill: project instructions do not override" \
  "do not override this runtime gate boundary" "$skill_gate"
check_contains "gate skill: workers or reviewers addressed" \
  "from a worker or reviewer" "$skill_gate"
check_contains "gate skill: tested_sha binding" "tested_sha" "$skill_gate"
check_contains "gate skill: missing evidence finding" \
  "a finding instead of rerunning the full suite" "$skill_gate"
check_contains "gate skill: evidence plausibility" \
  "assesses the plausibility of the supplied gate evidence" "$skill_gate"
readme_gate="$(cat "$ROOT/README.md")"
check_contains "gate docs: single full suite per tested commit" \
  "single full acceptance-suite run" "$readme_gate"
check_contains "gate docs: tested_sha binding" "tested_sha" "$readme_gate"
check_contains "gate docs: active mirror" "active.last_test" "$readme_gate"
check_contains "gate docs: verified gate evidence" "verified gate evidence" "$readme_gate"
check_contains "gate docs: reviewer does not rerun" "instead of rerunning the" "$readme_gate"
check_contains "gate docs: project AGENTS override" "AGENTS.md" "$readme_gate"
check_contains "gate docs: targeted diagnostics and mutations" \
  "diagnostics, mutations and typecheck/lint/build" "$readme_gate"
check_contains "gate docs: missing evidence becomes finding" \
  "report that as a finding" "$readme_gate"
check_contains "gate docs: evidence plausibility" \
  "evidence plausibility" "$readme_gate"
check_contains "gate docs: workers or reviewers addressed" \
  "from workers or reviewers" "$readme_gate"
changelog_gate="$(cat "$ROOT/CHANGELOG.md")"
check_contains "gate changelog: 2.14.0 heading" "## 2.14.0" "$changelog_gate"
check_contains "gate changelog: tested_sha" "tested_sha" "$changelog_gate"
check_contains "gate changelog: review prompt scope" "full configured acceptance suite" "$changelog_gate"
check_contains "gate changelog: version" "\`BOSS_VERSION\` is \`2.14.0\`" "$changelog_gate"
check_contains "gate changelog: 2.13.0 heading retained" "## 2.13.0" "$changelog_gate"

# 37. Engine-specific OpenCode OpenSpec skill documentation contracts.
plan_profile="$(cat "$ROOT/config/opencode/agents/boss-plan.md")"
apply_profile="$(cat "$ROOT/config/opencode/agents/boss-apply.md")"
check_contains "oc profile plan: explore spelling" "/openspec-explore" "$plan_profile"
check_contains "oc profile plan: propose spelling" "/openspec-propose" "$plan_profile"
check_not_contains "oc profile plan: no legacy opsx" "/opsx-" "$plan_profile"
check_contains "oc profile apply: apply spelling" "/openspec-apply-change" "$apply_profile"
check_not_contains "oc profile apply: no legacy opsx" "/opsx-" "$apply_profile"
skill_oc="$(cat "$ROOT/boss/SKILL.md")"
check_contains "oc skill: table row uses installed skills" \
  '| OpenCode | `/openspec-explore` | `/openspec-propose` | `/openspec-apply-change {change}` |' "$skill_oc"
check_not_contains "oc skill: no legacy opsx-explore" '/opsx-explore' "$skill_oc"
check_not_contains "oc skill: no legacy opsx-apply" '/opsx-apply' "$skill_oc"
readme_oc="$(cat "$ROOT/README.md")"
check_contains "oc docs: README table row uses installed skills" \
  '| OpenCode | `/openspec-explore` | `/openspec-propose` | `/openspec-apply-change {change}` |' "$readme_oc"
check_not_contains "oc docs: README no legacy OpenCode row" '| OpenCode | `/opsx-' "$readme_oc"
check_contains "oc docs: README runner example uses installed apply skill" \
  'apply = "/openspec-apply-change {change}"' "$readme_oc"
check_not_contains "oc docs: README no legacy OpenCode apply example" \
  '/opsx-apply {change}' "$readme_oc"
check_contains "oc docs: README doctor mentions OpenCode template warning" \
  "OpenCode template that does not mention" "$readme_oc"
check_contains "oc docs: README doctor warning is read-only" "read-only warning" "$readme_oc"

# 38. Planning in two turns, goal and derived changes, work alongside the operator.
skill_plan="$(cat "$ROOT/boss/SKILL.md")"; readme_plan="$(cat "$ROOT/README.md")"; plan_agent="$(cat "$ROOT/config/opencode/agents/boss-plan.md")"
check_contains "plan skill: derive section" "## Derive changes from the goal" "$skill_plan"
check_contains "plan skill: queue with origin and scope" 'boss queue add <change> --origin derived --scope' "$skill_plan"
check_contains "plan skill: no approval step" "without asking for approval" "$skill_plan"
check_contains "plan skill: an idea outside the goal is only suggested" "never queued" "$skill_plan"
check_contains "plan skill: goal reached" 'boss goal reached --reason' "$skill_plan"
check_contains "plan skill: planning questions section" "## Planning questions" "$skill_plan"
check_contains "plan skill: answers from goal and specs, the rest in one round" "pass the remaining" "$skill_plan"
check_contains "plan skill: derive message" '`derive_changes`' "$skill_plan"
check_contains "plan skill: held back message" '`plan_incomplete`' "$skill_plan"
check_contains "plan skill: two turns" '`/openspec-propose`' "$skill_plan"
check_contains "plan skill: proof of the skills" "unverifiable" "$skill_plan"
check_contains "plan skill: plan_ahead setting" "plan_ahead" "$skill_plan"
check_contains "plan docs: README planning section" "### Planning" "$readme_plan"
check_contains "plan docs: README explore statement" 'Nothing is open.' "$readme_plan"
check_contains "plan docs: README plan_ahead" "plan_ahead = true" "$readme_plan"
check_contains "plan docs: README goal section" "### Goal and derived changes" "$readme_plan"
check_contains "plan docs: README queue origin" "--origin operator|derived" "$readme_plan"
check_contains "plan docs: README goal reached" "boss goal [show|set <text>|reached --reason <text>]" "$readme_plan"
check_not_contains "plan docs: README no goal-derived name" "goal-derived change starts" "$readme_plan"
check_contains "plan agent: two turns" "two turns of one session" "$plan_agent"
check_contains "plan agent: explore first" "/openspec-explore <change>" "$plan_agent"
check_contains "plan agent: propose second" "/openspec-propose <change>" "$plan_agent"
check_contains "plan agent: nothing is open" "Nothing is open." "$plan_agent"
check_not_contains "plan agent: no legacy opsx" "/opsx-" "$plan_agent"

# Effort-first escalation: the skill grades and explains escalations.
skill_esc="$(cat "$ROOT/boss/SKILL.md")"; readme_esc="$(cat "$ROOT/README.md")"
check_contains "docs: skill grading criteria size" "size: few files and one clear step is \`simple\`" "$skill_esc"
check_contains "docs: skill grading criteria risk" "risk: concurrency, data migration, security" "$skill_esc"
check_contains "docs: skill grading criteria unclear parts" "unclear parts:" "$skill_esc"
check_contains "docs: skill grading criteria areas" "affected areas:" "$skill_esc"
check_contains "docs: skill names the grade command" "boss grade <change> simple|hard --reason <why>" "$skill_esc"
check_contains "docs: skill raises effort before a new session" "recommend a new session or another model while a higher effort is available" "$(printf '%s' "$skill_esc" | tr '\n' ' ' | sed 's/  */ /g')"
check_contains "docs: skill keeps the session before a new one" "more effort in the same worker session" "$(printf '%s' "$skill_esc" | tr '\n' ' ' | sed 's/  */ /g')"
check_contains "docs: skill tells the operator about a raise" "Tell the operator briefly about each raise" "$skill_esc"
check_contains "docs: skill overrule command" "boss escalation overrule --reason <why>" "$skill_esc"
check_contains "docs: readme levels" "### Levels, grading and escalation" "$readme_esc"
check_contains "docs: readme never uses /effort" "\`/effort\` and \`/model\` are never used" "$readme_esc"
check_contains "docs: readme default review rounds" "| \`max_review_rounds\` | \`10\` |" "$readme_esc"

# 40. Machine limits are documented for the operator and the chat session.
check_contains "machine docs: README section" "## Machine limits and slots" "$(cat "$ROOT/README.md")"
check_contains "machine docs: README command" "boss machine set <workers|changes_per_project|test_runs> <n>" "$(cat "$ROOT/README.md")"
check_contains "machine docs: README defaults" "| \`workers\` | worker turns running at the same time, all projects together | 2 | 4 |" "$(cat "$ROOT/README.md")"
check_contains "machine docs: README machine file" ".config/openspec-boss/machine.toml" "$(cat "$ROOT/README.md")"
check_contains "machine docs: README lowering" "Lowering it never stops running" "$(cat "$ROOT/README.md")"
check_contains "machine docs: README turn only" "during one turn only" "$(cat "$ROOT/README.md")"
check_contains "machine docs: skill command" "boss machine set <limit> <n>" "$(cat "$ROOT/boss/SKILL.md")"
check_contains "machine docs: skill defaults" "2 workers, 1 change per project and 1 test run" "$(cat "$ROOT/boss/SKILL.md")"
check_contains "machine docs: skill wait is no standstill" "waiting_slot" "$(cat "$ROOT/boss/SKILL.md")"
check_eq "machine docs: wrapper files" "present" \
  "$([ -f "$ROOT/commands/opencode/boss-machine.md" ] && [ -f "$ROOT/commands/claude/boss/machine.md" ] && echo present || echo absent)"
check_contains "machine docs: wrapper text" "boss machine" "$(cat "$ROOT/commands/opencode/boss-machine.md")"
check_contains "machine docs: installer ships the slot module" "boss_slots.py" "$(cat "$ROOT/install.sh")"
check_contains "machine docs: installer ships the machine module" "boss-machine.sh" "$(cat "$ROOT/install.sh")"
check_contains "merge docs: README merge sequence" "The base tip is part of the commit that was really tested" "$(cat "$ROOT/README.md")"
check_contains "merge docs: README conflicts go to the worker" "\`merge_conflict\` request names the files" "$(cat "$ROOT/README.md")"
check_contains "merge docs: README areas file" ".boss/areas.json" "$(cat "$ROOT/README.md")"
check_contains "merge docs: README areas command" "boss areas <change> [--path <p>]..." "$(cat "$ROOT/README.md")"
check_contains "merge docs: skill" "boss areas <change>" "$(cat "$ROOT/boss/SKILL.md")"
check_eq "areas docs: command wrappers" "present" "$([ -f "$ROOT/commands/opencode/boss-areas.md" ] && [ -f "$ROOT/commands/claude/boss/areas.md" ] && echo present || echo absent)"
check_contains "areas docs: installer ships the areas module and its helper" "boss-areas.sh" "$(cat "$ROOT/install.sh")"
check_contains "areas docs: installer ships boss_areas.py" "boss_areas.py" "$(cat "$ROOT/install.sh")"
check_not_contains "merge docs: no stop for a moved base is promised" "Merging a moved base is not available yet" "$(cat "$ROOT/README.md")"
check_contains "machine docs: CI compiles the slot module" "runtime/lib/boss_slots.py" "$(cat "$ROOT/.github/workflows/ci.yml")"
check_contains "machine docs: usage" "boss machine set" "$(run_boss_fail --help 2>&1 || true)"

finish_case
