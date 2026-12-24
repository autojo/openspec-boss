#!/usr/bin/env bash
# Regression case: planning -- the explore and the propose turn, questions
# between them, proof that the skills ran, validation, goal and queue, the
# operator's own changes and planning ahead.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"
install_chat_stubs
export BOSS_CHAT_POLL_MS=100 BOSS_CHAT_NOTIFY_AFTER_S=0 BOSS_SUPERVISOR_POLL_MS=100
TURN="$ROOT/runtime/lib/boss_turn.py"
SAMPLES="$ROOT/tests/samples"

# Workers ask through the runtime under test: $ASK holds "<needle>|<ask args>"
# lines; each is used once, for the first prompt that contains the needle.
ASK="$TMP/ask"
cat >"$TMP/hook.sh" <<EOS
#!/usr/bin/env bash
export HERDR_ENV=1 HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log"
[ -z "\${OP_WRITE:-}" ] || case "\$1" in *"apply workflow"*) mkdir -p "\$2/openspec/changes/op-change" && echo draft >>"\$2/openspec/changes/op-change/proposal.md" ;; esac
[ -f "$ASK" ] || exit 0
cp "$ASK" "$ASK.now"; : >"$ASK.rest"
while IFS='|' read -r needle args; do
  case "\$1" in
    *"\$needle"*) eval "bash '$ROOT/runtime/bin/boss' ask \$args --project '\$2'" >>"$TMP/ask.out" 2>&1 ;;
    *) printf '%s|%s\n' "\$needle" "\$args" >>"$ASK.rest" ;;
  esac
done <"$ASK.now"
mv "$ASK.rest" "$ASK"
EOS
chmod +x "$TMP/hook.sh"
export HERDR_PROMPT_HOOK="$TMP/hook.sh"

# pl_project <name> [<extra toml>] [<roles>] -- a project with a passing gate.
pl_project() {
  Q="$TMP/$1"; make_project "$Q" "${2:-}" "${3:-}"
  sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$Q/boss.toml"
  new_stub_state "$1"
  export HERDR_PROMPT_TEXT_LOG="$STUB/prompts.log"; : >"$HERDR_PROMPT_TEXT_LOG"
  export HERDR_VALIDATE_COUNT_FILE="$STUB/validate-count"; rm -f "$HERDR_VALIDATE_COUNT_FILE"
  rm -f "$ASK"
}
st() { jq -r "$1" "$Q/.boss/state.json"; }
steps() { grep -E '^(explore|propose|plan-correct|plan-recheck|other|apply)$' "$HERDR_STUB_LOG" | tr '\n' ' ' | sed 's/ $//'; }
messages() { run_boss inbox --all --project "$Q" --json; }
kind_count() { jq --arg k "$1" '[.messages[] | select(.kind == $k)] | length' <<<"$(messages)"; }
qadd() { printf -- '- [ ] %s — pending\n' "$1" >>"$Q/openspec/queue.md"; }

# 1. Proof that a skill ran, from real records of Claude Code, Codex and
# OpenCode (reduced to harmless fields). A mention proves nothing.
proof() { python3 "$TURN" skills "$1" ${3:+--since-ms "$3"} <"$SAMPLES/$2" | python3 "$TURN" skill-proof "$4"; }
for kind_file in "claude claude-skills" "codex codex-skills" "opencode opencode-skills"; do
  kind="${kind_file%% *}"; base="${kind_file##* }"; ext=jsonl; [ "$kind" != opencode ] || ext=json
  check_eq "proof $kind: explore verified" "verified" "$(proof "$kind" "$base-real.$ext" "" openspec-explore)"
  check_eq "proof $kind: propose verified" "verified" "$(proof "$kind" "$base-real.$ext" "" openspec-propose)"
  check_eq "proof $kind: no skill, record readable" "not_run" "$(proof "$kind" "$base-none-real.$ext" "" openspec-explore)"
done
since="$(python3 -c "import calendar,time; print(calendar.timegm(time.strptime('2026-12-24T03:58:40','%Y-%m-%dT%H:%M:%S'))*1000)")"
check_eq "proof claude: only the turn after the prompt counts (explore)" "not_run" "$(proof claude claude-skills-real.jsonl "$since" openspec-explore)"
check_eq "proof claude: only the turn after the prompt counts (propose)" "verified" "$(proof claude claude-skills-real.jsonl "$since" openspec-propose)"
oc_since="$(jq '[.[] | select(.type == "user")] | .[1].time.created' "$SAMPLES/opencode-skills-real.json")"
check_eq "proof opencode: later turn (explore)" "not_run" "$(proof opencode opencode-skills-real.json "$oc_since" openspec-explore)"
check_eq "proof opencode: later turn (propose)" "verified" "$(proof opencode opencode-skills-real.json "$oc_since" openspec-propose)"
# Reasoning that names the skill, a prompt that names it and a skill list prove nothing.
check_eq "proof opencode: reasoning mention is no proof" "not_run" \
  "$(jq -c '[.[] | select(.type != "assistant" or (.content | any(.type == "text")))] | map(if .type == "assistant" then .content |= map(select(.type != "tool")) else . end)' "$SAMPLES/opencode-skills-real.json" |
     python3 "$TURN" skills opencode | python3 "$TURN" skill-proof openspec-explore)"
check_contains "proof claude: the prompt names the skill but it is no proof" "openspec-explore" "$(cat "$SAMPLES/claude-skills-none-real.jsonl")"
check_contains "proof codex: the skill list names the skill but it is no proof" "skills/openspec-explore/SKILL.md" "$(cat "$SAMPLES/codex-skills-none-real.jsonl")"
check_eq "proof: no readable record is unverifiable" "unverifiable" "$(printf '' | python3 "$TURN" skills claude | python3 "$TURN" skill-proof openspec-explore)"
check_eq "proof: an unreadable opencode record is unverifiable" "unverifiable" "$(printf 'null' | python3 "$TURN" skills opencode | python3 "$TURN" skill-proof openspec-explore)"
check_eq "explore result: statement found" "true" "$(printf 'Done thinking.\nNothing is open.' | python3 "$TURN" nothing-open)"
check_eq "explore result: no statement" "false" "$(printf 'I looked around.' | python3 "$TURN" nothing-open)"

# 2. Explore and propose are two turns of one session; the log shows the order.
pl_project proj-seq; qadd c1
out="$(run_boss run --project "$Q" --once --json)"
check_eq "seq: finished" "finished" "$(jq -r .outcome <<<"$out")"
check_eq "seq: explore, then propose, then apply" "explore propose apply" "$(steps)"
check_eq "seq: both skills verified" "verified verified" "$(st '"\(.plan.proof.explore) \(.plan.proof.propose)"')"
check_eq "seq: plan done" "true" "$(st .plan.done)"
check_eq "seq: one plan worker for both turns, one apply worker" "2" "$(wc -l <"$HERDR_AGENT_START_LOG" | tr -d ' ')"
check_contains "seq: status shows the proof" "skills" "$(run_boss status --project "$Q")"
# A claude plan worker without a readable record cannot be proved: unverifiable, and it goes on.
pl_project proj-unv "" $'[roles]\nplan = "claude"\napply = "opencode"'; qadd c1
out="$(run_boss run --project "$Q" --once --json)"
check_eq "unverifiable: finished" "finished" "$(jq -r .outcome <<<"$out")"
check_eq "unverifiable: recorded as such" "unverifiable unverifiable" "$(st '"\(.plan.proof.explore) \(.plan.proof.propose)"')"
check_contains "unverifiable: the journal says so" "in the propose turn of c1: unverifiable" "$(cat "$Q/.boss/journal.md")"
# The skill did not run: the turn is repeated once, then the chat session is told.
pl_project proj-skip; qadd c1
out="$(HERDR_STUB_SKIP_SKILL=1 run_boss run --project "$Q" --once --json)"
check_eq "not_run: outcome" "plan_failed" "$(jq -r .outcome <<<"$out")"
check_eq "not_run: the explore turn ran twice" "explore explore" "$(steps)"
check_eq "not_run: recorded" "not_run" "$(st .plan.proof.explore)"
check_eq "not_run: request kind" "plan_failed" "$(st .pending_request.kind)"
check_contains "not_run: the chat session is told" "did not run" "$(messages | jq -r '.messages[] | select(.kind == "decision_needed") | .text')"
check_contains "not_run: the repeat names the skill" "did not run in your last turn" "$(cat "$HERDR_PROMPT_TEXT_LOG")"

# 3. Questions: the propose turn waits for the answers and receives them.
pl_project proj-q; qadd c1
printf '%s\n' 'Explore the change|"Which store?" --category product --option Files --option Database --recommend 1' >"$ASK"
out="$(run_boss run --project "$Q" --json)"
check_eq "questions: the run waits for the operator" "worker_question" "$(jq -r .outcome <<<"$out")"
check_eq "questions: no propose before the answer" "explore" "$(steps)"
check_eq "questions: the step is kept for a restart" "propose" "$(st .plan.step)"
qid="$(st '[.questions[] | select(.answer == null)][0].id')"
run_boss answer "$qid" 2 --project "$Q" >/dev/null
: >"$HERDR_PROMPT_TEXT_LOG"
out="$(run_boss resume --project "$Q" --json)"
check_eq "questions: finished after the answer" "no_next_change" "$(jq -r .outcome <<<"$out")"
check_eq "questions: propose follows, then apply" "explore propose apply" "$(steps)"
propose_prompt="$(sed '/^---PROMPT---$/q' "$HERDR_PROMPT_TEXT_LOG")"
check_contains "questions: the propose prompt starts with the skill" "/openspec-propose c1" "$(head -n 1 <<<"$propose_prompt")"
check_contains "questions: the answer comes with its source" "Answer (operator): Database" "$propose_prompt"
check_eq "questions: the answer counts as delivered" "true" "$(st '[.questions[] | select(.what == "explore")] | all(.delivered_at != null)')"
# Without a question the explore turn ends with the statement and nothing else is asked.
pl_project proj-none; qadd c1
out="$(HERDR_STUB_ANSWER='Looked at the specs. Nothing is open.' run_boss run --project "$Q" --once --json)"
check_eq "statement: the propose turn starts" "explore propose apply" "$(steps)"
check_eq "statement: finished" "finished" "$(jq -r .outcome <<<"$out")"

# 4. The explore turn ends clearly and writes no code.
pl_project proj-unclear; qadd c1
out="$(HERDR_STUB_ANSWER='I looked around.' run_boss run --project "$Q" --once --json)"
check_eq "unclear: asked once more, then reported" "plan_failed" "$(jq -r .outcome <<<"$out")"
check_eq "unclear: the worker was asked once" "explore other" "$(steps)"
check_contains "unclear: the chat session receives the last answer" "I looked around." "$(messages | jq -r '.messages[] | select(.kind == "decision_needed") | .text')"
check_eq "unclear: no propose" "0" "$(grep -c '^propose$' "$HERDR_STUB_LOG" || true)"
pl_project proj-empty; qadd c1
out="$(HERDR_STUB_ANSWER='' run_boss run --project "$Q" --once --json)"
check_eq "empty answer: counts as unclear" "plan_failed" "$(jq -r .outcome <<<"$out")"
pl_project proj-clarified; qadd c1
out="$(HERDR_STUB_ANSWER='Nothing is open.' run_boss run --project "$Q" --once --json)"
check_eq "clear result: no extra question to the worker" "explore propose apply" "$(steps)"
pl_project proj-code; qadd c1
out="$(HERDR_EXPLORE_WRITE_FILE=stray.txt run_boss run --project "$Q" --once --json)"
check_eq "code: the run stops" "plan_failed" "$(jq -r .outcome <<<"$out")"
check_eq "code: the propose turn does not start" "explore" "$(steps)"
check_contains "code: the files are named" "stray.txt" "$(messages | jq -r '.messages[] | select(.kind == "decision_needed") | .text')"

# 5. A planned change is valid before it becomes ready; errors go back to the plan session.
pl_project proj-val1; qadd c1
out="$(HERDR_VALIDATE_FAILS=1 run_boss run --project "$Q" --once --json)"
check_eq "validate: one correction, then ready" "finished" "$(jq -r .outcome <<<"$out")"
check_eq "validate: the correction turn ran once" "explore propose plan-correct apply" "$(steps)"
check_contains "validate: the plan session gets the error text" "has no Why section" "$(cat "$HERDR_PROMPT_TEXT_LOG")"
pl_project proj-val3; qadd c1
out="$(HERDR_VALIDATE_FAILS=9 run_boss run --project "$Q" --once --json)"
check_eq "validate: repeated failure is reported" "plan_failed" "$(jq -r .outcome <<<"$out")"
check_eq "validate: two corrections, no apply" "explore propose plan-correct plan-correct" "$(steps)"
check_contains "validate: the chat session gets the errors" "has no Why section" "$(messages | jq -r '.messages[] | select(.kind == "decision_needed") | .text')"
pl_project proj-val0; qadd c1
out="$(run_boss run --project "$Q" --once --json)"
check_eq "validate: success needs no correction" "explore propose apply" "$(steps)"

# 6. Queue entries show origin and scope; the operator's entries come first.
pl_project proj-queue
printf -- '# Change queue\n\n- [ ] old-line — pending\n' >"$Q/openspec/queue.md"
run_boss queue add derived-one --origin derived --scope "adds the flag; serves part one" --project "$Q" >/dev/null
printf -- '- [ ] operator-two — pending [apply=claude]\n' >>"$Q/openspec/queue.md"
list="$(run_boss queue list --project "$Q" --json)"
check_eq "queue: an old line is the operator's" "operator" "$(jq -r '.queue[] | select(.change == "old-line") | .origin' <<<"$list")"
check_eq "queue: origin and scope are read" "derived adds the flag; serves part one" "$(jq -r '.queue[] | select(.change == "derived-one") | "\(.origin) \(.scope)"' <<<"$list")"
check_eq "queue: runner block still parsed" "claude" "$(jq -r '.queue[] | select(.change == "operator-two") | .runners.apply' <<<"$list")"
check_eq "queue: the operator comes before the derived entry" "old-line" "$(run_boss queue next --project "$Q")"
run_boss queue set old-line --status "done" --project "$Q" >/dev/null
check_eq "queue: the second operator entry still comes first" "operator-two" "$(run_boss queue next --project "$Q")"
run_boss queue set operator-two --status "done" --project "$Q" >/dev/null
check_eq "queue: then the derived entry" "derived-one" "$(run_boss queue next --project "$Q")"
run_boss queue set derived-one --status active --project "$Q" >/dev/null
check_contains "queue: the scope survives a status change" "{derived: adds the flag; serves part one}" "$(cat "$Q/openspec/queue.md")"
check_contains "queue: text output shows the scope" "{derived: adds the flag; serves part one}" "$(run_boss queue list --project "$Q")"

# 7. A complete and valid change skips planning; an incomplete one of the operator is held back.
pl_project proj-ready; seed_change "$Q" ready1; git -C "$Q" add openspec/changes; git -C "$Q" commit -qm seed; qadd ready1
out="$(run_boss run --project "$Q" --once --json)"
check_eq "skip: no planning turn for a complete change" "apply" "$(steps)"
check_contains "skip: journal" "exploration skipped for ready1" "$(cat "$Q/.boss/journal.md")"
pl_project proj-invalid; seed_change "$Q" bad1; git -C "$Q" add openspec/changes; git -C "$Q" commit -qm seed; qadd bad1
out="$(HERDR_VALIDATE_FAILS=1 run_boss run --project "$Q" --once --json)"
check_eq "skip: a complete but invalid change is corrected, not planned again" "plan-correct apply" "$(steps)"
pl_project proj-draft
mkdir -p "$Q/openspec/changes/draft1"; printf '# half written\n' >"$Q/openspec/changes/draft1/proposal.md"
printf -- '- [ ] draft1 — pending\n' >"$Q/openspec/queue.md"; qadd c2
out="$(run_boss run --project "$Q" --once --json)"
check_eq "held back: the other change ran" "c2" "$(jq -r '.archived[0].change' <<<"$out")"
check_eq "held back: the draft is untouched" "# half written" "$(cat "$Q/openspec/changes/draft1/proposal.md")"
check_eq "held back: the draft was not planned" "1" "$(ls "$Q/openspec/changes/draft1" | wc -l | tr -d ' ')"
check_eq "held back: the chat session is asked once" "1" "$(kind_count plan_incomplete)"
check_contains "held back: the message names what is missing" "missing: specs, design, tasks" "$(messages | jq -r '.messages[] | select(.kind == "plan_incomplete") | .text')"
run_boss run --project "$Q" --once --json >/dev/null
check_eq "held back: not asked again" "1" "$(kind_count plan_incomplete)"
run_boss queue plan draft1 --project "$Q" >/dev/null
: >"$HERDR_STUB_LOG"
out="$(run_boss run --project "$Q" --once --json)"
check_eq "held back: after the request the boss plans it" "draft1" "$(jq -r '.archived[0].change' <<<"$out")"
check_eq "held back: planned with both turns" "explore propose apply" "$(steps)"

# 8. The goal: the chat session is asked once per state; nothing is derived by the runtime.
pl_project proj-goal
printf '# Goal\n\nKeep the app fast\n' >"$Q/openspec/goal.md"
derive_check() { bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-chat.sh"; goal_derive_check "$2"' _ "$ROOT" "$Q"; }
qadd g1; qadd g2
derive_check
check_eq "goal: two waiting changes need no request" "0" "$(kind_count derive_changes)"
run_boss queue set g2 --status "done" --project "$Q" >/dev/null
derive_check
check_eq "goal: one waiting change leaves one request" "1" "$(kind_count derive_changes)"
check_contains "goal: the request says how to queue" "--origin derived" "$(messages | jq -r '.messages[] | select(.kind == "derive_changes") | .action')"
derive_check; derive_check
check_eq "goal: once per state" "1" "$(kind_count derive_changes)"
run_boss queue set g1 --status active --project "$Q" >/dev/null
derive_check
check_eq "goal: a change that only starts does not ask again" "1" "$(kind_count derive_changes)"
run_boss queue set g1 --status "done" --project "$Q" >/dev/null
derive_check
check_eq "goal: a new state asks again" "2" "$(kind_count derive_changes)"
out="$(run_boss run --project "$Q" --once --json)"
check_eq "goal: the runtime derives nothing itself" "no_next_change" "$(jq -r .outcome <<<"$out")"
run_boss goal reached --reason "everything is done by g1 and g2" --project "$Q" >/dev/null
check_eq "goal reached: recorded" "everything is done by g1 and g2" "$(run_boss goal --project "$Q" --json | jq -r .goal_reached.reason)"
before="$(kind_count derive_changes)"
derive_check
check_eq "goal reached: nothing is asked while it holds" "$before" "$(kind_count derive_changes)"
check_contains "goal reached: status shows it" "goal reached: everything is done" "$(run_boss status --project "$Q")"
qadd g4
check_eq "goal reached: a queue change clears it" "null" "$(run_boss goal --project "$Q" --json | jq -r '.goal_reached')"
run_boss goal reached --reason "again" --project "$Q" >/dev/null
printf '# Goal\n\nKeep the app fast and small\n' >"$Q/openspec/goal.md"
check_eq "goal reached: a new goal clears it" "null" "$(run_boss goal --project "$Q" --json | jq -r '.goal_reached')"
run_boss goal reached --reason "again" --project "$Q" >/dev/null
mkdir -p "$Q/openspec/specs/cap"; printf '# spec\n' >"$Q/openspec/specs/cap/spec.md"
check_eq "goal reached: changed specs clear it" "null" "$(run_boss goal --project "$Q" --json | jq -r '.goal_reached')"
# Under a supervisor the goal is used as soon as the queue runs low.
pl_project proj-goal-sup
printf '# Goal\n\nKeep the app fast\n' >"$Q/openspec/goal.md"
run_boss_bg supervise --project "$Q" >"$TMP/sup.out" 2>&1 & sup=$!
wait_for_bg "goal supervised: the chat session is asked to derive" "jq -e '[.[] | select(.kind == \"derive_changes\")] | length == 1' <(python3 '$ROOT/runtime/lib/boss_state.py' inbox-list '$Q' all)" "$sup"
run_boss stop --project "$Q" >/dev/null 2>&1; wait_bounded "$sup" 30 >/dev/null
check_eq "goal supervised: the request exists once" "1" "$(kind_count derive_changes)"

# 9. Planning ahead beside the running change (the plan worker is a claude
# tab: the stub keeps one message list per round, so a record is unreadable).
ahead_project() {
  pl_project "$1" "${2:-}" $'[roles]\nplan = "claude"\napply = "opencode"'
  mkdir -p "$Q/openspec/changes/a1/specs/other"
  printf '# Proposal a1\n' >"$Q/openspec/changes/a1/proposal.md"; printf '# Design a1\n' >"$Q/openspec/changes/a1/design.md"
  printf '# Spec\n' >"$Q/openspec/changes/a1/specs/other/spec.md"; printf -- '- [ ] 1.1 Do it\n' >"$Q/openspec/changes/a1/tasks.md"
  git -C "$Q" add openspec/changes; git -C "$Q" commit -qm seed; qadd a1; qadd a2
}
ahead_project proj-ahead
out="$(run_boss run --project "$Q" --json)"
check_eq "ahead: both changes archived" "2" "$(jq -r '.archived | length' <<<"$out")"
check_eq "ahead: the next change was explored while a1 was built" "explore apply propose apply" "$(steps)"
check_contains "ahead: the plan was ready when its turn came" "exploration skipped for a2: the plan made ahead is ready" "$(cat "$Q/.boss/journal.md")"
check_contains "ahead: journal names the early start" "planning ahead: explore turn for a2 started beside the running change" "$(cat "$Q/.boss/journal.md")"
check_eq "ahead: planned once" "1" "$(grep -c '^explore$' "$HERDR_STUB_LOG")"
# The running change does not wait for a planning turn that still works.
state="$(st '.plan_ahead = {change: "a2", step: "explore", status: "sent", worker: {pane_id: "p9"}}')"
printf '%s\n' "$state" >"$Q/.boss/state.json"
advance() {
  bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-chat.sh"; . "$1/runtime/bin/boss-apply.sh"
    eval "agent_state_of() { printf %s \"$3\"; }"
    plan_ahead_collect() { echo collected; }; plan_ahead_advance "$2" a1' _ "$ROOT" "$Q" "$1" 2>&1
}
check_eq "ahead: a planning turn that works is left alone" "" "$(advance working)"
check_eq "ahead: an ended planning turn is collected" "collected" "$(advance idle)"
# Switched off: planning happens after the change, as before.
ahead_project proj-noahead $'[workers]\nplan_ahead = false'
out="$(run_boss run --project "$Q" --json)"
check_eq "no ahead: serial order" "apply explore propose apply" "$(steps)"
cp "$Q/boss.toml" "$TMP/good.toml"; sed -i 's/plan_ahead = false/plan_ahead = "yes"/' "$Q/boss.toml"
err="$(run_boss_fail config --project "$Q")"
cp "$TMP/good.toml" "$Q/boss.toml"
check_contains "no ahead: a non-boolean value is refused" "invalid_workers_config" "$err"
# A question raised ahead of time reaches the operator while the change goes on.
ahead_project proj-ahead-q
printf '%s\n' 'Explore the change|"Which format?" --category product --option Json --option Yaml --change a2' >"$ASK"
out="$(run_boss run --project "$Q" --json)"
check_eq "ahead question: the running change was finished" "a1" "$(jq -r '.archived[0].change' <<<"$out")"
check_eq "ahead question: then the run waits for the answer" "worker_question" "$(jq -r .outcome <<<"$out")"
check_eq "ahead question: the operator got one message" "1" "$(kind_count worker_question)"
qid="$(st '[.questions[] | select(.answer == null)][0].id')"
run_boss answer "$qid" 1 --project "$Q" >/dev/null
: >"$HERDR_PROMPT_TEXT_LOG"
out="$(run_boss resume --project "$Q" --json)"
check_eq "ahead question: a2 finished" "2" "$(jq -r '.archived | length' <<<"$out" | awk '{print ($1 >= 1) ? 2 : 0}')"
check_contains "ahead question: the propose prompt has the answer" "Answer (operator): Json" "$(cat "$HERDR_PROMPT_TEXT_LOG")"
check_eq "ahead question: explored once" "1" "$(grep -c '^explore$' "$HERDR_STUB_LOG")"
# The finished change altered what the plan relies on: the plan session checks it.
ahead_project proj-ahead-old
rm -rf "$Q/openspec/changes/a1/specs/other"; mkdir -p "$Q/openspec/changes/a1/specs/core"; printf '# Spec\n' >"$Q/openspec/changes/a1/specs/core/spec.md"
git -C "$Q" add -A openspec/changes; git -C "$Q" commit -qm "a1 touches core"
out="$(run_boss run --project "$Q" --json)"
check_eq "outdated: both archived" "2" "$(jq -r '.archived | length' <<<"$out")"
check_contains "outdated: the plan session checks the plan" "plan-recheck" "$(steps)"
check_contains "outdated: journal" "relies on what a1 changed" "$(cat "$Q/.boss/journal.md")"
check_contains "outdated: the check names the finished change" "finished change \"a1\" altered what this plan relies on" "$(cat "$HERDR_PROMPT_TEXT_LOG")"

finish_case
