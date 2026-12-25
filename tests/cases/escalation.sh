#!/usr/bin/env bash
# Regression case: escalation
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# Levels, grading, structured findings, progress, effort-first escalation,
# handover and the question at the end of the ladder.
ESC_PY="$ROOT/runtime/lib/boss_escalation.py"
esc_py() { python3 "$ESC_PY" "$@"; }
lib_fn() { env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; for m in apply status review run doctor model test request supervisor chat escalation; do . "$1/runtime/bin/boss-$m.sh"; done; shift; "$@"' _ "$ROOT" "$@"; }

LEVELS_OK=$'[levels.simple]\napply = ["opencode@high", "opencode@max", "claude"]\nreview = "claude"\n\n[levels.hard]\napply = ["claude@medium", "claude@high", "claude@xhigh"]\nreview = "codex"'

# --- configuration -------------------------------------------------------
new_stub_state esc-config
P_CFG="$TMP/proj-esc-config"
make_project "$P_CFG" "$LEVELS_OK" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
out="$(run_boss config-json --project "$P_CFG")"
check_eq "levels: simple ladder has three steps" "3" "$(printf '%s' "$out" | jq -r '.levels.simple.apply | length')"
check_eq "levels: default max_review_rounds is 10" "10" "$(printf '%s' "$out" | jq -r '.limits.max_review_rounds')"
check_eq "levels: default escalate_after_rounds" "3" "$(printf '%s' "$out" | jq -r '.limits.escalate_after_rounds')"
check_eq "levels: default rounds_per_step" "2" "$(printf '%s' "$out" | jq -r '.limits.rounds_per_step')"
check_eq "levels: default context_handover_percent" "85" "$(printf '%s' "$out" | jq -r '.limits.context_handover_percent')"
P_CFG_ONE="$TMP/proj-esc-config-one"
make_project "$P_CFG_ONE" $'[levels.hard]\napply = ["claude@high"]' $'[roles]\nplan = "opencode"\napply = "opencode"'
check_eq "levels: only one level is accepted" "0" "$(run_boss config-json --project "$P_CFG_ONE" >/dev/null 2>&1; echo $?)"
levels_bad() {
  local name="$1" extra="$2" token="$3" detail="$4" dir="$TMP/proj-esc-bad-$1" err rc
  make_project "$dir" "$extra" $'[roles]\nplan = "opencode"\napply = "opencode"'
  err="$(run_boss_fail config-json --project "$dir")"; rc=$?
  check_eq "levels bad $name: rejected" "1" "$rc"
  check_contains "levels bad $name: token" "$token" "$err"
  check_contains "levels bad $name: detail" "$detail" "$err"
}
levels_bad unknown-runner $'[levels.simple]\napply = ["nope@high"]' invalid_levels_config "unknown runner 'nope'"
levels_bad unsupported-effort $'[levels.simple]\napply = ["claude@turbo"]' invalid_levels_config "effort 'turbo' is not supported by claude"
levels_bad empty-list $'[levels.simple]\napply = []' invalid_levels_config "non-empty list"
levels_bad unknown-level $'[levels.medium]\napply = ["claude"]' invalid_levels_config "unknown level medium"
levels_bad unknown-key $'[levels.simple]\napply = ["claude"]\nfoo = 1' invalid_levels_config "unknown levels.simple setting foo"
levels_bad review-unknown $'[levels.simple]\napply = ["claude"]\nreview = "ghost"' invalid_levels_config "names unknown runner 'ghost'"
levels_bad limit-percent $'[limits]\ncontext_handover_percent = 101' invalid_limits_config "from 1 to 100"
levels_bad limit-zero $'[limits]\nrounds_per_step = 0' invalid_limits_config "positive integer"
levels_bad limit-unknown $'[limits]\nbogus = 3' invalid_limits_config "unknown limits setting bogus"
P_CFG_LIM="$TMP/proj-esc-config-lim"
make_project "$P_CFG_LIM" $'[limits]\nmax_review_rounds = 6\nescalate_after_rounds = 2' $'[roles]\nplan = "opencode"\napply = "opencode"'
out="$(run_boss config-json --project "$P_CFG_LIM")"
check_eq "limits: a configured max_review_rounds is kept" "6" "$(printf '%s' "$out" | jq -r '.limits.max_review_rounds')"
check_eq "limits: escalate_after_rounds is configurable" "2" "$(printf '%s' "$out" | jq -r '.limits.escalate_after_rounds')"
check_eq "limits: unset keys keep their defaults" "2" "$(printf '%s' "$out" | jq -r '.limits.rounds_per_step')"

# --- queue level and precedence -------------------------------------------
new_stub_state esc-queue
P_Q="$TMP/proj-esc-queue"
make_project "$P_Q" "$LEVELS_OK" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
run_boss queue add lvl-a --level hard --project "$P_Q" >/dev/null
run_boss queue add lvl-b --apply claude --level simple --project "$P_Q" >/dev/null
q="$(run_boss queue --project "$P_Q" --json | jq -c ".queue // .items")"
check_eq "queue: level is read" "hard" "$(printf '%s' "$q" | jq -r '.[] | select(.change == "lvl-a") | .level')"
check_eq "queue: level is kept next to the runner override" "claude simple" "$(printf '%s' "$q" | jq -r '.[] | select(.change == "lvl-b") | "\(.runners.apply) \(.level)"')"
check_contains "queue: the file shows the level" "level=simple" "$(cat "$P_Q/openspec/queue.md")"
run_boss queue set lvl-a --level none --project "$P_Q" >/dev/null
check_eq "queue: level none clears it" "null" "$(run_boss queue --project "$P_Q" --json | jq -r '(.queue // .items)[] | select(.change == "lvl-a") | .level // "null"')"
check_contains "queue: invalid level is refused" "--level must be simple, hard or none" "$(run_boss_fail queue add lvl-c --level medium --project "$P_Q")"
check_eq "queue: status keeps the status when the level is set" "pending" "$(run_boss queue --project "$P_Q" --json | jq -r '(.queue // .items)[] | select(.change == "lvl-b") | .status')"

# --- grade, ladder snapshot and resolution --------------------------------
new_stub_state esc-ladder
P_L="$TMP/proj-esc-ladder"
make_project "$P_L" "$LEVELS_OK" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
mkdir -p "$P_L/.boss"
printf '{"active_change":"ladder-a","phase":"apply"}\n' >"$P_L/.boss/state.json"
printf -- '- [ ] ladder-a — pending\n' >"$P_L/openspec/queue.md"
check_eq "grade: no grade means no escalation yet" "{}" "$(lib_fn escalation_of "$P_L" ladder-a)"
run_boss grade ladder-a simple --reason "one small file" --project "$P_L" >/dev/null
check_eq "grade: stored with reason and origin" "simple|one small file|chat" \
  "$(jq -r '.grades["ladder-a"] | "\(.level)|\(.reason)|\(.origin)"' "$P_L/.boss/state.json")"
check_contains "grade: needs a valid level" "usage: boss grade" "$(run_boss_fail grade ladder-a medium --project "$P_L")"
lib_fn escalation_ensure "$P_L" ladder-a >/dev/null
check_eq "ladder: level simple from the grade" "simple|chat" "$(jq -r '.escalation | "\(.level)|\(.grade.origin)"' "$P_L/.boss/state.json")"
check_eq "ladder: three steps snapshotted" "opencode@high opencode@max claude" \
  "$(jq -r '[.escalation.ladder[] | .runner + (if .effort then "@" + .effort else "" end)] | join(" ")' "$P_L/.boss/state.json")"
check_eq "ladder: reviewer of the level" "claude" "$(jq -r '.escalation.review' "$P_L/.boss/state.json")"
check_eq "ladder: first step sets the effort" "high" "$(lib_fn resolve_role_runner "$P_L" apply "" ladder-a | jq -r '.effort')"
check_eq "ladder: the source is the level" "opencode	level" "$(lib_fn role_runner_name_and_source "$P_L" apply "" ladder-a)"
check_eq "ladder: the level names the reviewer" "claude	level" "$(lib_fn role_runner_name_and_source "$P_L" review "" ladder-a)"
check_contains "grade: locked once the ladder is fixed" "grade_locked" "$(run_boss_fail grade ladder-a hard --reason late --project "$P_L")"
# A later change of boss.toml has no effect on the started change.
sed -i 's|"opencode@high", "opencode@max", "claude"|"claude@low"|' "$P_L/boss.toml"
check_eq "ladder: later config change is ignored" "high" "$(lib_fn resolve_role_runner "$P_L" apply "" ladder-a | jq -r '.effort')"
jq '.escalation.step = 1' "$P_L/.boss/state.json" >"$P_L/.boss/s.tmp" && mv "$P_L/.boss/s.tmp" "$P_L/.boss/state.json"
check_eq "ladder: second step raises the effort" "max" "$(lib_fn resolve_role_runner "$P_L" apply "" ladder-a | jq -r '.effort')"
check_eq "ladder: a fingerprint without effort stays equal" "true" \
  "$(a="$(lib_fn runner_core_fingerprint "$(lib_fn resolve_runner_json "$P_L" opencode | jq -c '.effort = "high"')")"; b="$(lib_fn runner_core_fingerprint "$(lib_fn resolve_runner_json "$P_L" opencode | jq -c '.effort = "max"')")"; [ "$a" = "$b" ] && echo true || echo false)"
check_eq "ladder: the full fingerprint differs" "true" \
  "$(a="$(lib_fn runner_config_fingerprint "$(lib_fn resolve_runner_json "$P_L" opencode | jq -c '.effort = "high"')")"; b="$(lib_fn runner_config_fingerprint "$(lib_fn resolve_runner_json "$P_L" opencode | jq -c '.effort = "max"')")"; [ "$a" != "$b" ] && echo true || echo false)"
# No grade at all: hard, with the reason.
mkdir -p "$P_L/.boss"
printf '{"active_change":"ladder-b","phase":"apply"}\n' >"$P_L/.boss/state.json"
printf -- '- [ ] ladder-b — pending\n' >"$P_L/openspec/queue.md"
sed -i 's|"claude@low"|"opencode@high", "opencode@max", "claude"|' "$P_L/boss.toml"
lib_fn escalation_ensure "$P_L" ladder-b >/dev/null
check_eq "grade: none given is hard by default" "hard|default" "$(jq -r '.escalation | "\(.level)|\(.grade.origin)"' "$P_L/.boss/state.json")"
check_eq "grade: hard starts on claude medium" "claude medium" "$(lib_fn resolve_role_runner "$P_L" apply "" ladder-b | jq -r '"\(.name) \(.effort)"')"
# A queue level beats the chat's grade; a named runner restricts the ladder.
printf '{"active_change":"ladder-c","phase":"apply","grades":{"ladder-c":{"level":"hard","reason":"x","origin":"chat"}},"change_runners":{"change":"ladder-c","runners":{"apply":"opencode"},"apply":"opencode"}}\n' >"$P_L/.boss/state.json"
printf -- '- [ ] ladder-c — pending [apply=opencode level=simple]\n' >"$P_L/openspec/queue.md"
lib_fn escalation_ensure "$P_L" ladder-c >/dev/null
check_eq "queue level wins over the chat grade" "simple|queue" "$(jq -r '.escalation | "\(.level)|\(.grade.origin)"' "$P_L/.boss/state.json")"
check_eq "a named runner leaves only its steps" "opencode@high opencode@max" \
  "$(jq -r '[.escalation.ladder[] | .runner + "@" + .effort] | join(" ")' "$P_L/.boss/state.json")"
printf '{"active_change":"ladder-d","phase":"apply"}\n' >"$P_L/.boss/state.json"
printf -- '- [ ] ladder-d — pending\n' >"$P_L/openspec/queue.md"
lib_fn escalation_ensure "$P_L" ladder-d codex >/dev/null
check_eq "an explicit runner without a step is its own single step" "codex|1" \
  "$(jq -r '.escalation | "\(.ladder[0].runner)|\(.ladder | length)"' "$P_L/.boss/state.json")"
# Without [levels] the roles stay and the ladder is empty.
new_stub_state esc-nolevels
P_NL="$TMP/proj-esc-nolevels"
make_project "$P_NL" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
mkdir -p "$P_NL/.boss"
printf '{"active_change":"nl-a","phase":"apply"}\n' >"$P_NL/.boss/state.json"
lib_fn escalation_ensure "$P_NL" nl-a >/dev/null
check_eq "no levels: empty ladder" "0" "$(lib_fn escalation_ladder_length "$P_NL" nl-a)"
check_eq "no levels: the role runner is used" "opencode	default" "$(lib_fn role_runner_name_and_source "$P_NL" apply "" nl-a)"
check_eq "no levels: effort of the runner is unchanged" "max" "$(lib_fn resolve_role_runner "$P_NL" apply "" nl-a | jq -r '.effort')"

# --- structured findings --------------------------------------------------
n="$(printf '%s' '{"findings":["plain text finding",{"description":"no kind","id":"A"},{"id":"B","kind":"cosmetic","description":"typo"},{"id":"C","kind":"weird","description":"odd kind"}],"earlier":[{"id":"Z","state":"fixed"},{"id":"Y"}]}' | esc_py normalize)"
check_eq "findings: a plain text finding is behaviour with a generated id" "behaviour|true" \
  "$(printf '%s' "$n" | jq -r '.findings[0] | "\(.kind)|\(.id | startswith("f-"))"')"
check_eq "findings: a finding without kind is behaviour" "behaviour" "$(printf '%s' "$n" | jq -r '.findings[1].kind')"
check_eq "findings: cosmetic is kept" "cosmetic" "$(printf '%s' "$n" | jq -r '.findings[2].kind')"
check_eq "findings: an unknown kind is behaviour" "behaviour" "$(printf '%s' "$n" | jq -r '.findings[3].kind')"
check_eq "findings: an incomplete earlier entry is dropped" "1" "$(printf '%s' "$n" | jq -r '.earlier | length')"
check_eq "findings: the id of an old result is stable" "$(printf '%s' "$n" | jq -r '.findings[0].id')" \
  "$(printf '%s' '{"findings":["plain text finding"]}' | esc_py normalize | jq -r '.findings[0].id')"
p="$(lib_fn review_prompt_for chg "$P_L" sha1 reviews/sha1-independent.json reviews/sha1-independent.md "" '[{"id":"F1","kind":"test","text":"missing test"}]')"
check_contains "review prompt: earlier findings with id and kind" "- [F1] (test) missing test" "$p"
check_contains "review prompt: asks fixed or open" "fixed or still open" "$p"
check_contains "review prompt: names the kinds" "cosmetic (naming, formatting, comments and wording only)" "$p"
check_not_contains "review prompt: first round has no earlier list" "earlier review round" "$(lib_fn review_prompt_for chg "$P_L" sha1 a b "" '[]')"

# --- progress -------------------------------------------------------------
rec() { printf '%s' "$2" | jq -c --argjson n "$1" '{round: $n, review: ., history: []}' | esc_py record; }
judge() { jq -nc --argjson h "$1" --argjson r "$2" --argjson n "$3" '{history: $h, review: $r, round: $n, escalate_after: 3}' | esc_py judge; }
H4="[$(rec 2 '{"findings":[{"id":"a","kind":"behaviour","description":"1"},{"id":"b","kind":"behaviour","description":"2"},{"id":"c","kind":"behaviour","description":"3"},{"id":"d","kind":"test","description":"4"}]}')]"
j="$(judge "$H4" '{"findings":[{"id":"e","kind":"behaviour","description":"new","state":"new"}],"earlier":[{"id":"a","state":"fixed"},{"id":"b","state":"fixed"},{"id":"c","state":"fixed"},{"id":"d","state":"fixed"}]}' 3)"
check_eq "progress: one new finding and four fixed ones" "progressing" "$(printf '%s' "$j" | jq -r '.judgement')"
j="$(judge "$H4" '{"findings":[{"id":"a","kind":"behaviour","description":"back"}],"earlier":[]}' 3)"
H_FIXED="[$(rec 2 '{"findings":[{"id":"x","kind":"behaviour","description":"1"}],"earlier":[{"id":"old","state":"fixed"}]}')]"
j="$(judge "$H_FIXED" '{"findings":[{"id":"old","kind":"behaviour","description":"it came back"}],"earlier":[]}' 3)"
check_eq "progress: a finding reported as fixed returns" "stuck|returned" "$(printf '%s' "$j" | jq -r '"\(.judgement)|\(.reasons[0].reason)"')"
j="$(judge "$H4" '{"findings":[{"id":"a","kind":"behaviour","description":"still"}],"earlier":[{"id":"a","state":"open"}]}' 3)"
check_eq "progress: a finding that stays open" "stuck|open_after_fix" "$(printf '%s' "$j" | jq -r '"\(.judgement)|\(.reasons[0].reason)"')"
H2="[$(rec 2 '{"findings":[{"id":"a","kind":"behaviour","description":"1"},{"id":"b","kind":"behaviour","description":"2"}]}')]"
j="$(judge "$H2" '{"findings":[{"id":"c","kind":"behaviour","description":"x"},{"id":"d","kind":"spec","description":"y"}],"earlier":[{"id":"a","state":"fixed"},{"id":"b","state":"fixed"}]}' 3)"
check_eq "progress: the same number is stuck" "stuck|not_fewer" "$(printf '%s' "$j" | jq -r '"\(.judgement)|\(.reasons[0].reason)"')"
j="$(judge "$H2" '{"findings":[{"id":"c","kind":"cosmetic","description":"x"},{"id":"d","kind":"behaviour","description":"y"}],"earlier":[{"id":"a","state":"fixed"},{"id":"b","state":"fixed"}]}' 3)"
check_eq "progress: cosmetic findings do not count" "progressing" "$(printf '%s' "$j" | jq -r '.judgement')"
check_eq "progress: round 2 is a normal round" "normal" "$(judge "$H2" '{"findings":[{"id":"a","kind":"behaviour","description":"x"}],"earlier":[{"id":"a","state":"open"}]}' 2 | jq -r '.judgement')"
check_eq "progress: no findings is clean" "clean" "$(judge "$H2" '{"findings":[],"earlier":[]}' 4 | jq -r '.judgement')"
check_eq "progress: the judgement has no side effects" "same" \
  "$(a="$(judge "$H2" '{"findings":[{"id":"q","kind":"test","description":"x"}]}' 4)"; b="$(judge "$H2" '{"findings":[{"id":"q","kind":"test","description":"x"}]}' 4)"; [ "$a" = "$b" ] && echo same || echo different)"

# --- cosmetic findings ----------------------------------------------------
cos() { jq -nc --argjson r "$1" --argjson n "$2" '{review: $r, round: $n, escalate_after: 3}' | esc_py cosmetic | jq -r '.accept'; }
COS_ONLY='{"findings":[{"id":"t","kind":"cosmetic","description":"typo"}]}'
COS_MIX='{"findings":[{"id":"t","kind":"cosmetic","description":"typo"},{"id":"m","kind":"test","description":"missing test"}]}'
check_eq "cosmetic: round 2 is fixed" "false" "$(cos "$COS_ONLY" 2)"
check_eq "cosmetic: round 3 is still normal" "false" "$(cos "$COS_ONLY" 3)"
check_eq "cosmetic: round 4 is accepted" "true" "$(cos "$COS_ONLY" 4)"
check_eq "cosmetic: a mixed round is not accepted" "false" "$(cos "$COS_MIX" 4)"
check_eq "cosmetic: an old result without kind is behaviour" "false" "$(cos '{"findings":["just text"]}' 5)"

# --- decisions: ten simulated rounds ---------------------------------------
LADDER3='[{"runner":"opencode","effort":"high"},{"runner":"opencode","effort":"max"},{"runner":"claude","effort":"high"}]'
dec() { jq -nc --argjson l "$LADDER3" --argjson step "$1" --argjson sr "$2" --argjson r "$3" --arg j "$4" --argjson ov "${5:-null}" --argjson pc "${6:-null}" \
  '{ladder: $l, step: $step, step_round: $sr, round: $r, judgement: $j, rounds_per_step: 2, max_review_rounds: 100000, overrule: $ov, context_percent: $pc, context_handover_percent: 85}' | esc_py decide; }
step=0; sr=0; seq=""
for r in 1 2 3 4 5 6 7 8 9 10; do
  jd="stuck"; [ "$r" -lt 3 ] && jd="normal"
  d="$(dec "$step" "$sr" "$r" "$jd")"
  act="$(printf '%s' "$d" | jq -r '.action')"
  seq="$seq$r:$act "
  case "$act" in raise|handover) step="$(printf '%s' "$d" | jq -r '.to_step')"; sr="$r" ;; ask) break ;; esac
done
check_eq "ten stuck rounds: normal, raise, wait, handover, wait, ask" "1:continue 2:continue 3:raise 4:continue 5:handover 6:continue 7:ask " "$seq"
check_eq "decision: progressing continues" "continue" "$(dec 0 0 5 progressing | jq -r '.action')"
check_eq "decision: an overruled round continues" "true|continue" "$(dec 0 0 3 stuck '{"round":3,"reason":"it is progress"}' | jq -r '"\(.overruled)|\(.action)"')"
check_eq "decision: a handover when the runner changes" "handover" "$(dec 1 3 5 stuck | jq -r '.action')"
check_eq "decision: the end of the ladder asks" "ladder_end" "$(dec 2 5 9 stuck | jq -r '.why')"
check_eq "decision: a full context hands over to the same step" "handover|1|context_full" \
  "$(dec 1 0 1 normal null 90 | jq -r '"\(.action)|\(.to_step)|\(.why)"')"
check_eq "decision: an unreadable context never hands over" "continue" "$(dec 1 0 1 normal null null | jq -r '.action')"
check_eq "decision: without a ladder a stuck change is reported" "report" \
  "$(jq -nc '{ladder: [], step: 0, step_round: 0, round: 4, judgement: "stuck", rounds_per_step: 2}' | esc_py decide | jq -r '.action')"
check_eq "decision: the round limit asks" "ask|round_limit" \
  "$(jq -nc '{ladder: [], step: 0, round: 10, judgement: "progressing", max_review_rounds: 10}' | esc_py decide | jq -r '"\(.action)|\(.why)"')"

# --- handover file ----------------------------------------------------------
HF='{"change":"hand-a","from":{"runner":"opencode","effort":"max"},"to":{"runner":"claude","effort":"high"},"reason":"stuck on the last step","round":5,"branch":"boss/hand-a","phase":"review","test":"pass, 12 executed","findings":[{"id":"F1","kind":"behaviour","text":"x breaks"}],"attempts":[{"round":3,"ids":["F1"],"judgement":"stuck","step":0}],"files":["src/x.sh"],"help":""}'
h="$(printf '%s' "$HF" | esc_py handover)"
check_contains "handover: names the steps" "From step: opencode@max" "$h"
check_contains "handover: names the open findings" "- [F1] (behaviour) x breaks" "$h"
check_contains "handover: names what was tried" "Round 3: findings F1; judged stuck" "$h"
check_contains "handover: names the files" "- src/x.sh" "$h"
check_contains "handover: without help it says so" "built from the recorded facts" "$h"
h2="$(printf '%s' "$HF" | jq -c '.help = "I tried a lock, it deadlocks."' | esc_py handover)"
check_contains "handover: with help the account is included" "I tried a lock, it deadlocks." "$h2"
check_not_contains "handover: with help the note is gone" "built from the recorded facts" "$h2"

# --- context usage ----------------------------------------------------------
mkdir -p "$TMP/cx-sessions/2026/12/24"
printf '%s\n' '{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":9000},"model_context_window":10000}}}' \
  >"$TMP/cx-sessions/2026/12/24/rollout-x-sid-cx1.jsonl"
cu="$(env BOSS_CODEX_SESSIONS_DIR="$TMP/cx-sessions" python3 "$ESC_PY" context codex sid-cx1)"
check_eq "context: Codex reports the use" "true|90.0" "$(printf '%s' "$cu" | jq -r '"\(.readable)|\(.percent)"')"
check_eq "context: Claude does not report its window" "false" "$(esc_py context claude sid-cx1 | jq -r '.readable')"
check_eq "context: OpenCode does not report its window" "false" "$(esc_py context opencode ses-1 | jq -r '.readable')"
check_eq "context: an unknown Codex session is unreadable" "false" "$(env BOSS_CODEX_SESSIONS_DIR="$TMP/cx-sessions" python3 "$ESC_PY" context codex nope | jq -r '.readable')"

# --- effort in the process of a restarted session --------------------------
printf '%s\n' '9100 1 0:00 0:01 claude --resume ses-1 --effort high --permission-mode bypassPermissions' >"$TMP/ps-claude"
printf '%s\n' '9100 1 0:00 0:01 codex resume ses-1 --config model_reasoning_effort=high' >"$TMP/ps-codex"
proc_check() {
  env BOSS_TURN_PS_FILE="$1" PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-escalation.sh"; turn_pane_roots() { printf 9100; }; worker_effort_in_process pane-1 "$2" "$3"' _ "$ROOT" "$2" "$3"
}
check_eq "process: claude runs with the effort" "0" "$(proc_check "$TMP/ps-claude" claude high; echo $?)"
check_eq "process: claude with another effort is not effective" "1" "$(proc_check "$TMP/ps-claude" claude max; echo $?)"
check_eq "process: codex runs with the effort" "0" "$(proc_check "$TMP/ps-codex" codex high; echo $?)"
check_eq "process: codex with another effort is not effective" "1" "$(proc_check "$TMP/ps-codex" codex low; echo $?)"
check_eq "start args: claude resumes the session" "--resume ses-1" \
  "$(lib_fn runner_tab_args apply '{"kind":"claude","model":"m","effort":"high","resume_session":"ses-1"}' | sed -n 1,2p | paste -sd' ' -)"
check_eq "start args: codex resumes the session" "resume ses-1" \
  "$(lib_fn runner_tab_args apply '{"kind":"codex","model":"m","effort":"high","resume_session":"ses-1"}' | sed -n 1,2p | paste -sd' ' -)"
check_contains "start args: the new effort is a start argument" "model_reasoning_effort=high" \
  "$(lib_fn runner_tab_args apply '{"kind":"codex","model":"m","effort":"high","resume_session":"ses-1"}')"

# --- doctor ------------------------------------------------------------------
new_stub_state esc-doctor
P_D="$TMP/proj-esc-doctor"
make_project "$P_D" $'[levels.hard]\napply = ["claude@high"]\nreview = "claude"' $'[roles]\nplan = "opencode"\napply = "claude"\nreview = "claude"'
d="$(run_boss_fail doctor --project "$P_D")"
check_contains "doctor: roles with one model warn" "roles: apply runner claude and review runner claude use the same model claude-opus-5-5" "$d"
check_contains "doctor: levels with one model warn" "level hard: apply step claude and review runner claude use the same model" "$d"
check_contains "doctor: the warning does not stop a run" "does not stop a run" "$d"
P_D2="$TMP/proj-esc-doctor2"
make_project "$P_D2" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
check_not_contains "doctor: different models do not warn" "same model" "$(run_boss_fail doctor --project "$P_D2")"

# --- the whole loop: normal rounds, raise, question, answer ------------------
ESC_HOOK="$TMP/esc-hook.py"
cat >"$ESC_HOOK" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time
text = sys.argv[1] if len(sys.argv) > 1 else ""
kind = "other"
for needle, name in (("Independently review", "review"), ("test gate for change", "test-fix"),
                     ("reported findings", "review-fix"), ("OpenSpec apply workflow", "apply"),
                     ("Explore the change", "explore")):
    if needle in text:
        kind = name
        break
state_path = os.environ["PIN_HOOK_SESSION_STATE"]
with open(state_path, "r", encoding="utf-8") as fh:
    root = json.load(fh)
data = root.get("data") if isinstance(root.get("data"), dict) else root
model = data.get("model") or {}
with open(os.environ["PIN_HOOK_LOG"], "a", encoding="utf-8") as fh:
    fh.write("prompt kind=%s variant=%s\n" % (kind, model.get("variant", "")))
now = int(time.time() * 1000)
nonce = text.split("Delivery tag (ignore): ", 1)[1].splitlines()[0].strip() if "Delivery tag (ignore): " in text else ""
msgs = [{"id": "u1", "type": "user", "time": {"created": now}, "text": "prompt " + nonce},
        {"id": "a1", "type": "assistant", "time": {"created": now + 1}, "model": model},
        {"id": "i1", "type": "idle", "time": {"created": now + 2}, "outcome": "succeeded"}]
with open(os.environ["PIN_HOOK_MESSAGES"], "w", encoding="utf-8") as fh:
    json.dump({"data": msgs, "cursor": {}}, fh)
PY
chmod +x "$ESC_HOOK"
new_stub_state esc-loop
P_E="$TMP/proj-esc-loop"
make_project "$P_E" $'[levels.simple]\napply = ["opencode@high", "opencode@max"]' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_E/boss.toml"
seed_change "$P_E" esc-chg
git -C "$P_E" add openspec/changes/esc-chg
git -C "$P_E" commit -qm "seed esc-chg"
printf -- '- [ ] esc-chg — pending [level=simple]\n' >"$P_E/openspec/queue.md"
ESC_STATE="$STUB/session.json"; ESC_MSGS="$STUB/messages.json"; ESC_API="$STUB/api.log"; ESC_PROMPTS="$STUB/prompts.log"
printf '{"data":{"id":"ses-esc","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"high"},"time":{"busy":0,"idle":0}}}\n' >"$ESC_STATE"
printf '%s' '{"data":[],"cursor":{}}' >"$ESC_MSGS"
: >"$ESC_API"; : >"$ESC_PROMPTS"
F1='{"id":"F1","kind":"behaviour","description":"the parser drops the last line","state":"%s"}'
jq -nc --arg new "$(printf "$F1" new)" --arg open "$(printf "$F1" open)" '
  [{verdict: "findings", findings: [($new | fromjson)], earlier: []},
   {verdict: "findings", findings: [($open | fromjson)], earlier: [{id: "F1", state: "open"}]}]' >"$STUB/review-rounds.json"
esc_run() {
  HERDR_STUB_START_MARKER="$STUB/started" HERDR_REVIEW_JSON_FILE="$STUB/review-rounds.json" \
    OPENCODE_STUB_SESSION_ID=ses-esc OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
    OPENCODE_STUB_SESSION_STATE_FILE="$ESC_STATE" OPENCODE_STUB_MESSAGES_FILE="$ESC_MSGS" \
    OPENCODE_STUB_API_LOG="$ESC_API" HERDR_PROMPT_HOOK="$ESC_HOOK" \
    PIN_HOOK_SESSION_STATE="$ESC_STATE" PIN_HOOK_MESSAGES="$ESC_MSGS" PIN_HOOK_LOG="$ESC_PROMPTS" \
    BOSS_GRADE_WAIT_S=0 "$@"
}
out="$(esc_run run_boss run --project "$P_E" --once --json)"
check_eq "loop: stops with a question at the end of the ladder" "worker_question" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "loop: queue level simple" "simple|queue" "$(jq -r '.escalation | "\(.level)|\(.grade.origin)"' "$P_E/.boss/state.json")"
check_eq "loop: the events in order" "grade raise ask" "$(jq -r '[.escalation.events[].type] | join(" ")' "$P_E/.boss/state.json")"
check_eq "loop: the raise came after round 3" "3" "$(jq -r '.escalation.events[] | select(.type == "raise") | .round' "$P_E/.boss/state.json")"
check_eq "loop: the raise names both steps" "opencode@high|opencode@max" \
  "$(jq -r '.escalation.events[] | select(.type == "raise") | "\(.from.runner)@\(.from.effort)|\(.to.runner)@\(.to.effort)"' "$P_E/.boss/state.json")"
check_eq "loop: the review fixes of rounds 1 to 3 ran on the first step, the rest raised" "high high max max" \
  "$(grep '^prompt kind=review-fix' "$ESC_PROMPTS" | sed 's/.*variant=//' | paste -sd' ' -)"
check_eq "loop: the raise used the same session" "1" "$(grep -c '^post /api/session/ses-esc/model ' "$ESC_API" || true)"
check_contains "loop: the raise set the new effort" '"variant":"max"' "$(grep '^post /api/session/ses-esc/model ' "$ESC_API")"
check_eq "loop: no second apply session was started" "1" "$(jq -r '[.workers.apply.session_id] | length' "$P_E/.boss/state.json")"
check_eq "loop: the review was run five times" "5" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
check_eq "loop: stuck judgements are recorded" "normal normal stuck stuck stuck" "$(jq -r '[.escalation.rounds[].judgement] | join(" ")' "$P_E/.boss/state.json")"
check_eq "loop: the question is open" "1" "$(jq -r '[.questions[] | select(.what == "escalation" and .answer == null)] | length' "$P_E/.boss/state.json")"
check_contains "loop: the question names the findings and a recommendation" "the parser drops the last line" "$(jq -r '.questions[0].question' "$P_E/.boss/state.json")"
check_eq "loop: the recommendation for a stuck change" "Stop the change and leave it to the operator" "$(jq -r '.questions[0].recommendation' "$P_E/.boss/state.json")"
check_eq "loop: the question is a product question" "product" "$(jq -r '.questions[0].category' "$P_E/.boss/state.json")"
check_eq "loop: the chat session was told of the raise" "1" "$(jq -s '[.[] | select(.kind == "escalation")] | length' "$P_E/.boss/inbox.jsonl")"
check_contains "loop: the journal names the raise" "raise in round 3, from opencode@high to opencode@max" "$(cat "$P_E/.boss/journal.md")"
check_contains "status: shows the level and step" "level: simple (queue" "$(run_boss status --project "$P_E")"
check_eq "status: json has the step" "opencode|max" "$(run_boss status --project "$P_E" --json | jq -r '"\(.escalation.current.runner)|\(.escalation.current.effort)"')"
# The operator accepts: the change is archived with its open finding in the summary.
QID="$(jq -r '.questions[0].id' "$P_E/.boss/state.json")"
run_boss answer "$QID" 2 --source operator --project "$P_E" >/dev/null
out="$(esc_run run_boss resume --project "$P_E" --json)"
check_eq "loop: accepted by the operator and archived" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
sum="$(run_boss summary esc-chg --project "$P_E" --json)"
check_eq "summary: the level" "simple" "$(printf '%s' "$sum" | jq -r '.escalation.level')"
check_eq "summary: the raise with its round and efforts" "raise|3|high|max" \
  "$(printf '%s' "$sum" | jq -r '.escalation.steps[] | select(.type == "raise") | "\(.type)|\(.round)|\(.from.effort)|\(.to.effort)"')"
check_contains "summary: the accepted finding" "the parser drops the last line" "$(printf '%s' "$sum" | jq -r '.open_notes | join(" ")')"
check_eq "next change starts on the first step again" "null" "$(jq -r '.escalation // "null"' "$P_E/.boss/state.json")"

# The deadline rule follows the recommendation, the park rule parks the change.
new_stub_state esc-rule
P_R="$TMP/proj-esc-rule"
make_project "$P_R" $'[levels.simple]\napply = ["opencode@high"]\n\n[questions]\nunanswered = "deadline"\ndeadline_min = 1' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
mkdir -p "$P_R/.boss"
printf '{"active_change":"rule-a","phase":"review","branch":"boss/rule-a","base_branch":"master","escalation":{"change":"rule-a","ladder":[{"runner":"opencode","effort":"high"}],"step":0,"rounds":[{"round":3,"judgement":"stuck","non_cosmetic":1}],"events":[]},"last_review":{"round":3,"details":[{"id":"F1","kind":"behaviour","text":"broken"}]},"questions":[]}\n' >"$P_R/.boss/state.json"
lib_fn escalation_ask "$P_R" rule-a ladder_end 3 >/dev/null
check_eq "ask: the question is recorded as product with a recommendation" "product|Stop the change and leave it to the operator" \
  "$(jq -r '.questions[0] | "\(.category)|\(.recommendation)"' "$P_R/.boss/state.json")"
jq '.questions[0].asked_at_s = 1' "$P_R/.boss/state.json" >"$P_R/.boss/s.tmp" && mv "$P_R/.boss/s.tmp" "$P_R/.boss/state.json"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-chat.sh"; . "$1/runtime/bin/boss-escalation.sh"; questions_apply_deadline "$2"' _ "$ROOT" "$P_R" >/dev/null 2>&1
check_eq "deadline rule: the recommendation is followed" "Stop the change and leave it to the operator|deadline" \
  "$(jq -r '.questions[0].answer | "\(.choice)|\(.source)"' "$P_R/.boss/state.json")"
check_eq "answered question applies as stop" "stop" "$(lib_fn escalation_answer_apply "$P_R" rule-a)"
printf '{"active_change":"rule-a","questions":[{"id":"q-1","change":"rule-a","what":"escalation","category":"product","answer":null,"asked_at_s":1,"question":"x","options":["Continue with more review rounds"],"recommendation":"Continue with more review rounds"}],"pending_request":{"kind":"worker_question","answer":null,"context":{"questions":[{"id":"q-1"}]}}}\n' >"$P_R/.boss/state.json"
printf '[questions]\n' >/dev/null
sed -i 's|unanswered = "deadline"|unanswered = "park"|' "$P_R/boss.toml"
check_eq "park rule: the escalation question parks the change once other work is ready" "ready" \
  "$(printf -- '- [ ] other — pending\n' >"$P_R/openspec/queue.md"; BOSS_PARK_GRACE_S=0 env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-chat.sh"; question_park_due "$2" && echo ready || echo not' _ "$ROOT" "$P_R" 2>/dev/null)"

# --- grade message and bounded wait -------------------------------------------
new_stub_state esc-grade
P_G="$TMP/proj-esc-grade"
make_project "$P_G" "$LEVELS_OK" $'[roles]\nplan = "opencode"\napply = "opencode"'
mkdir -p "$P_G/.boss"
printf '{"active_change":"grade-a","phase":"apply"}\n' >"$P_G/.boss/state.json"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-chat.sh"; . "$1/runtime/bin/boss-escalation.sh"; grade_request_message "$2" grade-a' _ "$ROOT" "$P_G" >/dev/null 2>&1
check_eq "grade message: the chat session is asked once" "1" "$(jq -s '[.[] | select(.kind == "grade_needed")] | length' "$P_G/.boss/inbox.jsonl")"
check_contains "grade message: tells how to answer" "boss grade grade-a simple|hard" "$(jq -r 'select(.kind == "grade_needed") | .action' "$P_G/.boss/inbox.jsonl" | head -n 1)"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-chat.sh"; . "$1/runtime/bin/boss-escalation.sh"; grade_request_message "$2" grade-a' _ "$ROOT" "$P_G" >/dev/null 2>&1
check_eq "grade message: not repeated" "1" "$(jq -s '[.[] | select(.kind == "grade_needed")] | length' "$P_G/.boss/inbox.jsonl")"
P_G2="$TMP/proj-esc-grade2"
make_project "$P_G2" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
mkdir -p "$P_G2/.boss"
printf '{"active_change":"grade-b","phase":"apply"}\n' >"$P_G2/.boss/state.json"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-chat.sh"; . "$1/runtime/bin/boss-escalation.sh"; grade_request_message "$2" grade-b' _ "$ROOT" "$P_G2" >/dev/null 2>&1
check_eq "grade message: none without [levels]" "0" "$([ -f "$P_G2/.boss/inbox.jsonl" ] && jq -s 'length' "$P_G2/.boss/inbox.jsonl" || echo 0)"

# --- the order: normal rounds, raise, handover, question ---------------------------
new_stub_state esc-order
P_O="$TMP/proj-esc-order"
make_project "$P_O" $'[levels.simple]\napply = ["opencode@high", "opencode@max", "opencode2"]\n\n[runners.opencode2]\nkind = "opencode"\nmodel = "deepseek/deepseek-flash"\neffort = "high"\napply = "/openspec-apply-change {change}"' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_O/boss.toml"
seed_change "$P_O" ord-chg
git -C "$P_O" add openspec/changes/ord-chg
git -C "$P_O" commit -qm "seed ord-chg"
printf -- '- [ ] ord-chg — pending [level=simple]\n' >"$P_O/openspec/queue.md"
ESC_STATE="$STUB/session.json"; ESC_MSGS="$STUB/messages.json"; ESC_API="$STUB/api.log"; ESC_PROMPTS="$STUB/prompts.log"
printf '{"data":{"id":"ses-esc","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"high"},"time":{"busy":0,"idle":0}}}\n' >"$ESC_STATE"
printf '%s' '{"data":[],"cursor":{}}' >"$ESC_MSGS"
: >"$ESC_API"; : >"$ESC_PROMPTS"
jq -nc --arg new "$(printf "$F1" new)" --arg open "$(printf "$F1" open)" '
  [{verdict: "findings", findings: [($new | fromjson)], earlier: []},
   {verdict: "findings", findings: [($open | fromjson)], earlier: [{id: "F1", state: "open"}]}]' >"$STUB/review-rounds.json"
out="$(esc_run run_boss run --project "$P_O" --once --json)"
check_eq "order: ends with the question" "worker_question" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "order: grade, raise, handover, ask" "grade raise handover ask" "$(jq -r '[.escalation.events[].type] | join(" ")' "$P_O/.boss/state.json")"
check_eq "order: rounds of the steps" "3 5 7" "$(jq -r '[.escalation.events[] | select(.type != "grade") | .round] | join(" ")' "$P_O/.boss/state.json")"
check_eq "order: the handover file was written" "present" "$([ -f "$P_O/.boss/handover/ord-chg-1.md" ] && echo present || echo absent)"
check_eq "order: the new runner is the third step" "opencode2" "$(jq -r '.workers.apply.runner' "$P_O/.boss/state.json")"
check_contains "order: the new session was told to read the handover" "handover/ord-chg-1.md" "$(cat "$STUB/prompts.log" "$HERDR_STUB_LOG" 2>/dev/null; cat "$P_O/.boss/journal.md")"
check_eq "order: the question comes after the handover" "7" "$(jq -r '.escalation.events[] | select(.type == "ask") | .round' "$P_O/.boss/state.json")"

# --- raising the effort of a live Claude or Codex session ---------------------
new_stub_state esc-raise
P_RS="$TMP/proj-esc-raise"
make_project "$P_RS" "" $'[roles]\nplan = "opencode"\napply = "claude"'
mkdir -p "$P_RS/.boss"
raise_setup() {
  local kind="$1" old_effort="$2" runner worker
  runner="$(lib_fn resolve_runner_json "$P_RS" "$kind" | jq -c --arg e "$old_effort" '.effort = $e')"
  worker="$(jq -nc --arg kind "$kind" --arg fp "$(lib_fn runner_config_fingerprint "$runner")" --arg core "$(lib_fn runner_core_fingerprint "$runner")" \
    '{runner: $kind, kind: $kind, tab_id: "tab-old", pane_id: "pane-old", session_id: "ses-old", session_source: "herdr",
      config_fingerprint: $fp, config_core_fingerprint: $core, agent: "apply-x", started_at: "2026-01-01T00:00:00Z"}')"
  jq -nc --argjson w "$worker" '{active_change: "raise-a", phase: "review", workers: {apply: $w}, worker: $w}' >"$P_RS/.boss/state.json"
}
raise_run() {
  local kind="$1" effort="$2" runner
  runner="$(lib_fn resolve_runner_json "$P_RS" "$kind" | jq -c --arg e "$effort" '.effort = $e')"
  HERDR_AGENT_START_LOG="$STUB/agent-start.log" lib_fn ensure_role_worker "$P_RS" apply apply "$runner" raise-a apply-x "$P_RS"
}
for kind in claude codex; do
  raise_setup "$kind" medium
  : >"$STUB/agent-start.log"; : >"$STUB/ps.txt"
  out="$(BOSS_TURN_PS_FILE="$STUB/ps.txt" HERDR_STUB_PS_FILE="$STUB/ps.txt" HERDR_STUB_PS_AGENT="$kind" raise_run "$kind" high 2>"$STUB/raise.err")"; rc=$?; [ "$rc" = 0 ] || cat "$STUB/raise.err" >&2
  check_eq "raise $kind: effective" "0" "$rc"
  check_eq "raise $kind: same session id" "ses-old" "$(printf '%s' "$out" | jq -r '.session_id')"
  case "$kind" in
    claude) check_contains "raise $kind: resumed with the new effort" "--resume ses-old" "$(cat "$STUB/agent-start.log")"; check_contains "raise $kind: effort is a start argument" "--effort high" "$(cat "$STUB/agent-start.log")" ;;
    codex) check_contains "raise $kind: resumed with the new effort" "resume ses-old" "$(cat "$STUB/agent-start.log")"; check_contains "raise $kind: effort is a start argument" "model_reasoning_effort=high" "$(cat "$STUB/agent-start.log")" ;;
  esac
  check_eq "raise $kind: the worker record has the new effort" "high" "$(jq -r '.workers.apply.effort' "$P_RS/.boss/state.json")"
  check_contains "raise $kind: journalled" "raised to high in the same session" "$(cat "$P_RS/.boss/journal.md")"
  # An ineffective raise: the process runs with the old effort, nothing is prompted.
  raise_setup "$kind" medium
  printf '9100 1 0:00 0:01 %s --effort medium model_reasoning_effort=medium\n' "$kind" >"$STUB/ps-old.txt"
  out="$(BOSS_TURN_PS_FILE="$STUB/ps-old.txt" raise_run "$kind" high 2>/dev/null)"; rc=$?
  check_eq "raise $kind: ineffective stops with exit 4" "4" "$rc"
  check_eq "raise $kind: ineffective names the effort mismatch" "mismatch|effort_not_raised" "$(jq -r '"\(.model.effort_status)|\(.prompt_failure.kind)"' "$P_RS/.boss/state.json")"
  # The worker must not pass as one with the new effort: the next turn raises again.
  check_eq "raise $kind: an ineffective raise is not recorded as done" "effort-not-confirmed" "$(jq -r '.workers.apply.config_fingerprint' "$P_RS/.boss/state.json")"
done

# A command line longer than the terminal is wide must not be cut.
wide_out="$(COLUMNS=40 bash -c '. "$1/runtime/bin/boss-lib.sh"; exec 3>&1; bash -c "sleep 20; : $(printf "x%.0s" $(seq 1 300)) --effort max" & p=$!; sleep 0.3; turn_ps_table | grep "^ *$p "; kill $p' _ "$ROOT" 2>/dev/null)"
check_contains "process table: long command lines stay complete" "--effort max" "$wide_out"

# --- an earlier finding that stays open --------------------------------------------
new_stub_state esc-carry
P_CO="$TMP/proj-esc-carry"
make_project "$P_CO" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
mkdir -p "$P_CO/.boss"
printf '{"last_review":{"round":3,"details":[{"id":"F1","kind":"behaviour","text":"x breaks"},{"id":"F2","kind":"spec","text":"y differs"}]}}\n' >"$P_CO/.boss/state.json"
co="$(lib_fn escalation_carry_open "$P_CO" '{"verdict":"clean","findings":[],"earlier":[{"id":"F1","state":"open"},{"id":"F2","state":"fixed"}]}')"
check_eq "open finding: a clean verdict beside it does not count" "findings|F1|behaviour|open|x breaks|1" \
  "$(jq -r '"\(.verdict)|\(.findings[0].id)|\(.findings[0].kind)|\(.findings[0].state)|\(.findings[0].description)|\(.findings | length)"' <<<"$co")"
co="$(lib_fn escalation_carry_open "$P_CO" '{"verdict":"findings","findings":[{"id":"N1","kind":"cosmetic","description":"typo"}],"earlier":[{"id":"F1","state":"open"}]}')"
check_eq "open finding: cosmetic findings beside it are not accepted" "false" \
  "$(jq -c '{review: ., round: 4, escalate_after: 3}' <<<"$co" | esc_py cosmetic | jq -r '.accept')"
co="$(lib_fn escalation_carry_open "$P_CO" '{"verdict":"findings","findings":[{"id":"F1","kind":"behaviour","description":"again"}],"earlier":[{"id":"F1","state":"open"}]}')"
check_eq "open finding: listed again is not doubled" "1" "$(jq -r '.findings | length' <<<"$co")"
check_eq "open finding: all fixed and clean stays clean" "clean" \
  "$(lib_fn escalation_carry_open "$P_CO" '{"verdict":"clean","findings":[],"earlier":[{"id":"F1","state":"fixed"},{"id":"F2","state":"fixed"}]}' | jq -r .verdict)"

# --- handover to a new session ---------------------------------------------------
new_stub_state esc-hand
P_H="$TMP/proj-esc-hand"
make_project "$P_H" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
mkdir -p "$P_H/.boss"
LADDER_H='[{"runner":"opencode","effort":"max"},{"runner":"claude","effort":"high"}]'
jq -nc --argjson l "$LADDER_H" '{active_change: "hand-a", phase: "review", branch: "boss/hand-a", base_branch: "master",
  workers: {apply: {tab_id: "tab-old", session_id: "ses-old", runner: "opencode", kind: "opencode"}}, worker: {role: "apply", tab_id: "tab-old"},
  last_review: {round: 5, details: [{id: "F1", kind: "behaviour", text: "x breaks"}]},
  escalation: {change: "hand-a", ladder: $l, step: 0, step_round: 3, rounds: [{round: 4, ids: ["F1"], judgement: "stuck", step: 0}], events: []}}' >"$P_H/.boss/state.json"
DEC='{"action":"handover","to_step":1,"reason":"the change is stuck","why":"stuck"}'
BOSS_HANDOVER_ASK_OLD=0 lib_fn escalation_take_step "$P_H" hand-a "$DEC" 5 stuck '{}' >/dev/null 2>&1
HF1="$P_H/.boss/handover/hand-a-1.md"
check_eq "handover: the file exists" "present" "$([ -f "$HF1" ] && echo present || echo absent)"
check_contains "handover: names the open finding" "- [F1] (behaviour) x breaks" "$(cat "$HF1")"
check_contains "handover: names both steps" "To step: claude@high" "$(cat "$HF1")"
check_contains "handover: without help from the old session" "built from the recorded facts" "$(cat "$HF1")"
check_eq "handover: the old worker is gone and the step moved" "null|1|5|5" \
  "$(jq -r '"\(.workers.apply // "null")|\(.escalation.step)|\(.escalation.step_round)|\(.escalation.handover.round)"' "$P_H/.boss/state.json" | sed 's/^{}|/null|/')"
check_eq "handover: the next runner is the next step" "claude high" "$(lib_fn resolve_role_runner "$P_H" apply "" hand-a | jq -r '"\(.name) \(.effort)"')"
pre="$(lib_fn escalation_prompt_prefix "$P_H" hand-a "ORIGINAL APPLY PROMPT")"
check_contains "handover: the new session gets the apply prompt" "ORIGINAL APPLY PROMPT" "$pre"
check_contains "handover: the new session is told to read the file" "Read $HF1 first" "$pre"
lib_fn escalation_handover_done "$P_H"
check_eq "handover: the file is handed over once" "1" "$(lib_fn escalation_prompt_prefix "$P_H" hand-a "x" >/dev/null 2>&1; echo $?)"
# With the account of the old session.
jq '.escalation.step = 0 | .escalation.handover = null | .workers.apply = {tab_id: "tab-old", session_id: "ses-old", runner: "opencode", kind: "opencode"}' "$P_H/.boss/state.json" >"$P_H/.boss/s.tmp" && mv "$P_H/.boss/s.tmp" "$P_H/.boss/state.json"
printf 'I tried a lock and it deadlocks; try a queue.\n' >"$P_H/.boss/handover/hand-a-2.account.md"
BOSS_HANDOVER_ASK_OLD=0 lib_fn escalation_take_step "$P_H" hand-a "$DEC" 6 stuck '{}' >/dev/null 2>&1
check_contains "handover: with the account of the old session" "I tried a lock and it deadlocks" "$(cat "$P_H/.boss/handover/hand-a-2.md")"
check_eq "handover: events are recorded" "handover handover" "$(jq -r '[.escalation.events[].type] | join(" ")' "$P_H/.boss/state.json")"

# The command itself records the overrule for the next judged round.
P_OVR="$TMP/proj-overrule"
make_project "$P_OVR"
mkdir -p "$P_OVR/.boss"
printf '{"active_change":"ovr-a","escalation":{"change":"ovr-a","rounds":[{"round":1}]}}\n' >"$P_OVR/.boss/state.json"
check_eq "overrule command: recorded" "overruled" "$(run_boss escalation overrule --reason "it is progress" --project "$P_OVR" --json | jq -r '.status')"
check_eq "overrule command: for the next round" "2|it is progress|ovr-a" "$(jq -r '"\(.escalation.overrule.round)|\(.escalation.overrule.reason)|\(.active_change)"' "$P_OVR/.boss/state.json")"

finish_case
