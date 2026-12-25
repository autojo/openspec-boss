#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-escalation -- levels, grading and effort-first escalation of a change.
# Contains only function definitions; nothing runs when this file is sourced.
#
# The state of one change lives in .escalation (see runtime/lib/boss_escalation.py
# for the decisions): the ladder as it was at the start of apply, the current
# step, the judged review rounds and every grade, raise and handover.

# escalation_step_label <step-json> -- "runner@effort".
escalation_step_label() {
  jq -r '(.runner // "?") + (if (.effort // "") != "" then "@" + .effort else "" end)' <<<"$1"
}

# escalation_event_add <project> <type> <round> <reason> <from-json> <to-json> --
# record one grade, raise or handover on the change.
escalation_event_add() {
  local project="$1" type="$2" round="$3" reason="$4" from="${5:-null}" to="${6:-null}"
  state_update "$project" '
    .escalation.events = ((.escalation.events // []) + [{type: $t, round: $r, reason: $why, from: $f, to: $to, at: $at}])
    | .updated_at = $at' --arg t "$type" --argjson r "$round" --arg why "$reason" \
    --argjson f "$from" --argjson to "$to" --arg at "$(now_iso)"
}

# escalation_ensure <project> <change> [<explicit-runner>] -- fix the grade and
# the ladder of the change from the configuration of this moment. Later changes
# of boss.toml or of the queue entry have no effect on a started change.
escalation_ensure() {
  local project="$1" change="$2" explicit="${3:-}" state cfg level reason origin queue_level fixed grade ladder at
  state="$(state_read_json "$project")"
  if jq -e --arg c "$change" '.escalation.change == $c' <<<"$state" >/dev/null 2>&1; then return 0; fi
  cfg="$(config_json "$project")" || return 1
  queue_level="$(queue_entry_runners_json "$project" "$change" | jq -r '.level // empty')"
  grade="$(jq -c --arg c "$change" '.grades[$c] // null' <<<"$state")"
  if [ -n "$queue_level" ]; then
    level="$queue_level"; origin="queue"; reason="the queue entry names level $queue_level"
  elif [ "$grade" != "null" ]; then
    level="$(jq -r '.level' <<<"$grade")"; origin="$(jq -r '.origin // "chat"' <<<"$grade")"
    reason="$(jq -r '.reason // ""' <<<"$grade")"
  else
    level="hard"; origin="default"; reason="no grade was given before apply; treated as hard"
  fi
  fixed="$explicit"
  [ -n "$fixed" ] || fixed="$(jq -r '.change_runners.runners.apply // .change_runners.apply // empty' <<<"$state")"
  ladder="$(jq -nc --argjson cfg "$cfg" --arg level "$level" --arg fixed "$fixed" \
    '{config: $cfg, level: $level, fixed_runner: $fixed}' | escalation_py ladder)" || return 1
  at="$(now_iso)"
  state_update "$project" '
    .escalation = ($ladder + {change: $c, step: 0, step_round: 0, rounds: [], accepted: [], overrule: null,
      grade: {level: $level, reason: $reason, origin: $origin, at: $at},
      events: [{type: "grade", round: 0, reason: ($level + " (" + $origin + "): " + $reason), from: null,
                to: {level: $level}, at: $at}]})
    | .updated_at = $at' --argjson ladder "$ladder" --arg c "$change" --arg level "$level" \
    --arg reason "$reason" --arg origin "$origin" --arg at "$at" || return 1
  journal_append "$project" "change $change graded $level (source $origin): $reason; ladder $(jq -r '[.ladder[] | (.runner + (if (.effort // "") != "" then "@" + .effort else "" end))] | if length == 0 then "none (roles)" else join(" > ") end' <<<"$ladder")"
  event_emit "$project" "change-graded" "$change" "" "$level" "" "change $change graded $level ($origin): $reason" \
    "$(jq -nc --arg level "$level" --arg origin "$origin" --arg reason "$reason" --argjson l "$ladder" \
      '{level: $level, origin: $origin, reason: $reason, ladder: $l.ladder}')" || true
}

# grade_request_message <project> <change> -- ask the chat session to grade a
# planned change; it is treated as hard when nobody does before apply starts.
grade_request_message() {
  local project="$1" change="$2" state
  jq -e 'has("levels")' <<<"$(config_json "$project")" >/dev/null 2>&1 || return 0
  state="$(state_read_json "$project")"
  jq -e --arg c "$change" '(.grades[$c] // null) != null or .escalation.change == $c' <<<"$state" >/dev/null && return 0
  [ -z "$(queue_entry_runners_json "$project" "$change" | jq -r '.level // empty')" ] || return 0
  chat_message_add "$project" grade_needed "$change" \
    "Change $change is planned. Grade it simple or hard before apply starts: weigh its size, risk, unclear parts and affected areas. Without a grade it runs as hard." \
    "boss grade $change simple|hard --reason <why>" "" "grade:$change" '{}' || true
}

# cmd_grade <change> <simple|hard> --reason <text> [--origin chat|operator]
cmd_grade() {
  local project_name="" change="" level="" reason="" origin="chat" json_only=0 arg
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --reason) reason="${1:-}"; shift ;;
      --origin) origin="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) if [ -z "$change" ]; then change="$arg"; elif [ -z "$level" ]; then level="$arg"; else usage_error "unexpected argument: $arg"; fi ;;
    esac
  done
  case "$level" in simple|hard) ;; *) usage_error "usage: boss grade <change> simple|hard --reason <why> [--origin chat|operator] [--project <path>]" ;; esac
  case "$origin" in chat|operator) ;; *) usage_error "--origin must be chat or operator" ;; esac
  [ -n "$change" ] || usage_error "usage: boss grade <change> simple|hard --reason <why>"
  local project
  project="$(resolve_project "$project_name")"
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  if [ -n "$(queue_entry_runners_json "$project" "$change" | jq -r '.level // empty')" ]; then
    die_json "grade_fixed" "the queue entry of $change names its level; the chat session does not change it"
  fi
  if state_read_json "$project" | jq -e --arg c "$change" '.escalation.change == $c' >/dev/null 2>&1; then
    die_json "grade_locked" "the ladder of $change was fixed when apply started; a grade no longer changes it"
  fi
  state_update "$project" '.grades = ((.grades // {}) + {($c): {level: $l, reason: $r, origin: $o, at: $at}}) | .updated_at = $at' \
    --arg c "$change" --arg l "$level" --arg r "$reason" --arg o "$origin" --arg at "$(now_iso)" ||
    die_json "state_write_failed" "cannot record the grade of $change"
  journal_append "$project" "change $change graded $level by the $origin${reason:+: $reason}"
  if [ "$json_only" -eq 1 ]; then
    jq -nc --arg c "$change" --arg l "$level" --arg r "$reason" --arg o "$origin" '{status: "graded", change: $c, level: $l, reason: $r, origin: $o}'
  else
    printf 'graded %s as %s (%s)\n' "$change" "$level" "$origin"
  fi
}

# cmd_escalation overrule [<change>] --reason <text> -- the chat session
# considers the round judged as stuck to be progress; no raise happens for it.
cmd_escalation() {
  local sub="" project_name="" change="" reason="" json_only=0 arg
  sub="${1:-}"; [ $# -eq 0 ] || shift
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --reason) reason="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) [ -z "$change" ] || usage_error "unexpected argument: $arg"; change="$arg" ;;
    esac
  done
  [ "$sub" = "overrule" ] || usage_error "usage: boss escalation overrule [<change>] --reason <why> [--project <path>] [--json]"
  [ -n "$reason" ] || usage_error "boss escalation overrule needs --reason <why>"
  local project active
  project="$(resolve_project "$project_name")"
  active="$(state_read_json "$project" | jq -r '.active_change // empty')"
  [ -n "$change" ] || change="$active"
  [ -n "$change" ] && [ "$change" = "$active" ] || die_json "no_active_change" "change ${change:-none} is not the active change of $project"
  state_read_json "$project" | jq -e '.escalation.change == .active_change' >/dev/null ||
    die_json "no_escalation" "the change has no judged round yet"
  state_update "$project" '
    .escalation.overrule = {round: (((.escalation.rounds // []) | length) + 1), reason: $r, at: $at} | .updated_at = $at' \
    --arg r "$reason" --arg at "$(now_iso)" || die_json "state_write_failed" "cannot record the overrule"
  journal_append "$project" "escalation of $change overruled for the next judged round: $reason"
  if [ "$json_only" -eq 1 ]; then jq -nc --arg c "$change" --arg r "$reason" '{status: "overruled", change: $c, reason: $r}'
  else printf 'the next stuck judgement of %s is overruled: %s\n' "$change" "$reason"; fi
}

# escalation_review_details <review-result-json> -- findings with id, kind,
# text and state, and the verdict on the earlier ones.
escalation_review_details() {
  escalation_py normalize <<<"$1"
}

# escalation_carry_open <project> <verdict-json> -- an earlier finding that the
# reviewer calls open but does not list again stays a finding of this round with
# its old kind and text; a verdict "clean" next to it does not count as clean.
escalation_carry_open() {
  jq -c --argjson prev "$(escalation_previous_findings "$1")" '
    if .verdict != "clean" and .verdict != "findings" then . else
      ([(.findings // [])[] | objects | .id // empty]) as $listed
      | ([(.earlier // [])[] | objects | select((.state // "" | tostring | ascii_downcase) == "open") | .id]) as $open
      | [$prev[] | select((.id as $i | $open | index($i)) and (.id as $i | $listed | index($i) | not))
         | {id, kind, state: "open", description: .text}] as $carried
      | if ($carried | length) == 0 then . else .findings = ((.findings // []) + $carried) | .verdict = "findings" end
    end' <<<"$2"
}

# escalation_previous_findings <project> -- the findings of the last review that
# the next reviewer has to judge again: [{id, kind, text}].
escalation_previous_findings() {
  state_read_json "$1" | jq -c '(.last_review.details // []) | map({id, kind, text})'
}

# escalation_record_round <project> <change> <review-result-json> <round> --
# store the round and its judgement; prints the judgement JSON.
escalation_record_round() {
  local project="$1" change="$2" review="$3" round="$4" history limits judged record escalate_after
  limits="$(config_limits_json "$project")" || return 1
  escalate_after="$(jq -r '.escalate_after_rounds' <<<"$limits")"
  history="$(escalation_of "$project" "$change" | jq -c '.rounds // []')"
  record="$(jq -nc --argjson r "$review" --argjson h "$history" --argjson n "$round" '{round: $n, review: $r, history: $h}' | escalation_py record)" || return 1
  judged="$(jq -nc --argjson r "$review" --argjson h "$history" --argjson n "$round" --argjson e "$escalate_after" \
    '{round: $n, review: $r, history: $h, escalate_after: $e}' | escalation_py judge)" || return 1
  state_update "$project" '
    .escalation.rounds = ((.escalation.rounds // []) + [($rec + {judgement: $j.judgement, reasons: $j.reasons, step: (.escalation.step // 0)})])
    | .updated_at = $at' --argjson rec "$record" --argjson j "$judged" --arg at "$(now_iso)" || return 1
  printf '%s\n' "$judged"
}

# escalation_context_percent <project> <role> -- context use of the worker
# session in percent, or nothing when its harness does not report it.
escalation_context_percent() {
  local project="$1" role="${2:-apply}" worker kind sid out
  worker="$(state_read_json "$project" | jq -c --arg r "$role" '.workers[$r] // {}')"
  kind="$(jq -r '.kind // empty' <<<"$worker")"
  sid="$(jq -r '.session_id // empty' <<<"$worker")"
  [ -n "$sid" ] || return 0
  out="$(escalation_py context "$kind" "$sid" 2>/dev/null || true)"
  jq -r 'if .readable then .percent else empty end' <<<"$out" 2>/dev/null || true
}

# escalation_decide <project> <change> <round> <judgement> -- the next step
# JSON; see boss_escalation.py decide.
escalation_decide() {
  local project="$1" change="$2" round="$3" judgement="$4" limits esc percent
  limits="$(config_limits_json "$project")" || return 1
  esc="$(escalation_of "$project" "$change")"
  percent="$(escalation_context_percent "$project" apply)"
  jq -nc --argjson e "$esc" --argjson l "$limits" --argjson n "$round" --arg j "$judgement" --arg p "${percent:-}" '
    {ladder: ($e.ladder // []), step: ($e.step // 0), step_round: ($e.step_round // 0), round: $n, judgement: $j,
     rounds_per_step: $l.rounds_per_step, max_review_rounds: 100000, overrule: ($e.overrule // null),
     context_percent: (if $p == "" then null else ($p | tonumber) end),
     context_handover_percent: $l.context_handover_percent}' | escalation_py decide
}

# escalation_consume_overrule <project> -- the overrule applies once.
escalation_consume_overrule() {
  state_update "$1" '.escalation.overrule = null' >/dev/null 2>&1 || true
}

# worker_effort_in_process <pane> <kind> <effort> -- whether the agent process
# in the pane was really started with this effort. A session record names the
# effort only after the next answer, so the command line is the evidence that is
# available before the prompt.
worker_effort_in_process() {
  local pane="$1" kind="$2" effort="$3" roots rows
  roots="$(turn_pane_roots "$pane")"
  [ -n "$roots" ] || return 1
  rows="$(turn_ps_table | python3 "$(boss_turn_py)" tree --roots "$roots" --also "$roots" 2>/dev/null)" || return 1
  case "$kind" in
    claude) jq -e --arg e "$effort" 'any(.rows[]?; (.command | test("(^|[[:space:]])--effort(=|[[:space:]]+)" + $e + "([[:space:]]|$)")))' <<<"$rows" >/dev/null ;;
    codex) jq -e --arg e "$effort" 'any(.rows[]?; (.command | test("model_reasoning_effort=\"?" + $e + "\"?([[:space:]]|$)")))' <<<"$rows" >/dev/null ;;
    *) return 1 ;;
  esac
}

# worker_effort_confirmed <pane> <kind> <effort> -- the check above, repeated for
# a few seconds because the agent process may appear shortly after its tab.
worker_effort_confirmed() {
  local tries="${BOSS_EFFORT_CONFIRM_TRIES:-10}"
  while :; do
    worker_effort_in_process "$1" "$2" "$3" && return 0
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || return 1
    sleep_ms 500
  done
}

# worker_effort_not_raised <project> <role> <runner-json> <detail> -- no prompt
# goes out: the model state names the effort that is really in use.
worker_effort_not_raised() {
  local project="$1" role="$2" runner="$3" detail="$4" declared effort
  declared="$(jq -r '.model // empty' <<<"$runner")"
  effort="$(runner_effort_value "$runner")"
  state_update "$project" '
    .model = {declared: (if $d == "" then null else $d end), effort_declared: $e, status: "mismatch", unpinned: false,
              confirmed: null, effort_confirmed: null, effort_status: "mismatch", effort_actual: null, actual: null,
              source: "process", seen: [], model_switched: [], message: $detail, checked_at: $at}
    | .prompt_failure = {kind: "effort_not_raised", role: $role, effort_declared: $e, action: "failed", at: $at}
    | .updated_at = $at' --arg d "$declared" --arg e "$effort" --arg role "$role" --arg detail "$detail" --arg at "$(now_iso)" 8>&- || true
  journal_append "$project" "effort raise for the $role worker not effective: $detail; no prompt was sent"
}

# worker_raise_effort <project> <key> <role> <runner-json> <label> <agent> <cwd> <existing-worker-json>
# -- continue the session of a live worker with the effort of the runner. Prints
# the worker JSON. Returns 1 when the session cannot be continued (a fresh
# worker takes over) and 4 when the new effort could not be confirmed.
worker_raise_effort() {
  local project="$1" key="$2" role="$3" runner="$4" label="$5" agent="$6" cwd="$7" existing="$8"
  local kind sid effort resume_runner worker pane
  kind="$(jq -r '.kind // empty' <<<"$runner")"
  effort="$(runner_effort_value "$runner")"
  case "$kind" in
    opencode)
      # The model pin before the prompt sets the variant on the same session and
      # confirms it from the session record; it fails closed.
      worker="$(jq -c --arg fp "$(runner_config_fingerprint "$runner")" --arg e "$effort" '
        . + {config_fingerprint: $fp, effort: (if $e == "" then .effort else $e end),
             model: ((.model // {}) + {effort_declared: (if $e == "" then null else $e end)})}' <<<"$existing")"
      printf '%s\n' "$worker"
      return 0
      ;;
    claude|codex)
      sid="$(jq -r '.session_id // empty' <<<"$existing")"
      [ -n "$sid" ] || return 1
      close_tab "$(jq -r '.tab_id // empty' <<<"$existing")"
      resume_runner="$(jq -c --arg sid "$sid" '. + {resume_session: $sid}' <<<"$runner")"
      worker="$(exec 8>&-; start_worker_tab "$project" "$role" "$resume_runner" "$label" "$agent" "$cwd")" || return 1
      worker="$(jq -c --arg sid "$sid" --arg src "$(jq -r '.session_source // "herdr"' <<<"$existing")" \
        '. + {session_id: $sid, session_source: $src}' <<<"$worker")"
      pane="$(jq -r '.pane_id // empty' <<<"$worker")"
      if [ -n "$effort" ] && ! worker_effort_confirmed "$pane" "$kind" "$effort"; then
        worker_effort_not_raised "$project" "$role" "$runner" "the $kind process in the resumed session does not run with effort $effort"
        record_worker_state "$project" "$key" "$worker" "$runner" "$role" >/dev/null
        # The worker must not pass as one that runs with this effort: the next
        # turn sees a differing effort again and repeats the raise.
        state_update "$project" '.workers[$k].config_fingerprint = "effort-not-confirmed"' --arg k "$key" 8>&- || true
        return 4
      fi
      record_worker_state "$project" "$key" "$worker" "$runner" "$role"
      return 0
      ;;
  esac
  return 1
}

# handover_dir_for <project> -- where the handover files of the change live.
handover_dir_for() { printf '%s/.boss/handover\n' "$1"; }

# escalation_handover_write <project> <change> <from-step> <to-step> <round> <reason> <review-result>
# -- write .boss/handover/<change>-<n>.md from the recorded facts, with the
# account of the old session when it gave one. Prints the file path.
escalation_handover_write() {
  local project="$1" change="$2" from="$3" to="$4" round="$5" reason="$6" review="$7"
  local dir n file account="" state facts files
  dir="$(handover_dir_for "$project")"
  mkdir -p "$dir" 2>/dev/null || return 1
  n=1
  while [ -e "$dir/$change-$n.md" ]; do n=$((n + 1)); done
  file="$dir/$change-$n.md"
  [ ! -f "$dir/$change-$n.account.md" ] || account="$(cat "$dir/$change-$n.account.md" 2>/dev/null || true)"
  state="$(state_read_json "$project")"
  files="$(git -C "$project" diff --name-only "$(jq -r '.base_branch // "HEAD"' <<<"$state")"...HEAD 2>/dev/null | head -n 30 | jq -Rsc 'split("\n") | map(select(length > 0))' 2>/dev/null || printf '[]')"
  [ -n "$files" ] || files='[]'
  facts="$(jq -nc --argjson s "$state" --arg change "$change" --argjson from "$from" --argjson to "$to" \
    --argjson round "$round" --arg reason "$reason" --argjson files "$files" --arg help "$account" --argjson review "$review" '
    {change: $change, from: $from, to: $to, round: $round, reason: $reason, branch: $s.branch, phase: $s.phase,
     test: (if $s.last_test then "\($s.last_test.result // "?"), \($s.last_test.count // 0) executed" else null end),
     findings: ($s.last_review.details // []),
     attempts: [($s.escalation.rounds // [])[] | {round, ids, judgement, step}],
     files: $files, help: $help}')"
  escalation_py handover <<<"$facts" >"$file" || return 1
  printf '%s\n' "$file"
}

# escalation_handover_ask_old <project> <change> <runner-json> <n-file-stem> --
# the old session may still write what it tried; the runtime builds the file
# from the recorded facts either way.
escalation_handover_ask_old() {
  local project="$1" change="$2" runner="$3" stem="$4" prompt
  [ "${BOSS_HANDOVER_ASK_OLD:-1}" = "1" ] || return 0
  prompt="Another session takes over change \"$change\". Write a short account to $stem.account.md: what you tried, why it did not work and what you would try next. Write only that file, then end your turn."
  (exec 8>&-; run_apply_prompt "$project" "$change" "$runner" "$prompt" "") >/dev/null 2>&1 || true
}

# escalation_next_handover_stem <project> <change> -- the path stem of the next
# handover file (without .md).
escalation_next_handover_stem() {
  local dir n=1
  dir="$(handover_dir_for "$1")"
  mkdir -p "$dir" 2>/dev/null || true
  while [ -e "$dir/$2-$n.md" ]; do n=$((n + 1)); done
  printf '%s/%s-%s\n' "$dir" "$2" "$n"
}

# escalation_take_step <project> <change> <decision-json> <round> <reason-tag> <review-result>
# -- move the change to the next step of its ladder: a raise keeps the session,
# a handover writes the file and starts a new session. Sets ESCALATION_HANDOVER
# to the handover file when there is one.
escalation_take_step() {
  local project="$1" change="$2" decision="$3" round="$4" tag="$5" review="$6"
  local action to_step esc from to old_runner stem file why text
  ESCALATION_HANDOVER=""
  action="$(jq -r '.action' <<<"$decision")"
  to_step="$(jq -r '.to_step' <<<"$decision")"
  why="$(jq -r '.reason' <<<"$decision")"
  esc="$(escalation_of "$project" "$change")"
  from="$(jq -c '(.ladder // [])[.step // 0] // {}' <<<"$esc")"
  to="$(jq -c --argjson i "$to_step" '(.ladder // [])[$i] // {}' <<<"$esc")"
  if [ "$action" = "handover" ]; then
    old_runner="$(resolve_role_runner "$project" apply "" "$change")" || old_runner=""
    stem="$(escalation_next_handover_stem "$project" "$change")"
    if [ -n "$old_runner" ] && [ -n "$(state_read_json "$project" | jq -r '.workers.apply.tab_id // empty')" ]; then
      escalation_handover_ask_old "$project" "$change" "$old_runner" "$stem"
    fi
  fi
  state_update "$project" '
    .escalation.step = $to | .escalation.step_round = $round | .escalation.overrule = null
    | .updated_at = $at' --argjson to "$to_step" --argjson round "$round" --arg at "$(now_iso)" || return 1
  if [ "$action" = "handover" ]; then
    file="$(escalation_handover_write "$project" "$change" "$from" "$to" "$round" "$why" "$review")" || file=""
    close_worker_tabs_of_role "$project" apply
    state_update "$project" '
      .escalation.handover = {file: $f, round: $round, at: $at}
      | .workers.apply = null
      | (if (.worker.role // "") == "apply" then .worker = null else . end)
      | .updated_at = $at' --arg f "${file:-}" --argjson round "$round" --arg at "$(now_iso)" || true
    ESCALATION_HANDOVER="$file"
  fi
  escalation_event_add "$project" "$action" "$round" "$why ($tag)" "$from" "$to"
  text="change $change: $action in round $round, from $(escalation_step_label "$from") to $(escalation_step_label "$to"): $why ($tag)"
  journal_append "$project" "$text"
  event_emit "$project" "escalation-$action" "$change" "review" "$action" "" "$text" \
    "$(jq -nc --argjson f "$from" --argjson t "$to" --argjson n "$round" --arg why "$why" --arg tag "$tag" \
      '{from: $f, to: $t, round: $n, reason: $why, trigger: $tag}')" || true
  chat_message_add "$project" escalation "$change" \
    "$(if [ "$action" = "raise" ]; then
        printf 'Change %s is stuck in review round %s (%s). The same worker session continues with more effort: %s. Its context is kept.' "$change" "$round" "$why" "$(escalation_step_label "$to")"
      else
        printf 'Change %s is stuck in review round %s (%s). A new session takes over on %s with a written handover%s.' "$change" "$round" "$why" "$(escalation_step_label "$to")" "${ESCALATION_HANDOVER:+ ($ESCALATION_HANDOVER)}"
      fi)" \
    "Tell the operator briefly. If you think the round was progress after all, say so before the next round with: boss escalation overrule --reason <why>" \
    "" "escalation:$change:$round:$action" "$(jq -nc --argjson f "$from" --argjson t "$to" '{from: $f, to: $t}')" || true
}

# close_worker_tabs_of_role <project> <role> -- close the tab of one worker role.
close_worker_tabs_of_role() {
  local tab
  tab="$(state_read_json "$1" | jq -r --arg r "$2" '.workers[$r].tab_id // empty')"
  [ -z "$tab" ] || close_tab "$tab"
}

# escalation_prompt_prefix <project> <change> <apply-prompt> -- after a handover
# the new session has no memory: it gets the apply prompt and the file once.
escalation_prompt_prefix() {
  local project="$1" change="$2" original="$3" file
  file="$(escalation_of "$project" "$change" | jq -r '.handover.file // empty')"
  [ -n "$file" ] || return 1
  [ -z "$(escalation_of "$project" "$change" | jq -r '.handover.delivered_at // empty')" ] || return 1
  [ -z "$original" ] || printf '%s\n\n' "$original"
  printf 'Handover: an earlier session worked on change "%s" and could not finish it. Read %s first; it names the open findings, what was tried and why it failed. Its work is in this checkout; look at git status and git diff before you continue and do not start over.\n\n' "$change" "$file"
}

escalation_handover_done() {
  state_update "$1" 'if .escalation.handover then .escalation.handover.delivered_at = $at else . end' --arg at "$(now_iso)" >/dev/null 2>&1 || true
}

# escalation_findings_text <project> -- findings of the last review as text for
# the worker: "[id] (kind) text" per line.
escalation_findings_text() {
  state_read_json "$1" | jq -r '
    if ((.last_review.details // []) | length) > 0
    then .last_review.details[] | "[\(.id)] (\(.kind)) \(.text)"
    else (.last_review.findings // [])[] | if type == "string" then . else tostring end end'
}

# escalation_ask <project> <change> <why> <round> -- stop with an overview and
# ask the operator through a question; the project rule for unanswered questions
# (park or deadline) applies to it.
escalation_ask() {
  local project="$1" change="$2" why="$3" round="$4" state esc overview recommend judgement text id options
  state="$(state_read_json "$project")"
  esc="$(escalation_of "$project" "$change")"
  judgement="$(jq -r '(.rounds // []) | last | .judgement // "normal"' <<<"$esc")"
  overview="$(jq -r --argjson s "$state" '
    "Open findings: " + (([$s.last_review.details[]? | "[\(.id)] (\(.kind)) \(.text)"] | join("; ")) | if . == "" then "none recorded" else . end)
    + ". Rounds: " + (((.rounds // []) | map("\(.round): \(.judgement), \(.non_cosmetic) open") | join("; ")) | if . == "" then "none" else . end)
    + ". Steps taken: " + (((.events // []) | map(select(.type != "grade") | "\(.type) in round \(.round)") | join(", ")) | if . == "" then "none" else . end)' <<<"$esc")"
  if [ "$judgement" = "progressing" ]; then recommend="Continue with more review rounds"; else recommend="Stop the change and leave it to the operator"; fi
  text="Change $change is still not clean after $round review round(s) ($why). $overview. Recommendation: $recommend."
  options='["Continue with more review rounds","Accept the committed state and archive; the open findings go into the summary","Stop the change and leave it to the operator"]'
  state_update "$project" '
    ((.question_seq // 0) + 1) as $n
    | .question_seq = $n
    | .questions = ((.questions // []) + [{
        id: ("q-\($lp)\($n)-\($as)"), change: $c, category: "product", question: $q, options: $o, recommendation: $rec,
        asked_at: $at, asked_at_s: $as, manual: false, worker: {}, answer: null, delivered_at: null,
        token: $tok, phase: "review", what: "escalation", role: "apply", ahead: false}])
    | .updated_at = $at' --arg c "$change" --arg q "$text" --argjson o "$options" --arg rec "$recommend" \
    --arg at "$(now_iso)" --argjson as "$(chat_now_s)" --arg tok "$$-$(now_ms)" --arg lp "$(lane_id_part "$project")" ||
    die_json "state_write_failed" "could not record the escalation question for $change"
  id="$(state_read_json "$project" | jq -r --arg c "$change" '[.questions[] | select(.change == $c and .what == "escalation" and .answer == null)] | last | .id')"
  escalation_event_add "$project" ask "$round" "$why" null null
  journal_append "$project" "change $change asks the operator ($why) after $round review round(s): question $id"
  event_emit "$project" "escalation-ask" "$change" "review" "ask" "$id" "$text" "$(jq -nc --arg why "$why" '{reason: $why}')" || true
}

# escalation_answer_apply <project> <change> -- apply the answer to the question
# above. Prints continue, accept or stop; prints nothing when none is answered.
escalation_answer_apply() {
  local project="$1" change="$2" answered choice
  answered="$(questions_answered "$project" "$change" escalation)" || return 0
  choice="$(jq -r '.[0].answer.choice' <<<"$answered")"
  questions_mark_delivered "$project" "$change" escalation
  case "$choice" in
    Continue*) printf 'continue\n' ;;
    Accept*) printf 'accept\n' ;;
    *) printf 'stop\n' ;;
  esac
}

# escalation_summary_json <state-json> -- grade, steps and accepted findings of
# a finished change for its summary.
escalation_summary_json() {
  jq -c '
    (.escalation // {}) as $e
    | if ($e.change // "") == "" then null
      else {level: ($e.grade.level // null), origin: ($e.grade.origin // null), reason: ($e.grade.reason // null),
            steps: [($e.events // [])[] | select(.type != "grade")],
            accepted_cosmetic: [($e.accepted // [])[]]} end' <<<"$1"
}

# escalation_wait_for_grade <project> <change> -- the grade is needed for the
# first apply prompt, so the loop gives the chat session a short, bounded time
# to give it. It never waits without a live chat session, with a grade, a level
# in the queue or without [levels]; a stop request ends the wait.
escalation_wait_for_grade() {
  local project="$1" change="$2" wait_s waited=0 state
  wait_s="${BOSS_GRADE_WAIT_S:-90}"
  case "$wait_s" in ''|*[!0-9]*) wait_s=90 ;; esac
  [ "$wait_s" -gt 0 ] || return 0
  jq -e 'has("levels")' <<<"$(config_json "$project" 2>/dev/null || printf '{}')" >/dev/null 2>&1 || return 0
  state="$(state_read_json "$project")"
  jq -e --arg c "$change" '.escalation.change == $c' <<<"$state" >/dev/null 2>&1 && return 0
  [ -z "$(queue_entry_runners_json "$project" "$change" | jq -r '.level // empty')" ] || return 0
  [ "$(chat_binding_json "$project" 2>/dev/null | jq -r '.pane_id // empty' 2>/dev/null || true)" != "" ] || return 0
  journal_append "$project" "waiting up to ${wait_s}s for the chat session to grade $change"
  while [ "$waited" -lt "$wait_s" ]; do
    state_read_json "$project" | jq -e --arg c "$change" '(.grades[$c] // null) != null' >/dev/null 2>&1 && return 0
    stop_requested_now "$project" && return 0
    chat_session_gone "$project" && return 0
    sleep 2
    waited=$((waited + 2))
  done
  journal_append "$project" "no grade for $change within ${wait_s}s; it runs as hard"
}

# escalation_next_decision <project> <change> <reason> -- the next ladder step as
# a decision JSON (raise or handover); fails when the ladder has no further step.
escalation_next_decision() {
  local project="$1" change="$2" reason="$3" esc
  esc="$(escalation_of "$project" "$change")"
  jq -ec --arg why "$reason" '
    (.step // 0) as $i | (.ladder // []) as $l
    | select($i + 1 < ($l | length))
    | {action: (if $l[$i].runner == $l[$i + 1].runner then "raise" else "handover" end),
       to_step: ($i + 1), step: $i, reason: $why, from: $l[$i], to: $l[$i + 1]}' <<<"$esc"
}
