#!/usr/bin/env bash
# Regression case: worker-questions -- boss ask, answers, authority, parking,
# deadline, stop causes and change summaries.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"
install_chat_stubs
export BOSS_CHAT_POLL_MS=100 BOSS_CHAT_NOTIFY_AFTER_S=0 BOSS_SUPERVISOR_POLL_MS=100

# Workers ask through the runtime under test: $ASK holds "<needle>|<ask args>"
# lines; each is used once, for the first prompt that contains the needle.
ASK="$TMP/ask"
cat >"$TMP/hook.sh" <<EOS
#!/usr/bin/env bash
export HERDR_ENV=1 HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log"
[ -z "\${WORK_FILE:-}" ] || case "\$1" in *"apply workflow"*|*"were answered"*) echo work >>"\$2/\$WORK_FILE" ;; esac
for turn in "Explore the change" "OpenSpec apply workflow" "test gate for change" "Independently review" "reported findings"; do
  case "\$1" in *"\$turn"*'ask "<question>" --category technical|product|irreversible'*) printf '%s\n' "\$turn" >>"$TMP/instructed" ;;
    *"\$turn"*) printf '%s\n' "\$turn" >>"$TMP/uninstructed" ;; esac
done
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

# q_project <name> <changes> [<extra toml>] [<roles>]
q_project() {
  Q="$TMP/$1"; make_project "$Q" "${3:-}" "${4:-}"
  sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$Q/boss.toml"
  local c
  for c in $2; do seed_change "$Q" "$c"; printf -- '- [ ] %s — pending\n' "$c" >>"$Q/openspec/queue.md"; done
  git -C "$Q" add openspec/changes; git -C "$Q" commit -qm seed --allow-empty
  new_stub_state "$1"
  export HERDR_PROMPT_TEXT_LOG="$STUB/prompts.log"; : >"$HERDR_PROMPT_TEXT_LOG"
  rm -f "$ASK"
}
st() { jq -r "$1" "$Q/.boss/state.json"; }
qid() { jq -r "[.questions[] | select(.answer == null)][${1:-0}].id" "$Q/.boss/state.json"; }
outcome() { jq -r '.outcome' <<<"$1"; }

# 1. A question pauses without a counted round; the answer continues the turn
# in the same worker session.
q_project proj-ask c1
printf '%s\n' 'OpenSpec apply workflow|"Which colour?" --category product --option Red --option Blue --recommend 2' \
  'OpenSpec apply workflow|"Which library?" --category technical --option A' >"$ASK"
out="$(run_boss run --project "$Q" --json)"
check_eq "ask: run pauses" "worker_question" "$(outcome "$out")"
check_eq "ask: request kind" "worker_question" "$(st .pending_request.kind)"
check_eq "ask: both questions in one request" "2" "$(st '.pending_request.context.questions | length')"
check_eq "ask: recommendation resolved" "Blue" "$(st '.questions[0].recommendation')"
check_eq "ask: worker recorded" "$(st .workers.apply.pane_id)" "$(st '.questions[0].worker.pane_id')"
check_eq "ask: phase stays" "apply" "$(st .phase)"
check_eq "ask: no fix round counted" "0" "$(st .apply_fix_rounds)"
msg="$(run_boss inbox --project "$Q" --json | jq -c '.messages[] | select(.kind == "worker_question")')"
check_eq "ask: one message for all questions" "2" "$(jq '.data.questions | length' <<<"$msg")"
check_contains "ask: message shows options" "2. Blue" "$(jq -r .text <<<"$msg")"
check_contains "ask: message shows the recommendation" "Recommendation: Blue" "$(jq -r .text <<<"$msg")"
run_boss inbox --ack "$(jq -r .id <<<"$msg")" --project "$Q" >/dev/null
check_eq "ask: acknowledging is not answering" "null" "$(st .pending_request.answer)"
check_eq "ask: unanswered resume stays paused" "pending_operator_request" "$(outcome "$(run_boss resume --project "$Q" --json)")"
rid="$(st .pending_request.id)"; q1="$(qid 0)"; q2="$(qid 1)"
check_contains "answer: several questions need ids" "question_id_required" "$(run_boss_fail answer "$rid" 1 --project "$Q")"
check_contains "answer: bad option" "invalid_request_choice" "$(run_boss_fail answer "$q1" 9 --project "$Q")"
check_contains "answer: chat-boss needs a reason" "reason_required" "$(run_boss_fail answer "$q2" 1 --source chat-boss --project "$Q")"
check_contains "answer: unknown source" "invalid_answer_source" "$(run_boss_fail answer "$q2" 1 --source deadline --project "$Q")"
run_boss answer "$q2" 1 --source chat-boss --reason "spec names it" --project "$Q" >/dev/null
check_eq "answer: one open question keeps the request" "null" "$(st .pending_request.answer)"
run_boss answer "$q1" Green --project "$Q" --json >"$TMP/a.json"
check_eq "answer: free text and default source" "Green operator" "$(jq -r '"\(.choice) \(.source)"' "$TMP/a.json")"
check_contains "answer: repeating is idempotent" '"already_answered":true' "$(run_boss answer "$q1" Green --project "$Q" --json)"
check_contains "answer: a second answer is refused" "request_already_answered" "$(run_boss_fail answer "$q1" Red --project "$Q")"
starts="$(wc -l <"$HERDR_AGENT_START_LOG")"; : >"$HERDR_PROMPT_TEXT_LOG"
out="$(run_boss resume --project "$Q" --json)"
check_eq "resume: finishes" "no_next_change" "$(outcome "$out")"
check_eq "resume: no second worker" "$starts" "$(wc -l <"$HERDR_AGENT_START_LOG")"
first="$(sed '/^---PROMPT---$/q' "$HERDR_PROMPT_TEXT_LOG")"
check_contains "resume: prompt has question and answer" "Answer (operator): Green" "$first"
check_contains "resume: prompt has the reason" "Reason: spec names it" "$first"
check_not_contains "resume: same session gets no full prompt" "OpenSpec apply workflow" "$first"

# 2. Summary of the finished change.
sum="$(run_boss summary c1 --project "$Q" --json)"
check_eq "summary: tests" "pass 2" "$(jq -r '"\(.tests.result) \(.tests.count)"' <<<"$sum")"
check_eq "summary: decisions with source" "chat-boss,operator" "$(jq -r '[.decisions[].source] | sort | join(",")' <<<"$sum")"
check_contains "summary: text" "Which colour?: Green (source operator)" "$(run_boss summary c1 --project "$Q")"
check_eq "summary: message once" "1" "$(run_boss inbox --all --project "$Q" --json | jq '[.messages[] | select(.kind == "change_finished")] | length')"
check_contains "summary: unknown change" "summary_not_found" "$(run_boss_fail summary nope --project "$Q")"

# 3. A lost session gets a handover with the original prompt.
q_project proj-lost c1
printf '%s\n' 'OpenSpec apply workflow|"Name?" --category product' >"$ASK"
run_boss run --project "$Q" --json >/dev/null
jq '.workers.apply.config_fingerprint = "old"' "$Q/.boss/state.json" >"$TMP/s" && mv "$TMP/s" "$Q/.boss/state.json"
run_boss answer "$(st .pending_request.id)" Zed --project "$Q" >/dev/null
: >"$HERDR_PROMPT_TEXT_LOG"; run_boss resume --project "$Q" --json >/dev/null
first="$(sed '/^---PROMPT---$/q' "$HERDR_PROMPT_TEXT_LOG")"
check_contains "lost: handover" "Handover" "$first"
check_contains "lost: original prompt" "OpenSpec apply workflow" "$first"
check_contains "lost: answer" "Answer (operator): Zed" "$first"

# 4. Questions in explore, test-fix, review and review-fix turns.
q_project proj-phases "" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "opencode"'
printf -- '- [ ] c1 — pending\n' >"$Q/openspec/queue.md"
sed -i 's|^command = .*|command = "if [ -f fixed ]; then echo 2 passed, 0 failed; else echo 1 passed, 1 failed; exit 1; fi"|' "$Q/boss.toml"
printf '%s\n' 'Explore the change|"E?" --category product' 'test gate for change|"T?" --category product' \
  'Independently review|"R?" --category product' 'reported findings|"F?" --category product' >"$ASK"
export HERDR_REVIEW_FINDINGS=1 HERDR_NEVER_FIX=1
out="$(run_boss run --project "$Q" --json)"
check_eq "explore: question pauses" "worker_question explore" "$(outcome "$out") $(st .phase)"
run_boss answer "$(st .pending_request.id)" yes --project "$Q" >/dev/null
out="$(run_boss resume --project "$Q" --json)"
check_eq "test fix: question pauses" "worker_question test T?" "$(outcome "$out") $(st .phase) $(st '.questions[-1].question')"
check_eq "test fix: round not counted" "0" "$(st .apply_fix_rounds)"
run_boss answer "$(st .pending_request.id)" yes --project "$Q" >/dev/null
out="$(WORK_FILE=fixed run_boss resume --project "$Q" --json)"
check_eq "review: question pauses" "worker_question review R?" "$(outcome "$out") $(st .phase) $(st '.questions[-1].question')"
check_eq "review: round not counted" "0" "$(st '.review_window_shas | length')"
rm -f "$STUB/review-count"; run_boss answer "$(st .pending_request.id)" yes --project "$Q" >/dev/null
out="$(run_boss resume --project "$Q" --json)"
check_eq "review fix: question pauses" "worker_question F?" "$(outcome "$out") $(st '.questions[-1].question')"
run_boss answer "$(st .pending_request.id)" yes --project "$Q" >/dev/null
unset HERDR_REVIEW_FINDINGS
out="$(run_boss resume --project "$Q" --json)"
check_eq "review fix: finishes" "no_next_change" "$(outcome "$out")"
check_eq "review fix: rounds in the summary" "clean 2" "$(run_boss summary c1 --project "$Q" --json | jq -r '"\(.review.result) \(.review.rounds)"')"
unset HERDR_REVIEW_FINDINGS HERDR_NEVER_FIX
check_eq "prompts: every kind of worker turn explains boss ask" "5" "$(sort -u "$TMP/instructed" | grep -c .)"
check_eq "prompts: none leaves it out" "" "$(cat "$TMP/uninstructed" 2>/dev/null)"

# 5. Authority: irreversible and technical_decisions = "operator".
q_project proj-auth c1 $'[questions]\ntechnical_decisions = "operator"'
printf '%s\n' 'OpenSpec apply workflow|"Drop table?" --category irreversible --option yes' \
  'OpenSpec apply workflow|"Lib?" --category technical --option A' 'OpenSpec apply workflow|"Odd?" --category nonsense' >"$ASK"
run_boss run --project "$Q" --json >/dev/null
check_contains "auth: irreversible refused" "operator_decision_required" "$(run_boss_fail answer "$(qid 0)" 1 --source chat-boss --reason x --project "$Q")"
check_contains "auth: technical refused by config" "operator_decision_required" "$(run_boss_fail answer "$(qid 1)" 1 --source chat-boss --reason x --project "$Q")"
check_eq "auth: unknown category counts as product" "product" "$(st '.questions[2].category')"
check_eq "auth: refused answers change nothing" "3" "$(st '[.questions[] | select(.answer == null)] | length')"
run_boss answer "$(qid 0)" 1 --source operator --project "$Q" >/dev/null; check_eq "auth: operator may answer" "0" "$?"

# 6. Parking: the queue goes on, the work stays on its branch, an answered
# change comes first and its parking commit disappears.
export BOSS_PARK_GRACE_S=0
q_project proj-park "c1 c2 c3"
base="$(git -C "$Q" branch --show-current)"
printf '%s\n' 'OpenSpec apply workflow|"Which?" --category product --option A' >"$ASK"
WORK_FILE=work.txt run_boss_bg supervise --project "$Q" >"$TMP/park.out" 2>&1 & sup=$!
wait_for_bg "park: queue finishes c2 and c3" "test -f '$Q/.boss/summaries/c3.json'" "$sup"
wait_for_bg "park: supervisor waits for answers" "jq -e '.status == \"waiting_parked\"' '$Q/.boss/supervisor.json'" "$sup"
check_eq "park: change is parked" "c1" "$(st '.parked[0].change')"
check_contains "park: work is in a marked commit" "parked c1" "$(git -C "$Q" log -1 --format=%s boss/c1)"
check_eq "park: work is kept" "work" "$(git -C "$Q" show boss/c1:work.txt | head -n 1)"
check_eq "park: checkout is on the base branch" "$base" "$(git -C "$Q" branch --show-current)"
check_contains "park: status shows it" "parked: c1" "$(run_boss status --project "$Q")"
check_contains "park: queue shows it" "parked" "$(grep c1 "$Q/openspec/queue.md")"
run_boss answer "$(qid 0)" 1 --project "$Q" >/dev/null
wait_for_bg "park: answered change is finished" "test -f '$Q/.boss/summaries/c1.json'" "$sup"
run_boss stop --project "$Q" >/dev/null 2>&1; wait_bounded "$sup" 30 >/dev/null
check_not_contains "park: final history has no parking commit" "parked" "$(git -C "$Q" log --format=%s "$base")"
check_eq "park: parked work is merged" "work" "$(git -C "$Q" show "$base:work.txt" | head -n 1)"
check_eq "park: nothing left parked" "0" "$(st '.parked | length')"

# 7. An answered parked change goes before new queue entries.
q_project proj-prio "c1 c2 c3"
printf '%s\n' 'change "c1"|"Which?" --category product' >"$ASK"
cat >"$TMP/prio-hook.sh" <<EOS
#!/usr/bin/env bash
"$TMP/hook.sh" "\$@"
case "\$1" in *'change "c2"'*|*' c2'*) id="\$(jq -r '[.questions[]? | select(.answer == null)][0].id // empty' "\$2/.boss/state.json")"
  [ -z "\$id" ] || HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" answer "\$id" ok --project "\$2" ;; esac
EOS
chmod +x "$TMP/prio-hook.sh"
HERDR_PROMPT_HOOK="$TMP/prio-hook.sh" run_boss_bg supervise --project "$Q" >"$TMP/prio.out" 2>&1 & sup=$!
wait_for_bg "prio: all finish" "test -f '$Q/.boss/summaries/c3.json' -a -f '$Q/.boss/summaries/c1.json'" "$sup"
run_boss stop --project "$Q" >/dev/null 2>&1; wait_bounded "$sup" 30 >/dev/null
check_eq "prio: order" "c2 c1 c3" "$(run_boss inbox --all --project "$Q" --json | jq -r '[.messages[] | select(.kind == "change_finished") | .change] | join(" ")')"

# 8. A rejecting hook keeps the change active and is not bypassed.
q_project proj-hook "c1 c2"
mkdir -p "$Q/.git/hooks"
printf '#!/bin/sh\necho "hook says no" >&2\nexit 1\n' >"$Q/.git/hooks/pre-commit"; chmod +x "$Q/.git/hooks/pre-commit"
printf '%s\n' 'OpenSpec apply workflow|"Which?" --category product' >"$ASK"
WORK_FILE=work.txt run_boss run --project "$Q" --json >/dev/null
out="$(run_boss run --project "$Q" --json)"
check_eq "hook: change stays active" "c1 pending_operator_request" "$(st .active_change) $(outcome "$out")"
check_eq "hook: work stays in the checkout" "boss/c1 work" "$(git -C "$Q" branch --show-current) $(cat "$Q/work.txt")"
check_contains "hook: message has the output" "hook says no" "$(run_boss inbox --project "$Q" --json | jq -r '.messages[] | select(.kind == "standstill") | .text')"
run_boss answer "$(qid 0)" ok --project "$Q" >/dev/null
out="$(run_boss resume --project "$Q" --json)"
check_eq "hook: rejected apply commit is a request" "commit_failed" "$(st .pending_request.kind)"
check_contains "hook: request has the output" "hook says no" "$(st .pending_request.reason)"

# 9. Deadline rule with a fake clock.
q_project proj-deadline c1 $'[questions]\nunanswered = "deadline"\ndeadline_min = 10'
printf '%s\n' 'OpenSpec apply workflow|"Which?" --category product --option A --option B --recommend 2' >"$ASK"
export BOSS_CHAT_NOW=1000
run_boss run --project "$Q" --json >/dev/null
export BOSS_CHAT_NOW=1599; run_boss_bg supervise --project "$Q" >"$TMP/dl.out" 2>&1 & sup=$!
sleep 3
check_eq "deadline: nothing before it" "null" "$(st '.questions[0].answer')"
run_boss stop --project "$Q" >/dev/null 2>&1; wait_bounded "$sup" 30 >/dev/null
q_project proj-deadline2 "c1 c2" $'[questions]\nunanswered = "deadline"\ndeadline_min = 10' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "opencode"'
export HERDR_REVIEW_FINDINGS=1
printf '%s\n' 'OpenSpec apply workflow|"Which?" --category product --option A --option B --recommend 2' \
  'change "c2"|"Delete?" --category irreversible --option yes --recommend 1' \
  'change "c2"|"Which name?" --category product --option X' >"$ASK"
export BOSS_CHAT_NOW=1000; run_boss run --project "$Q" --json >/dev/null
export BOSS_CHAT_NOW=1600; run_boss_bg supervise --project "$Q" >"$TMP/dl2.out" 2>&1 & sup=$!
wait_for_bg "deadline: change finishes" "test -f '$Q/.boss/summaries/c1.json'" "$sup"
check_eq "deadline: recommendation with source" "B deadline" "$(jq -r '.decisions[0] | "\(.choice) \(.source)"' "$Q/.boss/summaries/c1.json")"
check_eq "summary: review rounds and deadline decision of one change" "clean 2 deadline" \
  "$(run_boss summary c1 --project "$Q" --json | jq -r '"\(.review.result) \(.review.rounds) \(.decisions[0].source)"')"
wait_for_bg "deadline: irreversible question waits" "jq -e 'any(.questions[]; .category == \"irreversible\")' '$Q/.boss/state.json'" "$sup"
sleep 2
check_eq "deadline: no answer without a recommendation" "null" "$(st '.questions[] | select(.question == "Which name?") | .answer')"
check_eq "deadline: irreversible is never answered" "null" "$(st '.questions[] | select(.category == "irreversible") | .answer')"
run_boss stop --project "$Q" >/dev/null 2>&1; wait_bounded "$sup" 30 >/dev/null
unset BOSS_CHAT_NOW BOSS_PARK_GRACE_S HERDR_REVIEW_FINDINGS

# 10. Configuration.
cfg_err() { q_project "proj-cfg-$1" c1 "$2"; check_contains "config: $1" "$3" "$(run_boss_fail config-json --project "$Q")"; }
cfg_err unanswered $'[questions]\nunanswered = "guess"' invalid_questions_config
cfg_err deadline $'[questions]\ndeadline_min = 0' invalid_questions_config
cfg_err technical $'[questions]\ntechnical_decisions = "x"' invalid_questions_config
cfg_err unknown $'[questions]\nfoo = 1' invalid_questions_config
cfg_err heartbeat $'[chat]\nheartbeat_s = 0' invalid_chat_config
cfg_err notify $'[chat]\nnotify_command = ""' invalid_chat_config
q_project proj-retired c1 $'[agent]\nenabled = false\nheartbeat_s = 5' $'[roles]\napply = "opencode"\nboss = "opencode"'
check_eq "config: defaults" '{"unanswered":"park","deadline_min":60,"technical_decisions":"boss"}' "$(run_boss config-json --project "$Q" | jq -c .questions)"
check_eq "config: retired keys are ignored" "false false" "$(run_boss config-json --project "$Q" | jq -r '"\(has("agent")) \(.roles | has("boss"))"')"
doc="$(run_boss doctor --project "$Q" 2>&1)"
check_contains "doctor: roles.boss" "roles.boss in boss.toml is ignored" "$doc"
check_contains "doctor: [agent]" "[agent] in boss.toml is ignored" "$doc"
check_contains "doctor: replacement" 'technical_decisions = "operator"' "$doc"
check_contains "doctor: heartbeat replacement" "move heartbeat_s to [chat]" "$doc"

# 11. The stop of a failed worker start names the real cause.
q_project proj-dialog c1 "" $'[roles]\napply = "claude"'
printf 'WARNING: Claude Code running in Bypass Permissions mode\n1. No, exit\n2. Yes, I accept\n' >"$STUB/pane.txt"
HERDR_STUB_PANE_FILE="$STUB/pane.txt" HERDR_STUB_WAIT_FAIL_COUNT=99 run_boss run --project "$Q" --json >"$TMP/dialog.json" 2>"$TMP/dialog.err"
check_contains "cause: dialog is named" "bypass" "$(st .pending_request.reason | tr '[:upper:]' '[:lower:]')"
check_eq "cause: remedy is stored" "true" "$(st '(.pending_request.context.cause.remedy // "") != ""')"
check_contains "cause: message has the remedy" "Remedy:" "$(run_boss inbox --project "$Q" --json | jq -r '.messages[0].text')"
q_project proj-unknown c1
printf 'something odd on screen\n' >"$STUB/pane.txt"
HERDR_STUB_PANE_FILE="$STUB/pane.txt" HERDR_STUB_PROMPT_ERROR=weird_failure run_boss run --project "$Q" --json >/dev/null 2>&1
check_contains "cause: unknown is said" "cause unknown" "$(st .pending_request.reason)"
check_contains "cause: last output is shown" "something odd on screen" "$(st .pending_request.reason)"
check_contains "cause: harness error is shown" "weird_failure" "$(st .pending_request.reason)"

finish_case
