#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-agent -- serialized boss-agent event handler and bounded decisions.

agent_wakeup_status() {
  local project="$1" event_id="$2"
  state_read_json "$project" | jq -r --arg eid "$event_id" \
    '.agent_policy.wakeups[$eid].status // empty' 2>/dev/null || true
}

agent_wakeup_result_json() {
  local project="$1" event_id="$2"
  state_read_json "$project" | jq -c --arg eid "$event_id" --arg project "$project" '
    (.agent_policy.wakeups[$eid] // null) as $w
    | if $w == null then null else
        {project: $project, event_id: $eid, status: $w.status,
         reason: ($w.reason // null), request_id: ($w.request_id // null),
         action: ($w.action // null), already_processed: true,
         wakeup: $w}
      end' 2>/dev/null || printf 'null\n'
}

agent_wakeup_record() {
  local project="$1" event_id="$2" status="$3" event_type="${4:-}" request_id="${5:-}" reason="${6:-}" extra="${7:-}"
  [ -n "$extra" ] || extra='{}'
  printf '%s' "$extra" | jq -e 'type == "object"' >/dev/null 2>&1 || extra='{}'
  local at
  at="$(now_iso)"
  state_update "$project" '
    . as $s
    | ($s.agent_policy // {}) as $p
    | (($s.active_change // $s.active.change // "") | if . == "" then ($p.change // null) else . end) as $active
    | .agent_policy = ($p + {
        change: $active,
        retries: ($p.retries // {}),
        extra_rounds_used: ($p.extra_rounds_used // {}),
        occurrence_retries: ($p.occurrence_retries // {}),
        wakeups: (($p.wakeups // {}) + {($eid): ({status: $status, at: $at,
          event_type: (if $etype == "" then null else $etype end),
          request_id: (if $rid == "" then null else $rid end),
          reason: (if $reason == "" then null else $reason end)} + $extra)}),
        last_decision: ($p.last_decision // null),
        last_heartbeat: ($p.last_heartbeat // null)
      })
    | .updated_at = $at
  ' --arg eid "$event_id" --arg status "$status" --arg etype "$event_type" \
    --arg rid "$request_id" --arg reason "$reason" --arg at "$at" --argjson extra "$extra" 2>/dev/null || true
}

agent_record_failure() {
  local project="$1" event_id="$2" event_json="$3" reason="$4" status="${5:-failed}"
  local event_type request_id pending_id journal_rid
  event_type="$(printf '%s' "$event_json" | jq -r '.type // empty' 2>/dev/null || true)"
  request_id="$(printf '%s' "$event_json" | jq -r '.request_id // empty' 2>/dev/null || true)"
  pending_id="$(state_read_json "$project" | jq -r '.pending_request.id // empty' 2>/dev/null || true)"
  journal_rid="${pending_id:-$request_id}"
  if [ "$(agent_wakeup_status "$project" "$event_id")" = "" ]; then
    agent_wakeup_record "$project" "$event_id" "$status" "$event_type" "$journal_rid" "$reason" '{}'
    journal_append "$project" "boss-agent fallback for event $event_id (${event_type:-event}): $reason; pending operator request ${journal_rid:-none} remains unanswered"
  fi
  return 0
}

agent_artifact_evidence_json() {
  local project="$1" pending_json="$2" event_json="$3"
  local change pause_at pause_ms ready_json late_json role state worker active=false guard_active=false diag_active=false worker_state=""
  change="$(printf '%s' "$pending_json" | jq -r '.change // empty' 2>/dev/null || true)"
  [ -n "$change" ] || change="$(printf '%s' "$event_json" | jq -r '.change // empty' 2>/dev/null || true)"
  pause_at="$(printf '%s' "$pending_json" | jq -r '.created_at // .context.at // empty' 2>/dev/null || true)"
  [ -n "$pause_at" ] || pause_at="$(printf '%s' "$event_json" | jq -r '.at // empty' 2>/dev/null || true)"
  pause_ms="$(printf '%s' "$pending_json" | jq -r '.created_at_ms // 0' 2>/dev/null || printf 0)"
  case "$pause_ms" in ''|*[!0-9]*|0) pause_ms=0 ;; esac
  if [ "$pause_ms" -eq 0 ] && [ -n "$pause_at" ]; then
    pause_ms="$(iso_to_ms "$pause_at" 2>/dev/null || printf 0)"
  fi
  case "$pause_ms" in ''|*[!0-9]*) pause_ms=0 ;; esac
  ready_json="$(artifacts_ready_json "$project" "$change" 2>/dev/null || printf '{"ready":false}')"
  late_json="$(python3 - "$project" "$change" "$pause_ms" <<'PY' 2>/dev/null || printf '[]\n'
import json, os, sys
project, change, pause_ms = sys.argv[1], sys.argv[2], int(sys.argv[3])
base = os.path.join(project, "openspec", "changes", change)
out = []
if pause_ms > 0 and os.path.isdir(base):
    for root, _dirs, files in os.walk(base):
        for name in files:
            path = os.path.join(root, name)
            try:
                mtime_ms = int(os.stat(path).st_mtime * 1000)
            except OSError:
                continue
            if mtime_ms > pause_ms:
                out.append({"path": os.path.relpath(path, project), "mtime_ms": mtime_ms})
out.sort(key=lambda item: (-item["mtime_ms"], item["path"]))
print(json.dumps(out))
PY
)"
  state="$(state_read_json "$project")"
  case "$change" in
    *) : ;;
  esac
  local phase
  phase="$(printf '%s' "$pending_json" | jq -r '.phase // .context.phase // empty' 2>/dev/null || true)"
  case "$phase" in
    explore) role="plan" ;;
    review) role="review" ;;
    *) role="apply" ;;
  esac
  if [ "$(printf '%s' "$pending_json" | jq -r '.kind // empty' 2>/dev/null || true)" = "artifacts_missing" ]; then
    role="plan"
  fi
  worker="$(printf '%s' "$state" | jq -c --arg r "$role" '(.workers[$r] // (if $r == "plan" then .plan_worker elif $r == "review" then .review_worker else .worker end) // null)' 2>/dev/null || printf 'null')"
  if [ "$worker" != "null" ] && [ -n "$worker" ]; then
    local pane_id agent_st
    pane_id="$(printf '%s' "$worker" | jq -r '.pane_id // empty' 2>/dev/null || true)"
    worker_state="$(printf '%s' "$worker" | jq -r '.state // empty' 2>/dev/null || true)"
    agent_st=""
    if [ -n "$pane_id" ]; then agent_st="$(agent_state_of "$pane_id" 2>/dev/null || true)"; fi
    case "$agent_st" in working|busy|in_progress) active=true ;; esac
    case "$worker_state" in working|busy|in_progress|active) active=true ;; esac
  fi
  guard_active="$(printf '%s' "$state" | jq -r '.artifact_guard.worker.active // false' 2>/dev/null || printf false)"
  [ "$guard_active" = "true" ] && active=true
  diag_active="$(printf '%s' "$state" | jq -r 'if ((.settle_diagnostic.active // false) == true) or ((.settle_diagnostic.running_jobs // 0) > 0) then "true" else "false" end' 2>/dev/null || printf false)"
  [ "$diag_active" = "true" ] && active=true
  local ready late_count confirmed
  ready="$(printf '%s' "$ready_json" | jq -r '.ready // false' 2>/dev/null || printf false)"
  late_count="$(printf '%s' "$late_json" | jq -r 'length' 2>/dev/null || printf 0)"
  case "$late_count" in ''|*[!0-9]*) late_count=0 ;; esac
  if [ "$ready" = "true" ] || [ "$late_count" -gt 0 ] || [ "$active" = "true" ]; then confirmed=true; else confirmed=false; fi
  jq -nc --argjson ready "$ready_json" --argjson late "$late_json" \
    --argjson active "$active" --argjson confirmed "$confirmed" \
    --arg pause_at "$pause_at" --argjson pause_ms "$pause_ms" --arg role "$role" --argjson worker "$worker" '
    {kind: "artifacts", ready: ($ready.ready // false),
     artifacts: $ready, late_artifacts: $late,
     active_worker: $active, worker_role: $role, worker: $worker,
     pause_at: (if $pause_at == "" then null else $pause_at end),
     pause_ms: $pause_ms, confirmed: $confirmed}'
}

agent_quiet_evidence_json() {
  local project="$1" pending_json="$2"
  local state role worker pane_id worker_kind sid agent_st diag
  local active=false quiet=false readable=false source="no_evidence"
  local diag_kind jobs=0 herdr_state="" diag_blocked=false
  state="$(state_read_json "$project")"
  role="$(printf '%s' "$pending_json" | jq -r '
    (.context.operation // .phase // "") as $op
    | if $op == "explore" then "plan" elif $op == "review" then "review" elif $op == "apply" or $op == "test" then "apply" else
        ((.phase // "") | if . == "explore" then "plan" elif . == "review" then "review" else "apply" end)
      end' 2>/dev/null || printf apply)"
  worker="$(printf '%s' "$state" | jq -c --arg r "$role" '(.workers[$r] // .worker // (if $r == "plan" then .plan_worker elif $r == "review" then .review_worker else null end) // null)' 2>/dev/null || printf 'null')"
  diag="$(printf '%s' "$state" | jq -c '.settle_diagnostic // null' 2>/dev/null || printf null)"
  if [ "$diag" != "null" ] && [ -n "$diag" ]; then
    diag_kind="$(printf '%s' "$diag" | jq -r '.kind // "opencode"' 2>/dev/null || printf opencode)"
    if [ "$diag_kind" = "codex" ]; then
      herdr_state="$(printf '%s' "$diag" | jq -r '.herdr_state // ""' 2>/dev/null || true)"
      if [ "$(printf '%s' "$diag" | jq -r 'if (.active // false) == true or ((.herdr_state // "") == "working") then "true" else "false" end' 2>/dev/null || printf false)" = "true" ]; then
        active=true
        source="codex-active"
      fi
      if [ "$(printf '%s' "$diag" | jq -r 'if (.session_readable // false) == true then "true" else "false" end' 2>/dev/null || printf false)" = "true" ]; then
        readable=true
      fi
      if [ "$active" != "true" ] && [ "$(printf '%s' "$diag" | jq -r 'if (.session_readable // false) == true or ((.herdr_state // "") | IN("idle","done","blocked")) or ((.quiet_for_ms // 0) > 0) then "true" else "false" end' 2>/dev/null || printf false)" = "true" ]; then
        quiet=true; readable=true; source="codex-evidence"
      elif [ "$active" != "true" ] && [ "$readable" = "true" ]; then
        source="codex-readable"
      elif [ "$active" != "true" ]; then
        source="codex-unproven"
      fi
    else
      local diag_reason diag_active_flag diag_busy diag_idle diag_unproven=false
      diag_reason="$(printf '%s' "$diag" | jq -r '.reason // ""' 2>/dev/null || true)"
      diag_active_flag="$(printf '%s' "$diag" | jq -r 'if .active == true then "true" else "false" end' 2>/dev/null || printf false)"
      jobs="$(printf '%s' "$diag" | jq -r 'if (.running_jobs // .jobs // null) == null then "" else (.running_jobs // .jobs | tostring) end' 2>/dev/null || true)"
      case "$jobs" in ''|*[!0-9]*) jobs="" ;; esac
      diag_busy="$(printf '%s' "$diag" | jq -r 'if (.busy // null) == null then "" else (.busy | tostring) end' 2>/dev/null || true)"
      diag_idle="$(printf '%s' "$diag" | jq -r 'if (.idle // null) == null then "" else (.idle | tostring) end' 2>/dev/null || true)"
      case "$diag_busy" in ''|*[!0-9]*) diag_busy="" ;; esac
      case "$diag_idle" in ''|*[!0-9]*) diag_idle="" ;; esac
      case "$diag_reason" in
        session_unreadable|unreadable_*|preprompt_busy|preprompt_timeout) diag_unproven=true ;;
      esac
      if [ "$diag_active_flag" = "true" ] || { [ -n "$jobs" ] && [ "$jobs" -gt 0 ]; }; then
        active=true; quiet=false; readable=false; source="opencode-active"; diag_blocked=true
      elif [ -n "$diag_busy" ] && [ -n "$diag_idle" ] && [ "$diag_busy" -gt "$diag_idle" ]; then
        active=true; quiet=false; readable=false; source="opencode-busy"; diag_blocked=true
      elif [ "$diag_unproven" = "true" ]; then
        quiet=false; readable=false; source="opencode-unproven"; diag_blocked=true
      elif [ "$(printf '%s' "$diag" | jq -r 'if .active == false then "true" else "false" end' 2>/dev/null || printf false)" = "true" ] && [ "$jobs" = "0" ]; then
        quiet=true; readable=true; source="opencode-evidence"
      else
        quiet=false; readable=false; source="opencode-unproven"; diag_blocked=true
      fi
    fi
  fi
  if [ "$worker" != "null" ] && [ -n "$worker" ]; then
    pane_id="$(printf '%s' "$worker" | jq -r '.pane_id // empty' 2>/dev/null || true)"
    worker_kind="$(printf '%s' "$worker" | jq -r '.kind // empty' 2>/dev/null || true)"
    sid="$(worker_opencode_session_id "$worker" 2>/dev/null || true)"
    if [ -n "$pane_id" ]; then
      agent_st="$(agent_state_of "$pane_id" 2>/dev/null || true)"
      case "$agent_st" in
        idle|done|blocked)
          if [ "$active" != "true" ] && [ "$diag_blocked" != "true" ]; then
            quiet=true; readable=true; source="herdr-$agent_st"
          fi
          ;;
        working|busy)
          quiet=false; active=true; readable=false; source="herdr-$agent_st"
          ;;
      esac
    fi
    if [ "$worker_kind" = "opencode" ] && [ -n "$sid" ]; then
      local active_json oc_rc
      if active_json="$(opencode_session_active_json 2>/dev/null)"; then
        opencode_session_is_active "$sid" >/dev/null 2>&1; oc_rc=$?
        if [ "$oc_rc" -eq 0 ]; then
          quiet=false; active=true; readable=false; source="opencode-active-session"
        elif [ "$oc_rc" -eq 1 ]; then
          local job_count=""
          if job_count="$(opencode_session_running_job_count "$sid" 2>/dev/null)"; then
            if [ "$job_count" -eq 0 ] 2>/dev/null; then
              if [ "$active" != "true" ]; then quiet=true; readable=true; active=false; diag_blocked=false; source="opencode-quiet-session"; fi
            else
              quiet=false; active=true; readable=false; source="opencode-running-jobs"
            fi
          elif [ "$source" = "no_evidence" ]; then
            source="opencode-unreadable"
          fi
        fi
      elif [ "$source" = "no_evidence" ]; then
        source="opencode-unreadable"
      fi
    fi
  fi
  jq -nc --argjson quiet "$quiet" --argjson readable "$readable" --argjson active "$active" \
    --arg source "$source" --arg role "$role" --argjson worker "$worker" \
    '{kind: "worker_quiet", quiet: $quiet, readable: $readable, active: $active,
      source: $source, worker_role: $role, worker: $worker}'
}

# agent_decision_apply <project> <event-json> <decision-json> -- validate and
# enforce the bounded policy before recording any autonomous answer. Prints a
# compact result JSON; returns 0 for a processed observation/escalation or
# recorded answer, 1 for a rejected/invalid decision.
agent_decision_apply() {
  local project="$1" event_json="$2" decision="$3"
  local event_id event_type state pending pending_id pending_kind active phase choices action reason evidence
  local request_id extra_rounds evidence_json
  local agent_cfg max_retries max_extra policy used remaining n mode
  local artifact_evidence quiet_evidence confirmed=0 validation_error="" transient=false
  local answer_json wakeup_json decision_json remaining_cap remaining_cap_text extra_arg
  local retries_before extra_before active_change result_choice
  event_id="$(printf '%s' "$event_json" | jq -r '.id // empty' 2>/dev/null || true)"
  event_type="$(printf '%s' "$event_json" | jq -r '.type // empty' 2>/dev/null || true)"
  if ! printf '%s' "$decision" | jq -e 'type == "object"' >/dev/null 2>&1; then
    agent_record_failure "$project" "$event_id" "$event_json" "invalid decision JSON: expected one JSON object" "rejected"
    jq -nc --arg project "$project" --arg eid "$event_id" \
      '{project: $project, event_id: $eid, status: "rejected", reason: "invalid_decision_json"}'
    return 1
  fi
  action="$(printf '%s' "$decision" | jq -r '.action // empty' 2>/dev/null || true)"
  reason="$(printf '%s' "$decision" | jq -r '.reason // empty' 2>/dev/null || true)"
  request_id="$(printf '%s' "$decision" | jq -r '.request_id // empty' 2>/dev/null || true)"
  extra_rounds="$(printf '%s' "$decision" | jq -r 'if (.extra_rounds // null) == null then "" else (.extra_rounds | tostring) end' 2>/dev/null || true)"
  evidence_json="$(printf '%s' "$decision" | jq -c '
    (if (.evidence // null) == null then []
     elif (.evidence | type) == "string" then [.evidence]
     elif (.evidence | type) == "array" then .evidence
     else [] end)
    | map(select(type == "string" and length > 0))' 2>/dev/null || printf '[]')"
  state="$(state_read_json "$project")"
  pending="$(printf '%s' "$state" | jq -c '.pending_request // null' 2>/dev/null || printf null)"
  pending_id="$(printf '%s' "$pending" | jq -r '.id // empty' 2>/dev/null || true)"
  pending_kind="$(printf '%s' "$pending" | jq -r '.kind // empty' 2>/dev/null || true)"
  active="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty' 2>/dev/null || true)"
  phase="$(printf '%s' "$state" | jq -r '.phase // empty' 2>/dev/null || true)"
  agent_cfg="$(config_agent_json "$project" 2>/dev/null || printf '{}')"
  max_retries="$(printf '%s' "$agent_cfg" | jq -r '.max_auto_retries // 2' 2>/dev/null || printf 2)"
  max_extra="$(printf '%s' "$agent_cfg" | jq -r '.max_auto_extra_rounds // 2' 2>/dev/null || printf 2)"
  local policy_json policy_change retries_used extra_used
  policy_json="$(agent_policy_view_json "$project" "$(config_json "$project" 2>/dev/null || printf '{}')" "$state" 2>/dev/null || printf '{}')"
  policy_change="$(printf '%s' "$policy_json" | jq -r '.change // empty' 2>/dev/null || true)"
  retries_before="$(printf '%s' "$policy_json" | jq -r --arg k "$pending_kind" '.retries[$k] // 0' 2>/dev/null || printf 0)"
  extra_before="$(printf '%s' "$policy_json" | jq -r --arg k "$pending_kind" '.extra_rounds_used[$k] // 0' 2>/dev/null || printf 0)"
  case "$action" in
    retry|continue|continue-extra|inspect|none) ;;
    *)
      validation_error="invalid_agent_action: unknown action '${action}'"
      ;;
  esac
  if [ -z "$validation_error" ] && [ -z "$reason" ]; then
    validation_error="invalid_decision_contract: reason must be a non-empty string"
  fi
  if [ -z "$validation_error" ]; then
    case "$action" in
      retry|continue|continue-extra)
        if [ "$(printf '%s' "$evidence_json" | jq -r 'length' 2>/dev/null || printf 0)" -eq 0 ]; then
          validation_error="invalid_decision_contract: evidence must list at least one concrete fact"
        fi
        ;;
    esac
  fi
  if [ -z "$validation_error" ] && [ "$event_type" = "turn-heartbeat" ]; then
    case "$action" in
      none|inspect) ;;
      *) validation_error="invalid_agent_action: heartbeat events are observation-only" ;;
    esac
  fi
  if [ -z "$validation_error" ] && [ "$(printf '%s' "$pending" | jq -r '(.status // "") == "answered" or (.answer // null) != null' 2>/dev/null || printf false)" = "true" ]; then
    validation_error="request_already_answered: pending request ${pending_id} is already answered"
  fi
  if [ -z "$validation_error" ]; then
    case "$action" in
      none|inspect)
        if [ -n "$pending_id" ] && [ -n "$request_id" ] && [ "$request_id" != "$pending_id" ]; then
          validation_error="request_not_found: decision names stale request '$request_id' (current $pending_id)"
        fi
        ;;
      *)
        if [ -z "$pending_id" ] || [ "$pending" = "null" ]; then
          validation_error="no_pending_request: action $action requires an unanswered pending request"
        elif [ -n "$request_id" ] && [ "$request_id" != "$pending_id" ]; then
          validation_error="request_not_found: decision names stale request '$request_id' (current $pending_id)"
        fi
        ;;
    esac
  fi
  # Observe/escalate without answering.
  if [ -z "$validation_error" ] && { [ "$action" = "none" ] || [ "$action" = "inspect" ]; }; then
    local obs_status obs_journal
    if [ -n "$pending_id" ] && [ "$pending" != "null" ]; then
      obs_status="escalated"
      obs_journal="boss-agent decision for event $event_id request $pending_id: action=$action (no automatic answer; operator request remains pending) source=boss-agent reason=$(one_line "$reason") evidence=$(one_line "$evidence_json")"
    else
      obs_status="observed"
      obs_journal="boss-agent observation for event $event_id (${event_type:-event}): action=$action reason=$(one_line "$reason") evidence=$(one_line "$evidence_json")"
      state_update "$project" '
        . as $s
        | ($s.agent_policy // {}) as $p
        | .agent_policy = ($p + {
            change: (if ($p.change // "") != "" then $p.change else (($s.active_change // $s.active.change // "") | if . == "" then null else . end) end),
            last_heartbeat: {event_id: $eid, at: $at, action: $action, reason: $reason,
              evidence: $evidence, event_type: $etype}
          })
        | .updated_at = $at
      ' --arg eid "$event_id" --arg at "$(now_iso)" --arg action "$action" \
        --arg reason "$reason" --argjson evidence "$evidence_json" --arg etype "$event_type" 2>/dev/null || true
    fi
    agent_wakeup_record "$project" "$event_id" "$obs_status" "$event_type" "$pending_id" "$reason" \
      "$(jq -nc --arg action "$action" --argjson evidence "$evidence_json" '{action: $action, evidence: $evidence}')"
    journal_append "$project" "$obs_journal"
    jq -nc --arg project "$project" --arg eid "$event_id" --arg status "$obs_status" \
      --arg action "$action" --arg request_id "$pending_id" --arg reason "$reason" \
      --argjson evidence "$evidence_json" \
      '{project: $project, event_id: $eid, status: $status, action: $action,
        request_id: (if $request_id == "" then null else $request_id end),
        reason: $reason, evidence: $evidence}'
    return 0
  fi
  if [ -z "$validation_error" ] && [ "$action" = "retry" ]; then
    case "$pending_kind" in
      artifacts_missing|prompt_failed|worker_settle_unavailable|worker_settle_timeout|review_unverifiable) ;;
      *)
        validation_error="invalid_agent_action: autonomous retry is not allowed for request kind '${pending_kind:-unknown}'"
        ;;
    esac
    if [ -z "$validation_error" ]; then
      if [ "$pending_kind" = "artifacts_missing" ]; then
        artifact_evidence="$(agent_artifact_evidence_json "$project" "$pending" "$event_json")"
        confirmed="$(printf '%s' "$artifact_evidence" | jq -r '.confirmed // false' 2>/dev/null || printf false)"
        if [ "$confirmed" != "true" ]; then
          validation_error="insufficient_evidence: artifacts_missing retry requires artifacts now complete, late artifact writes, or an active worker"
        fi
      else
        transient=true
        quiet_evidence="$(agent_quiet_evidence_json "$project" "$pending")"
        local q_quiet q_readable q_active q_source
        q_quiet="$(printf '%s' "$quiet_evidence" | jq -r '.quiet // false' 2>/dev/null || printf false)"
        q_readable="$(printf '%s' "$quiet_evidence" | jq -r '.readable // false' 2>/dev/null || printf false)"
        q_active="$(printf '%s' "$quiet_evidence" | jq -r '.active // false' 2>/dev/null || printf false)"
        q_source="$(printf '%s' "$quiet_evidence" | jq -r '.source // "unknown"' 2>/dev/null || printf unknown)"
        if [ "$q_active" = "true" ] || { [ "$q_quiet" != "true" ] && [ "$q_readable" != "true" ]; }; then
          validation_error="insufficient_evidence: transient retry requires quiet or readable worker/session evidence (source=$q_source active=$q_active quiet=$q_quiet readable=$q_readable)"
        fi
      fi
    fi
    if [ -z "$validation_error" ]; then
      local occ_retried
      occ_retried="$(printf '%s' "$policy_json" | jq -r --arg rid "$pending_id" '.occurrence_retries[$rid] // 0' 2>/dev/null || printf 0)"
      if [ "$transient" = "true" ] && [ "$occ_retried" -ge 1 ] 2>/dev/null; then
        validation_error="autonomous_retry_cap_reached: one automatic retry per occurrence already used for request $pending_id"
      elif [ "$retries_before" -ge "$max_retries" ] 2>/dev/null; then
        validation_error="autonomous_retry_cap_reached: max_auto_retries ($max_retries) reached for $pending_kind in this change"
      fi
    fi
    if [ -z "$validation_error" ]; then
      local new_retries remaining_retries
      new_retries=$((retries_before + 1))
      remaining_retries=$((max_retries - new_retries))
      [ "$remaining_retries" -ge 0 ] || remaining_retries=0
      remaining_cap="$(jq -nc --arg kind "$pending_kind" --argjson used "$new_retries" \
        --argjson remaining "$remaining_retries" --argjson max "$max_retries" \
        --argjson extra_remaining "$(printf '%s' "$policy_json" | jq -r '.extra_rounds_remaining.tests_failed // .extra_rounds_remaining.review_findings // 0' 2>/dev/null || printf 0)" '
        {kind: $kind, retry_used: $used, max_auto_retries: $max,
         remaining_retries: $remaining,
         remaining_cap: $remaining,
         remaining_extra_rounds: $extra_remaining}')"
      result_choice="retry"
      answer_json="$(jq -nc --arg choice "$result_choice" --arg src "boss-agent" --arg at "$(now_iso)" \
        --arg reason "$reason" --argjson evidence "$evidence_json" --arg eid "$event_id" \
        --argjson cap "$remaining_cap" \
        '{choice: $choice, source: $src, answered_at: $at, reason: $reason,
          evidence: $evidence, event_id: $eid, remaining_cap: $cap,
          remaining_retries: $cap.remaining_retries, remaining_extra_rounds: $cap.remaining_extra_rounds}')"
      wakeup_json="$(jq -nc --arg at "$(now_iso)" --arg action "$result_choice" --arg rid "$pending_id" \
        --arg reason "$reason" --argjson evidence "$evidence_json" --argjson cap "$remaining_cap" \
        '{status: "decided", at: $at, action: $action, request_id: $rid,
          reason: $reason, evidence: $evidence, remaining_cap: $cap}')"
      decision_json="$(jq -nc --arg eid "$event_id" --arg rid "$pending_id" --arg at "$(now_iso)" \
        --arg action "$result_choice" --arg kind "$pending_kind" --arg reason "$reason" \
        --argjson evidence "$evidence_json" --argjson cap "$remaining_cap" \
        '{event_id: $eid, request_id: $rid, action: $action, kind: $kind,
          source: "boss-agent", reason: $reason, evidence: $evidence,
          remaining_cap: $cap, at: $at}')"
      mode="retry"
      n=1
      if ! state_update "$project" '
        . as $s
        | ($s.pending_request // null) as $pr
        | if ($pr == null) or ($pr.id != $rid) or (($pr.status // "") == "answered") or (($pr.answer // null) != null) then .
          else
            ($s.agent_policy // {}) as $p
            | ($p.retries // {}) as $retries
            | ($p.extra_rounds_used // {}) as $extra
            | ($p.occurrence_retries // {}) as $occ
            | ($p + {
                change: (if $active == "" then ($p.change // null) else $active end),
                retries: ($retries + {($kind): (($retries[$kind] // 0) + 1)}),
                extra_rounds_used: $extra,
                occurrence_retries: (if $occ_flag then ($occ + {($rid): 1}) else $occ end),
                wakeups: (($p.wakeups // {}) + {($eid): $wakeup}),
                last_decision: $decision
              }) as $newp
            | .pending_request.status = "answered"
            | .pending_request.answer = $ans
            | .agent_policy = $newp
            | .updated_at = $at
          end
      ' --arg rid "$pending_id" --arg eid "$event_id" --arg kind "$pending_kind" \
        --arg active "$active" --argjson occ_flag "$([ "$transient" = "true" ] && printf true || printf false)" \
        --argjson wakeup "$wakeup_json" --argjson decision "$decision_json" \
        --argjson ans "$answer_json" --arg at "$(now_iso)" 2>/dev/null; then
        validation_error="state_write_failed: could not record the autonomous decision"
      fi
    fi
  fi
  if [ -z "$validation_error" ] && { [ "$action" = "continue" ] || [ "$action" = "continue-extra" ]; }; then
    case "$pending_kind" in
      tests_failed|review_findings) ;;
      *)
        validation_error="invalid_agent_action: budget action $action is not allowed for request kind '${pending_kind:-unknown}'"
        ;;
    esac
    if [ -z "$validation_error" ]; then
      if [ "$action" = "continue" ]; then
        n=0
        extra_arg=""
        if [ -n "$extra_rounds" ] && [ "$extra_rounds" != "0" ]; then
          validation_error="invalid_decision_contract: extra_rounds is only valid for continue-extra"
        fi
      else
        case "$extra_rounds" in
          ''|*[!0-9]*|0)
            validation_error="invalid_extra_rounds: continue-extra requires a positive integer extra_rounds"
            ;;
          *)
            n="$extra_rounds"
            extra_arg="--extra-rounds $n"
            ;;
        esac
      fi
    fi
    used="$extra_before"
    if [ -z "$validation_error" ] && [ "$action" = "continue-extra" ]; then
      remaining=$((max_extra - used))
      if [ "$remaining" -le 0 ] 2>/dev/null; then
        validation_error="autonomous_extra_rounds_cap_reached: max_auto_extra_rounds ($max_extra) exhausted for $pending_kind in this budget window"
      elif [ "$n" -gt "$remaining" ] 2>/dev/null; then
        validation_error="autonomous_extra_rounds_cap_reached: requested $n extra round(s) but only $remaining remaining for $pending_kind"
      fi
    fi
    if [ -z "$validation_error" ]; then
      local new_used remaining_after
      new_used=$((used + n))
      remaining_after=$((max_extra - new_used))
      [ "$remaining_after" -ge 0 ] || remaining_after=0
      remaining_cap="$(jq -nc --arg kind "$pending_kind" --argjson used "$new_used" \
        --argjson remaining "$remaining_after" --argjson max "$max_extra" \
        --argjson retry_remaining "$(printf '%s' "$policy_json" | jq -r --arg k "$pending_kind" '.retries_remaining[$k] // 0' 2>/dev/null || printf 0)" '
        {kind: $kind, extra_rounds_used: $used, max_auto_extra_rounds: $max,
         remaining_extra_rounds: $remaining,
         remaining_cap: $remaining,
         remaining_retries: $retry_remaining}')"
      result_choice="$action"
      if [ "$action" = "continue-extra" ]; then
        answer_json="$(jq -nc --arg choice "$result_choice" --arg src "boss-agent" --arg at "$(now_iso)" \
          --arg reason "$reason" --argjson evidence "$evidence_json" --arg eid "$event_id" \
          --argjson cap "$remaining_cap" --argjson extra "$n" \
          '{choice: $choice, extra_rounds: $extra, source: $src, answered_at: $at,
            reason: $reason, evidence: $evidence, event_id: $eid,
            remaining_cap: $cap, remaining_extra_rounds: $cap.remaining_extra_rounds,
            remaining_retries: $cap.remaining_retries}')"
        wakeup_json="$(jq -nc --arg at "$(now_iso)" --arg action "$result_choice" --arg rid "$pending_id" \
          --arg reason "$reason" --argjson evidence "$evidence_json" --argjson cap "$remaining_cap" \
          --argjson extra "$n" \
          '{status: "decided", at: $at, action: $action, request_id: $rid,
            reason: $reason, evidence: $evidence, extra_rounds: $extra, remaining_cap: $cap}')"
        decision_json="$(jq -nc --arg eid "$event_id" --arg rid "$pending_id" --arg at "$(now_iso)" \
          --arg action "$result_choice" --arg kind "$pending_kind" --arg reason "$reason" \
          --argjson evidence "$evidence_json" --argjson cap "$remaining_cap" --argjson extra "$n" \
          '{event_id: $eid, request_id: $rid, action: $action, kind: $kind,
            source: "boss-agent", reason: $reason, evidence: $evidence, extra_rounds: $extra,
            remaining_cap: $cap, at: $at}')"
      else
        answer_json="$(jq -nc --arg choice "$result_choice" --arg src "boss-agent" --arg at "$(now_iso)" \
          --arg reason "$reason" --argjson evidence "$evidence_json" --arg eid "$event_id" \
          --argjson cap "$remaining_cap" \
          '{choice: $choice, source: $src, answered_at: $at, reason: $reason,
            evidence: $evidence, event_id: $eid, remaining_cap: $cap,
            remaining_extra_rounds: $cap.remaining_extra_rounds,
            remaining_retries: $cap.remaining_retries}')"
        wakeup_json="$(jq -nc --arg at "$(now_iso)" --arg action "$result_choice" --arg rid "$pending_id" \
          --arg reason "$reason" --argjson evidence "$evidence_json" --argjson cap "$remaining_cap" \
          '{status: "decided", at: $at, action: $action, request_id: $rid,
            reason: $reason, evidence: $evidence, remaining_cap: $cap}')"
        decision_json="$(jq -nc --arg eid "$event_id" --arg rid "$pending_id" --arg at "$(now_iso)" \
          --arg action "$result_choice" --arg kind "$pending_kind" --arg reason "$reason" \
          --argjson evidence "$evidence_json" --argjson cap "$remaining_cap" \
          '{event_id: $eid, request_id: $rid, action: $action, kind: $kind,
            source: "boss-agent", reason: $reason, evidence: $evidence,
            remaining_cap: $cap, at: $at}')"
      fi
      mode="$action"
      if ! state_update "$project" '
        . as $s
        | ($s.pending_request // null) as $pr
        | if ($pr == null) or ($pr.id != $rid) or (($pr.status // "") == "answered") or (($pr.answer // null) != null) then .
          else
            ($s.agent_policy // {}) as $p
            | ($p.retries // {}) as $retries
            | ($p.extra_rounds_used // {}) as $extra
            | ($p.occurrence_retries // {}) as $occ
            | ($p + {
                change: (if $active == "" then ($p.change // null) else $active end),
                retries: $retries,
                extra_rounds_used: (if $n > 0 then ($extra + {($kind): (($extra[$kind] // 0) + $n)}) else $extra end),
                occurrence_retries: $occ,
                wakeups: (($p.wakeups // {}) + {($eid): $wakeup}),
                last_decision: $decision
              }) as $newp
            | .pending_request.status = "answered"
            | .pending_request.answer = $ans
            | .agent_policy = $newp
            | .updated_at = $at
          end
      ' --arg rid "$pending_id" --arg eid "$event_id" --arg kind "$pending_kind" \
        --arg active "$active" --argjson n "$n" \
        --argjson wakeup "$wakeup_json" --argjson decision "$decision_json" \
        --argjson ans "$answer_json" --arg at "$(now_iso)" 2>/dev/null; then
        validation_error="state_write_failed: could not record the autonomous decision"
      fi
    fi
  fi
  if [ -n "$validation_error" ]; then
    agent_record_failure "$project" "$event_id" "$event_json" "$validation_error" "rejected"
    jq -nc --arg project "$project" --arg eid "$event_id" --arg error "$validation_error" \
      --arg action "${action:-}" --arg request_id "${pending_id:-}" \
      '{project: $project, event_id: $eid, status: "rejected", error: $error,
        action: (if $action == "" then null else $action end),
        request_id: (if $request_id == "" then null else $request_id end)}'
    return 1
  fi
  # Verify the answer was actually recorded (operator race guard).
  state="$(state_read_json "$project")"
  if [ "$(printf '%s' "$state" | jq -r --arg rid "$pending_id" '.pending_request.id == $rid and .pending_request.status == "answered" and .pending_request.answer.source == "boss-agent"' 2>/dev/null || printf false)" != "true" ]; then
    agent_record_failure "$project" "$event_id" "$event_json" "state_write_failed: answer was not recorded for request $pending_id" "rejected"
    jq -nc --arg project "$project" --arg eid "$event_id" \
      '{project: $project, event_id: $eid, status: "rejected", error: "state_write_failed"}'
    return 1
  fi
  local journal_extra
  if [ "$result_choice" = "continue-extra" ]; then journal_extra=" --extra-rounds $n"; else journal_extra=""; fi
  remaining_cap_text="$(printf '%s' "$remaining_cap" | jq -rc '.' 2>/dev/null || printf '{}')"
  journal_append "$project" "operator request $pending_id answered: choice=$result_choice$journal_extra source=boss-agent kind=$pending_kind reason=$(one_line "$reason") evidence=$(one_line "$evidence_json") remaining cap: $(one_line "$remaining_cap_text")"
  journal_append "$project" "boss-agent decision for event $event_id: request=$pending_id action=$result_choice$journal_extra source=boss-agent reason=$(one_line "$reason") evidence=$(one_line "$evidence_json") remaining_cap=$(one_line "$remaining_cap_text")"
  event_emit "$project" "agent-decision" \
    "$(printf '%s' "$state" | jq -r '.pending_request.change // .active_change // .active.change // empty' 2>/dev/null || true)" \
    "$(printf '%s' "$state" | jq -r '.pending_request.phase // .phase // empty' 2>/dev/null || true)" \
    "$result_choice" "$pending_id" \
    "boss-agent decision for request $pending_id: action=$result_choice source=boss-agent reason=$(one_line "$reason")" \
    "$(jq -nc --arg event_id "$event_id" --arg request_id "$pending_id" --arg kind "$pending_kind" \
      --arg action "$result_choice" --arg reason "$reason" --argjson evidence "$evidence_json" \
      --argjson cap "$remaining_cap" --argjson extra "$( [ "$result_choice" = "continue-extra" ] && printf '%s' "$n" || printf null)" '
      {event_id: $event_id, request_id: $request_id, kind: $kind, action: $action,
       source: "boss-agent", reason: $reason, evidence: $evidence,
       extra_rounds: $extra, remaining_cap: $cap}')" "$event_id" || true
  event_emit "$project" "request-answered" \
    "$(printf '%s' "$state" | jq -r '.pending_request.change // .active_change // .active.change // empty' 2>/dev/null || true)" \
    "$(printf '%s' "$state" | jq -r '.pending_request.phase // .phase // empty' 2>/dev/null || true)" \
    "$result_choice" "$pending_id" \
    "operator request $pending_id answered by boss-agent: choice=$result_choice$journal_extra" \
    "$(jq -nc --arg event_id "$event_id" --arg request_id "$pending_id" --arg kind "$pending_kind" \
      --arg choice "$result_choice" --arg reason "$reason" --argjson evidence "$evidence_json" \
      --argjson cap "$remaining_cap" --argjson extra "$( [ "$result_choice" = "continue-extra" ] && printf '%s' "$n" || printf null)" '
      {event_id: $event_id, request_id: $request_id, kind: $kind, choice: $choice,
       source: "boss-agent", reason: $reason, evidence: $evidence,
       extra_rounds: $extra, remaining_cap: $cap}')" "$event_id:$result_choice" || true
  jq -nc --arg project "$project" --arg eid "$event_id" --arg status "decided" \
    --arg action "$result_choice" --arg request_id "$pending_id" --arg reason "$reason" \
    --argjson evidence "$evidence_json" --argjson cap "$remaining_cap" \
    '{project: $project, event_id: $eid, status: $status, action: $action,
      choice: $action, request_id: $request_id, reason: $reason, evidence: $evidence,
      remaining_cap: $cap, source: "boss-agent"}'
  return 0
}

agent_handler_prompt() {
  local project="$1" event_id="$2" event_json="$3" status_json="$4" pending_json="$5" journal_tail="$6" policy_json="$7"
  local decision_rel=".boss/agent-decision-$event_id.json"
  cat <<EOF
# Boss agent event handler

You are the configured roles.boss agent supervising the autonomous boss loop for $project.

Handle exactly one event; one event may record at most one decision for the current pending operator request.

Event JSON:
$event_json

Pending operator request:
$pending_json

Current status:
$status_json

Recent journal:
$journal_tail

Bounded policy and remaining caps:
$policy_json

Decision contract: write exactly one JSON object to $decision_rel (relative to $project) and end your turn:
{"request_id":"<pending request id or null>","action":"retry|continue|continue-extra|inspect|none","extra_rounds":0,"reason":"...","evidence":["file:line or timestamped fact"]}

Rules:
- Never edit boss.toml, limits, model pins, or bypass the test, review or model gate.
- For artifacts_missing, action retry is allowed only with evidence that artifacts are now complete, artifacts were written after the pause, or a worker is still active.
- For prompt_failed, worker_settle_unavailable, worker_settle_timeout and review_unverifiable, one bounded retry per occurrence is allowed only after confirming the worker/session is quiet or readable.
- For tests_failed or review_findings budget requests, continue or continue-extra is allowed only within the remaining autonomous extra-round allowance; continue-extra needs extra_rounds between 1 and the remaining allowance.
- For model_mismatch, dirty_workspace, archive_failed and any unclear or destructive case, do not answer autonomously: use action inspect or none so the pending operator request stays unanswered.
- For turn-heartbeat events, inspect state, journal, test-log, suite-lock and worker/session evidence and choose action none or inspect to keep waiting; do not interrupt a running worker.
- Do not modify the operator-owned project configuration. End the turn right after writing the decision file.
EOF
}

agent_handle_event_json() {
  local project="$1" event_id="$2"
  local event_json event_type existing_result existing_status
  local agent_cfg enabled boss_runner runner agent
  local lock lock_ok=1 i=0 at
  local state pending pending_id pending_kind pending_status pending_answered
  local status_json journal_tail policy_json context_json decision_file generic_file
  local worker worker_rc=0 agent_name kind worker_session worker_started worker_wait_sid
  local prompt_start_ms prompt_rc=0 wait_rc=0 session_id session_source prompt
  local decision="" result_json
  event_json="$(event_read_by_id "$project" "$event_id" 2>/dev/null || true)"
  if [ -z "$event_json" ] || [ "$event_json" = "null" ]; then
    die_json "event_not_found" "no event '$event_id' in $(event_file_for "$project")" \
      "$(jq -nc --arg id "$event_id" '{event_id: $id}')"
  fi
  event_type="$(printf '%s' "$event_json" | jq -r '.type // empty' 2>/dev/null || true)"
  existing_status="$(agent_wakeup_status "$project" "$event_id")"
  if [ -n "$existing_status" ]; then
    existing_result="$(agent_wakeup_result_json "$project" "$event_id")"
    jq -c --arg project "$project" --arg eid "$event_id" --arg status "$existing_status" '
      . + {project: $project, event_id: $eid, status: $status, already_processed: true}' <<<"$existing_result"
    return 0
  fi
  agent_cfg="$(config_agent_json "$project" 2>/dev/null || printf '{}')"
  enabled="$(printf '%s' "$agent_cfg" | jq -r '.enabled // false' 2>/dev/null || printf false)"
  boss_runner="$(printf '%s' "$agent_cfg" | jq -r '.boss_runner // empty' 2>/dev/null || true)"
  if [ "$enabled" != "true" ] || [ -z "$boss_runner" ]; then
    if [ -n "$boss_runner" ]; then
      agent_record_failure "$project" "$event_id" "$event_json" "agent policy disabled" "skipped"
      jq -nc --arg project "$project" --arg eid "$event_id" \
        '{project: $project, event_id: $eid, status: "skipped", reason: "agent_policy_disabled", fallback: true}'
    else
      agent_record_failure "$project" "$event_id" "$event_json" "roles.boss is not configured" "unavailable"
      jq -nc --arg project "$project" --arg eid "$event_id" \
        '{project: $project, event_id: $eid, status: "unavailable", reason: "boss_runner_missing", fallback: true}'
    fi
    return 0
  fi
  # Serialize boss-agent turns per project. Concurrent events wait briefly or
  # fall back without spawning a concurrent agent turn.
  lock="$(state_dir_for "$project")/agent-turn.lock.d"
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  local lock_timeout="${BOSS_AGENT_LOCK_TIMEOUT_S:-30}"
  case "$lock_timeout" in ''|*[!0-9]*) lock_timeout=30 ;; esac
  local lock_deadline=$(( $(now_ms) + lock_timeout * 1000 ))
  local lock_wait_i=0 lock_pid=""
  while ! mkdir "$lock" 2>/dev/null; do
    lock_pid="$(cat "$lock/pid" 2>/dev/null | tr -d ' \r\n\t' || true)"
    case "$lock_pid" in
      '')
        if [ "$lock_wait_i" -ge 10 ]; then
          rm -rf "$lock" 2>/dev/null || true
          lock_wait_i=0
          continue
        fi
        ;;
      *[!0-9]*)
        rm -rf "$lock" 2>/dev/null || true
        lock_wait_i=0
        continue
        ;;
      *)
        if ! kill -0 "$lock_pid" 2>/dev/null; then
          rm -rf "$lock" 2>/dev/null || true
          lock_wait_i=0
          continue
        fi
        ;;
    esac
    lock_wait_i=$((lock_wait_i + 1))
    if [ "$(now_ms)" -ge "$lock_deadline" ]; then
      lock_ok=0
      break
    fi
    sleep 0.05 2>/dev/null || sleep 1
  done
  if [ "$lock_ok" -ne 1 ]; then
    agent_record_failure "$project" "$event_id" "$event_json" "another boss-agent turn is active (busy)" "busy"
    jq -nc --arg project "$project" --arg eid "$event_id" \
      '{project: $project, event_id: $eid, status: "busy", reason: "agent_turn_busy", fallback: true}'
    return 0
  fi
  printf '%s\n' "${BASHPID:-$$}" >"$lock/pid" 2>/dev/null || true
  # Re-check after acquiring the lock; another turn may have handled the event.
  existing_status="$(agent_wakeup_status "$project" "$event_id")"
  if [ -n "$existing_status" ]; then
    existing_result="$(agent_wakeup_result_json "$project" "$event_id")"
    rm -rf "$lock" 2>/dev/null || true
    jq -c --arg project "$project" --arg eid "$event_id" --arg status "$existing_status" '
      . + {project: $project, event_id: $eid, status: $status, already_processed: true}' <<<"$existing_result"
    return 0
  fi
  state="$(state_read_json "$project")"
  pending="$(printf '%s' "$state" | jq -c '.pending_request // null' 2>/dev/null || printf null)"
  pending_id="$(printf '%s' "$pending" | jq -r '.id // empty' 2>/dev/null || true)"
  pending_kind="$(printf '%s' "$pending" | jq -r '.kind // empty' 2>/dev/null || true)"
  pending_status="$(printf '%s' "$pending" | jq -r '.status // "pending"' 2>/dev/null || printf pending)"
  pending_answered="$(printf '%s' "$pending" | jq -r '(.answer // null) != null or (.status // "") == "answered"' 2>/dev/null || printf false)"
  local event_request_id
  event_request_id="$(printf '%s' "$event_json" | jq -r '.request_id // empty' 2>/dev/null || true)"
  if [ "$event_type" != "turn-heartbeat" ]; then
    if [ "$pending" = "null" ] || [ -z "$pending_id" ] || [ "$pending_status" = "answered" ] || [ "$pending_answered" = "true" ]; then
      agent_wakeup_record "$project" "$event_id" "skipped" "$event_type" "${pending_id:-$event_request_id}" "no unanswered pending request" '{}'
      journal_append "$project" "boss-agent skipped event $event_id (${event_type:-event}): no unanswered pending operator request"
      rm -rf "$lock" 2>/dev/null || true
      jq -nc --arg project "$project" --arg eid "$event_id" \
        '{project: $project, event_id: $eid, status: "skipped", reason: "no_unanswered_pending_request"}'
      return 0
    fi
    if [ -n "$event_request_id" ] && [ "$event_request_id" != "$pending_id" ]; then
      agent_wakeup_record "$project" "$event_id" "skipped" "$event_type" "$pending_id" "stale event for request $event_request_id" '{}'
      journal_append "$project" "boss-agent skipped stale event $event_id: request $event_request_id is not current (pending $pending_id)"
      rm -rf "$lock" 2>/dev/null || true
      jq -nc --arg project "$project" --arg eid "$event_id" \
        '{project: $project, event_id: $eid, status: "skipped", reason: "stale_request_event"}'
      return 0
    fi
  else
    # A heartbeat is observation-only for the active change that emitted it:
    # skip post-archive/change-switch stale slots and never let a heartbeat
    # act on a newer pending operator request.
    local active_now
    active_now="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty' 2>/dev/null || true)"
    local event_change
    event_change="$(printf '%s' "$event_json" | jq -r '.change // empty' 2>/dev/null || true)"
    if [ -z "$event_change" ] || [ -z "$active_now" ] || [ "$event_change" != "$active_now" ] || [ "$pending" != "null" ]; then
      agent_wakeup_record "$project" "$event_id" "skipped" "$event_type" "" "stale heartbeat for inactive change" '{}'
      journal_append "$project" "boss-agent skipped stale heartbeat event $event_id: change ${event_change:-none} is not active (${active_now:-none}) or a request is pending"
      rm -rf "$lock" 2>/dev/null || true
      jq -nc --arg project "$project" --arg eid "$event_id" \
        '{project: $project, event_id: $eid, status: "skipped", reason: "stale_heartbeat"}'
      return 0
    fi
  fi
  runner="$(resolve_role_runner "$project" boss "" 2>/dev/null || true)"
  if [ -z "$runner" ] || [ "$runner" = "null" ]; then
    agent_record_failure "$project" "$event_id" "$event_json" "roles.boss runner could not be resolved" "unavailable"
    rm -rf "$lock" 2>/dev/null || true
    jq -nc --arg project "$project" --arg eid "$event_id" \
      '{project: $project, event_id: $eid, status: "unavailable", reason: "boss_runner_unresolved", fallback: true}'
    return 0
  fi
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  local cfg_json
  cfg_json="$(config_json "$project" 2>/dev/null || printf '{}')"
  status_json="$(printf '%s' "$state" | jq -c --arg project "$project" --argjson cfg "$cfg_json" '
    {project: $project,
     status: (.status // (if (.active_change // .active.change // "") == "" then "idle" else "active" end)),
     paused: (.paused // false),
     active_change: (.active_change // .active.change // null),
     phase: (.phase // null),
     branch: (.branch // null),
     worker: (.worker // .active.worker // null),
     workers: (.workers // {}),
     last_test: (.last_test // null),
     last_review: (.last_review // null),
     last_result: (.last_result // null),
     settle_diagnostic: (.settle_diagnostic // null),
     artifact_guard: (.artifact_guard // null),
     model: (.model // null),
     pending_request: (.pending_request // null),
     limits: ($cfg.limits // {}),
     roles: ($cfg.roles // {}),
     tests: ($cfg.tests // {})}' 2>/dev/null || printf '{}')"
  policy_json="$(agent_policy_view_json "$project" "$cfg_json" "$state" 2>/dev/null || printf '{}')"
  journal_tail="$(journal_file_for "$project")"
  if [ -f "$journal_tail" ]; then
    journal_tail="$(tail -n 30 "$journal_tail" 2>/dev/null | tr '\r\n\t' '   ' | sed -e 's/[[:space:]]\{2,\}/ /g' | cut -c1-3000 || true)"
  else
    journal_tail=""
  fi
  decision_file="$project/.boss/agent-decision-$event_id.json"
  generic_file="$project/.boss/agent-decision.json"
  rm -f "$decision_file" "$generic_file" 2>/dev/null || true
  prompt="$(agent_handler_prompt "$project" "$event_id" "$event_json" "$status_json" "$pending" "$journal_tail" "$policy_json")"
  agent_name="$(role_agent_name boss "$(basename "$project")")"
  worker="$(exec 8>&-; ensure_role_worker "$project" boss boss "$runner" "boss-agent" "$agent_name" "$project")" || worker_rc=$?
  if [ "$worker_rc" -ne 0 ] || [ -z "$worker" ]; then
    agent_record_failure "$project" "$event_id" "$event_json" "boss-agent worker could not be started" "unavailable"
    rm -rf "$lock" 2>/dev/null || true
    jq -nc --arg project "$project" --arg eid "$event_id" \
      '{project: $project, event_id: $eid, status: "unavailable", reason: "agent_worker_start_failed", fallback: true}'
    return 0
  fi
  worker_session="$(printf '%s' "$worker" | jq -r '.session_id // empty')"
  worker_started="$(printf '%s' "$worker" | jq -r '.started_at // empty')"
  worker_wait_sid="$(worker_opencode_session_id "$worker")"
  prompt_start_ms="$(now_ms)"
  send_prompt "$(printf '%s' "$worker" | jq -r '.agent')" "$prompt" "$kind" "$project" "$worker_wait_sid" "$prompt_start_ms" \
    "$runner" "$project" boss "$worker_session" "$worker_started" || prompt_rc=$?
  if [ "$prompt_rc" -ne 0 ]; then
    agent_record_failure "$project" "$event_id" "$event_json" "boss-agent prompt failed (exit $prompt_rc)" "failed"
    rm -rf "$lock" 2>/dev/null || true
    jq -nc --arg project "$project" --arg eid "$event_id" --argjson rc "$prompt_rc" \
      '{project: $project, event_id: $eid, status: "failed", reason: "agent_prompt_failed", exit_code: $rc, fallback: true}'
    return 0
  fi
  if [ -n "${BOSS_LAST_PROMPT_SENT_MS:-}" ]; then prompt_start_ms="$BOSS_LAST_PROMPT_SENT_MS"; fi
  if [ "$kind" = "opencode" ]; then
    worker="$(opencode_worker_backfill "$project" boss "$worker" "$project" "$prompt_start_ms" "$BOSS_OPENCODE_SESSION_WAIT_MS" 2>/dev/null || true)"
    worker_wait_sid="$(worker_opencode_session_id "$worker")"
  fi
  wait_worker_settle "$(printf '%s' "$worker" | jq -r '.agent')" "" "$kind" "$worker_wait_sid" "$prompt_start_ms" "$project" || wait_rc=$?
  if [ "$wait_rc" -ne 0 ]; then
    agent_record_failure "$project" "$event_id" "$event_json" "boss-agent turn did not settle (wait code $wait_rc)" "failed"
    rm -rf "$lock" 2>/dev/null || true
    jq -nc --arg project "$project" --arg eid "$event_id" --argjson rc "$wait_rc" \
      '{project: $project, event_id: $eid, status: "failed", reason: "agent_settle_failed", wait_code: $rc, fallback: true}'
    return 0
  fi
  session_id="$worker_session"
  session_source="herdr"
  if [ "$kind" = "opencode" ]; then
    session_id="$worker_wait_sid"
    session_source="opencode"
  fi
  [ -n "$session_id" ] || session_id="$(agent_session_of "$(printf '%s' "$worker" | jq -r '.pane_id')")"
  if [ -n "$session_id" ]; then
    state_update_worker_session "$project" boss "$session_id" "$session_source" || true
  fi
  if [ -f "$decision_file" ]; then
    decision="$(cat "$decision_file" 2>/dev/null || true)"
  elif [ -f "$generic_file" ]; then
    decision="$(cat "$generic_file" 2>/dev/null || true)"
  fi
  if [ -z "$decision" ]; then
    agent_record_failure "$project" "$event_id" "$event_json" "boss-agent wrote no decision file" "failed"
    rm -rf "$lock" 2>/dev/null || true
    jq -nc --arg project "$project" --arg eid "$event_id" \
      '{project: $project, event_id: $eid, status: "failed", reason: "decision_missing", fallback: true}'
    return 0
  fi
  result_json="$(agent_decision_apply "$project" "$event_json" "$decision")"
  rm -rf "$lock" 2>/dev/null || true
  printf '%s\n' "$result_json"
}

cmd_agent() {
  local sub="" event_id="" project_name="" json_only=0 arg project
  if [ $# -gt 0 ]; then
    case "$1" in
      handle) sub="handle"; shift ;;
    esac
  fi
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *)
        if [ -z "$event_id" ]; then event_id="$arg"; else usage_error "unexpected argument: $arg"; fi
        ;;
    esac
  done
  [ "$sub" = "handle" ] && [ -n "$event_id" ] || usage_error "usage: boss agent handle <event-id> [--project <path>] [--json]"
  project="$(resolve_project "$project_name")"
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  agent_handle_event_json "$project" "$event_id"
}
