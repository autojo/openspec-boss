#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-status -- status, queue, goal and journal views.

status_build_json_base() {
  local project="$1" cfg state queue goal journal_file journal_tail active_change next_change derived quota_json limits_json
  local effective_limits_json budget_overrides_json supervisor_json test_json="null" state_dir supervisor_mode view="null"
  local events_json chat_json machine_json
  machine_json="$(machine_status_for "$project")"
  cfg="$(config_json "$project")" || return 1
  limits_json="$(config_limits_json "$project" "$cfg")" || return 1
  state="$(state_read_json "$project")"
  effective_limits_json="$(operator_request_effective_limits_json "$limits_json" "$state")"
  budget_overrides_json="$(printf '%s' "$state" | jq -c '.budget_overrides // {}')"
  events_json="$(events_summary_json "$project" 10)"
  chat_json="$(chat_status_json "$project" 2>/dev/null || printf '{}')"
  supervisor_json="$(supervisor_overview_json "$project" 2>/dev/null || printf '{}')"
  [ -n "$supervisor_json" ] || supervisor_json='{}'
  supervisor_mode="$(jq -r '.mode // ""' <<<"$supervisor_json")"
  state_dir="$(state_dir_for "$project")"
  if [ -f "$state_dir/test-operation.json" ]; then
    test_json="$(jq -c 'objects' "$state_dir/test-operation.json" 2>/dev/null)" || test_json=null
    [ -n "$test_json" ] || test_json=null
  fi
  if [ -f "$state_dir/queue-view.json" ]; then
    view="$(jq -c 'objects' "$state_dir/queue-view.json" 2>/dev/null)" || view=null
    [ -n "$view" ] || view=null
  fi
  queue="$(queue_list_json "$project")"
  goal="$(goal_text_of "$project")"
  journal_file="$(journal_file_for "$project")"
  # jq reads the journal itself: a long one does not fit into an argument.
  [ -r "$journal_file" ] || journal_file=/dev/null
  journal_tail="$(awk 'NF' "$journal_file" | tail -n 20)"
  quota_json="$(quota_overview_json "$project" "$state" "$cfg" 2>/dev/null || printf '{}')"
  [ -n "$quota_json" ] || quota_json='{}'
  active_change="$(printf '%s' "$state" | jq -r '.active_change // .active.change // .change // empty')"
  next_change="$(printf '%s' "$queue" | jq -r --arg a "$active_change" '
    [ .[] | select(.change != $a) | select(.status == "pending" or .status == "active") | .change ] | .[0] // empty')"
  if [ "$supervisor_mode" != "queue" ] && [ -z "$next_change" ]; then
    next_change="$(printf '%s' "$state" | jq -r --arg a "$active_change" '
      if (.next_change // "") != "" and (.next_change // "") != $a then .next_change else empty end')"
  fi
  local lock_held=false lock_owner=null stopping=false
  if run_lock_held "$project"; then
    lock_held=true
    lock_owner="$(run_lock_owner "$project")" || lock_owner=null
    [ ! -f "$(stop_file_for "$project")" ] || stopping=true
  fi
  jq -nc --arg project "$project" --argjson cfg "$cfg" --argjson s "$state" \
    --argjson queue "$queue" --arg goal "$goal" --arg goal_reached "$(goal_reached_reason "$project" 2>/dev/null || true)" --rawfile journal_text "$journal_file" \
    --arg journal_tail "$journal_tail" --arg next_change "$next_change" \
    --argjson lock_held "$lock_held" --argjson lock_owner "$lock_owner" --argjson stopping "$stopping" --argjson quota "$quota_json" \
    --argjson limits "$limits_json" --argjson effective_limits "$effective_limits_json" \
    --argjson budget_overrides "$budget_overrides_json" \
    --argjson supervisor "$supervisor_json" --argjson view "$view" --argjson test "$test_json" \
    --argjson events "$events_json" --argjson chat "$chat_json" --argjson machine "$machine_json" \
    --argjson now "$(date +%s)" '
    def resolve_role($role; $change; $explicit):
      if ($explicit // "") != "" then {runner: $explicit, source: "cli"}
      else
        ($s.change_runners // null) as $snap
        | (($snap | type) == "object" and $change != ""
           and (($snap.change // "") == $change)) as $snap_ok
        | (if $snap_ok then
             ((($snap.runners // {})[$role] // $snap[$role]) // null)
           else null end) as $snap_runner
        | (if ($snap_ok and $snap_runner != null) then
             {runner: $snap_runner, source: "queue-snapshot"}
           elif $snap_ok then null
           else
             (([$queue[] | select(.change == $change)][0].runners // {})[$role] // null) as $qrunner
             | if $change != "" and $qrunner != null
               then {runner: $qrunner, source: "queue"} else null end
           end) as $picked
        | if $picked != null then $picked
          else
            (($cfg.roles // {})[$role]
              // (if $role == "review" then ($cfg.review // {}).runner else null end)
              // (if $role == "plan" then ($cfg.roles // {}).apply else null end)
              // null) as $def
            | if $def != null and $def != ""
              then {runner: $def, source: "default"}
              else {runner: null, source: null} end
          end
      end;
    ($s.active_change // $s.active.change // $s.change // null) as $active
    | (($active // (if $next_change == "" then null else $next_change end)) // "") as $eff_change
    | {
        plan: resolve_role("plan"; $eff_change; null),
        apply: resolve_role("apply"; $eff_change; null),
        review: resolve_role("review"; $eff_change; null)
      } as $effective_runners
    | (if $next_change == "" then null else
        {change: $next_change,
         runners: (([$queue[] | select(.change == $next_change)][0].runners // {}))}
       end) as $next_queue_runners
    | ($s.phase // $s.active.phase // null) as $phase
    | ($s.branch // $s.active.branch // null) as $branch
    | ($s.worker // $s.active.worker // null) as $worker
    | ($s.last_test // $s.active.last_test // null) as $last_test
    | ($s.last_review // $s.active.last_review // null) as $last_review
    | ($s.status // (if $active == null then "idle" else "active" end)) as $status
    | (if $lock_held and $test.change == $active and $phase == "test" and
          ($test.status == "running" or $test.status == "waiting_suite_lock" or $test.status == "stopping")
       then $test + {elapsed_s: (if $test.started_epoch then [$now - $test.started_epoch, 0] | max else null end)}
       else null end) as $test_now
    | (if $stopping or $supervisor.status == "stopping" then "stopping"
       elif $supervisor.status == "waiting_run_lock" then "waiting_run_lock"
       elif $test_now != null then
         if $test_now.status == "running" then "tests_running" else $test_now.status end
       elif $s.pending_request != null then "waiting_request"
       elif ($s.status // "") == "waiting_area" then "waiting_area"
       elif (($machine.waiting // []) | length) > 0 then "waiting_slot"
       elif ($quota.waiting_quota // false) then "waiting_quota"
       elif $supervisor.status == "backoff" then "backoff"
       elif ($lock_held or $supervisor.live) and $phase != null then $phase
       elif $supervisor.mode == "queue" and
         (["queue_drained", "stopped", "failed", "stale"] | index($supervisor.status)) != null then $supervisor.status
       else $status end) as $activity
    | {
        project: $project,
        status: (if $stopping or $supervisor.status == "stopping" then "stopping" else $status end),
        paused: ($s.paused // false),
        stop_requested: ($s.stop_requested // false),
        active_change: $active,
        phase: $phase,
        branch: $branch,
        activity: $activity,
        area_wait: ($s.area_wait // null),
        merge_conflict: ($s.merge.conflict // null),
        machine: $machine,
        current_test: $test_now,
        queue_run: (if $supervisor.mode == "queue" then
          {id: $supervisor.run_id, archived_count:
           (if $s.queue_run.id == $supervisor.run_id then ($s.queue_run.archived | length)
            else ($supervisor.archived_count // 0) end)}
          else null end),
        status_tab: (if $view.run_id == $supervisor.run_id then $view else null end),
        base_branch: ($s.base_branch // $s.active.base_branch // null),
        worker: $worker,
        last_test: $last_test,
        last_review: $last_review,
        last_result: ($s.last_result // null),
        settle_diagnostic: ($s.settle_diagnostic // null),
        turn_progress: ($s.turn_progress // null),
        last_turn: ($s.last_turn // null),
        plan: ($s.plan // null),
        plan_ahead: ($s.plan_ahead // null),
        goal_reached: (if $goal_reached == "" then null else {reason: $goal_reached} end),
        artifact_guard: ($s.artifact_guard // null),
        model: ($s.model // $worker.model // null),
        model_pin: ($s.model_pin // $worker.model_pin // null),
        limits: $limits,
        effective_limits: $effective_limits,
        unattended: $cfg.unattended,
        unattended_budget: ($s.unattended_budget // null),
        budget_overrides: $budget_overrides,
        budgets: {
          apply_fix_rounds: ($s.apply_fix_rounds // 0),
          max_apply_fix_rounds: $effective_limits.max_apply_fix_rounds,
          review_window_rounds: (($s.review_window_shas // []) | unique | length),
          max_review_rounds: $effective_limits.max_review_rounds
        },
        escalation: (if ($s.escalation // null) == null then null else
          ($s.escalation | {change, level: (.grade.level // null), grade, step: (.step // 0), ladder: (.ladder // []),
             current: ((.ladder // [])[.step // 0] // null), events: (.events // []), rounds: (.rounds // []),
             accepted: (.accepted // []), handover: (.handover // null)}) end),
        pending_request: ($s.pending_request // null),
        last_request: ($s.last_request // null),
        pending_fix: ($s.pending_fix // null),
        last_event: $events.last_event,
        last_event_id: $events.last_event_id,
        recent_events: $events.recent_events,
        unread_event_count: $events.unread_event_count,
        seen_event_id: $events.seen_event_id,
        chat: $chat,
        open_questions: [($s.questions // [])[] | select(.answer == null)],
        parked: [($s.parked // [])[] | {change, phase: .state.phase, branch: .state.branch, parked_at}],
        supervisor: $supervisor,
        quota: $quota,
        waiting_quota: ($quota.waiting_quota // false),
        resume_at: ($quota.resume_at // null),
        resume_at_iso: ($quota.resume_at_iso // null),
        quota_wait: ($quota.quota_wait // null),
        effective_runners: $effective_runners,
        next_queue_runners: $next_queue_runners,
        next_change: (if $next_change == "" then null else $next_change end),
        goal: (if $goal == "" then null else $goal end),
        queue: $queue,
        items: $queue,
        journal: ($journal_text | until(endswith("\n") | not; .[:-1])),
        journal_tail: ($journal_tail | split("\n") | map(select(length > 0))),
        active: $s.active,
        workers: ($s.workers // {}),
        roles: {
          plan: (($cfg.roles // {}).plan // null),
          apply: (($cfg.roles // {}).apply // null),
          review: (($cfg.roles // {}).review // ($cfg.review // {}).runner // null)
        },
        runners: ($cfg.runners // {}),
        lock: {path: ($project + "/.boss/run.lock"), held: $lock_held, owner_pid: $lock_owner},
        started_at: ($s.started_at // null),
        updated_at: ($s.updated_at // null)
      }'
}

# status_build_json <project> -- the status object. With lanes, it also lists
# every active change (lanes and the one in the checkout) in "active_changes"
# and the lanes in "lanes"; without lanes the object is the one it always was.
status_build_json() {
  local out lanes active waits
  out="$(status_build_json_base "$@")" || return 1
  if project_is_lane "$1"; then
    jq -c --arg home "$(project_home "$1")" --arg change "$(lane_field "$1" .change)" '. + {lane: {home: $home, change: $change}}' <<<"$out"
    return 0
  fi
  if ! lanes_mode "$1"; then printf '%s\n' "$out"; return 0; fi
  lanes="$(lanes_status_json "$1")"
  waits="$(supervisor_state_read_json "$1" | jq -c '.lane_waits // {}')"
  jq -c --argjson lanes "$lanes" --argjson waits "$waits" --arg limit "$(parallel_max_changes "$1" 2>/dev/null || printf 1)" '
    . + {lanes: $lanes,
         parallel: {max_changes: ($limit | tonumber? // 1), waiting_to_start: $waits},
         active_changes:
           ((if .active_change != null then
               [{change: .active_change, where: "checkout", worktree: null, phase: .phase, status: .status,
                 pending_request: .pending_request,
                 waiting_for: (if .pending_request != null then ("request " + .pending_request.id) else null end)}]
             else [] end)
            + [$lanes[] | select(.done | not)
               | {change, where: "worktree", worktree, phase, status, pending_request, waiting_for, area_wait}])}' <<<"$out"
}

cmd_events() {
  local project_name="" json_only=0 ack=0 tail_n=20 arg project file seen_file summary last_id tmp
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      --ack) ack=1 ;;
      --tail)
        tail_n=20
        if [ $# -gt 0 ]; then
          case "$1" in
            ''|*[!0-9]*) ;;
            *) tail_n="$1"; shift ;;
          esac
        fi
        ;;
      --tail=*)
        tail_n="${arg#--tail=}"
        case "$tail_n" in ''|*[!0-9]*) usage_error "--tail requires a non-negative integer" ;; esac
        ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) usage_error "unexpected argument: $arg" ;;
    esac
  done
  case "$tail_n" in ''|*[!0-9]*) usage_error "--tail requires a non-negative integer" ;; esac
  project="$(resolve_project "$project_name")"
  file="$(event_file_for "$project")"
  seen_file="$(events_seen_file_for "$project")"
  last_id=""
  if [ "$ack" -eq 1 ]; then
    last_id="$(events_jsonl_to_array "$file" | jq -r 'if length > 0 then .[-1].id else "" end' 2>/dev/null || true)"
    mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
    tmp="$(mktemp "${seen_file}.XXXXXX" 2>/dev/null || mktemp)" || return 1
    printf '%s\n' "$last_id" >"$tmp" && mv "$tmp" "$seen_file" || { rm -f "$tmp" 2>/dev/null; return 1; }
  fi
  summary="$(events_summary_json "$project" "$tail_n")"
  if [ "$json_only" -eq 1 ]; then
    printf '%s' "$summary" | jq -c --arg project "$project" --argjson ack "$([ "$ack" -eq 1 ] && printf true || printf false)" \
      --arg acked_id "$last_id" '
      {project: $project, events: .recent_events, recent_events: .recent_events,
       last_event: .last_event, last_event_id: .last_event_id,
       unread_event_count: .unread_event_count, total_event_count: .total_event_count,
       seen_event_id: .seen_event_id, acked: $ack,
       acked_event_id: (if $ack then (if $acked_id == "" then null else $acked_id end) else null end)}'
    return 0
  fi
  if [ "$ack" -eq 1 ]; then
    if [ -n "$last_id" ]; then
      printf 'acknowledged through: %s\n' "$last_id"
    else
      printf 'acknowledged: no events\n'
    fi
  fi
  printf '%s' "$summary" | jq -r '
    if (.recent_events | length) == 0 then "no events"
    else .recent_events[] |
      "\(.id // "-") \(.at // "-") \(.type // "?")" +
      (if (.change // "") != "" then " change=\(.change)" else "" end) +
      (if (.phase // "") != "" then " phase=\(.phase)" else "" end) +
      (if (.outcome // "") != "" then " outcome=\(.outcome)" else "" end) +
      (if (.request_id // "") != "" then " request=\(.request_id)" else "" end) +
      (if (.summary // "") != "" then " - \(.summary)" else "" end)
    end'
}

cmd_status() {
  local project_name="" json_only=0 arg project out
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) usage_error "unexpected argument: $arg" ;;
    esac
  done
  project="$(resolve_project "$project_name")"
  out="$(status_build_json "$project")" || exit 1
  if [ "$json_only" -eq 1 ]; then
    printf '%s\n' "$out"
    return 0
  fi
  printf 'project: %s\n' "$project"
  printf '%s\n' "$out" | jq -r '
    def sval: if . == null then "?" else tostring end;
    "status: \(.status)" +
    (if .paused then " (paused)" else "" end),
    "active change: \(.active_change // "-")",
    (if .last_event != null then
       "last event: \(.last_event.id) \(.last_event.at // "-") \(.last_event.type // "?")" +
       (if (.last_event.change // "") != "" then " change=\(.last_event.change)" else "" end) +
       (if (.last_event.phase // "") != "" then " phase=\(.last_event.phase)" else "" end) +
       (if (.last_event.outcome // "") != "" then " outcome=\(.last_event.outcome)" else "" end) +
       (if (.last_event.summary // "") != "" then " - \(.last_event.summary)" else "" end)
     else "last event: -" end),
    "unread events: \(.unread_event_count // 0)",
    (if (.recent_events | length) > 0 then
       "recent events:\n" + (.recent_events | map(
         "  - \(.id) \(.at // "-") \(.type // "?")" +
         (if (.change // "") != "" then " change=\(.change)" else "" end) +
         (if (.phase // "") != "" then " phase=\(.phase)" else "" end) +
         (if (.outcome // "") != "" then " outcome=\(.outcome)" else "" end) +
         (if (.summary // "") != "" then " - \(.summary)" else "" end)) | join("\n"))
     else empty end),
    (if .chat.bound != true then "chat session: none bound (boss start or boss attach)"
     elif .chat.pane_id == null then "chat session: bound without push target, \(.chat.unhandled_messages) unhandled message(s)"
     else "chat session: \(.chat.kind) in pane \(.chat.pane_id), " +
       (if .chat.reachable == true then "reachable (\(.chat.session_state))"
        elif .chat.reachable == false then "closed; run boss attach in a new session" else "state unknown" end) +
       ", \(.chat.unhandled_messages) unhandled message(s)" end),
    (.open_questions[]? | "open question \(.id) (change \(.change), \(.category)): \(.question)"),
    (.parked[]? | "parked: \(.change) at phase \(.phase // "-") on \(.branch // "-")"),
    (if (.lanes // null) != null then
       "changes (limit \(.parallel.max_changes)):",
       (.active_changes[] | "  - \(.change) [\(.where)] phase \(.phase // "-") \(.status // "-")" +
          (if .worktree != null then " worktree \(.worktree)" else "" end) +
          (if .waiting_for != null then ", waiting for \(.waiting_for)" else "" end) +
          (if .area_wait != null then ", waits for its areas: \(.area_wait.reason)" else "" end)),
       (.parallel.waiting_to_start | to_entries[] | "  - \(.key) waits to start: \(.value)")
     else empty end),
    "phase: \(.phase // "-")",
    "branch: \(.branch // "-")",
    (if .area_wait != null then "waiting for its areas since \(.area_wait.since // "?"): \(.area_wait.reason) (no worker slot used; not a standstill)" else empty end),
    (if .merge_conflict != null then "merge conflict (\(.merge_conflict.kind // "base")): \((.merge_conflict.files // []) | join(", "))" else empty end),
    (.machine.limits as $ml | .machine.waiting[]? | select(.type != "test")
      | "waiting for a \(.type) slot (limit \(if .type == "worker" then $ml.workers else "?" end), waiting since \(.since // "?"); not a standstill)"),
    (if (.machine.error // null) != null then "machine limits: \(.machine.error.message); the default limits apply" else empty end),
    (if .current_test.status == "waiting_suite_lock" then
       "test: waiting for suite lock (owner \(.current_test.holder.project // "unknown"), pid \(.current_test.holder.pid // "unknown"))"
     elif .current_test != null then
       "test: \(.current_test.status) (\(.current_test.elapsed_s // 0)s elapsed, timeout \(.current_test.timeout_s)s)",
       "test log: \(.current_test.log)"
     else empty end),
    (if .activity == "queue_drained" then "queue drained: \(.queue_run.archived_count) archived" else empty end),
    (if .worker != null then
      if (.worker | type) == "string" then "worker: \(.worker)"
      else "worker: \(.worker.role // "?") \(.worker.runner // "?") [\(.worker.kind // "?")] agent=\(.worker.agent // "-") state=\(.worker.state // "-") model=\(.worker.model_status // .worker.model.status // "unknown")" end
     else "worker: -" end),
    (if .last_test != null then
      if (.last_test | type) == "string" then "last test: \(.last_test)"
      else "last test: \(.last_test.result // "unknown") (executed \(.last_test.count // 0), failed \(.last_test.failed // 0))" end
     else "last test: -" end),
    (if .last_review != null then
      if (.last_review | type) == "string" then "last review: \(.last_review)"
      else "last review: \(.last_review.result // "unknown")" +
        (if .last_review.model then " by \(.last_review.model)" else "" end) +
        (if (.last_review.model_status // "") != "" then " (\(.last_review.model_status))" else "" end) end
     else "last review: -" end),
    (if .model != null then
       (.model) as $m
       | "model: \($m.status // "unknown")" +
         (if ($m.declared // null) != null then " declared=\($m.declared)" else "" end) +
         (if ($m.effort_declared // null) != null then " effort_declared=\($m.effort_declared)" else "" end) +
         (if ($m.actual // null) != null then " actual=\($m.actual)" else "" end) +
         (if ($m.effort_actual // null) != null then " effort_actual=\($m.effort_actual)" else "" end) +
         (if ($m.effort_status // "") != "" then " effort_status=\($m.effort_status)" else "" end) +
         (if (($m.model_switched // []) | length) > 0 then " model_switched=\(($m.model_switched // []) | map((.model // "?") + "#" + (.effort // "?")) | join(","))" else "" end)
     else empty end),
    (if .model_pin != null then
       (.model_pin) as $p
       | "model pin: action=\($p.action // "unknown")" +
         (if ($p.role // null) != null then " role=\($p.role)" else "" end) +
         (if ($p.session_id // null) != null then " session=\($p.session_id)" else "" end) +
         (if ($p.restored // false) then " restored=true" else " restored=false" end)
     else empty end),
    (if .turn_progress != null then
       "worker turn: running \((.turn_progress.idle_ms // 0) / 1000 | floor)s since the last progress (\(.turn_progress.mode // "?"), herdr \(.turn_progress.herdr_state // "?"))"
     else empty end),
    (if .settle_diagnostic != null then
       (.settle_diagnostic) as $sd
       | if ($sd.kind // "") == "codex" then
           "worker settle evidence: reason=\($sd.reason // "unknown") source=\($sd.source // "unknown") session_readable=\($sd.session_readable | sval) last_activity_at=\($sd.last_activity_at | sval) quiet_for_ms=\($sd.quiet_for_ms | sval) turn_complete=\($sd.turn_complete | sval) herdr_state=\($sd.herdr_state | sval) artifact_latest_ms=\($sd.artifact_latest_ms | sval)"
         else
           "worker settle evidence: reason=\($sd.reason // "unknown") active=\($sd.active | sval) jobs=\($sd.running_jobs | sval) delivered=\($sd.delivered | sval)" +
           (if $sd.delivered_by != null then " delivered_by=\($sd.delivered_by)" else "" end) +
           (if $sd.fallback != null then " fallback=\($sd.fallback | sval)" else "" end) +
           " delivered_at=\($sd.delivered_at | sval) idle_at=\($sd.idle_at | sval) busy=\($sd.busy | sval) idle=\($sd.idle | sval)" +
           (if $sd.outcome != null then " outcome=\($sd.outcome)" else "" end) +
           (if $sd.idle_outcome != null then " idle_outcome=\($sd.idle_outcome)" else "" end) +
           (if $sd.message_count != null then " messages=\($sd.message_count)" else "" end) +
           (if $sd.pages_read != null then " pages=\($sd.pages_read)" else "" end) +
           (if $sd.history_capped != null then " history_capped=\($sd.history_capped | sval)" else "" end) +
           (if $sd.elapsed_ms != null then " elapsed_ms=\($sd.elapsed_ms)" else "" end) +
           (if $sd.settled != null then " settled=\($sd.settled | sval)" else "" end)
         end
     else empty end),
    (if .artifact_guard != null then
       (.artifact_guard) as $ag
       | "artifact guard: outcome=\($ag.outcome // "unknown") elapsed_ms=\($ag.elapsed_ms // 0) active=\($ag.worker.active // false | sval) quiet_for_ms=\($ag.worker.quiet_for_ms // 0 | sval) artifacts_ready=\($ag.artifacts.ready // false | sval) artifact_mtimes=" + (((($ag.artifact_mtimes // []) | map("\(.path)@\(.mtime_ms // 0)") | join(","))))
     else empty end),
    "limits: max_apply_fix_rounds=\(.limits.max_apply_fix_rounds // 3) max_review_rounds=\(.limits.max_review_rounds // 10)",
    "effective limits: max_apply_fix_rounds=\(.effective_limits.max_apply_fix_rounds // 3) max_review_rounds=\(.effective_limits.max_review_rounds // 10)",
    (.budget_overrides // {} | to_entries[] |
      "budget override \(.key): base=\(.value.base_limit // "?") extra=\(.value.extra_rounds // 0) effective=\(.value.effective_limit // "?") source=\(.value.source // "continue-extra") request=\(.value.request_id // "-")"),
    "budget window: test-fix \(.budgets.apply_fix_rounds // 0)/\(.budgets.max_apply_fix_rounds // 3), review \(.budgets.review_window_rounds // 0)/\(.budgets.max_review_rounds // 10)",
    (if .escalation then .escalation |
      "level: \(.level // "none") (\(.grade.origin // "?"): \(.grade.reason // ""))"
        + (if (.ladder | length) > 0 then "; step \((.step // 0) + 1)/\(.ladder | length): \(.current.runner)" + (if (.current.effort // "") != "" then "@\(.current.effort)" else "" end) else "; no ladder, roles are used" end)
     else empty end),
    (.escalation.events[]? | select(.type != "grade") | "escalation: \(.type) in round \(.round): \(.reason)"),
    (if .unattended_budget then .unattended_budget |
      "extra windows used: test-fix \(.used.extra_test_fix_windows // 0)/\(.allowance.extra_test_fix_windows), review \(.used.extra_review_windows // 0)/\(.allowance.extra_review_windows)"
     else empty end),
    (if (.supervisor // {}) != {} then
       (.supervisor // {}) as $sup
       | "supervisor: \($sup.status // "stopped")" +
         (if ($sup.pid // null) != null then " (pid \($sup.pid))" else "" end) +
         (if ($sup.live // false) then " live" else " not-running" end) +
         (if ($sup.stale // false) then " stale" else "" end) +
         (if ($sup.child_pid // null) != null then " child=\($sup.child_pid)" +
            (if ($sup.child_mode // null) != null then " mode=\($sup.child_mode)" else "" end)
          else "" end) +
         (if ($sup.child_outcome // null) != null then " child_outcome=\($sup.child_outcome)" else "" end) +
         (if ($sup.waiting_request_id // null) != null then " waiting_request=\($sup.waiting_request_id)" else "" end) +
         (if $sup.status == "waiting_run_lock" then " owner_pid=\(.lock.owner_pid // "unknown")" else "" end) +
         (if ($sup.retry_attempt // 0) > 0 then " retry=\($sup.retry_attempt)" else "" end) +
         (if ($sup.next_retry_at // null) != null then " next_retry=\($sup.next_retry_at)" else "" end) +
         (if ($sup.last_error // null) != null then " error=\($sup.last_error)" else "" end) +
         (if ($sup.stop_reason // null) != null then " stop_reason=\($sup.stop_reason)" else "" end)
     else empty end),
    (if (.pending_request // null) != null then
       (.pending_request) as $r
       | "operator request: \($r.id) [\($r.status // "pending")]",
         "operator request kind: \($r.kind)",
         "operator request change: \($r.change // "-")",
         "operator request phase: \($r.phase // "-")",
         "operator request reason: \($r.reason // "")",
         "operator request choices: \((($r.choices // []) | map(.id + (if .requires_extra_rounds then " --extra-rounds <n>" else "" end)) | join(", ")))",
         (($r.choices // [])[] |
           "  choice \(.id): \(.label // .id) - \(.description // "") [\(.command // ("boss answer " + $r.id + " " + .id))]"),
         "operator request answer: \($r.answer_command // ("boss answer " + $r.id + " <choice> [--extra-rounds <n>]"))",
         "operator request resume: \($r.resume_command // "boss resume") (\($r.consumes_with // "boss resume consumes the recorded answer"))",
         (if ($r.answer // null) != null then
            "operator request answered: \($r.answer.choice) (source \($r.answer.source // "-"))"
          else "operator request answer: unanswered (boss resume records the default)" end)
     else empty end),
    (if (.quota // null) != null then
      (
        ((if ((.quota.providers // {}) | length) > 0 then .quota.providers
          elif (.quota.provider // null) != null then {(.quota.provider): {status: (.quota.status // "unknown"), windows: (.quota.windows // {})}}
          else {} end)
         | to_entries[]
         | (if (.value.windows.five_hour.used_percent // null) != null then ((.value.windows.five_hour.used_percent | tostring) + "%") else "unknown" end) as $u5
         | (if (.value.windows.week.used_percent // null) != null then ((.value.windows.week.used_percent | tostring) + "%") else "unknown" end) as $uw
         | "quota \(.key): \(.value.status // "unknown") (5h \($u5), week \($uw))"),
        (if (.quota.quota_wait // null) != null then
           (.quota.quota_wait.blocking_windows // []) as $bw
           | if ($bw | length) > 0 then
               "quota wait: " + ($bw | map(
                 ((.provider // "unknown") | tostring) + " " + ((.window // "unknown") | tostring) + " " +
                 (if .used_percent != null then ((.used_percent | tostring) + "%") else "unknown%" end) +
                 " (threshold \(.threshold_percent // "unknown")%)"
               ) | join(", ")) + " until " + ((.quota.resume_at_iso // .quota.resume_at // "unknown") | tostring)
             else
               "quota wait: " + ((.quota.provider // "unknown") | tostring) + " until " + ((.quota.resume_at_iso // .quota.resume_at // "unknown") | tostring)
             end
         else empty end),
        ((.quota.warnings // [])[] | "quota warning: \(.)")
      )
     else empty end),
    "effective runners: plan=\(.effective_runners.plan.runner // "-")[\(.effective_runners.plan.source // "-")] apply=\(.effective_runners.apply.runner // "-")[\(.effective_runners.apply.source // "-")] review=\(.effective_runners.review.runner // "-")[\(.effective_runners.review.source // "-")]",
    (if .next_queue_runners != null and (((.next_queue_runners.runners // {}) | length) > 0) then
       "next queue overrides: \(.next_queue_runners.change) " +
       ([["plan", (.next_queue_runners.runners.plan // null)],
         ["apply", (.next_queue_runners.runners.apply // null)],
         ["review", (.next_queue_runners.runners.review // null)]]
        | map(select(.[1] != null) | "\(.[0])=\(.[1])") | join(" "))
     else empty end),
    "next change: \(.next_change // "-")",
    (if .goal != null then "goal: \(.goal)" else "goal: -" end),
    (if .goal_reached != null then "goal reached: \(.goal_reached.reason)" else empty end),
    (if .plan != null then "plan: \(.plan.change) step \(.plan.step // "explore")" +
       (if (.plan.proof // {}) != {} then " (skills: " + ([.plan.proof | to_entries[] | "\(.key) \(.value)"] | join(", ")) + ")" else "" end) else empty end),
    (if .plan_ahead != null then "planning ahead: \(.plan_ahead.change) \(.plan_ahead.status // "")" else empty end),
    (if (.queue | length) > 0 then
      "queue:\n" + (.queue | map(
        "  - \(.change) [\(.status)]" +
        (if ((.runners // {}) | length) > 0 then
           " [" + ([["plan", (.runners.plan // null)], ["apply", (.runners.apply // null)], ["review", (.runners.review // null)]]
                   | map(select(.[1] != null) | "\(.[0])=\(.[1])") | join(" ")) + "]"
         else "" end)
      ) | join("\n"))
     else "queue: (empty)" end),
    (if (.journal_tail | length) > 0 then
      "journal:\n" + (.journal_tail | map("  " + .) | join("\n"))
     else "journal: (empty)" end)'
}

queue_view_open() {
  local project="$1" run_id="$2" state_dir view tab pane created workspace command tmp
  command -v herdr >/dev/null 2>&1 || { printf 'Herdr is unavailable\n' >&2; return 1; }
  state_dir="$(state_dir_for "$project")"
  if [ -f "$state_dir/queue-view.json" ]; then
    view="$(jq -c --arg id "$run_id" 'select(.run_id == $id)' "$state_dir/queue-view.json" 2>/dev/null)" || view=""
    tab="$(jq -r '.tab_id // empty' <<<"$view")"
    if [ -n "$tab" ] && herdr_raw tab get "$tab" >/dev/null; then
      printf '%s\n' "$view"
      return 0
    fi
  fi
  workspace="$(ensure_workspace "$project" "${project##*/}")" || return 1
  created="$(herdr_json tab create --workspace "$workspace" --cwd "$project" --label "Boss queue" --no-focus)" || return 1
  tab="$(jq -r '.tab.tab_id // empty' <<<"$created")"
  pane="$(jq -r '.root_pane.pane_id // empty' <<<"$created")"
  [ -n "$tab" ] && [ -n "$pane" ] || die_json "queue_view_failed" "Herdr did not return a tab and pane for $project"
  printf -v command '%q ' bash "$BOSS_RUNTIME_BIN" __queue-view-watch "$project" "$run_id" "$tab"
  if ! view="$(herdr_raw pane run "$pane" "$command")"; then
    printf '%s\n' "$view" >&2
    herdr_raw tab close "$tab" >/dev/null || true
    return 1
  fi
  view="$(jq -nc --arg id "$run_id" --arg tab "$tab" --arg pane "$pane" --arg workspace "$workspace" '
    {status:"available", run_id:$id, tab_id:$tab, pane_id:$pane, workspace_id:$workspace, label:"Boss queue"}')"
  tmp="$(mktemp "$state_dir/queue-view.XXXXXX")" || return 1
  printf '%s\n' "$view" >"$tmp" && mv "$tmp" "$state_dir/queue-view.json" || return 1
  printf '%s\n' "$view"
}

queue_watch_render() {
  jq -r '
    def sval: if . == null then "?" else tostring end;
    "Boss queue · \(.project)",
    (if .activity == "queue_drained" then "Queue drained · \(.queue_run.archived_count) archived"
     else "\(.activity) · \(.queue_run.archived_count // 0) archived" end),
    (if .active_change then "  \(.active_change) · \(.phase)" else empty end),
    (if .next_change then "Next: \(.next_change)" else empty end),
    (if .activity == "waiting_run_lock" then "Project lock owner: \(.lock.owner_pid // "unknown")" else empty end),
    (if .activity == "waiting_quota" then "Quota resumes at \(.resume_at_iso // .resume_at // "unknown")" else empty end),
    "Unread events: \(.unread_event_count // 0)",
    (if .last_event != null then
       "Last event: \(.last_event.type // "?")" +
       (if (.last_event.change // "") != "" then " \(.last_event.change)" else "" end) +
       (if (.last_event.outcome // "") != "" then " [\(.last_event.outcome)]" else "" end) +
       (if (.last_event.summary // "") != "" then " · \(.last_event.summary)" else "" end)
     else empty end),
    (if (.recent_events | length) > 0 then
       "Recent events: " + (.recent_events[-10:] | map(
         (.type // "?") +
         (if (.change // "") != "" then ":" + .change else "" end) +
         (if (.outcome // "") != "" then "[" + .outcome + "]" else "" end)) | join(" -> "))
     else empty end),
    (if .pending_request then "Request \(.pending_request.id): \(.pending_request.reason)" else empty end),
    (if .settle_diagnostic then
       (.settle_diagnostic) as $sd
       | if ($sd.kind // "") == "codex" then
           "Settle evidence: reason=\($sd.reason // "unknown") source=\($sd.source // "unknown") session_readable=\($sd.session_readable | sval) last_activity_at=\($sd.last_activity_at | sval) quiet_for_ms=\($sd.quiet_for_ms | sval) turn_complete=\($sd.turn_complete | sval)"
         else
           "Settle evidence: reason=\($sd.reason // "unknown") active=\($sd.active | sval) jobs=\($sd.running_jobs | sval) delivered=\($sd.delivered | sval)" +
           (if $sd.delivered_by != null then " delivered_by=\($sd.delivered_by)" else "" end) +
           (if $sd.fallback != null then " fallback=\($sd.fallback | sval)" else "" end) +
           " idle_at=\($sd.idle_at | sval)" +
           (if $sd.outcome != null then " outcome=\($sd.outcome)" else "" end) +
           (if $sd.idle_outcome != null then " idle_outcome=\($sd.idle_outcome)" else "" end) +
           (if $sd.message_count != null then " messages=\($sd.message_count)" else "" end) +
           (if $sd.pages_read != null then " pages=\($sd.pages_read)" else "" end) +
           (if $sd.history_capped != null then " history_capped=\($sd.history_capped | sval)" else "" end) +
           (if $sd.elapsed_ms != null then " elapsed_ms=\($sd.elapsed_ms)" else "" end)
         end
     else empty end),
    (if .artifact_guard then
       (.artifact_guard) as $ag
       | "Artifact guard: outcome=\($ag.outcome // "unknown") elapsed_ms=\($ag.elapsed_ms // 0) artifacts_ready=\($ag.artifacts.ready // false | sval)"
     else empty end),
    (if .supervisor.last_error then "Detail: \(.supervisor.last_error)" else empty end),
    (if .current_test.status == "waiting_suite_lock" then
      "Suite owner: \(.current_test.holder.project // "unknown") (pid \(.current_test.holder.pid // "unknown"))"
     elif .current_test then
      "Test · \(.current_test.elapsed_s // 0)s elapsed · timeout \(.current_test.timeout_s)s", "Log: \(.current_test.log)"
     else empty end)' <<<"$1"
}

queue_view_watch() {
  local project="$1" run_id="$2" tab="$3" status activity previous="" log
  trap 'exit 0' INT TERM HUP
  while :; do
    status="$(status_build_json "$project")" || return 1
    [ "$(jq -r '.queue_run.id // ""' <<<"$status")" = "$run_id" ] || return 0
    activity="$(jq -r '.activity' <<<"$status")"
    if [ "$activity" != "$previous" ]; then
      herdr_raw tab rename "$tab" "Boss · ${activity//_/ }" >/dev/null || true
      previous="$activity"
    fi
    [ ! -t 1 ] || printf '\033[H\033[2J'
    queue_watch_render "$status"
    log="$(jq -r '.current_test.log // ""' <<<"$status")"
    if [ -f "$log" ]; then printf '\n'; tail -n 10 -- "$log"; fi
    case "$activity" in queue_drained|stopped|failed|stale) return 0 ;; esac
    sleep 1
  done
}

queue_start() {
  local project="$1" json_only="$2" result run_id view active_change target_change
  git_repo_check "$project"
  active_change="$(state_read_json "$project" | jq -r '.active_change // .active.change // empty')"
  target_change="$active_change"
  [ -n "$target_change" ] || target_change="$(queue_next_change "$project")"
  if [ -n "$active_change" ]; then
    ensure_active_change_runners_snapshot "$project" "$active_change" || return 1
  elif [ -n "$target_change" ]; then
    change_runners_snapshot_json "$project" "$target_change" >/dev/null || return 1
  fi
  resolve_role_runner "$project" apply "" "$target_change" >/dev/null || return 1
  config_limits_json "$project" >/dev/null || return 1
  result="$(python3 "$(boss_process_py)" start-queue "$project" "$BOSS_RUNTIME_BIN" 8)" ||
    die_json "queue_start_failed" "cannot launch the queue supervisor for $project"
  run_id="$(jq -r '.run_id // empty' <<<"$result")"
  if [ -n "$run_id" ]; then
    view="$(python3 "$(boss_process_py)" queue-view "$project" "$BOSS_RUNTIME_BIN" "$run_id")" ||
      view='{"status":"unavailable","reason":"could not open the Herdr status tab"}'
    result="$(jq -c --argjson view "$view" '. + {status_tab:$view}' <<<"$result")" || return 1
  fi
  if [ "$json_only" -eq 1 ]; then
    printf '%s\n' "$result"
  else
    jq -r '"queue: \(.status) (\(.action), mode=\(.mode // "-"))" +
      (if .run_id then " run=\(.run_id)" else "" end) +
      (if .waiting_request_id then " request=\(.waiting_request_id)" else "" end) +
      (if .status_tab.tab_id then " tab=\(.status_tab.tab_id)"
       elif .status_tab then " tab unavailable: \(.status_tab.reason)" else "" end) +
      (if .log then " log=\(.log)" else "" end)' <<<"$result"
  fi
  jq -e '.action != "failed" and .status != "failed"' <<<"$result" >/dev/null
}

cmd_queue() {
  local sub="" project_name="" json_only=0 arg project
  if [ $# -gt 0 ]; then
    case "$1" in
      list|next|add|remove|set|run|plan) sub="$1"; shift ;;
    esac
  fi
  [ -n "$sub" ] || sub="list"
  local add_change="" add_status="pending" status_given=0
  local plan_value="" apply_value="" review_value="" have_plan=0 have_apply=0 have_review=0
  local origin_value="" scope_value="" have_origin=0 have_scope=0 level_value="" have_level=0
  local -a role_args=()
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      --status) add_status="${1:-}"; status_given=1; shift ;;
      --plan) plan_value="${1:-}"; have_plan=1; shift ;;
      --apply) apply_value="${1:-}"; have_apply=1; shift ;;
      --review) review_value="${1:-}"; have_review=1; shift ;;
      --origin) origin_value="${1:-}"; have_origin=1; shift ;;
      --scope) scope_value="${1:-}"; have_scope=1; shift ;;
      --level) level_value="${1:-}"; have_level=1; shift ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) if [ -z "$add_change" ]; then add_change="$arg"; else usage_error "unexpected argument: $arg"; fi ;;
    esac
  done
  if [ "$have_origin" -eq 1 ]; then
    case "$origin_value" in operator|derived) ;; *) usage_error "--origin must be operator or derived" ;; esac
  fi
  if [ "$have_level" -eq 1 ]; then
    case "$level_value" in simple|hard|none) ;; *) usage_error "--level must be simple, hard or none" ;; esac
  fi
  [ "$have_plan" -eq 0 ] || [ -n "$plan_value" ] || usage_error "--plan requires a runner name or 'none'"
  [ "$have_apply" -eq 0 ] || [ -n "$apply_value" ] || usage_error "--apply requires a runner name or 'none'"
  [ "$have_review" -eq 0 ] || [ -n "$review_value" ] || usage_error "--review requires a runner name or 'none'"
  if [ "$status_given" -eq 1 ]; then
    case "$add_status" in
      pending|done|active) ;;
      *) usage_error "--status must be pending, done or active" ;;
    esac
  fi
  [ "$have_plan" -eq 0 ] || role_args+=("plan=$plan_value")
  [ "$have_apply" -eq 0 ] || role_args+=("apply=$apply_value")
  [ "$have_review" -eq 0 ] || role_args+=("review=$review_value")
  [ "$have_level" -eq 0 ] || role_args+=("level=$level_value")
  [ "$have_origin" -eq 0 ] || role_args+=("origin=$origin_value")
  [ "$have_scope" -eq 0 ] || role_args+=("scope=$scope_value")
  project="$(resolve_project "$project_name")"
  case "$sub" in
    run)
      [ -z "$add_change" ] || usage_error "usage: boss queue run [--project <path>] [--json]"
      queue_start "$project" "$json_only"
      return
      ;;
    add)
      [ -n "$add_change" ] || usage_error "usage: boss queue add <change> [--status pending|done|active] [--plan <runner>] [--apply <runner>] [--review <runner>] [--level simple|hard] [--origin operator|derived] [--scope <text>]"
      if [ "${#role_args[@]}" -gt 0 ]; then
        queue_add_change "$project" "$add_change" "$add_status" "${role_args[@]}" >/dev/null
      else
        queue_add_change "$project" "$add_change" "$add_status" >/dev/null
      fi
      ;;
    plan)
      [ -n "$add_change" ] || usage_error "usage: boss queue plan <change>"
      plan_request "$project" "$add_change" || die_json "state_write_failed" "cannot record the planning request for $add_change"
      journal_append "$project" "the operator asked the boss to plan $add_change"
      ;;
    remove)
      [ -n "$add_change" ] || usage_error "usage: boss queue remove <change>"
      queue_remove_change "$project" "$add_change" >/dev/null
      ;;
    set)
      [ -n "$add_change" ] || usage_error "usage: boss queue set <change> [--status <status>] [--plan <runner|none>] [--apply <runner|none>] [--review <runner|none>] [--level simple|hard|none]"
      if [ "$status_given" -eq 1 ]; then
        if [ "${#role_args[@]}" -gt 0 ]; then
          queue_set_status "$project" "$add_change" "$add_status" "${role_args[@]}" >/dev/null
        else
          queue_set_status "$project" "$add_change" "$add_status" >/dev/null
        fi
      else
        if [ "${#role_args[@]}" -gt 0 ]; then
          queue_set_status "$project" "$add_change" "-" "${role_args[@]}" >/dev/null
        else
          queue_set_status "$project" "$add_change" "-" >/dev/null
        fi
      fi
      ;;
  esac
  local queue next
  queue="$(queue_list_json "$project")"
  if [ "$sub" = "next" ]; then
    next="$(queue_candidates_json "$project" | jq -r '.[0] // empty')"
    if [ "$json_only" -eq 1 ]; then
      jq -nc --arg project "$project" --arg next "$next" '{project: $project, next_change: (if $next == "" then null else $next end)}'
    else
      [ -n "$next" ] && printf '%s\n' "$next"
    fi
    return 0
  fi
  if [ "$json_only" -eq 1 ]; then
    jq -nc --arg project "$project" --argjson queue "$queue" \
      '{project: $project, queue: $queue, items: $queue}'
  else
    printf '%s' "$queue" | jq -r '.[] |
      "- [\(if .status == "done" then "x" else " " end)] \(.change) [\(.status)]" +
      (if ((.runners // {}) | length) > 0 then
         " [" + ([["plan", (.runners.plan // null)], ["apply", (.runners.apply // null)], ["review", (.runners.review // null)]]
                 | map(select(.[1] != null) | "\(.[0])=\(.[1])") | join(" ")) + "]"
       else "" end) +
      (if (.origin // "operator") == "derived" or (.scope // "") != "" then
         " {" + (.origin // "operator") + (if (.scope // "") != "" then ": " + .scope else "" end) + "}"
       else "" end)'
  fi
}

cmd_goal() {
  local sub="show" project_name="" json_only=0 arg project text="" goal_file
  if [ $# -gt 0 ]; then
    case "$1" in
      show|set|reached) sub="$1"; shift ;;
    esac
  fi
  local reason=""
  local -a words=()
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      --reason) reason="${1:-}"; shift ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) words+=("$arg") ;;
    esac
  done
  project="$(resolve_project "$project_name")"
  goal_file="$(goal_file_for "$project")"
  if [ "$sub" = "reached" ]; then
    [ -n "$(goal_text_of "$project")" ] || die_json "no_goal" "the project has no goal; set one with boss goal set <text>"
    [ -n "$reason" ] || usage_error "usage: boss goal reached --reason <which parts were implemented by which changes>"
    mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
    state_update "$project" '.goal_reached = {reason: $r, fingerprint: $fp, at: $at} | .updated_at = $at' \
      --arg r "$reason" --arg fp "$(goal_fingerprint "$project")" --arg at "$(now_iso)" ||
      die_json "state_write_failed" "cannot record that the goal is reached in $project"
    journal_append "$project" "goal reached: $(one_line "$reason")"
    event_emit "$project" "goal-reached" "" "" "goal_reached" "" "goal reached: $(one_line "$reason")" \
      "$(jq -nc --arg r "$reason" '{reason: $r}')" || true
    if [ "$json_only" -eq 1 ]; then
      jq -nc --arg project "$project" --arg reason "$reason" '{project: $project, status: "goal_reached", reason: $reason}'
    else
      printf 'goal reached: %s\nThe boss asks again only after the goal, the specs or the queue change.\n' "$reason"
    fi
    return 0
  fi
  if [ "$sub" = "set" ]; then
    [ "${#words[@]}" -gt 0 ] || usage_error "usage: boss goal set <text>"
    text="$(printf '%s ' "${words[@]}" | sed -e 's/[[:space:]]*$//')"
    mkdir -p "$(dirname "$goal_file")" 2>/dev/null || true
    printf '%s\n' "$text" >"$goal_file" || die_json "goal_write" "cannot write $goal_file"
    if [ "$json_only" -eq 1 ]; then
      jq -nc --arg project "$project" --arg goal "$text" --arg path "$goal_file" \
        '{project: $project, goal: $goal, path: $path, status: "set"}'
    else
      printf 'goal: %s\n' "$text"
    fi
    return 0
  fi
  text="$(goal_text_of "$project")"
  reason="$(goal_reached_reason "$project" 2>/dev/null || true)"
  if [ "$json_only" -eq 1 ]; then
    jq -nc --arg project "$project" --arg goal "$text" --arg reached "$reason" \
      '{project: $project, goal: (if $goal == "" then null else $goal end),
        goal_reached: (if $reached == "" then null else {reason: $reached} end)}'
  else
    [ -n "$text" ] && printf '%s\n' "$text"
    [ -z "$reason" ] || printf 'reached: %s\n' "$reason"
  fi
}

cmd_journal() {
  local project_name="" json_only=0 tail_n=20 change="" tag="" arg project file
  local -a words=()
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      --tail) tail_n="${1:-20}"; shift ;;
      --change) change="${1:-}"; shift ;;
      --tag) tag="${1:-}"; shift ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) words+=("$arg") ;;
    esac
  done
  project="$(resolve_project "$project_name")"
  file="$(journal_file_for "$project")"
  if [ "${#words[@]}" -gt 0 ]; then
    local text
    text="$(printf '%s ' "${words[@]}" | sed -e 's/[[:space:]]*$//')"
    local meta=""
    [ -n "$change" ] && meta="$meta change=$change"
    [ -n "$tag" ] && meta="$meta tag=$tag"
    journal_append "$project" "${text}${meta:+ ($(one_line "$meta"))}"
    if [ "$json_only" -eq 1 ]; then
      jq -nc --arg project "$project" --arg path "$file" --arg entry "$text" \
        '{project: $project, path: $path, status: "appended", entry: $entry}'
    else
      printf 'journal: appended to %s\n' "$file"
    fi
    return 0
  fi
  local content
  content=""
  [ -f "$file" ] && content="$(tail -n "$tail_n" "$file" 2>/dev/null || true)"
  if [ "$json_only" -eq 1 ]; then
    jq -nc --arg project "$project" --arg path "$file" --arg content "$content" \
      '{project: $project, path: $path, text: $content,
        entries: ($content | split("\n") | map(select(length > 0))),
        tail: $content}'
  else
    [ -n "$content" ] && printf '%s\n' "$content"
  fi
}
