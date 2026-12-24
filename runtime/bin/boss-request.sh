#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-request -- operator request view and answer interface.

request_render_text() {
  local project="$1" out="$2"
  printf '%s' "$out" | jq -r '
    "project: \(.project)",
    "limits: max_apply_fix_rounds=\(.limits.max_apply_fix_rounds // 3) max_review_rounds=\(.limits.max_review_rounds // 10)",
    "effective limits: max_apply_fix_rounds=\(.effective_limits.max_apply_fix_rounds // 3) max_review_rounds=\(.effective_limits.max_review_rounds // 10)",
    (.budget_overrides // {} | to_entries[] |
      "budget override \(.key): base=\(.value.base_limit // "?") extra=\(.value.extra_rounds // 0) effective=\(.value.effective_limit // "?") source=\(.value.source // "continue-extra") request=\(.value.request_id // "-")"),
    (if .pending_request == null then
       "no pending operator request"
     else
       (.pending_request) as $r
       | "operator request: \($r.id) [\($r.status // "pending")]",
         "kind: \($r.kind)",
         "change: \($r.change // "-")",
         "phase: \($r.phase // "-")",
         "reason: \($r.reason // "")",
         (if (($r.context // null) | type) == "object" and (($r.context // {}) | length) > 0 then
            "context: \($r.context | tojson)"
          else empty end),
         "choices:",
         (($r.choices // [])[] |
           "  - \(.id): \(.label // .id) - \(.description // "")" +
           (if .requires_extra_rounds then " (requires --extra-rounds <n>)" else "" end) +
           "\n    command: \(.command // ("boss answer " + $r.id + " " + .id))"),
         "answer command: \($r.answer_command // ("boss answer " + $r.id + " <choice> [--extra-rounds <n>]"))",
         "resume command: \($r.resume_command // "boss resume") (\($r.consumes_with // "boss resume consumes the recorded answer"))",
         (if ($r.answer // null) != null then
            "answer: \($r.answer.choice)" +
            (if ($r.answer | has("extra_rounds")) and $r.answer.extra_rounds != null then " --extra-rounds \($r.answer.extra_rounds)" else "" end) +
            " (source \($r.answer.source // "-"), at \($r.answer.answered_at // "-"))"
          else "answer: (none)" end)
     end)'
}

cmd_request() {
  local project_name="" json_only=0 arg project state limits eff out change_name="" lane_reqs="[]" c lane lane_json lane_text=""
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --change) change_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) usage_error "unexpected argument: $arg" ;;
    esac
  done
  project="$(resolve_project "$project_name")"
  if [ -n "$change_name" ] && ! project_is_lane "$project"; then
    project="$(lane_project_for_change "$project" "$change_name")" ||
      die_json "change_not_found" "no lane for change $change_name in $project"
  fi
  if ! project_is_lane "$project"; then
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      lane="$(lane_project_for_change "$project" "$c")" || continue
      lane_json="$(state_read_json "$lane" | jq -c --arg c "$c" --arg wt "$lane" '{change: $c, worktree: $wt, pending_request: (.pending_request // null)} | select(.pending_request != null)')"
      [ -z "$lane_json" ] || lane_reqs="$(jq -c --argjson r "$lane_json" '. + [$r]' <<<"$lane_reqs")"
    done < <(lane_names "$project")
  fi
  state="$(state_read_json "$project")"
  limits="$(config_limits_json "$project")" || exit 1
  eff="$(operator_request_effective_limits_json "$limits" "$state")"
  out="$(jq -nc --arg project "$project" --argjson s "$state" \
    --argjson limits "$limits" --argjson eff "$eff" '
    {project: $project,
     pending_request: ($s.pending_request // null),
     last_request: ($s.last_request // null),
     limits: $limits,
     effective_limits: $eff,
     budget_overrides: ($s.budget_overrides // {})}')"
  # Open requests of lanes; the existing fields keep their meaning.
  [ "$lane_reqs" = "[]" ] || out="$(jq -c --argjson l "$lane_reqs" '. + {lane_requests: $l}' <<<"$out")"
  if [ "$json_only" -eq 1 ]; then
    printf '%s\n' "$out"
    return 0
  fi
  request_render_text "$project" "$out"
  if [ "$lane_reqs" != "[]" ]; then
    jq -r '.[] | "lane \(.change): operator request \(.pending_request.id) [\(.pending_request.status // "pending")] kind \(.pending_request.kind): \(.pending_request.reason)\n  answer: boss answer \(.pending_request.id) <choice>"' <<<"$lane_reqs"
  fi
}

cmd_answer() {
  local project_name="" json_only=0 arg project
  local request_id="" choice="" extra_set=0 extra_rounds="" source="operator" reason="" qids
  local state pending pending_id last_id answered at answer_json updated req
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      --extra-rounds)
        extra_set=1
        extra_rounds="${1:-}"
        [ $# -gt 0 ] && shift
        ;;
      --source) source="${1:-}"; [ $# -gt 0 ] && shift ;;
      --reason) reason="$(one_line "${1:-}")"; [ $# -gt 0 ] && shift ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *)
        if [ -z "$request_id" ]; then
          request_id="$arg"
        elif [ -z "$choice" ]; then
          choice="$arg"
        else
          usage_error "unexpected argument: $arg"
        fi
        ;;
    esac
  done
  if [ -z "$request_id" ] || [ -z "$choice" ]; then
    usage_error "usage: boss answer <id> <choice> [--extra-rounds <n>] [--source operator|chat-boss] [--reason <text>] [--project <path>] [--json]"
  fi
  case "$source" in
    operator|chat-boss) ;;
    *) die_json "invalid_answer_source" "--source must be operator or chat-boss" "$(jq -nc --arg s "$source" '{source: $s}')" ;;
  esac
  project="$(resolve_project "$project_name")"
  project="$(lane_route_id "$project" "$request_id")"
  state="$(state_read_json "$project")"
  # A question request, also of a parked change, is answered by question id.
  qids="$(jq -r --arg id "$request_id" '
    first((.pending_request, (.parked // [])[].request) | objects | select(.id == $id and .kind == "worker_question")
      | [.context.questions[].id] | join(" ")) // empty' <<<"$state")"
  case "$qids" in
    "") ;;
    *" "*) die_json "question_id_required" "request $request_id contains several questions; answer each by its id: $qids" \
        "$(jq -nc --arg id "$request_id" --arg q "$qids" '{request_id: $id, question_ids: ($q | split(" "))}')" ;;
    *) request_id="$qids" ;;
  esac
  case "$request_id" in
    q-*)
      [ "$extra_set" -eq 0 ] || die_json "invalid_request_choice" "--extra-rounds is not valid for a worker question" \
        "$(jq -nc --arg id "$request_id" '{request_id: $id}')"
      answer_question "$project" "$request_id" "$choice" "$source" "$reason" "$json_only"
      return 0
      ;;
  esac
  pending="$(printf '%s' "$state" | jq -c '.pending_request // null' 2>/dev/null || printf 'null')"
  if [ -z "$pending" ] || [ "$pending" = "null" ]; then
    last_id="$(printf '%s' "$state" | jq -r '.last_request.id // empty' 2>/dev/null || true)"
    if [ -n "$last_id" ] && [ "$request_id" = "$last_id" ]; then
      die_json "request_not_found" "operator request $request_id is not pending (it was already consumed or cancelled)" \
        "$(jq -nc --arg id "$request_id" '{request_id: $id}')"
    fi
    die_json "no_pending_request" "no operator request is pending for $project" \
      "$(jq -nc --arg id "$request_id" '{request_id: $id}')"
  fi
  pending_id="$(printf '%s' "$pending" | jq -r '.id // empty')"
  if [ "$request_id" != "$pending_id" ]; then
    die_json "request_not_found" "no pending operator request with id '$request_id' in $project (current: $pending_id)" \
      "$(jq -nc --arg id "$request_id" --arg current "$pending_id" '{request_id: $id, current_request_id: $current}')"
  fi
  answered="$(printf '%s' "$pending" | jq -r '(.answer // null) != null')"
  if [ "$answered" = "true" ]; then
    local stored_choice stored_extra want_extra
    stored_choice="$(printf '%s' "$pending" | jq -r '.answer.choice // empty')"
    stored_extra="$(printf '%s' "$pending" | jq -r 'if (.answer | has("extra_rounds")) and .answer.extra_rounds != null then (.answer.extra_rounds | tostring) else "" end')"
    want_extra="$extra_rounds"
    [ "$extra_set" -eq 1 ] || want_extra=""
    if [ "$choice" != "$stored_choice" ] || [ "$want_extra" != "$stored_extra" ]; then
      die_json "request_already_answered" "operator request $pending_id was already answered with '$stored_choice'" \
        "$(jq -nc --arg id "$pending_id" --arg choice "$stored_choice" --arg requested "$choice" \
          '{request_id: $id, answered_choice: $choice, requested_choice: $requested}')"
    fi
    updated="$pending"
    if [ "$json_only" -eq 1 ]; then
      jq -nc --arg project "$project" --arg id "$pending_id" --arg c "$stored_choice" \
        --argjson req "$updated" \
        --argjson er "$(printf '%s' "$pending" | jq -c '.answer.extra_rounds // null')" '
        {project: $project, status: "answered", request_id: $id, choice: $c,
         extra_rounds: $er, source: ($req.answer.source // "operator"),
         already_answered: true, request: $req}'
    else
      printf 'already answered: %s %s (source %s)\n' "$pending_id" "$stored_choice" "$(printf '%s' "$pending" | jq -r '.answer.source // "operator"')"
    fi
    return 0
  fi
  local valid requires_extra
  valid="$(printf '%s' "$pending" | jq -r --arg c "$choice" 'any(.choices[]?; .id == $c)')"
  if [ "$valid" != "true" ]; then
    die_json "invalid_request_choice" "choice '$choice' is not offered by operator request $pending_id" \
      "$(jq -nc --arg id "$pending_id" --arg choice "$choice" \
        --argjson choices "$(printf '%s' "$pending" | jq -c '[.choices[]?.id]')" \
        '{request_id: $id, choice: $choice, choices: $choices}')"
  fi
  requires_extra="$(printf '%s' "$pending" | jq -r --arg c "$choice" '(.choices[]? | select(.id == $c) | (.requires_extra_rounds // false))' | head -n 1)"
  if [ "$requires_extra" = "true" ]; then
    case "$extra_rounds" in
      ''|*[!0-9]*)
        die_json "invalid_extra_rounds" "choice '$choice' requires a positive integer --extra-rounds value" \
          "$(jq -nc --arg id "$pending_id" --arg value "$extra_rounds" '{request_id: $id, extra_rounds: $value}')"
        ;;
    esac
    extra_rounds="$(printf '%s' "$extra_rounds" | sed 's/^0*//')"
    case "$extra_rounds" in
      ''|0)
        die_json "invalid_extra_rounds" "choice '$choice' requires a positive integer --extra-rounds value" \
          "$(jq -nc --arg id "$pending_id" --arg value "0" '{request_id: $id, extra_rounds: $value}')"
        ;;
    esac
  else
    if [ "$extra_set" -eq 1 ]; then
      die_json "invalid_request_choice" "--extra-rounds is only valid for continue-extra; choice '$choice' does not take extra rounds" \
        "$(jq -nc --arg id "$pending_id" --arg choice "$choice" '{request_id: $id, choice: $choice}')"
    fi
    extra_rounds=""
  fi
  answer_authority_check "$project" "$pending_id" technical "$source" "$reason"
  at="$(now_iso)"
  if [ -n "$extra_rounds" ]; then
    answer_json="$(jq -nc --arg c "$choice" --arg src "$source" --arg r "$reason" --arg at "$at" --argjson er "$extra_rounds" \
      '{choice: $c, extra_rounds: $er, source: $src, answered_at: $at} + (if $r == "" then {} else {reason: $r} end)')"
  else
    answer_json="$(jq -nc --arg c "$choice" --arg src "$source" --arg r "$reason" --arg at "$at" \
      '{choice: $c, source: $src, answered_at: $at} + (if $r == "" then {} else {reason: $r} end)')"
  fi
  if ! state_update "$project" '
    .pending_request.status = "answered"
    | .pending_request.answer = $ans
    | .decisions = ((.decisions // []) + [{change: .pending_request.change, id: .pending_request.id, category: "request",
        question: .pending_request.reason, choice: $ans.choice, source: $ans.source, reason: ($ans.reason // null), at: $at}])
    | .updated_at = $at
  ' --argjson ans "$answer_json" --arg at "$at"; then
    die_json "state_write_failed" "could not record the answer for operator request $pending_id in $project"
  fi
  if [ -n "$extra_rounds" ]; then
    journal_append "$project" "operator request $pending_id answered: choice=$choice --extra-rounds $extra_rounds source=$source${reason:+ reason=$reason}; boss resume consumes the recorded answer"
  else
    journal_append "$project" "operator request $pending_id answered: choice=$choice source=$source${reason:+ reason=$reason}; boss resume consumes the recorded answer"
  fi
  event_emit "$project" "request-answered" "$(printf '%s' "$pending" | jq -r '.change // empty')" \
    "$(printf '%s' "$pending" | jq -r '.phase // empty')" "$choice" "$pending_id" \
    "operator request $pending_id answered: choice=$choice source=$source" \
    "$(jq -nc --arg kind "$(printf '%s' "$pending" | jq -r '.kind // empty')" --arg choice "$choice" \
      --arg source "$source" --argjson extra "$(printf '%s' "$answer_json" | jq -c '.extra_rounds // null')" \
      '{kind: $kind, choice: $choice, source: $source, extra_rounds: $extra}')" || true
  inbox_py inbox-mark "$project" handled-request "$source" "$pending_id" >/dev/null || true
  state="$(state_read_json "$project")"
  updated="$(printf '%s' "$state" | jq -c '.pending_request // null')"
  if [ "$json_only" -eq 1 ]; then
    jq -nc --arg project "$project" --arg id "$pending_id" --arg c "$choice" \
      --argjson req "$updated" \
      --argjson er "$(printf '%s' "$updated" | jq -c '.answer.extra_rounds // null')" '
      {project: $project, status: "answered", request_id: $id, choice: $c,
       extra_rounds: $er, source: $req.answer.source, already_answered: false, request: $req}'
  else
    printf 'answered: %s %s%s (run boss resume --project %s to consume it)\n' \
      "$pending_id" "$choice" \
      "$([ -n "$extra_rounds" ] && printf ' --extra-rounds %s' "$extra_rounds")" \
      "$project"
  fi
}
