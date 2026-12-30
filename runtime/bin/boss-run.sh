#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-run -- the serial autonomous change loop and its stop/resume boundary.

stop_requested_now() {
  local project="$1" state
  [ -f "$(stop_file_for "$project")" ] && return 0
  if [ "${BOSS_SUPERVISED:-0}" = "1" ] && supervisor_stop_requested "$project"; then
    return 0
  fi
  state="$(state_read_json "$project")"
  [ "$(printf '%s' "$state" | jq -r '.stop_requested // false')" = "true" ]
}

run_signal_stop() {
  printf '%s\n' "$(now_iso)" >"$(stop_file_for "$BOSS_RUN_PROJECT")"
}

set_state_phase() {
  local project="$1" phase="$2"
  state_update "$project" '
    .phase = $p
    | .status = "running"
    | .paused = false
    | .phase_started_at = $at
    | if $p != "review" then .review_checkpoint = null else . end
    | .updated_at = $at
    | (if (.active | type) == "object" then .active.phase = $p | .active.phase_started_at = $at else . end)
  ' --arg p "$phase" --arg at "$(now_iso)"
  if [ "$phase" = "apply" ]; then
    grade_request_message "$project" "$(state_read_json "$project" | jq -r '.active_change // empty')" || true
  fi
}

# --- quota wait loop and gating -----------------------------------------

quota_stop_during_wait() {
  local project="$1" state active phase at
  rm -f "$(stop_file_for "$project")" 2>/dev/null || true
  state="$(state_read_json "$project")"
  active="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty')"
  phase="$(printf '%s' "$state" | jq -r '.phase // empty')"
  at="$(now_iso)"
  operator_cancel_pending_and_overrides "$project" "$at" "stop" || true
  state_update "$project" '
    .paused = true
    | .stop_requested = false
    | .status = "paused"
    | .last_result = {
        status: "stopped",
        reason: "operator_stop",
        active_change: (if $active == "" then null else $active end),
        phase: (if $phase == "" then null else $phase end),
        waiting_quota: (.quota_wait != null),
        resume_at: (if (.quota_wait // null) != null then (.quota_wait.resume_at // null) else null end),
        at: $at
      }
    | .updated_at = $at
  ' --arg active "$active" --arg phase "$phase" --arg at "$(now_iso)"
  journal_append "$project" "stop honoured while waiting for quota; paused with active change ${active:-none} phase ${phase:-none}"
}

# quota_wait_loop <project> -- own the in-process wait until the blocking
# quota resets, re-probing on the configured poll/reset boundary and honouring
# boss stop. Returns 0 when work may continue and 2 when stopped while waiting.
quota_wait_loop() {
  local project="$1" state wait_json kinds_json eval rc sleep_s remaining poll now resume chunk
  local -a kinds=()
  while :; do
    if stop_requested_now "$project"; then
      quota_stop_during_wait "$project"
      return 2
    fi
    state="$(state_read_json "$project")"
    wait_json="$(printf '%s' "$state" | jq -c '.quota_wait // null')"
    [ "$wait_json" != "null" ] || return 0
    kinds=()
    kinds_json="$(printf '%s' "$wait_json" | jq -c '.kinds // ((.providers // []) + (if .provider != null then [.provider] else [] end)) | unique')"
    while IFS= read -r kind; do
      [ -n "$kind" ] && kinds+=("$kind")
    done < <(printf '%s' "$kinds_json" | jq -r '.[]?')
    now="$(quota_now_epoch)"
    if [ "${#kinds[@]}" -gt 0 ]; then
      eval="$(QUOTA_CFG_JSON="$(config_quota_json "$project")" QUOTA_NOW_EPOCH="$now" quota_evaluate_kinds_json "$project" "${kinds[@]}")" || return 1
    else
      eval="$(QUOTA_CFG_JSON="$(config_quota_json "$project")" QUOTA_NOW_EPOCH="$now" quota_evaluate_kinds_json "$project")" || return 1
    fi
    if [ "$(printf '%s' "$eval" | jq -r '.eligibility // "eligible"')" = "blocked" ]; then
      state_update "$project" '
        .status = "waiting_quota"
        | .paused = true
        | .pause_reason = "quota_exhausted"
        | .stop_requested = false
        | .quota = $q
        | .quota_wait = ((.quota_wait // {}) + {
            provider: ($q.provider // null),
            providers: ($q.providers_blocked // []),
            blocking_windows: ($q.blocking_windows // []),
            windows: ($q.windows // {}),
            thresholds: ($q.thresholds // {}),
            source: ($q.source // null),
            observed_at: ($q.observed_at // null),
            observed_epoch: ($q.observed_epoch // null),
            resume_at: ($q.resume_at // null),
            resume_at_iso: ($q.resume_at_iso // null),
            updated_at: $at
          })
        | .last_result = (.last_result // {}) + {
            status: "waiting_quota",
            provider: ($q.provider // null),
            blocking_windows: ($q.blocking_windows // []),
            resume_at: ($q.resume_at // null),
            resume_at_iso: ($q.resume_at_iso // null),
            at: $at
          }
        | .updated_at = $at
      ' --argjson q "$eval" --arg at "$(now_iso)" 2>/dev/null || true
      event_emit "$project" "quota-wait" \
        "$(state_read_json "$project" | jq -r '.active_change // .active.change // empty')" \
        "$(state_read_json "$project" | jq -r '.phase // empty')" \
        "blocked" "" "quota wait until $(printf '%s' "$eval" | jq -r '.resume_at_iso // .resume_at // "unknown"')" \
        "$(jq -nc --argjson q "$eval" '{provider: ($q.provider // null), providers_blocked: ($q.providers_blocked // []),
          blocking_windows: ($q.blocking_windows // []), resume_at: ($q.resume_at // null),
          resume_at_iso: ($q.resume_at_iso // null), thresholds: ($q.thresholds // {})}')" \
        "$(printf '%s' "$eval" | jq -r '"\(.provider // "unknown"):\(.resume_at // "unknown")"')" || true
      now="$(quota_now_epoch)"
      resume="$(printf '%s' "$eval" | jq -r '.resume_at // empty')"
      poll="$(printf '%s' "$eval" | jq -r '.thresholds.poll_s // 60')"
      case "$poll" in ''|*[!0-9]*|0) poll=60 ;; esac
      remaining=0
      case "$resume" in
        ''|*[!0-9.]*) remaining=0 ;;
        *) remaining="$(python3 -c 'import math,sys; print(max(0, math.ceil(float(sys.argv[2])-float(sys.argv[1]))))' "$now" "$resume" 2>/dev/null || printf 0)" ;;
      esac
      if [ "$remaining" -gt 0 ] 2>/dev/null; then
        chunk="$remaining"
        [ "$chunk" -le "$poll" ] || chunk="$poll"
      else
        chunk="$poll"
      fi
      [ "$chunk" -ge 1 ] 2>/dev/null || chunk=1
      sleep "$chunk" 8>&- 9>&- 2>/dev/null || sleep 1 8>&- 9>&-
      continue
    fi
    # A usage limit reported by the worker holds the wait until its reset
    # time even when the quota files look eligible.
    local limit_until
    limit_until="$(printf '%s' "$wait_json" | jq -r '.limit_until // empty')"
    case "$limit_until" in
      ''|*[!0-9.]*) ;;
      *)
        remaining="$(python3 -c 'import math,sys; print(max(0, math.ceil(float(sys.argv[2])-float(sys.argv[1]))))' "$now" "$limit_until" 2>/dev/null || printf 0)"
        if [ "$remaining" -gt 0 ] 2>/dev/null; then
          poll="$(printf '%s' "$eval" | jq -r '.thresholds.poll_s // 60')"
          case "$poll" in ''|*[!0-9]*|0) poll=60 ;; esac
          chunk="$remaining"; [ "$chunk" -le "$poll" ] || chunk="$poll"
          sleep "$chunk" 8>&- 9>&- 2>/dev/null || sleep 1 8>&- 9>&-
          continue
        fi
        ;;
    esac
    # Eligible or unknown (unknown allows work with a warning): clear wait.
    local ctx change phase provider reset old_resume status window_desc
    ctx="$(printf '%s' "$wait_json" | jq -r '.context // "quota"')"
    change="$(printf '%s' "$wait_json" | jq -r '.change // empty')"
    phase="$(printf '%s' "$wait_json" | jq -r '.phase // empty')"
    provider="$(printf '%s' "$wait_json" | jq -r '.provider // empty')"
    reset="$(printf '%s' "$wait_json" | jq -r 'if .resume_at != null then (.resume_at | tostring) else "unknown" end')"
    window_desc="$(printf '%s' "$wait_json" | jq -r '
      (.blocking_windows // []) as $bw
      | if ($bw | length) == 0 then
          "window=unknown used=unknown% threshold=unknown% source=\(.source // "unknown")"
        else ($bw | map("provider=\(.provider // "unknown") window=\(.window // "unknown") used=\(.used_percent // "unknown")% threshold=\(.threshold_percent // "unknown")% source=\(.source // "unknown")") | join("; "))
        end')"
    status="$(printf '%s' "$state" | jq -r 'if (.active_change // .active.change // "") != "" then "running" else "idle" end')"
    state_update "$project" '
      .quota = $q
      | .quota_wait = null
      | .paused = false
      | .stop_requested = false
      | .pause_reason = null
      | .status = $status
      | .quota_resume = (if $ctx == "post_turn" then {
          context: $ctx, phase: (if $phase == "" then null else $phase end),
          change: (if $change == "" then null else $change end), at: $at
        } else null end)
      | .last_result = {
          status: "quota_resumed",
          provider: (if $provider == "" then null else $provider end),
          resume_at: $reset,
          context: $ctx,
          change: (if $change == "" then null else $change end),
          phase: (if $phase == "" then null else $phase end),
          at: $at
        }
      | .updated_at = $at
    ' --argjson q "$eval" --arg status "$status" --arg ctx "$ctx" \
      --arg change "$change" --arg phase "$phase" --arg provider "$provider" \
      --arg reset "$reset" --arg at "$(now_iso)" 2>/dev/null || true
    journal_append "$project" "quota resume: provider ${provider:-unknown} reset ${reset} resumed change ${change:-none} phase ${phase:-none} (context $ctx; $window_desc)"
    event_emit "$project" "quota-resume" "$change" "$phase" "resumed" "" \
      "quota resume for ${change:-none} phase ${phase:-none} (context $ctx)" \
      "$(jq -nc --argjson q "$eval" --arg change "$change" --arg phase "$phase" --arg ctx "$ctx" \
        '{provider: ($q.provider // null), resume_at: ($q.resume_at // null), context: $ctx,
          change: (if $change == "" then null else $change end),
          phase: (if $phase == "" then null else $phase end)}')" \
      "${ctx}:${provider:-unknown}:${reset}:${change}:${phase}" || true
    if [ "$(printf '%s' "$eval" | jq -r '.eligibility // empty')" = "unknown" ]; then
      journal_append "$project" "quota unknown for ${provider:-runner}; allowing work with a warning"
    fi
    quota_journal_warnings "$project" "quota warning after wait" "$eval"
    return 0
  done
}

# quota_preflight_for_runner <project> <runner-json> <context> <change> <phase>
# -- gate a worker start. Returns 0 eligible/unknown, 3 resumed after a quota
# wait, 2 stopped while waiting, 1 error.
quota_preflight_for_runner() {
  local project="$1" runner="$2" context="$3" change="$4" phase="$5"
  local kind eval elig rc
  kind="$(quota_runner_kind "$runner")"
  case "$kind" in
    claude|codex) ;;
    *) return 0 ;;
  esac
  eval="$(quota_evaluate_kinds_json "$project" "$kind")" || return 1
  quota_record_state "$project" "$eval"
  elig="$(printf '%s' "$eval" | jq -r '.eligibility // "eligible"')"
  case "$elig" in
    blocked)
      quota_journal_pause "$project" "$eval" "$context" "$change" "$phase"
      quota_pause_state "$project" "$eval" "$context" "$change" "$phase" ""
      quota_wait_loop "$project"
      rc=$?
      [ "$rc" -eq 2 ] && return 2
      [ "$rc" -eq 0 ] || return 1
      return 3
      ;;
    unknown)
      journal_append "$project" "quota unknown for ${kind:-runner}; allowing work with a warning"
      quota_journal_warnings "$project" "quota warning before ${phase:-worker}" "$eval"
      return 0
      ;;
    *)
      quota_journal_warnings "$project" "quota warning before ${phase:-worker}" "$eval"
      return 0
      ;;
  esac
}

# quota_limit_gate <project> <kind> <change> <phase> -- a worker stopped because
# its provider's usage limit was reached (BOSS_TURN_LIMIT_JSON holds the
# message). Waits like a quota pause until the reset time of the message, or
# at the quota interval when it names none, then the same worker session is
# told to continue. No gate runs for the turn. Returns 0 resumed, 2 stopped
# while waiting, 1 error.
quota_limit_gate() {
  local project="$1" kind="$2" change="$3" phase="$4"
  local base="{}" limit reset now poll until eval rc provider
  limit="${BOSS_TURN_LIMIT_JSON:-null}"
  [ "$limit" != "null" ] || limit='{}'
  state_finish_worker_turn "$project"
  case "$kind" in
    claude|codex) base="$(quota_evaluate_kinds_json "$project" "$kind" 2>/dev/null || printf '{}')" ;;
  esac
  printf '%s' "$base" | jq -e 'type == "object"' >/dev/null 2>&1 || base='{}'
  reset="$(jq -r '.reset_epoch // empty' <<<"$limit")"
  now="$(quota_now_epoch)"
  poll="$(jq -r '.thresholds.poll_s // 60' <<<"$base")"
  case "$poll" in ''|*[!0-9]*|0) poll=60 ;; esac
  case "$reset" in ''|*[!0-9]*) reset=""; until=$(( ${now%.*} + poll )) ;; *) until="$reset" ;; esac
  provider="${kind:-worker}"
  eval="$(jq -c --arg p "$provider" --arg msg "$(jq -r '.message // ""' <<<"$limit")" --arg rt "$(jq -r '.reset_text // ""' <<<"$limit")" \
    --arg reset "$reset" --argjson poll "$poll" '
    . + {eligibility: "blocked", provider: (.provider // $p),
         providers_blocked: [(.provider // $p)],
         kinds: (if (.kinds // []) | length > 0 then .kinds else (if $p == "worker" then [] else [$p] end) end),
         blocking_windows: (if ((.blocking_windows // []) | length) > 0 then .blocking_windows
            else [{provider: $p, window: "usage_limit", used_percent: null, threshold_percent: null,
                   resets_at: (if $reset == "" then null else ($reset | tonumber) end),
                   source: "worker_message", message: $msg, reset_text: (if $rt == "" then null else $rt end)}] end),
         resume_at: (if $reset == "" then (.resume_at // null) else ($reset | tonumber) end),
         thresholds: ((.thresholds // {}) + {poll_s: (.thresholds.poll_s // $poll)})}' <<<"$base")" || return 1
  quota_record_state "$project" "$eval"
  quota_journal_pause "$project" "$eval" "post_turn" "$change" "$phase"
  quota_pause_state "$project" "$eval" "post_turn" "$change" "$phase" ""
  state_update "$project" '.quota_wait.limit_until = $u | .quota_wait.limit_reset_known = ($known == "true") | .quota_wait.limit_message = $m' \
    --argjson u "$until" --arg known "$([ -n "$reset" ] && printf true || printf false)" --arg m "$(jq -r '.message // ""' <<<"$limit")" || return 1
  [ -n "$reset" ] || journal_append "$project" "usage limit reached during the $phase turn; the message names no reset time, so the limit is checked every ${poll}s"
  quota_wait_loop "$project"
  rc=$?
  [ "$rc" -eq 2 ] && return 2
  [ "$rc" -eq 0 ] || return 1
  return 0
}

# quota_post_turn_gate <project> <kind> <change> <phase> -- finish ownership
# bookkeeping and check the worker runner's quota before advancing. Returns 0
# eligible/unknown, 3 resumed after a wait, 2 stopped, 1 error.
quota_post_turn_gate() {
  local project="$1" kind="$2" change="$3" phase="$4"
  local eval elig rc
  case "$kind" in
    claude|codex) ;;
    *) return 0 ;;
  esac
  state_finish_worker_turn "$project"
  eval="$(quota_evaluate_kinds_json "$project" "$kind")" || return 1
  quota_record_state "$project" "$eval"
  elig="$(printf '%s' "$eval" | jq -r '.eligibility // "eligible"')"
  case "$elig" in
    blocked)
      quota_journal_pause "$project" "$eval" "post_turn" "$change" "$phase"
      quota_pause_state "$project" "$eval" "post_turn" "$change" "$phase" ""
      quota_wait_loop "$project"
      rc=$?
      [ "$rc" -eq 2 ] && return 2
      [ "$rc" -eq 0 ] || return 1
      return 3
      ;;
    unknown)
      journal_append "$project" "quota unknown after worker turn for ${kind:-runner}; allowing next step with a warning"
      quota_journal_warnings "$project" "quota warning after worker turn" "$eval"
      state_update "$project" '.quota_resume = null | .updated_at = $at' --arg at "$(now_iso)" 2>/dev/null || true
      return 0
      ;;
    *)
      quota_journal_warnings "$project" "quota warning after worker turn" "$eval"
      state_update "$project" '.quota_resume = null | .updated_at = $at' --arg at "$(now_iso)" 2>/dev/null || true
      return 0
      ;;
  esac
}

# quota_manual_block <project> <runner-json> <context> <change> <phase> -- for
# manual worker commands: write waiting_quota and return 0 when blocked, 1 when
# the worker may start.
quota_clear_manual_wait() {
  local project="$1" file state
  file="$(state_file_for "$project")"
  [ -f "$file" ] || return 0
  state="$(state_read_json "$project")"
  if ! printf '%s' "$state" | jq -e '
    ((.status // "") == "waiting_quota")
    or (((.paused // false) == true) and ((.pause_reason // "") == "quota_exhausted"))' >/dev/null 2>&1; then
    return 0
  fi
  state_update "$project" '
    . as $s
    | .quota_wait = null
    | .quota_resume = null
    | .pause_reason = null
    | .paused = false
    | .stop_requested = false
    | .status = (if ($s.active_change // $s.active.change // "") == "" then "idle" else "running" end)
    | .last_result = (if (($s.last_result.status // "") == "waiting_quota") then null else $s.last_result end)
    | .updated_at = $at
  ' --arg at "$(now_iso)" 2>/dev/null || true
}

quota_manual_block() {
  local project="$1" runner="$2" context="$3" change="$4" phase="${5:-}"
  local kind eval elig
  kind="$(quota_runner_kind "$runner")"
  case "$kind" in
    claude|codex) ;;
    *) quota_clear_manual_wait "$project"; return 1 ;;
  esac
  eval="$(quota_evaluate_kinds_json "$project" "$kind")" || return 1
  quota_record_state "$project" "$eval"
  elig="$(printf '%s' "$eval" | jq -r '.eligibility // "eligible"')"
  if [ "$elig" = "blocked" ]; then
    quota_journal_pause "$project" "$eval" "$context" "$change" "$phase"
    quota_pause_state "$project" "$eval" "$context" "$change" "$phase" "$change"
    return 0
  fi
  quota_clear_manual_wait "$project"
  if [ "$elig" = "unknown" ]; then
    journal_append "$project" "quota unknown for ${kind:-runner}; allowing work with a warning"
  fi
  quota_journal_warnings "$project" "quota warning for manual ${phase:-start}" "$eval"
  return 1
}

quota_manual_blocked_json() {
  local project="$1" change="${2:-}" state wait
  state="$(state_read_json "$project")"
  wait="$(printf '%s' "$state" | jq -c '.quota_wait // {}')"
  jq -nc --arg project "$project" --arg change "$change" --argjson w "$wait" \
    '{project: $project,
      change: (if $change == "" then null else $change end),
      status: "waiting_quota", waiting_quota: true,
      provider: ($w.provider // null),
      blocking_windows: ($w.blocking_windows // []),
      resume_at: ($w.resume_at // null),
      resume_at_iso: ($w.resume_at_iso // null),
      context: ($w.context // null), phase: ($w.phase // null)}'
}

# pause_change <project> <reason> <result-json> [<request-context-json>] --
# pause with the named result, create one operator request for actionable stop
# kinds and suppress it when a requested stop wins the boundary race. Returns 1
# (with PAUSE_OUTCOME=stopped) when the stop won.
pause_change() {
  local project="$1" reason="$2" result_json="${3:-null}" context_json="${4:-}"
  PAUSE_OUTCOME=""
  if stop_requested_now "$project"; then
    honor_stop "$project"
    PAUSE_OUTCOME="stopped"
    return 1
  fi
  state_update "$project" '
    .paused = true
    | .stop_requested = false
    | .status = "paused"
    | .last_result = $r
    | .updated_at = $at
  ' --argjson r "$result_json" --arg at "$(now_iso)"
  local active phase kind
  active="$(state_read_json "$project" | jq -r '.active_change // .active.change // empty')"
  phase="$(state_read_json "$project" | jq -r '.phase // empty')"
  journal_append "$project" "paused $reason; active change ${active:-none} phase ${phase:-none}"
  kind="$(printf '%s' "$result_json" | jq -r '.status // empty' 2>/dev/null || true)"
  if operator_request_actionable "$kind"; then
    [ -n "$context_json" ] || context_json="$result_json"
    printf '%s' "$context_json" | jq -e 'type == "object"' >/dev/null 2>&1 || context_json="$result_json"
    if ! operator_request_create "$project" "$kind" "$reason" "$context_json" >/dev/null; then
      if [ -f "$(stop_file_for "$project")" ]; then
        honor_stop "$project"
        PAUSE_OUTCOME="stopped"
        return 1
      fi
    fi
  fi
  if [ "$kind" = "model_mismatch" ]; then
    local mm_request
    mm_request="$(state_read_json "$project" | jq -r '.pending_request.id // empty' 2>/dev/null || true)"
    event_emit "$project" "model-mismatch" "$active" "$phase" "model_mismatch" "$mm_request" \
      "$reason" "$result_json" || true
  fi
  return 0
}

# plan_failed_pause <project> <change> <kind> <reason> <detail> -- planning
# stopped for something the chat session has to look at: the skill did not run,
# the explore turn wrote files or had no result, or the plan stays invalid.
plan_failed_pause() {
  local project="$1" change="$2" kind="$3" reason="$4" detail="$5" remedy result
  case "$kind" in
    skill_not_run) remedy="Look at the plan worker pane; the OpenSpec skill did not start. Fix the worker, then retry." ;;
    code_written) remedy="The explore turn must not change files outside openspec/changes/$change/. Keep or revert the listed files, then retry." ;;
    unclear) remedy="The last answer of the plan worker is below. Answer for it, or tell it to raise questions with boss ask or to state that nothing is open, then retry." ;;
    validation) remedy="openspec validate still rejects the change. Correct the files under openspec/changes/$change/ or decide how it should read, then retry." ;;
    *) remedy="Look at the plan worker, then retry." ;;
  esac
  result="$(jq -nc --arg change "$change" --arg kind "$kind" --arg reason "$reason" --arg detail "$detail" --arg remedy "$remedy" --arg at "$(now_iso)" \
    '{status: "plan_failed", change: $change, failure: $kind, reason: $reason, at: $at,
      cause: {worker_output: $detail, remedy: $remedy}}')"
  pause_change "$project" "because planning of $change failed: $reason" "$result" "$result"
}

# model_mismatch_detail_text <model-json> -- one-line declared/actual model and
# effort evidence for model_mismatch pauses, operator requests and status.
model_mismatch_detail_text() {
  local model_json="$1"
  printf '%s' "$model_json" | jq -r '
    def v: if . == null or . == "" then "?" else tostring end;
    "declared model " + (.declared | v) +
    " effort " + (.effort_declared | v) +
    ", actual model " + ((.actual // .confirmed // "unknown") | v) +
    " effort " + ((.effort_actual // .effort) | v) +
    ", effort_status=" + ((.effort_status // "unverifiable") | v) +
    (if (.session_id // null) != null and (.session_id // "") != "" then ", session=" + (.session_id | tostring) else "" end) +
    (if (.model_switched // []) | length > 0 then
       ", model-switched=" + ((.model_switched // []) | map((.model // "?") + "#" + (.effort // "?") + (if .at != null then "@" + (.at | tostring) else "" end)) | join(","))
     else "" end)' 2>/dev/null || true
}

# run_worker_captured <project> <command...> -- run one worker call and keep its
# stderr, so that a stop can name the cause. The output is passed on afterwards.
run_worker_captured() {
  local file rc=0
  file="$(state_dir_for "$1")/worker-error.log"
  shift
  # A subshell, because a failing worker call ends with exit.
  ("$@") 2>"$file" || rc=$?
  cat "$file" >&2
  return "$rc"
}

# worker_failure_cause_json <project> <role> -- error, remedy and last visible
# output of the failed worker call.
worker_failure_cause_json() {
  local project="$1" role="$2" err output="" pane
  err="$(jq -Rsc '[split("\n")[] | (try fromjson catch null) | select(type == "object" and has("error"))] | last // {}' \
    "$(state_dir_for "$project")/worker-error.log" 2>/dev/null || printf '{}')"
  output="$(jq -r '.pane_tail // empty' <<<"$err")"
  if [ -z "$output" ]; then
    pane="$(state_read_json "$project" | jq -r --arg r "$role" '.workers[$r].pane_id // empty')"
    [ -z "$pane" ] || output="$(pane_visible_tail "$pane" 20)"
  fi
  jq -nc --argjson e "$err" --arg output "$output" '
    {known: (($e.remedy // $e.dialog // null) != null), code: ($e.error // null), message: ($e.message // null),
     dialog: ($e.dialog // null), remedy: ($e.remedy // null), harness_error: ($e.herdr_error // null),
     worker_output: $output}'
}

# pause_worker_turn_failure <project> <change> <phase> <rc> <what> -- map a
# worker call failure to a named pause outcome in WORKER_FAILURE_OUTCOME.
pause_worker_turn_failure() {
  local project="$1" change="$2" phase="$3" rc="$4" what="$5" status reason result context
  local model_json prompt_failure_json declared actual delivery effort_declared effort_actual effort_status model_pin_json pf_kind pf_role expected_role detail
  local settle_json settle_summary cause expected turn_detail
  # The wait ran in a subshell, so its variables are gone; the state has them.
  turn_detail="$(state_read_json "$project" | jq -c --arg rc "$rc" '
    ({"6": "dialog_open", "7": "crashed"}[$rc]) as $o
    | if $o != null and .last_turn.outcome == $o then (.last_turn.detail // {}) else {} end' 2>/dev/null || true)"
  [ -n "$turn_detail" ] || turn_detail='{}'
  settle_json="$(state_read_json "$project" | jq -c '.settle_diagnostic // null' 2>/dev/null || printf null)"
  settle_summary="$(printf '%s' "$settle_json" | jq -r '
    def v: if . == null then "?" else tostring end;
    if . == null then "" elif .kind == "codex" then
      " (evidence: reason=\(.reason // "unknown") source=\(.source // "unknown") session_readable=\(.session_readable | v) last_activity_at=\(.last_activity_at | v) quiet_for_ms=\(.quiet_for_ms | v) turn_complete=\(.turn_complete | v) herdr_state=\(.herdr_state | v))"
    else
      " (evidence: reason=\(.reason // "unknown") active=\(.active | v) jobs=\(.running_jobs | v) delivered=\(.delivered | v) idle_at=\(.idle_at | v) busy=\(.busy | v) idle=\(.idle | v))"
    end' 2>/dev/null || true)"
  case "$rc" in
    2)
      status="worker_settle_unavailable"
      reason="because the OpenCode worker could not be bound to a readable session while $what$settle_summary"
      result="$(jq -nc --arg change "$change" --arg phase "$phase" --arg status "$status" --arg what "$what" --arg at "$(now_iso)" --argjson sd "$settle_json" \
        '{status: $status, change: $change, phase: $phase, operation: $what, at: $at} + (if $sd == null then {} else {settle_diagnostic: $sd} end)')"
      ;;
    3)
      status="standstill"
      reason="because the worker made no progress while $what and the turn was stopped$settle_summary"
      result="$(jq -nc --arg change "$change" --arg phase "$phase" --arg status "$status" --arg what "$what" --arg at "$(now_iso)" --argjson sd "$settle_json" --argjson d "$turn_detail" \
        '{status: $status, change: $change, phase: $phase, operation: $what, at: $at, cause: {worker_output: ($d.worker_output // "")}} + (if $sd == null then {} else {settle_diagnostic: $sd} end)')"
      ;;
    8)
      status="worker_settle_timeout"
      reason="because the worker session did not become idle before the $what prompt$settle_summary"
      result="$(jq -nc --arg change "$change" --arg phase "$phase" --arg status "$status" --arg what "$what" --arg at "$(now_iso)" --argjson sd "$settle_json" \
        '{status: $status, change: $change, phase: $phase, operation: $what, at: $at} + (if $sd == null then {} else {settle_diagnostic: $sd} end)')"
      ;;
    6|7)
      if [ "$rc" -eq 6 ]; then status="dialog_open"; else status="crashed"; fi
      cause="$(jq -nc --argjson d "$turn_detail" '{worker_output: ($d.text // $d.worker_output // $d.last_answer // ""), remedy: ($d.remedy // null), harness_error: ($d.error // $d.reason // null)}')"
      if [ "$status" = "dialog_open" ]; then
        reason="because the $what worker shows a dialog that needs input: $(jq -r '(.worker_output // "") | gsub("\\s+"; " ") | .[-300:]' <<<"$cause")"
      else
        reason="because the $what worker ended without finishing: $(jq -r '(.harness_error // "unknown") | tostring | .[0:300]' <<<"$cause")"
      fi
      result="$(jq -nc --arg change "$change" --arg phase "$phase" --arg status "$status" --arg what "$what" --arg at "$(now_iso)" --arg reason "$reason" --argjson cause "$cause" \
        '{status: $status, change: $change, phase: $phase, operation: $what, reason: $reason, cause: $cause, at: $at}')"
      ;;
    9)
      # A stop ended the wait for a worker slot; pause_change honours it below.
      status="stopped"
      reason="because a stop was requested while the $what turn waited for a worker slot; no prompt was sent"
      result="$(jq -nc --arg change "$change" --arg phase "$phase" --arg what "$what" --arg at "$(now_iso)" \
        '{status: "stopped", reason: "operator_stop", change: $change, phase: $phase, operation: $what, at: $at}')"
      ;;
    4)
      status="model_mismatch"
      model_json="$(state_read_json "$project" | jq -c '.model // {}' 2>/dev/null || printf '{}')"
      prompt_failure_json="$(state_read_json "$project" | jq -c '.prompt_failure // {}' 2>/dev/null || printf '{}')"
      model_pin_json="$(state_read_json "$project" | jq -c '.model_pin // null' 2>/dev/null || printf 'null')"
      declared="$(printf '%s' "$model_json" | jq -r '.declared // empty' 2>/dev/null || true)"
      actual="$(printf '%s' "$model_json" | jq -r '.actual // .confirmed // empty' 2>/dev/null || true)"
      effort_declared="$(printf '%s' "$model_json" | jq -r '.effort_declared // empty' 2>/dev/null || true)"
      effort_actual="$(printf '%s' "$model_json" | jq -r '.effort_actual // empty' 2>/dev/null || true)"
      effort_status="$(printf '%s' "$model_json" | jq -r '.effort_status // empty' 2>/dev/null || true)"
      delivery="$(printf '%s' "$prompt_failure_json" | jq -r '.delivery_error // empty' 2>/dev/null || true)"
      pf_kind="$(printf '%s' "$prompt_failure_json" | jq -r '.kind // empty' 2>/dev/null || true)"
      pf_role="$(printf '%s' "$prompt_failure_json" | jq -r '.role // empty' 2>/dev/null || true)"
      case "$what" in
        explore) expected_role="plan" ;;
        apply) expected_role="apply" ;;
        review) expected_role="review" ;;
        *) expected_role="$what" ;;
      esac
      if [ "$pf_kind" = "codex_model_drift" ] && [ "$pf_role" = "$expected_role" ]; then
        reason="because the Codex $what worker model changed from ${declared:-declared} to ${actual:-another model} while sending the prompt${delivery:+ ($delivery)}"
      else
        detail="$(model_mismatch_detail_text "$model_json")"
        if [ -n "$delivery" ]; then
          reason="because the $what worker model mismatch could not be pinned before sending the prompt ($detail; delivery=$delivery)"
        else
          reason="because the $what worker model mismatch could not be verified or restored ($detail)"
        fi
      fi
      result="$(jq -nc --arg change "$change" --arg phase "$phase" --arg what "$what" --arg at "$(now_iso)" \
        --arg reason "$reason" --argjson m "$model_json" --argjson pf "$prompt_failure_json" --argjson mp "$model_pin_json" \
        '{status: "model_mismatch", change: $change, phase: $phase, operation: $what, reason: $reason, at: $at,
          model: $m, prompt_failure: $pf}
        + (if $mp != null then {model_pin: $mp} else {} end)')"
      ;;
    *)
      status="prompt_failed"
      expected="$what"
      [ "$what" != "explore" ] || expected="plan"
      cause="$(worker_failure_cause_json "$project" "$expected")"
      reason="because sending the prompt to the $what worker failed: $(jq -r '
        (.message // "") as $m
        | if .known then (if .dialog then "Claude shows the \(.dialog) dialog. " else "" end) + $m
          else "cause unknown"
            + (if $m != "" then "; " + $m else "" end)
            + (if .harness_error then "; harness error \(.harness_error.code): \(.harness_error.message)" else "" end)
            + "; last visible worker output: " + (if .worker_output == "" then "none" else (.worker_output | .[-300:] | gsub("\\s+"; " ")) end)
          end' <<<"$cause")"
      result="$(jq -nc --arg change "$change" --arg phase "$phase" --arg status "$status" --arg what "$what" --arg at "$(now_iso)" \
        --arg reason "$reason" --argjson cause "$cause" \
        '{status: $status, change: $change, phase: $phase, operation: $what, reason: $reason, cause: $cause, at: $at}')"
      ;;
  esac
  context="$result"
  if pause_change "$project" "$reason" "$result" "$context"; then
    WORKER_FAILURE_OUTCOME="$status"
  else
    WORKER_FAILURE_OUTCOME="${PAUSE_OUTCOME:-stopped}"
  fi
}

# dirty_guard_check_and_pause <project> <context> [<active-change>] -- fail
# closed on dirty paths or a working-tree snapshot error. Returns 1 after
# pausing and sets DIRTY_GUARD_OUTCOME to dirty_workspace or snapshot_error.
dirty_guard_check_and_pause() {
  local project="$1" context="$2" active="${3:-}" guard kind err paths result
  DIRTY_GUARD_OUTCOME=""
  local ownership_err
  late_files_adopt "$project" || true
  ownership_err="$(state_read_json "$project" | jq -r '.active.turn_baseline.error // empty' 2>/dev/null || true)"
  if [ -n "$ownership_err" ]; then
    guard="$(jq -nc --arg e "ownership unknown after snapshot failure: $ownership_err" '{kind: "error", error: $e}')"
  else
    guard="$(dirty_guard_result_json "$project")"
  fi
  kind="$(printf '%s' "$guard" | jq -r '.kind // "error"')"
  [ "$kind" = "clean" ] && return 0
  if [ "$kind" = "error" ]; then
    err="$(printf '%s' "$guard" | jq -r '.error // "working-tree snapshot failed"')"
    result="$(jq -nc --arg change "$active" --arg err "$err" --arg at "$(now_iso)" \
      '{status: "snapshot_error", change: (if $change == "" then null else $change end), error: $err, at: $at}')"
    DIRTY_GUARD_OUTCOME="snapshot_error"
    if ! pause_change "$project" "$context: working-tree snapshot failed: $err" "$result" "$result"; then
      DIRTY_GUARD_OUTCOME="${PAUSE_OUTCOME:-stopped}"
    fi
    return 1
  fi
  paths="$(printf '%s' "$guard" | jq -c '.paths // []')"
  result="$(jq -nc --arg change "$active" --argjson paths "$paths" --arg at "$(now_iso)" \
    '{status: "dirty_workspace", change: (if $change == "" then null else $change end), paths: $paths, at: $at}')"
  DIRTY_GUARD_OUTCOME="dirty_workspace"
  if ! pause_change "$project" "$context: unrelated uncommitted files in the checkout" "$result" "$result"; then
    DIRTY_GUARD_OUTCOME="${PAUSE_OUTCOME:-stopped}"
  fi
  return 1
}

honor_stop() {
  local project="$1" active phase result at
  rm -f "$(stop_file_for "$project")" 2>/dev/null || true
  at="$(now_iso)"
  operator_cancel_pending_and_overrides "$project" "$at" "stop" || true
  state_update "$project" '.paused = true | .stop_requested = false | .status = "paused" | .updated_at = $at' --arg at "$at"
  active="$(state_read_json "$project" | jq -r '.active_change // .active.change // empty')"
  phase="$(state_read_json "$project" | jq -r '.phase // empty')"
  result="$(jq -nc --arg active "$active" --arg phase "$phase" --arg at "$(now_iso)" \
    '{status: "stopped", reason: "operator_stop", active_change: (if $active == "" then null else $active end), phase: (if $phase == "" then null else $phase end), at: $at}')"
  state_update "$project" '.last_result = $r | .updated_at = $at' --argjson r "$result" --arg at "$(now_iso)"
  journal_append "$project" "stop honoured at safe boundary; paused with active change ${active:-none} phase ${phase:-none}"
}

cmd_stop() {
  local project_name="" json_only=0 arg project active phase held=false pending_id="" at sup_active=false change_name="" stop_lanes=0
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
  if [ -n "$change_name" ]; then
    # One change: its lane, or the change built in the checkout.
    if ! project_is_lane "$project"; then
      local lane_of
      if lane_of="$(lane_project_for_change "$project" "$change_name")"; then
        project="$lane_of"
      elif [ "$(state_read_json "$project" | jq -r '.active_change // empty')" != "$change_name" ]; then
        die_json "change_not_found" "change $change_name has no lane and is not active in $project"
      fi
    fi
    if project_is_lane "$project"; then
      printf '%s\n' "$(now_iso)" >"$(lane_hold_file "$project")" 2>/dev/null || true
    fi
  elif ! project_is_lane "$project" && [ -n "$(lane_names "$project" | head -n 1)" ]; then
    stop_lanes=1
  fi
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  at="$(now_iso)"
  [ "$stop_lanes" -eq 0 ] || lane_stop_all "$project"
  supervisor_record_stop "$project" || die_json "stop_unavailable" "cannot record the stop request in $project"
  if supervisor_lock_held "$project"; then
    sup_active=true
  fi
  printf '%s\n' "$at" >"$(stop_file_for "$project")" 2>/dev/null || true
  if run_lock_held "$project"; then
    held=true
    if [ -f "$(state_file_for "$project")" ]; then
      state_update "$project" '.stop_requested = true | .updated_at = $at' --arg at "$at" 2>/dev/null || true
    fi
  else
    rm -f "$(stop_file_for "$project")" 2>/dev/null || true
    pending_id="$(state_read_json "$project" | jq -r '.pending_request.id // empty' 2>/dev/null || true)"
    if [ -f "$(state_file_for "$project")" ]; then
      state_update "$project" '.stop_requested = false | .paused = true | .status = "paused" | .updated_at = $at' --arg at "$at" 2>/dev/null || true
    else
      state_update "$project" '{status: "paused", paused: true, stop_requested: false, active_change: null, phase: null, updated_at: $at}' --arg at "$at" 2>/dev/null || true
    fi
    operator_cancel_pending_and_overrides "$project" "$at" "stop" || true
  fi
  active="$(state_read_json "$project" | jq -r '.active_change // .active.change // empty')"
  phase="$(state_read_json "$project" | jq -r '.phase // empty')"
  journal_append "$project" "stop requested"
  if [ "$held" = "true" ] || [ "$sup_active" = "true" ]; then
    jq -nc --arg project "$project" --arg active "$active" --arg phase "$phase" --argjson sup "$sup_active" \
      '{project: $project, status: "stopping", requested: true,
        stop_requested: true, active_change: (if $active == "" then null else $active end),
        phase: (if $phase == "" then null else $phase end),
        supervisor_stop_requested: $sup,
        cancelled_request_id: null}'
  else
    jq -nc --arg project "$project" --arg active "$active" --arg phase "$phase" --arg cancelled "$pending_id" --argjson sup "$sup_active" \
      '{project: $project, status: "paused", stopped: true,
        requested: true, stop_requested: false, paused: true,
        active_change: (if $active == "" then null else $active end),
        phase: (if $phase == "" then null else $phase end),
        supervisor_stop_requested: $sup,
        cancelled_request_id: (if $cancelled == "" then null else $cancelled end)}'
  fi
}

cmd_resume() {
  # cmd_run takes the project run lock before clearing the pause/stop markers,
  # so resume obeys the same serialization as a fresh run. The explicit resume
  # flag lets a budget pause continue with a fresh window.
  BOSS_EXPLICIT_RESUME=1 cmd_run "$@"
}

run_managed_test_gate() {
  local project="$1" change="$2" result_file test_pid rc
  MANAGED_TEST_RESULT=""
  result_file="$(mktemp "$(state_dir_for "$project")/test-result.XXXXXX")" || return 1
  test_gate_execute "$project" "$change" test managed >"$result_file" &
  test_pid=$!
  while :; do
    wait "$test_pid"
    rc=$?
    [ "$rc" -gt 128 ] && kill -0 "$test_pid" 2>/dev/null || break
  done
  MANAGED_TEST_RESULT="$(cat "$result_file")"
  rm -f "$result_file"
  return "$rc"
}

pause_test_recovery() {
  local project="$1" result
  result="$(jq -nc --arg at "$(now_iso)" '{status: "test_recovery_required", at: $at}')"
  pause_change "$project" "because the previous test attempt has not settled or cannot be verified" "$result" "$result"
}

grant_unattended_window() {
  local project="$1" run_id="$2" kind="$3" pending="$4" state available used key
  [ -n "$run_id" ] || return 1
  stop_requested_now "$project" && return 1
  if [ "$kind" = "tests_failed" ]; then key="extra_test_fix_windows"; else key="extra_review_windows"; fi
  state="$(state_read_json "$project")"
  available="$(jq -r --arg k "$key" '.unattended_budget.allowance[$k] // 0' <<<"$state")"
  used="$(jq -r --arg k "$key" '.unattended_budget.used[$k] // 0' <<<"$state")"
  [ "$used" -lt "$available" ] || return 1
  state_update "$project" '
    .unattended_budget.used[$key] = $count
    | .unattended_budget.last_grant = {source: "project_policy", kind: $kind, used: $count,
        allowance: $available, base_limit: $pending.base_limit, exhausted_limit: $pending.effective_limit, at: $at}
    | .resume_dispatch = ($pending + {kind: $kind, source: "project_policy"})
    | .pending_fix = null
    | .review_checkpoint = null
    | .budget_overrides = ((.budget_overrides // {}) | del(.[$kind]))
    | if $kind == "tests_failed" then .apply_fix_rounds = 0 else .review_window_shas = [] end
    | .updated_at = $at
  ' --arg key "$key" --arg kind "$kind" --argjson count "$((used + 1))" --argjson available "$available" \
    --argjson pending "$pending" --arg at "$(now_iso)" ||
    die_json "unattended_state_failed" "cannot record the authorized $kind window"
  journal_append "$project" "unattended policy granted $kind window $((used + 1))/$available for $(jq -r '.change' <<<"$pending") (base $(jq -r '.base_limit' <<<"$pending"), exhausted limit $(jq -r '.effective_limit' <<<"$pending"))"
}

mark_policy_fix_dispatch() {
  state_update "$1" '
    if .resume_dispatch.source == "project_policy" then .resume_dispatch.delivery = "dispatching" else . end
  ' || die_json "unattended_state_failed" "cannot record the authorized fix prompt"
}

# merge_resolve_queue_file <project> <change> -- finish a merge whose only
# conflict is the queue file: a parked change edits it on two branches. The base
# version wins, with this change marked done.
merge_resolve_queue_file() {
  local project="$1" change="$2"
  [ "$(git -C "$project" diff --name-only --diff-filter=U 2>/dev/null)" = "openspec/queue.md" ] || return 1
  git -C "$project" checkout --ours -- openspec/queue.md >/dev/null 2>&1 || return 1
  queue_set_status "$project" "$change" "done"
  git -C "$project" add openspec/queue.md >/dev/null 2>&1 || return 1
  git -C "$project" -c user.name="${BOSS_GIT_AUTHOR_NAME:-boss}" \
    -c user.email="${BOSS_GIT_AUTHOR_EMAIL:-boss@localhost}" commit -q --no-edit >/dev/null 2>&1
}

archive_change_and_merge() {
  local project="$1" change="$2" branch="$3" base="$4" rc=0 out archive_dir active_dir short_sha commit_sha merged=false
  local prep_msg prep_rc=0
  if project_is_lane "$project"; then lane_archive_and_merge "$@"; return $?; fi
  if lanes_mode "$project"; then
    # A change built in the checkout merges one at a time with the lanes.
    merge_slot_enter "$project" "$project" "$change" "$project" || return $?
    prep_msg="$(merge_prepare "$project" "$change" "$branch" "$base")" || prep_rc=$?
    if [ "$prep_rc" -ne 0 ]; then printf '%s' "$prep_msg"; return "$prep_rc"; fi
  fi
  active_dir="$project/openspec/changes/$change"
  if [ -d "$active_dir" ]; then
    if ! command -v openspec >/dev/null 2>&1; then
      printf 'openspec CLI is not available; cannot archive change %s' "$change"
      return 1
    fi
    out="$(cd "$project" && openspec archive "$change" --yes 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
      if lanes_mode "$project"; then
        prep_msg="$(merge_archive_failed "$project" "$change" "$base" "$out")" && prep_rc=0 || prep_rc=$?
        printf '%s' "$prep_msg"
        return "$prep_rc"
      fi
      printf 'openspec archive failed for %s (exit %s): %s' "$change" "$rc" "$(printf '%s' "$out" | tail -n 3)"
      return 1
    fi
    if [ -d "$active_dir" ]; then
      printf 'openspec archive reported success but did not archive %s' "$change"
      return 1
    fi
  fi
  queue_set_status "$project" "$change" "done"
  archive_dir="$(ls -d "$project"/openspec/changes/archive/*-"$change" 2>/dev/null | head -n 1 || true)"
  commit_sha="$(git_commit_all "$project" "chore(openspec): archive $change" "$change")" || { printf 'could not commit archive changes for %s: %s' "$change" "$(git_commit_error_text "$project")"; return 1; }
  if [ -z "$commit_sha" ]; then
    commit_sha="$(git -C "$project" rev-parse HEAD 2>/dev/null || true)"
  fi
  short_sha="$(printf '%s' "$commit_sha" | cut -c1-7)"
  local current
  current="$(git_current_branch "$project")"
  if [ -n "$base" ] && [ "$current" != "$base" ]; then
    if ! git -C "$project" checkout "$base" >/dev/null 2>&1; then
      printf 'cannot check out base branch %s in %s' "$base" "$project"
      return 1
    fi
  fi
  if [ -n "$branch" ] && git_branch_exists "$project" "$branch"; then
    if ! git -C "$project" merge --ff-only "$branch" >/dev/null 2>&1; then
      if ! git -C "$project" -c user.name="${BOSS_GIT_AUTHOR_NAME:-boss}" \
          -c user.email="${BOSS_GIT_AUTHOR_EMAIL:-boss@localhost}" \
          merge --no-edit "$branch" >/dev/null 2>&1 &&
          ! merge_resolve_queue_file "$project" "$change"; then
        git -C "$project" merge --abort >/dev/null 2>&1 || true
        printf 'could not merge change branch %s into %s in %s' "$branch" "$base" "$project"
        return 1
      fi
    fi
    if ! git -C "$project" merge-base --is-ancestor "$branch" "$base" >/dev/null 2>&1; then
      printf 'change branch %s is not merged into %s in %s' "$branch" "$base" "$project"
      return 1
    fi
    merged=true
    git -C "$project" branch -D "$branch" >/dev/null 2>&1 || {
      git -C "$project" branch -d "$branch" >/dev/null 2>&1 || log "warning: could not delete change branch $branch"
    }
  fi
  jq -nc --arg change "$change" --arg branch "$branch" --arg base "$base" \
    --arg archive "${archive_dir:-}" --arg sha "$commit_sha" --argjson merged "$merged" \
    --arg at "$(now_iso)" \
    '{status: "archived", change: $change, branch: $branch, base_branch: $base,
      archive: (if $archive == "" then null else $archive end),
      commit: (if $sha == "" then null else $sha end), merged: $merged, at: $at}'
}

cmd_run() {
  local project_name="" runner_name="" once=0 max_changes=0 json_only=0 arg change_name=""
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --change) change_name="${1:-}"; shift ;;
      --runner) runner_name="${1:-}"; shift ;;
      --once) once=1 ;;
      --max-changes) max_changes="${1:-0}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) usage_error "unexpected argument: $arg" ;;
    esac
  done
  [ "$once" -eq 1 ] && max_changes=1
  case "$max_changes" in ''|*[!0-9]*) usage_error "--max-changes must be a non-negative integer" ;; esac
  local project apply_runner project_state outcome="" archived_count=0 archived_json="[]" stop_loop=0
  local run_effective_runners="" run_effective_change=""
  local limits_json max_apply_fix max_review unattended_policy
  local queue_run_id="${BOSS_QUEUE_RUN_ID:-}"
  project="$(resolve_project "$project_name")"
  if [ -n "$change_name" ]; then
    project="$(lane_project_for_change "$project" "$change_name")" ||
      die_json "change_not_found" "no lane for change $change_name in $project"
  fi
  if project_is_lane "$project"; then
    # Only the operator's own run releases a hold or lets a lane supervisor that
    # ended failed or stopped be started again; the supervisor's child does not.
    if [ "${BOSS_SUPERVISED:-0}" != "1" ]; then
      rm -f "$(lane_hold_file "$project")" 2>/dev/null || true
      case "$(jq -r '.status // empty' "$project/.boss/supervisor.json" 2>/dev/null || true)" in
        failed|stopped) rm -f "$project/.boss/supervisor.json" 2>/dev/null || true ;;
      esac
    fi
  elif [ "${BOSS_SUPERVISED:-0}" != "1" ] && lanes_mode "$project"; then
    # Only the operator's own run, resume or start lets a stopped lane go on;
    # the child of the supervisor does not.
    lane_release_holds "$project"
  fi
  apply_runner="$(resolve_role_runner "$project" apply "$runner_name")" || exit 1
  limits_json="$(config_limits_json "$project")" || exit 1
  unattended_policy="$(config_json "$project" | jq -ce '.unattended')" || exit 1
  max_apply_fix="$(printf '%s' "$limits_json" | jq -r '.max_apply_fix_rounds')"
  max_review="$(printf '%s' "$limits_json" | jq -r '.max_review_rounds')"
  git_repo_check "$project"
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  run_lock_acquire "$project"
  BOSS_RUN_PROJECT="$project"
  trap 'run_signal_stop' INT TERM HUP
  heartbeat_ticker_start "$project"
  project_state="$(state_read_json "$project")"
  local pending_before
  pending_before="$(printf '%s' "$project_state" | jq -c '.pending_request // null' 2>/dev/null || printf 'null')"
  if [ "${BOSS_SUPERVISED:-0}" = "1" ] && supervisor_stop_requested "$project"; then
    honor_stop "$project"
    outcome="stopped"
  elif [ -n "$pending_before" ] && [ "$pending_before" != "null" ]; then
    if question_park_due "$project"; then
      park_active_change "$project" || outcome="pending_operator_request"
    elif [ "${BOSS_EXPLICIT_RESUME:-0}" != "1" ] ||
         jq -e '.kind == "worker_question" and .answer == null' <<<"$pending_before" >/dev/null; then
      # A plain run with an open request does no work at all: no ownership/dirty
      # mutation, gate, worker, counter reset or pause clearing.
      outcome="pending_operator_request"
    else
      if ! operator_request_resolve_on_resume "$project"; then
        exit 1
      fi
      if [ "${REQUEST_RESUME_OUTCOME:-}" = "inspect" ]; then
        outcome="operator_inspect"
      elif [ "${REQUEST_RESUME_OUTCOME:-}" = "retry" ]; then
        state_update "$project" '
          if .review_checkpoint.state == "dispatching" or
             (.review_checkpoint.state == "fix_settled" and .model.status == "mismatch")
          then .review_checkpoint.state = "pending" else . end
          | if .resume_dispatch.source == "project_policy" then del(.resume_dispatch.delivery) else . end
        '
      fi
    fi
  fi
  if [ -z "$outcome" ]; then
    if ! python3 "$(boss_process_py)" reconcile-test "$(state_dir_for "$project")/test-operation.json"; then
      pause_test_recovery "$project" && outcome="test_recovery_required" || outcome="${PAUSE_OUTCOME:-stopped}"
    fi
  fi
  if [ -z "$outcome" ]; then
    # A crash during a worker turn leaves its baseline in state; adopt only the
    # files changed during that turn before checking the working tree.
    state_finish_worker_turn "$project"
    # Refuse/pause a resumed active change when unrelated uncommitted work
    # exists; only the active change's own recorded work is allowed.
    project_state="$(state_read_json "$project")"
    local initial_active
    initial_active="$(printf '%s' "$project_state" | jq -r '.active_change // .active.change // empty')"
    if [ -n "$initial_active" ]; then
      ensure_active_change_runners_snapshot "$project" "$initial_active" || exit 1
      if ! dirty_guard_check_and_pause "$project" "on resume" "$initial_active"; then
        outcome="$DIRTY_GUARD_OUTCOME"
      fi
    fi
  fi
  if [ -z "$outcome" ]; then
    ensure_project_ignores "$project"
    # Starting a run clears an operator pause/stop from a previous invocation;
    # the active change (if any) resumes at its recorded phase. A persisted
    # waiting_quota state is not cleared before its quota is re-probed.
    rm -f "$(stop_file_for "$project")" 2>/dev/null || true
    if [ -n "$queue_run_id" ]; then
      state_update "$project" '
        .queue_run = (if .queue_run.id == $id then .queue_run else {id: $id, archived: []} end)
      ' --arg id "$queue_run_id" || die_json "queue_state_failed" "cannot record the queue run for $project"
    fi
    if [ "${BOSS_EXPLICIT_RESUME:-0}" = "1" ] && [ -n "$initial_active" ]; then
      local resume_state resume_status resume_kind resume_phase resume_dispatch resume_override
      resume_state="$(state_read_json "$project")"
      resume_status="$(printf '%s' "$resume_state" | jq -r '.last_result.status // empty')"
      resume_kind="$(printf '%s' "$resume_state" | jq -r '.pending_fix.kind // empty')"
      resume_dispatch="$(printf '%s' "$resume_state" | jq -c '.resume_dispatch // null')"
      if [ "$resume_dispatch" = "null" ] && [ "$resume_kind" = "$resume_status" ] && { [ "$resume_status" = "tests_failed" ] || [ "$resume_status" = "review_findings" ]; }; then
        if [ "$resume_status" = "tests_failed" ]; then resume_phase="test"; else resume_phase="review"; fi
        resume_override="$(printf '%s' "$resume_state" | jq -c --arg k "$resume_status" '.budget_overrides[$k] // null')"
        state_update "$project" '
          .resume_dispatch = .pending_fix
          | .phase = $p
          | (if (.active | type) == "object" then .active.phase = $p else . end)
          | .apply_fix_rounds = 0
          | .review_window_shas = []
          | .budget_overrides = ((.budget_overrides // {}) | del(.[$kind]))
          | .updated_at = $at
        ' --arg p "$resume_phase" --arg kind "$resume_status" --arg at "$(now_iso)"
        if [ "$resume_override" != "null" ]; then
          journal_budget_override_cleared "$project" "$resume_status" "$resume_override" "fresh continue"
        fi
        journal_append "$project" "explicit resume from $resume_status budget pause: fresh budget window (max_apply_fix_rounds=$max_apply_fix, max_review_rounds=$max_review); dispatching stored $resume_kind fix"
      fi
    fi
    if [ ! -f "$(state_file_for "$project")" ]; then
      state_update "$project" '{status: "running", paused: false, stop_requested: false, active_change: null, phase: null, pending_request: null, last_request: null, budget_overrides: {}, request_seq: 0, updated_at: $at}' --arg at "$(now_iso)"
      journal_append "$project" "loop run started"
    else
      local quota_wait_pending=false quota_wait_rc=0
      if printf '%s' "$project_state" | jq -e '.quota_wait != null' >/dev/null 2>&1; then
        quota_wait_pending=true
        state_update "$project" '
          .status = "waiting_quota"
          | .paused = true
          | .pause_reason = "quota_exhausted"
          | .stop_requested = false
          | .updated_at = $at
        ' --arg at "$(now_iso)"
      else
        state_update "$project" '.paused = false | .stop_requested = false | .status = (if (.active_change // .active.change // "") == "" then "idle" else "running" end) | .updated_at = $at' --arg at "$(now_iso)"
      fi
      journal_append "$project" "loop run started"
      if [ "$quota_wait_pending" = "true" ]; then
        quota_wait_loop "$project"
        quota_wait_rc=$?
        if [ "$quota_wait_rc" -eq 2 ]; then
          outcome="stopped"
        elif [ "$quota_wait_rc" -ne 0 ]; then
          die_json "quota_wait_failed" "could not resume persisted quota wait for $project"
        fi
      fi
    fi
  fi

  while [ -z "$outcome" ]; do
    if stop_requested_now "$project"; then
      honor_stop "$project"
      outcome="stopped"
      break
    fi
    project_state="$(state_read_json "$project")"
    local active phase base branch
    active="$(printf '%s' "$project_state" | jq -r '.active_change // .active.change // empty')"
    if chat_session_gone "$project"; then
      chat_hold "$project"
      outcome="chat_session_closed"
      break
    fi
    if [ -z "$active" ] && [ -n "$(parked_ready_change "$project")" ]; then
      # An answered parked change goes before new work.
      if ! dirty_guard_check_and_pause "$project" "paused before resuming a parked change" ""; then
        outcome="$DIRTY_GUARD_OUTCOME"
        break
      fi
      active="$(parked_ready_change "$project")"
      unpark_change "$project" "$active"
    fi
    if [ -z "$active" ]; then
      if [ -z "$queue_run_id" ] && ! dirty_guard_check_and_pause "$project" "paused before starting a change" ""; then
        outcome="$DIRTY_GUARD_OUTCOME"
        break
      fi
      local next source derived_flag=false
      if project_is_lane "$project"; then
        # A lane works on exactly its own change and ends when it is archived.
        if lane_done "$project"; then outcome="lane_finished"; break; fi
        next="$(lane_field "$project" .change)"
        source="lane"
        if ! lane_ensure_setup "$project"; then
          local setup_result
          setup_result="$(jq -nc --arg change "$next" --arg out "$LANE_ERROR" --arg at "$(now_iso)" \
            '{status: "setup_failed", change: $change, output: $out, at: $at}')"
          if pause_change "$project" "because the setup of the worktree of $next failed" "$setup_result" "$setup_result"; then
            outcome="setup_failed"
          else
            outcome="${PAUSE_OUTCOME:-stopped}"
          fi
          break
        fi
      elif [ -z "$queue_run_id" ] && lanes_mode "$project"; then
        # Parallel changes: the lanes take the queue; the checkout only
        # finishes a change that is already active here.
        outcome="lanes_only"
        state_update "$project" '.status = "idle" | .paused = false | .updated_at = $at' --arg at "$(now_iso)" || true
        break
      else
        goal_derive_check "$project" || true
        next="$(queue_next_change "$project")"
        source="queue"
        if [ "$(queue_list_json "$project" | jq -r --arg c "$next" '[.[] | select(.change == $c)] | first | .origin // "operator"')" = "derived" ]; then
          source="goal"
          derived_flag=true
        fi
      fi
      if [ -z "$next" ]; then
        outcome="no_next_change"
        [ -z "$queue_run_id" ] || outcome="queue_drained"
        if jq -e '((.parked // []) | length) > 0' <<<"$project_state" >/dev/null; then
          # Only changes with unanswered questions are left.
          outcome="waiting_parked"
        fi
        state_update "$project" '
          .status = "idle" | .paused = false | .stop_requested = false
          | .active_change = null | .phase = null | .branch = null
          | .next_change = null
          | .last_result = {status: $outcome, at: $at}
          | .updated_at = $at
        ' --arg outcome "$outcome" --arg at "$(now_iso)"
        if [ "$outcome" = "queue_drained" ]; then
          journal_append "$project" "queue drained ($(jq '.queue_run.archived | length' <<<"$project_state") archived)"
          event_emit "$project" "queue-drained" "" "" "queue_drained" "" \
            "queue drained ($(jq '.queue_run.archived | length' <<<"$project_state") archived)" \
            "$(jq -nc --arg id "${queue_run_id:-}" --argjson count "$(jq '.queue_run.archived | length' <<<"$project_state")" \
              '{run_id: (if $id == "" then null else $id end), archived_count: $count}')" \
            "${queue_run_id:-}:$(jq '.queue_run.archived | length' <<<"$project_state")" || true
        elif [ "$outcome" = "waiting_parked" ]; then
          journal_append "$project" "only parked changes with open questions are left; waiting for answers"
        else
          journal_append "$project" "no next change can be derived; waiting for operator input"
        fi
        chat_queue_empty_message "$project" || true
        break
      fi
      if [ -n "$queue_run_id" ] && ! dirty_guard_check_and_pause "$project" "paused before starting a change" ""; then
        outcome="$DIRTY_GUARD_OUTCOME"
        break
      fi
      if ls -d "$project"/openspec/changes/archive/*-"$next" >/dev/null 2>&1 && [ ! -d "$project/openspec/changes/$next" ]; then
        queue_set_status "$project" "$next" "done"
        continue
      fi
      if project_is_lane "$project"; then
        base="$(lane_field "$project" .base_branch)"
      else
        base="$(git_current_branch "$project")"
      fi
      if [ -z "$base" ] || printf '%s' "$base" | grep -q '^boss/'; then
        base="$(printf '%s' "$project_state" | jq -r '.base_branch // empty')"
      fi
      if [ -z "$base" ]; then
        if git_branch_exists "$project" main; then base="main"
        elif git_branch_exists "$project" master; then base="master"
        else die_json "base_branch_unknown" "cannot determine a base branch in $project"
        fi
      fi
      local next_runners_json
      next_runners_json="$(change_runners_snapshot_json "$project" "$next")" || exit 1
      if ! artifacts_ready "$project" "$next"; then
        local pre_plan_runner pre_rc
        pre_plan_runner="$(resolve_role_runner "$project" plan "" "$next")" || exit 1
        quota_preflight_for_runner "$project" "$pre_plan_runner" "pre_start" "$next" "explore"
        pre_rc=$?
        if [ "$pre_rc" -eq 2 ]; then
          outcome="stopped"
          break
        fi
        if [ "$pre_rc" -ne 0 ] && [ "$pre_rc" -ne 3 ]; then
          exit 1
        fi
      fi
      branch="$(git_ensure_change_branch "$project" "$next" "$base")" || exit 1
      local started
      started="$(now_iso)"
      budget_overrides_clear_all "$project" "new change"
      state_update "$project" '
        .version = 1
        | .active_change = $change
        | .phase = "explore"
        | .branch = $branch
        | .base_branch = $base
        | .status = "running"
        | .paused = false
        | .stop_requested = false
        | .started_at = $started
        | .updated_at = $started
        | .workers = {}
        | .worker = null
        | .review_worker = null
        | .plan_worker = null
        | .change_runners = $runners
        | .escalation = null
        | del(.merge, .area_wait)
        | .apply_fix_rounds = 0
        | .review_window_shas = []
        | .budget_overrides = {}
        | .pending_fix = null
        | .resume_dispatch = null
        | .last_test = null
        | .last_review = null
        | .model = null
        | .next_change = null
        | .quota_resume = null
        | .active = {
            change: $change, phase: "explore", branch: $branch, base_branch: $base,
            started_at: $started, phase_started_at: $started, worker: null,
            last_test: null, last_review: null,
            owned_paths: [], owned_fingerprints: {}
          }
        | .phase_started_at = $started
        | .derived_from_goal = $derived
        | .last_result = {status: "started", change: $change, source: $source, at: $started}
      ' --arg change "$next" --arg branch "$branch" --arg base "$base" --arg started "$started" --arg source "$source" --argjson derived "$derived_flag" --argjson runners "$next_runners_json"
      if printf '%s' "$(queue_list_json "$project")" | jq -e --arg c "$next" 'any(.[]; .change == $c)' >/dev/null 2>&1; then
        queue_set_status "$project" "$next" active
      else
        queue_add_change "$project" "$next" active
      fi
      journal_append "$project" "started change $next from $source on branch $branch (base $base)"
      if [ -n "$(queue_entry_runners_json "$project" "$next" | jq -r '.level // empty')" ]; then
        escalation_ensure "$project" "$next" "$runner_name" || exit 1
      fi
      goal_derive_check "$project" || true
      event_emit "$project" "change-started" "$next" "explore" "started" "" \
        "started change $next from $source on branch $branch (base $base)" \
        "$(jq -nc --arg change "$next" --arg branch "$branch" --arg base "$base" --arg source "$source" \
          '{change: $change, branch: $branch, base_branch: $base, source: $source}')" || true
      active="$next"
    fi

    # Ensure the active change branch is checked out (also after restart).
    project_state="$(state_read_json "$project")"
    if [ -n "$queue_run_id" ] &&
       [ "$(jq -r '.unattended_budget.change // ""' <<<"$project_state")" != "$active" ]; then
      state_update "$project" '.unattended_budget = {change: $change, allowance: $allowance, used: {}}' \
        --arg change "$active" --argjson allowance "$unattended_policy" ||
        die_json "unattended_state_failed" "cannot record the policy for $active"
    fi
    branch="$(printf '%s' "$project_state" | jq -r '.branch // empty')"
    base="$(printf '%s' "$project_state" | jq -r '.base_branch // empty')"
    if [ -z "$branch" ]; then
      branch="boss/$(normalize_name "$active")"
      state_update "$project" '.branch = $b | .active.branch = $b' --arg b "$branch"
    fi
    if [ "$(git_current_branch "$project")" != "$branch" ]; then
      if git_branch_exists "$project" "$branch"; then
        git -C "$project" checkout "$branch" >/dev/null 2>&1 || die_json "branch_checkout_failed" "cannot check out recorded branch $branch"
      else
        git_ensure_change_branch "$project" "$active" "$base" >/dev/null || exit 1
      fi
    fi
    if [ -n "$active" ] && [ "$run_effective_change" != "$active" ]; then
      run_effective_runners="$(effective_runners_json "$project" "$active" "$runner_name" 2>/dev/null || printf '{}')"
      [ -n "$run_effective_runners" ] || run_effective_runners='{}'
      run_effective_change="$active"
    fi

    local change_done=0
    while :; do
      if stop_requested_now "$project"; then
        honor_stop "$project"
        outcome="stopped"
        stop_loop=1
        break
      fi
      project_state="$(state_read_json "$project")"
      if [ "$(questions_open_json "$project" "$active")" != "[]" ]; then
        if question_pause "$project" "$active" "$(jq -r '.phase // "explore"' <<<"$project_state")"; then
          outcome="worker_question"
        else
          outcome="${PAUSE_OUTCOME:-stopped}"
        fi
        stop_loop=1
        break
      fi
      if chat_session_gone "$project"; then
        chat_hold "$project"
        outcome="chat_session_closed"
        stop_loop=1
        break
      fi
      phase="$(printf '%s' "$project_state" | jq -r '.phase // "explore"')"
      if jq -e '.resume_dispatch.source == "project_policy" and .resume_dispatch.delivery == "dispatching"' <<<"$project_state" >/dev/null; then
        local delivery_result
        delivery_result="$(jq -nc --arg change "$active" --arg phase "$phase" '{status:"prompt_failed", change:$change, phase:$phase, reason:"policy_fix_delivery_unresolved"}')"
        pause_change "$project" "because the authorized fix prompt could not be reconciled" "$delivery_result" &&
          outcome="prompt_failed" || outcome="${PAUSE_OUTCOME:-stopped}"
        stop_loop=1
        break
      fi
      case "$phase" in explore) ;; *) plan_ahead_advance "$project" "$active" || true ;; esac
      if [ "$phase" = "apply" ] && project_is_lane "$project"; then
        # The areas come from the plan: before apply starts, check them against
        # all running changes and claim, in one step. Waiting holds no worker slot.
        local area_rc=0
        lane_area_gate "$project" "$active" || area_rc=$?
        case "$area_rc" in
          0)
            if [ "$(jq -r '.area_wait // empty' <<<"$project_state")" != "" ]; then
              lane_merge_base_before_apply "$project" "$active"
              state_update "$project" '.area_wait = null | .status = "running" | .updated_at = $at' --arg at "$(now_iso)"
              journal_append "$project" "the areas of $active are free; apply starts"
            fi
            ;;
          1)
            if [ "$(jq -r '.status // ""' <<<"$project_state")" != "waiting_area" ] ||
               [ "$(jq -r '.area_wait.reason // ""' <<<"$project_state")" != "$AREA_WAIT_REASON" ]; then
              state_update "$project" '.status = "waiting_area" | .area_wait = {reason: $r, since: (.area_wait.since // $at)} | .updated_at = $at' \
                --arg r "$AREA_WAIT_REASON" --arg at "$(now_iso)"
              journal_append "$project" "$active waits for its areas: $AREA_WAIT_REASON"
            fi
            sleep "${BOSS_AREA_POLL_S:-3}" 2>/dev/null || sleep 1
            continue
            ;;
          *)
            local area_result
            area_result="$(jq -nc --arg change "$active" --arg reason "$AREA_ERROR" --arg at "$(now_iso)" \
              '{status: "area_dependency", change: $change, reason: $reason, at: $at}')"
            pause_change "$project" "because the dependencies of $active cannot be met: $AREA_ERROR" "$area_result" "$area_result" &&
              outcome="area_dependency" || outcome="${PAUSE_OUTCOME:-stopped}"
            stop_loop=1
            break
            ;;
        esac
      fi
      case "$phase" in
        apply|test|commit|review)
          if [ "$phase" = "apply" ]; then escalation_wait_for_grade "$project" "$active"; fi
          escalation_ensure "$project" "$active" "$runner_name" || exit 1
          ;;
      esac
      case "$phase" in
        explore)
          local plan_runner model_result gate_rc worker_rc=0 skip_pair skip_runner skip_source plan_step plan_reps plan_proof
          local plan_validation plan_val_rc
          if ! plan_in_progress "$project" "$active"; then
            plan_ahead_adopt "$project" "$active"
          fi
          if ! plan_in_progress "$project" "$active" && plan_ahead_ready "$project" "$active"; then
            journal_append "$project" "exploration skipped for $active: the plan made ahead is ready"
            event_emit "$project" "exploration-skipped" "$active" "explore" "skipped" "" \
              "exploration skipped for $active: the plan made ahead is ready" '{"ahead":true}' || true
            plan_ahead_adopt_done "$project" "$active"
            set_state_phase "$project" apply
            state_update "$project" '.last_result = {status: "exploration_skipped", change: $c, at: $at} | .updated_at = $at' --arg c "$active" --arg at "$(now_iso)"
            continue
          fi
          # Artifacts that are complete and valid are used as they are, also when the
          # plan stopped before its propose turn wrote them (the operator finished them).
          if { ! plan_in_progress "$project" "$active" || { [ "$(plan_step_of "$project" "$active")" = "propose" ] && [ "$(state_read_json "$project" | jq -r '.plan.proof.propose // empty')" != "not_run" ]; }; } \
             && artifacts_ready "$project" "$active" && ! questions_answered "$project" "$active" explore >/dev/null; then
            plan_validation="$(plan_validate "$project" "$active")" && plan_val_rc=0 || plan_val_rc=$?
            if [ "$plan_val_rc" -eq 0 ]; then
              skip_pair="$(role_runner_name_and_source "$project" apply "$runner_name" "$active" 2>/dev/null || true)"
              skip_runner="${skip_pair%%$'\t'*}"
              skip_source="${skip_pair#*$'\t'}"
              journal_append "$project" "exploration skipped for $active: change artifacts already present; apply uses ${skip_runner:-unknown} (source ${skip_source:-unknown})"
              event_emit "$project" "exploration-skipped" "$active" "explore" "skipped" "" \
                "exploration skipped for $active: change artifacts already present" \
                "$(jq -nc --arg runner "${skip_runner:-}" --arg source "${skip_source:-}" \
                  '{runner: (if $runner == "" then null else $runner end),
                    source: (if $source == "" then null else $source end)}')" || true
              if plan_in_progress "$project" "$active"; then plan_update "$project" "$active" '.done = true | .step = "done"' || true; fi
              set_state_phase "$project" apply
              state_update "$project" '.last_result = {status: "exploration_skipped", change: $c, at: $at} | .updated_at = $at' --arg c "$active" --arg at "$(now_iso)"
              continue
            fi
            # Complete but not valid: one correction turn starts the plan.
            plan_update "$project" "$active" '.step = "correct" | .validation_errors = $plan_errors' --arg plan_errors "$plan_validation" || true
            journal_append "$project" "change $active has all artifacts but openspec validate rejects it; planning starts with a correction"
          fi
          plan_step="$(plan_step_of "$project" "$active")"
          plan_runner="$(resolve_role_runner "$project" plan "" "$active")" || exit 1
          quota_preflight_for_runner "$project" "$plan_runner" "pre_start" "$active" "explore"
          gate_rc=$?
          if [ "$gate_rc" -eq 2 ]; then
            outcome="stopped"
            stop_loop=1
            break
          fi
          if [ "$gate_rc" -ne 0 ] && [ "$gate_rc" -ne 3 ]; then exit 1; fi
          model_result="$(exec 8>&-; run_worker_captured "$project" run_exploration "$project" "$active" "$plan_runner" "$branch")" || worker_rc=$?
          if [ "$worker_rc" -ne 0 ]; then
            if [ "$worker_rc" -eq 5 ]; then
              quota_limit_gate "$project" "$(quota_runner_kind "$plan_runner")" "$active" "explore"
              limit_rc=$?
              if [ "$limit_rc" -eq 2 ]; then outcome="stopped"; stop_loop=1; break; fi
              if [ "$limit_rc" -ne 0 ]; then exit 1; fi
              continue
            fi
            pause_worker_turn_failure "$project" "$active" "$phase" "$worker_rc" "explore"
            outcome="$WORKER_FAILURE_OUTCOME"
            stop_loop=1
            break
          fi
          case "$plan_step" in
            propose|correct|recheck) questions_mark_delivered "$project" "$active" explore; questions_mark_delivered "$project" "$active" propose ;;
          esac
          if turn_raised_question "$project" "$active"; then
            # The answers reach the worker with the propose turn.
            case "$plan_step" in explore|clarify) plan_set_step "$project" "$active" propose ;; esac
            continue
          fi
          quota_post_turn_gate "$project" "$(quota_runner_kind "$plan_runner")" "$active" "explore"
          gate_rc=$?
          if [ "$gate_rc" -eq 2 ]; then
            outcome="stopped"
            stop_loop=1
            break
          fi
          if [ "$gate_rc" -eq 1 ]; then exit 1; fi
          if [ "$(state_read_json "$project" | jq -r '.model.status // empty')" = "mismatch" ]; then
            local mismatch_json mismatch_result mismatch_detail mismatch_reason
            mismatch_json="$(state_read_json "$project" | jq -c '.model')"
            mismatch_detail="$(model_mismatch_detail_text "$mismatch_json")"
            mismatch_reason="on model mismatch during exploration${mismatch_detail:+: $mismatch_detail}"
            mismatch_result="$(jq -nc --arg change "$active" --arg phase "explore" --arg reason "$mismatch_reason" --argjson m "$mismatch_json" --arg at "$(now_iso)" \
              '{status: "model_mismatch", change: $change, phase: $phase, reason: $reason, model: $m, at: $at}')"
            if pause_change "$project" "$mismatch_reason" "$mismatch_result" "$mismatch_result"; then
              outcome="model_mismatch"
            else
              outcome="${PAUSE_OUTCOME:-stopped}"
            fi
            stop_loop=1
            break
          fi
          if [ "$gate_rc" -eq 3 ]; then continue; fi
          # The skill of the turn must really have run.
          plan_proof="$(state_read_json "$project" | jq -r --arg s "$plan_step" '.plan.proof[$s] // ""')"
          if [ "$plan_proof" = "not_run" ]; then
            plan_reps="$(state_read_json "$project" | jq -r --arg s "$plan_step" '.plan.repeats[$s] // 0')"
            if [ "$plan_reps" -lt 1 ]; then
              plan_update "$project" "$active" '.repeats[$plan_step] = 1' --arg plan_step "$plan_step" || true
              journal_append "$project" "the skill of the $plan_step turn for $active did not run; repeating the turn once"
              continue
            fi
            plan_failed_pause "$project" "$active" skill_not_run "the skill of the $plan_step turn for $active did not run, also not in the repeated turn" \
              "$(state_read_json "$project" | jq -r '.last_turn.detail.last_answer // ""')" && outcome="plan_failed" || outcome="${PAUSE_OUTCOME:-stopped}"
            stop_loop=1
            break
          fi
          case "$plan_step" in
            explore|clarify)
              local plan_verdict plan_files
              plan_files="$(state_read_json "$project" | jq -r '(.active.owned_paths // []) | join(", ")')"
              if [ -n "$plan_files" ]; then
                plan_failed_pause "$project" "$active" code_written "the explore turn for $active changed files outside the planning area: $plan_files" "$plan_files" \
                  && outcome="plan_failed" || outcome="${PAUSE_OUTCOME:-stopped}"
                stop_loop=1
                break
              fi
              plan_verdict="$(plan_explore_verdict "$project" "$active")"
              case "$plan_verdict" in
                nothing_open|unverifiable)
                  [ "$plan_verdict" = "unverifiable" ] && plan_update "$project" "$active" '.proof.explore_result = "unverifiable"' >/dev/null 2>&1 || true
                  journal_append "$project" "explore turn for $active ended: ${plan_verdict//_/ }; starting the propose turn"
                  plan_set_step "$project" "$active" propose
                  ;;
                *)
                  plan_reps="$(state_read_json "$project" | jq -r '.plan.repeats.result // 0')"
                  if [ "$plan_reps" -lt 1 ]; then
                    plan_update "$project" "$active" '.repeats.result = 1 | .step = "clarify"' || true
                    journal_append "$project" "explore turn for $active ended without a clear result; asking once"
                  else
                    plan_failed_pause "$project" "$active" unclear "the explore turn for $active ended without questions and without the statement that nothing is open, also when asked again" \
                      "$(state_read_json "$project" | jq -r '.last_turn.detail.last_answer // ""')" && outcome="plan_failed" || outcome="${PAUSE_OUTCOME:-stopped}"
                    stop_loop=1
                    break
                  fi
                  ;;
              esac
              continue
              ;;
          esac
          local guard_rc=0 guard_json guard_settle art art_result timeout_result
          guard_json="$(guard_plan_artifacts "$project" "$active")" || guard_rc=$?
          guard_settle="$(state_read_json "$project" | jq -c '.settle_diagnostic // null' 2>/dev/null || printf null)"
          if [ "$guard_rc" -eq 1 ]; then
            timeout_result="$(jq -nc --arg change "$active" --arg phase "explore" --arg at "$(now_iso)" \
              --argjson g "$guard_json" --argjson sd "$guard_settle" '
              {status: "standstill", change: $change, phase: $phase,
               operation: "explore", artifact_guard: $g, at: $at}
              + (if $sd == null then {} else {settle_diagnostic: $sd} end)')"
            if pause_change "$project" "because the worker remained active during the explore artifact guard" "$timeout_result" "$timeout_result"; then
              outcome="standstill"
            else
              outcome="${PAUSE_OUTCOME:-stopped}"
            fi
            stop_loop=1
            break
          fi
          if [ "$guard_rc" -ne 0 ]; then
            art="$(printf '%s' "$guard_json" | jq -c '.artifacts // {}' 2>/dev/null || printf '{}')"
            art_result="$(jq -nc --arg change "$active" --argjson a "$art" --argjson g "$guard_json" \
              --argjson sd "$guard_settle" --arg at "$(now_iso)" '
              {status: "artifacts_missing", change: $change, artifacts: $a,
               artifact_guard: $g, at: $at}
              + (if $sd == null then {} else {settle_diagnostic: $sd} end)')"
            if pause_change "$project" "because exploration did not write the change artifacts" "$art_result" "$art_result"; then
              outcome="artifacts_missing"
            else
              outcome="${PAUSE_OUTCOME:-stopped}"
            fi
            stop_loop=1
            break
          fi
          # The planned change must be valid before it becomes ready.
          plan_validation="$(plan_validate "$project" "$active")" && plan_val_rc=0 || plan_val_rc=$?
          if [ "$plan_val_rc" -ne 0 ]; then
            plan_reps="$(state_read_json "$project" | jq -r '.plan.rounds // 0')"
            if [ "$plan_reps" -ge 2 ]; then
              plan_failed_pause "$project" "$active" validation "openspec validate still rejects $active after two corrections" "$plan_validation" \
                && outcome="plan_failed" || outcome="${PAUSE_OUTCOME:-stopped}"
              stop_loop=1
              break
            fi
            plan_update "$project" "$active" '.rounds = ((.rounds // 0) + 1) | .step = "correct" | .validation_errors = $plan_errors' --arg plan_errors "$plan_validation" || true
            journal_append "$project" "openspec validate rejects $active; the plan session gets the errors (correction $((plan_reps + 1)) of 2)"
            continue
          fi
          plan_update "$project" "$active" '.done = true | .step = "done"' || true
          state_update "$project" '.last_result = {status: "explored", change: $c, at: $at} | .updated_at = $at' --arg c "$active" --arg at "$(now_iso)"
          journal_append "$project" "exploration complete for $active; starting apply"
          event_emit "$project" "exploration-complete" "$active" "explore" "complete" "" \
            "exploration complete for $active; starting apply" || true
          set_state_phase "$project" apply
          ;;
        apply)
          local apply_prompt test_cmd model_result gate_rc worker_rc=0
          apply_runner="$(resolve_role_runner "$project" apply "$runner_name" "$active")" || exit 1
          quota_preflight_for_runner "$project" "$apply_runner" "pre_start" "$active" "apply"
          gate_rc=$?
          if [ "$gate_rc" -eq 2 ]; then
            outcome="stopped"
            stop_loop=1
            break
          fi
          if [ "$gate_rc" -ne 0 ] && [ "$gate_rc" -ne 3 ]; then exit 1; fi
          test_cmd="$(config_test_command "$project" 2>/dev/null || true)"
          apply_prompt="$(compose_apply_prompt "$project" "$active" "$apply_runner" "$branch" "$test_cmd")"
          apply_prompt="$(question_answer_prompt "$project" "$active" apply "$apply_prompt" "$apply_runner" || printf '%s' "$apply_prompt")"
          worker_turn_note "$project" "$active" apply apply
          model_result="$(exec 8>&-; run_worker_captured "$project" run_apply_prompt "$project" "$active" "$apply_runner" "$apply_prompt" "$runner_name")" || worker_rc=$?
          if [ "$worker_rc" -ne 0 ]; then
            if [ "$worker_rc" -eq 5 ]; then
              quota_limit_gate "$project" "$(quota_runner_kind "$apply_runner")" "$active" "apply"
              limit_rc=$?
              if [ "$limit_rc" -eq 2 ]; then outcome="stopped"; stop_loop=1; break; fi
              if [ "$limit_rc" -ne 0 ]; then exit 1; fi
              continue
            fi
            pause_worker_turn_failure "$project" "$active" "$phase" "$worker_rc" "apply"
            outcome="$WORKER_FAILURE_OUTCOME"
            stop_loop=1
            break
          fi
          questions_mark_delivered "$project" "$active" apply
          if turn_raised_question "$project" "$active"; then continue; fi
          quota_post_turn_gate "$project" "$(quota_runner_kind "$apply_runner")" "$active" "apply"
          gate_rc=$?
          if [ "$gate_rc" -eq 2 ]; then
            outcome="stopped"
            stop_loop=1
            break
          fi
          if [ "$gate_rc" -eq 1 ]; then exit 1; fi
          if [ "$(state_read_json "$project" | jq -r '.model.status // empty')" = "mismatch" ]; then
            local mismatch_json mismatch_result mismatch_detail mismatch_reason
            mismatch_json="$(state_read_json "$project" | jq -c '.model')"
            mismatch_detail="$(model_mismatch_detail_text "$mismatch_json")"
            mismatch_reason="on model mismatch during apply${mismatch_detail:+: $mismatch_detail}"
            mismatch_result="$(jq -nc --arg change "$active" --arg phase "apply" --arg reason "$mismatch_reason" --argjson m "$mismatch_json" --arg at "$(now_iso)" \
              '{status: "model_mismatch", change: $change, phase: $phase, reason: $reason, model: $m, at: $at}')"
            if pause_change "$project" "$mismatch_reason" "$mismatch_result" "$mismatch_result"; then
              outcome="model_mismatch"
            else
              outcome="${PAUSE_OUTCOME:-stopped}"
            fi
            stop_loop=1
            break
          fi
          if [ "$gate_rc" -eq 3 ]; then continue; fi
          set_state_phase "$project" test
          state_update "$project" '.last_result = {status: "applied", change: $c, at: $at} | .updated_at = $at' --arg c "$active" --arg at "$(now_iso)"
          journal_append "$project" "apply worker settled for $active; running the test gate"
          event_emit "$project" "apply-settled" "$active" "apply" "settled" "" \
            "apply worker settled for $active; running the test gate" || true
          ;;
        test)
          local test_out test_rc=0 test_result test_count test_tail fix_rounds apply_runner model_result gate_rc resume_kind counted_fix=0
          set_state_phase "$project" test
          resume_kind="$(printf '%s' "$project_state" | jq -r '.resume_dispatch.kind // empty')"
          if [ "$resume_kind" = "tests_failed" ] && jq -e '.last_test.result == "pass"' <<<"$project_state" >/dev/null; then
            # A manual gate passed after the stored failure: test again.
            state_update "$project" '.resume_dispatch = null | .pending_fix = null | .updated_at = $at' --arg at "$(now_iso)"
            resume_kind=""
          fi
          if [ "$resume_kind" = "tests_failed" ]; then
            test_out="$(printf '%s' "$project_state" | jq -c '.resume_dispatch.test // .last_test // empty')"
            if [ -z "$test_out" ] || [ "$test_out" = "null" ]; then
              die_json "resume_state_missing" "cannot resume tests_failed without the stored test result for $active"
            fi
            state_update "$project" '
              if .resume_dispatch.source != "project_policy" then .resume_dispatch = null | .pending_fix = null else . end
              | .updated_at = $at
            ' --arg at "$(now_iso)"
            journal_append "$project" "resuming stored test failure for $active; sending fix prompt without re-running the gate"
            test_result="$(printf '%s' "$test_out" | jq -r '.result')"
            test_count="$(printf '%s' "$test_out" | jq -r '.count')"
          elif questions_answered "$project" "$active" test_fix >/dev/null && jq -e '.last_test != null and .last_test.result != "pass"' <<<"$project_state" >/dev/null; then
            # The fix turn stopped for a question: continue it before testing
            # again. Only a red result is reused; a stored green one says nothing
            # about the code as it is now.
            test_out="$(jq -c '.last_test' <<<"$project_state")"
            test_result="$(jq -r '.result' <<<"$test_out")"
            test_count="$(jq -r '.count' <<<"$test_out")"
          else
            run_managed_test_gate "$project" "$active" || test_rc=$?
            if [ "$test_rc" -eq 125 ]; then
              pause_test_recovery "$project" && outcome="test_recovery_required" || outcome="${PAUSE_OUTCOME:-stopped}"
              stop_loop=1
              break
            fi
            if [ "$test_rc" -eq 130 ] || stop_requested_now "$project"; then
              honor_stop "$project"
              outcome="stopped"
              stop_loop=1
              break
            fi
            test_out="$MANAGED_TEST_RESULT"
            if [ -z "$test_out" ]; then
              die_json "test_gate_failed" "test gate could not run for $active"
            fi
            state_update "$project" '.last_test = $t | .active.last_test = $t | .updated_at = $at' \
              --argjson t "$test_out" --arg at "$(now_iso)"
            test_result="$(printf '%s' "$test_out" | jq -r '.result')"
            test_count="$(printf '%s' "$test_out" | jq -r '.count')"
            journal_append "$project" "test gate for $active: $test_result (executed $test_count)"
            if [ "$test_result" = "pass" ]; then
              event_emit "$project" "test-gate-passed" "$active" "test" "passed" "" \
                "test gate for $active: pass (executed $test_count)" \
                "$(printf '%s' "$test_out" | jq -c '{result: (.result // null), count: (.count // 0),
                  failed: (.failed // 0), command: (.command // null), log: (.log // null),
                  exit_code: (.exit_code // null)}' 2>/dev/null || printf '{}')" \
                "$(printf '%s' "$test_out" | jq -r '.log // .command // empty' 2>/dev/null || true)" || true
            else
              event_emit "$project" "test-gate-failed" "$active" "test" "$test_result" "" \
                "test gate for $active: $test_result (executed $test_count)" \
                "$(printf '%s' "$test_out" | jq -c '{result: (.result // null), count: (.count // 0),
                  failed: (.failed // 0), command: (.command // null), log: (.log // null),
                  exit_code: (.exit_code // null)}' 2>/dev/null || printf '{}')" \
                "$(printf '%s' "$test_out" | jq -r '.log // .command // empty' 2>/dev/null || true)" || true
            fi
          fi
          if [ "$test_result" = "pass" ]; then
            budget_override_clear_kind "$project" "tests_failed" "green test gate"
            # No fix turn follows that would deliver an open answer.
            questions_mark_delivered "$project" "$active" test_fix
            set_state_phase "$project" commit
            state_update "$project" '.apply_fix_rounds = 0 | .pending_fix = null | .resume_dispatch = null | .last_result = {status: "tests_passed", change: $c, count: $n, at: $at} | .updated_at = $at' \
              --arg c "$active" --argjson n "$test_count" --arg at "$(now_iso)"
          else
            local effective_apply extra_rounds budget_at budget_result budget_context esc_dec
            fix_rounds="$(state_read_json "$project" | jq -r '.apply_fix_rounds // 0')"
            effective_apply="$(operator_effective_limit_for "$project" "tests_failed" "$max_apply_fix")"
            if [ "$fix_rounds" -ge "$effective_apply" ] 2>/dev/null &&
               esc_dec="$(escalation_next_decision "$project" "$active" "the test gate stayed red for $fix_rounds fix attempts")"; then
              escalation_take_step "$project" "$active" "$esc_dec" "$(state_read_json "$project" | jq -r '.last_review.round // 0')" test_budget '{}' ||
                die_json "escalation_failed" "cannot record the escalation step for $active"
              state_update "$project" '.apply_fix_rounds = 0 | .resume_dispatch = {kind: "tests_failed", source: "escalation", test: .last_test} | .updated_at = $at' --arg at "$(now_iso)"
              continue
            fi
            if [ "$fix_rounds" -ge "$effective_apply" ] 2>/dev/null; then
              budget_at="$(now_iso)"
              extra_rounds="$(state_read_json "$project" | jq -r '.budget_overrides.tests_failed.extra_rounds // 0')"
              budget_result="$(jq -nc --arg change "$active" --argjson t "$test_out" --argjson rounds "$fix_rounds" \
                --argjson limit "$effective_apply" --argjson base "$max_apply_fix" --argjson extra "$extra_rounds" --arg at "$budget_at" \
                '{status: "tests_failed", change: $change, test: $t, fix_rounds: $rounds, limit: $limit, max_apply_fix_rounds: $limit, base_limit: $base, extra_rounds: $extra, effective_limit: $limit, at: $at}')"
              if grant_unattended_window "$project" "$queue_run_id" tests_failed "$budget_result"; then continue; fi
              budget_context="$(jq -nc --arg change "$active" --argjson t "$test_out" --argjson counter "$fix_rounds" \
                --argjson base "$max_apply_fix" --argjson extra "$extra_rounds" --argjson effective "$effective_apply" --arg at "$budget_at" \
                '{budget_kind: "test_fix", counter: $counter, fix_rounds: $counter, configured_limit: $base, base_limit: $base,
                  extra_rounds: $extra, effective_limit: $effective, pending_fix_kind: "tests_failed",
                  change: $change, test: {result: $t.result, count: $t.count, failed: $t.failed}, at: $at}')"
              if pause_change "$project" "after the test gate stayed red for $active ($fix_rounds/$effective_apply test-fix attempts in this window)" "$budget_result" "$budget_context"; then
                state_update "$project" '
                  .pending_fix = {kind: "tests_failed", change: $change, test: $t, fix_rounds: $rounds, limit: $limit, base_limit: $base, extra_rounds: $extra, effective_limit: $limit, at: $at}
                  | .updated_at = $at
                ' --arg change "$active" --argjson t "$test_out" --argjson rounds "$fix_rounds" --argjson limit "$effective_apply" \
                  --argjson base "$max_apply_fix" --argjson extra "$extra_rounds" --arg at "$budget_at"
                journal_append "$project" "budget pause for $active: test-fix window $fix_rounds/$effective_apply exhausted; effective limit max_apply_fix_rounds=$effective_apply (base=$max_apply_fix extra=$extra_rounds)"
                outcome="tests_failed"
              else
                outcome="${PAUSE_OUTCOME:-stopped}"
              fi
              stop_loop=1
              break
            fi
            apply_runner="$(resolve_role_runner "$project" apply "$runner_name" "$active")" || exit 1
            quota_preflight_for_runner "$project" "$apply_runner" "pre_start" "$active" "test"
            gate_rc=$?
            if [ "$gate_rc" -eq 2 ]; then
              outcome="stopped"
              stop_loop=1
              break
            fi
            if [ "$gate_rc" -ne 0 ] && [ "$gate_rc" -ne 3 ]; then exit 1; fi
            test_tail="$(test_output_tail "$(printf '%s' "$test_out" | jq -r '.log')" 40)"
            local fix_prompt esc_prefix
            fix_prompt="$(compose_test_fix_prompt "$project" "$active" "$test_result" "$test_count" "$test_tail" "$(printf '%s' "$test_out" | jq -r '.command')")"
            fix_prompt="$(question_answer_prompt "$project" "$active" test_fix "$fix_prompt" "$apply_runner" || printf '%s' "$fix_prompt")"
            if esc_prefix="$(escalation_prompt_prefix "$project" "$active" "$(compose_apply_prompt "$project" "$active" "$apply_runner" "$branch" "$(config_test_command "$project" 2>/dev/null || true)")")"; then
              fix_prompt="$esc_prefix$fix_prompt"
              escalation_handover_done "$project"
            fi
            worker_turn_note "$project" "$active" test_fix apply
            journal_append "$project" "returning $test_result test gate for $active to the apply worker (round $((fix_rounds + 1))/$effective_apply)"
            local fix_worker_rc=0
            if [ "$resume_kind" = "tests_failed" ]; then mark_policy_fix_dispatch "$project"; fi
            local tree_before
            tree_before="$(turn_tree_fingerprint "$project")"
            model_result="$(exec 8>&-; run_worker_captured "$project" run_apply_prompt "$project" "$active" "$apply_runner" "$fix_prompt" "$runner_name")" || fix_worker_rc=$?
            if [ "$fix_worker_rc" -ne 0 ]; then
              if [ "$fix_worker_rc" -eq 5 ]; then
                quota_limit_gate "$project" "$(quota_runner_kind "$apply_runner")" "$active" "test"
                limit_rc=$?
                [ "$limit_rc" -ne 0 ] || state_update "$project" '.resume_dispatch = {kind: "tests_failed", source: "limit_reached", test: .last_test} | .updated_at = $at' --arg at "$(now_iso)"
                if [ "$limit_rc" -eq 2 ]; then outcome="stopped"; stop_loop=1; break; fi
                if [ "$limit_rc" -ne 0 ]; then exit 1; fi
                continue
              fi
              pause_worker_turn_failure "$project" "$active" "$phase" "$fix_worker_rc" "apply"
              outcome="$WORKER_FAILURE_OUTCOME"
              stop_loop=1
              break
            fi
            local answered_fix=0 tree_after
            if questions_answered "$project" "$active" test_fix >/dev/null; then answered_fix=1; fi
            questions_mark_delivered "$project" "$active" test_fix
            if turn_raised_question "$project" "$active"; then continue; fi
            tree_after="$(turn_tree_fingerprint "$project")"
            if [ "$tree_before" = "$tree_after" ] &&
               { [ "$answered_fix" -eq 1 ] || [ "$(state_read_json "$project" | jq -r '.gate_recheck // ""')" != "$active $tree_after" ]; }; then
              # The fix turn changed no code, but the cause may lie outside the
              # change and be gone: run the gate once more for this state of the
              # code, and again after an answered question.
              journal_append "$project" "test-fix turn for $active changed no code; running the gate once more in case the cause was outside the change"
              state_update "$project" '
                .apply_fix_rounds = ((.apply_fix_rounds // 0) + 1)
                | .gate_recheck = $k | .resume_dispatch = null | .pending_fix = null
                | .updated_at = $at' --arg k "$active $tree_after" --arg at "$(now_iso)"
              continue
            fi
            if [ "$tree_before" = "$tree_after" ]; then
              # Still red after that second gate run: the result stays valid, so
              # the gate does not run again.
              journal_append "$project" "test-fix turn for $active changed no code; the $test_result gate result stays valid and the gate does not run again"
              chat_message_add "$project" no_effect "$active" \
                "The test-fix turn for $active ended without any change to the code, so the red gate result stays valid and the gate was not run again. The fix attempt counts against the budget." \
                "Look at what the worker answered, or let the loop prompt it again." "" "no_effect:$active:$(now_ms)" '{}' || true
              state_update "$project" '
                .apply_fix_rounds = ((.apply_fix_rounds // 0) + 1)
                | .resume_dispatch = {kind: "tests_failed", source: "no_change", test: .last_test}
                | .updated_at = $at' --arg at "$(now_iso)"
              continue
            fi
            if [ "$(jq -r '.resume_dispatch.source // ""' <<<"$project_state")" = "project_policy" ]; then
              state_update "$project" '
                .resume_dispatch = null | .apply_fix_rounds = ((.apply_fix_rounds // 0) + 1)
              ' || die_json "unattended_state_failed" "cannot record the settled test-fix prompt"
              counted_fix=1
            fi
            quota_post_turn_gate "$project" "$(quota_runner_kind "$apply_runner")" "$active" "test"
            gate_rc=$?
            if [ "$gate_rc" -eq 2 ]; then
              outcome="stopped"
              stop_loop=1
              break
            fi
            if [ "$gate_rc" -eq 1 ]; then exit 1; fi
            state_update "$project" '.apply_fix_rounds = ((.apply_fix_rounds // 0) + 1 - $counted) | .pending_fix = null | .resume_dispatch = null | .updated_at = $at' \
              --argjson counted "$counted_fix" --arg at "$(now_iso)"
            if [ "$(state_read_json "$project" | jq -r '.model.status // empty')" = "mismatch" ]; then
              local mismatch_json mismatch_result mismatch_detail mismatch_reason
              mismatch_json="$(state_read_json "$project" | jq -c '.model')"
              mismatch_detail="$(model_mismatch_detail_text "$mismatch_json")"
              mismatch_reason="on model mismatch during test fix${mismatch_detail:+: $mismatch_detail}"
              mismatch_result="$(jq -nc --arg change "$active" --arg phase "test" --arg reason "$mismatch_reason" --argjson m "$mismatch_json" --arg at "$(now_iso)" \
                '{status: "model_mismatch", change: $change, phase: $phase, reason: $reason, model: $m, at: $at}')"
              if pause_change "$project" "$mismatch_reason" "$mismatch_result" "$mismatch_result"; then
                outcome="model_mismatch"
              else
                outcome="${PAUSE_OUTCOME:-stopped}"
              fi
              stop_loop=1
              break
            fi
            if [ "$gate_rc" -eq 3 ]; then continue; fi
          fi
          ;;
        commit)
          local commit_sha
          if ! dirty_guard_check_and_pause "$project" "before commit" "$active"; then
            outcome="$DIRTY_GUARD_OUTCOME"
            stop_loop=1
            break
          fi
          if ! commit_sha="$(git_commit_all "$project" "feat(boss): apply $active" "$active")"; then
            local commit_error commit_result
            commit_error="$(git_commit_error_text "$project")"
            commit_result="$(jq -nc --arg change "$active" --arg e "$commit_error" --arg at "$(now_iso)" \
              '{status: "commit_failed", change: $change, error: $e, at: $at}')"
            pause_change "$project" "because the commit of $active was rejected: ${commit_error:-git gave no output}" "$commit_result" "$commit_result" &&
              outcome="commit_failed" || outcome="${PAUSE_OUTCOME:-stopped}"
            stop_loop=1
            break
          fi
          [ -n "$commit_sha" ] || commit_sha="$(git -C "$project" rev-parse HEAD 2>/dev/null || true)"
          budget_override_clear_kind "$project" "tests_failed" "commit"
          state_update "$project" '
            .last_test = (if (.last_test.result // "") == "pass" then (.last_test + {tested_sha: $s, tested_at: $at}) else .last_test end)
            | .active.last_test = (
                if (.active.last_test.result // .last_test.result // "") == "pass" then
                  ((.active.last_test // .last_test) + {tested_sha: $s, tested_at: $at})
                else .active.last_test end)
            | .apply_fix_rounds = 0
            | .pending_fix = null
            | .resume_dispatch = null
            | .last_result = {status: "committed", change: $c, commit: $s, at: $at}
            | .active.owned_paths = []
            | .active.owned_fingerprints = {}
            | .active.turn_baseline = null
            | .updated_at = $at
          ' --arg c "$active" --arg s "$commit_sha" --arg at "$(now_iso)"
          journal_append "$project" "committed change $active on $(printf '%s' "$commit_sha" | cut -c1-7)"
          if [ -n "$(review_runner_configured "$project" "$active" 2>/dev/null || true)" ]; then
            set_state_phase "$project" review
          else
            state_update "$project" '.last_review = {result: "skipped", reason: "no_review_runner", at: $at} | .active.last_review = .last_review' --arg at "$(now_iso)"
            set_state_phase "$project" archive
          fi
          ;;
        review)
          local review_name review_runner review_out review_verdict review_findings review_round window_round apply_runner model_result test_cmd
          local resume_kind review_from_resume=0 gate_rc review_rc=0 effective_review checkpoint_state stale_review_file=""
          review_out=""
          checkpoint_state="$(jq -r '.review_checkpoint.state // ""' <<<"$project_state")"
          review_name="$(review_runner_configured "$project" "$active" 2>/dev/null || true)"
          if [ -z "$review_name" ]; then
            state_update "$project" '.last_review = {result: "skipped", reason: "no_review_runner", at: $at} | .active.last_review = .last_review' --arg at "$(now_iso)"
            set_state_phase "$project" archive
            continue
          fi
          effective_review="$(operator_effective_limit_for "$project" "review_findings" "$max_review")"
          resume_kind="$(printf '%s' "$project_state" | jq -r '.resume_dispatch.kind // empty')"
          if [ "$checkpoint_state" = "dispatching" ]; then
            local delivery_failure
            delivery_failure="$(jq -nc --arg change "$active" '{status:"review_unverifiable", change:$change, reason:"fix_delivery_unresolved"}')"
            pause_change "$project" "because the previous review fix prompt could not be reconciled" "$delivery_failure" &&
              outcome="review_unverifiable" || outcome="${PAUSE_OUTCOME:-stopped}"
            stop_loop=1
            break
          elif [ "$checkpoint_state" = "fix_settled" ]; then
            review_verdict="findings"
            review_from_resume=1
          elif [ "$resume_kind" = "review_findings" ]; then
            review_from_resume=1
            review_verdict="findings"
            review_findings="$(printf '%s' "$project_state" | jq -c '.resume_dispatch.findings // []')"
            review_round="$(printf '%s' "$project_state" | jq -r '.resume_dispatch.review_round // .last_review.round // 1')"
            window_round="$(printf '%s' "$project_state" | jq -r '.resume_dispatch.window_round // 0')"
            state_update "$project" '
              if .resume_dispatch.source != "project_policy" then .resume_dispatch = null | .pending_fix = null else . end
              | .updated_at = $at
            ' --arg at "$(now_iso)"
            journal_append "$project" "resuming stored review findings for $active; sending fix prompt without re-reviewing the commit"
          elif questions_answered "$project" "$active" escalation >/dev/null; then
            local esc_choice
            esc_choice="$(escalation_answer_apply "$project" "$active")"
            journal_append "$project" "the operator answered the escalation question of $active: $esc_choice"
            case "$esc_choice" in
              accept)
                state_update "$project" '.escalation.accepted = ((.escalation.accepted // []) + [{round: (.last_review.round // 0), kind: "operator", findings: (.last_review.details // [])}]) | .updated_at = $at' --arg at "$(now_iso)"
                budget_override_clear_kind "$project" "review_findings" "accepted by the operator"
                set_state_phase "$project" archive
                continue
                ;;
              stop)
                local stop_result
                stop_result="$(jq -nc --arg change "$active" --arg at "$(now_iso)" '{status: "review_unverifiable", change: $change, verdict: "stopped_by_operator", at: $at}')"
                pause_change "$project" "because the operator chose to stop $active after the escalation question" "$stop_result" "$stop_result" &&
                  outcome="review_unverifiable" || outcome="${PAUSE_OUTCOME:-stopped}"
                stop_loop=1
                break
                ;;
            esac
            # continue: a fresh window on the last step of the ladder; the stored findings go to the worker.
            state_update "$project" '.review_window_shas = [] | .escalation.step_round = (.last_review.round // 0) | .updated_at = $at' --arg at "$(now_iso)"
            review_from_resume=1
            review_verdict="findings"
            review_findings="$(jq -c '.last_review.findings // []' <<<"$project_state")"
            review_round="$(jq -r '.last_review.round // 1' <<<"$project_state")"
            window_round=0
          elif questions_answered "$project" "$active" review_fix >/dev/null; then
            # The fix turn stopped for a question: continue it with the known findings.
            review_from_resume=1
            review_verdict="findings"
            review_findings="$(jq -c '.last_review.findings // []' <<<"$project_state")"
            review_round="$(jq -r '.last_review.round // 1' <<<"$project_state")"
            window_round="$(jq -r '.last_review.window_round // 0' <<<"$project_state")"
          else
            review_runner="$(resolve_role_runner "$project" review "" "$active")" || exit 1
            quota_preflight_for_runner "$project" "$review_runner" "pre_start" "$active" "review"
            gate_rc=$?
            if [ "$gate_rc" -eq 2 ]; then
              outcome="stopped"
              stop_loop=1
              break
            fi
            if [ "$gate_rc" -ne 0 ] && [ "$gate_rc" -ne 3 ]; then exit 1; fi
            if review_out="$(review_checkpoint_read "$project" "$active" "$review_runner")"; then
              journal_append "$project" "using the saved verified review for $active at $(jq -r '.reviewed_sha' <<<"$review_out")"
              gate_rc=0
            else
              if [ -n "$checkpoint_state" ]; then
                stale_review_file="$(jq -r '.review_checkpoint.result.file // ""' <<<"$project_state")"
                state_update "$project" '.review_checkpoint = null'
              fi
              review_out="$(exec 8>&-; run_worker_captured "$project" review_worker_turn "$project" "$active" "$review_runner" "$stale_review_file")" || review_rc=$?
              if [ "$review_rc" -ne 0 ]; then
                if [ "$review_rc" -eq 5 ]; then
                  quota_limit_gate "$project" "$(quota_runner_kind "$review_runner")" "$active" "review"
                  limit_rc=$?
                  [ "$limit_rc" -ne 0 ] || state_update "$project" '(if .review_checkpoint.state? == "dispatching" then .review_checkpoint.state = "pending" else . end)'
                  if [ "$limit_rc" -eq 2 ]; then outcome="stopped"; stop_loop=1; break; fi
                  if [ "$limit_rc" -ne 0 ]; then exit 1; fi
                  continue
                fi
                pause_worker_turn_failure "$project" "$active" "$phase" "$review_rc" "review"
                outcome="$WORKER_FAILURE_OUTCOME"
                stop_loop=1
                break
              fi
              questions_mark_delivered "$project" "$active" review
              if turn_raised_question "$project" "$active"; then continue; fi
              review_checkpoint_save "$project" "$active" "$review_runner" "$review_out" ||
                die_json "review_state_failed" "cannot persist the review for $active"
              quota_post_turn_gate "$project" "$(quota_runner_kind "$review_runner")" "$active" "review"
              gate_rc=$?
              if [ "$gate_rc" -eq 2 ]; then
                outcome="stopped"
                stop_loop=1
                break
              fi
              if [ "$gate_rc" -eq 1 ]; then exit 1; fi
            fi
            if [ "$(state_read_json "$project" | jq -r '.model.status // empty')" = "mismatch" ]; then
              local mismatch_json mismatch_result mismatch_detail mismatch_reason
              mismatch_json="$(state_read_json "$project" | jq -c '.model')"
              mismatch_detail="$(model_mismatch_detail_text "$mismatch_json")"
              mismatch_reason="on reviewer model mismatch${mismatch_detail:+: $mismatch_detail}"
              mismatch_result="$(jq -nc --arg change "$active" --arg phase "review" --arg reason "$mismatch_reason" --argjson m "$mismatch_json" --arg at "$(now_iso)" \
                '{status: "model_mismatch", change: $change, phase: $phase, reason: $reason, model: $m, at: $at}')"
              if pause_change "$project" "$mismatch_reason" "$mismatch_result" "$mismatch_result"; then
                outcome="model_mismatch"
              else
                outcome="${PAUSE_OUTCOME:-stopped}"
              fi
              stop_loop=1
              break
            fi
            if [ "$gate_rc" -eq 3 ]; then continue; fi
            review_verdict="$(printf '%s' "$review_out" | jq -r '.verdict')"
            review_findings="$(printf '%s' "$review_out" | jq -c '.findings // []')"
            review_round="$(printf '%s' "$review_out" | jq -r '.round // 1')"
            window_round="$(printf '%s' "$review_out" | jq -r '.window_round // .round // 1')"
            journal_append "$project" "review for $active: $review_verdict (round $review_round, window $window_round/$effective_review)"
            if [ "$review_verdict" = "clean" ]; then
              event_emit "$project" "review-clean" "$active" "review" "clean" "" \
                "review for $active: clean (round $review_round, window $window_round/$effective_review)" \
                "$(printf '%s' "${review_out:-}" | jq -c '{verdict: .verdict, findings: (.findings // []), reviewed_sha: (.reviewed_sha // null), round: (.round // null), window_round: (.window_round // null), reviewer: (.reviewer // null)}' 2>/dev/null || printf '{}')" \
                "${review_round}:${window_round}" || true
            else
              event_emit "$project" "review-findings" "$active" "review" "findings" "" \
                "review for $active: findings (round $review_round, window $window_round/$effective_review)" \
                "$(printf '%s' "${review_out:-}" | jq -c '{verdict: .verdict, findings: (.findings // []), reviewed_sha: (.reviewed_sha // null), round: (.round // null), window_round: (.window_round // null), reviewer: (.reviewer // null)}' 2>/dev/null || printf '{}')" \
                "${review_round}:${window_round}" || true
            fi
            if [ "$review_verdict" = "findings" ] && [ "$(jq -r '.model_status // ""' <<<"$review_out")" != "question" ]; then
              local esc_limits esc_after esc_review esc_judged esc_judgement esc_decision esc_action esc_cosmetic
              esc_limits="$(config_limits_json "$project")" || exit 1
              esc_after="$(jq -r '.escalate_after_rounds' <<<"$esc_limits")"
              esc_review="$(jq -nc --argjson f "$review_findings" --argjson e "$(jq -c '.earlier // []' <<<"$review_out")" '{findings: $f, earlier: $e}')"
              esc_cosmetic="$(jq -nc --argjson r "$esc_review" --argjson n "$review_round" --argjson e "$esc_after" '{review: $r, round: $n, escalate_after: $e}' | escalation_py cosmetic | jq -r '.accept')"
              if [ "$esc_cosmetic" = "true" ]; then
                state_update "$project" '.escalation.accepted = ((.escalation.accepted // []) + [{round: $n, kind: "cosmetic", findings: ($d // [])}]) | .updated_at = $at' \
                  --argjson n "$review_round" --argjson d "$(jq -c '.details // []' <<<"$review_out")" --arg at "$(now_iso)"
                journal_append "$project" "review round $review_round for $active has only cosmetic findings; they are accepted and listed in the summary"
                event_emit "$project" "cosmetic-accepted" "$active" "review" "accepted" "" \
                  "review round $review_round for $active: only cosmetic findings accepted" "$(jq -nc --argjson d "$(jq -c '.details // []' <<<"$review_out")" '{findings: $d}')" || true
                budget_override_clear_kind "$project" "review_findings" "only cosmetic findings"
                set_state_phase "$project" archive
                continue
              fi
              esc_judged="$(escalation_record_round "$project" "$active" "$esc_review" "$review_round")" || esc_judged='{"judgement":"normal"}'
              esc_judgement="$(jq -r '.judgement' <<<"$esc_judged")"
              esc_decision="$(escalation_decide "$project" "$active" "$review_round" "$esc_judgement")" || esc_decision='{"action":"continue"}'
              esc_action="$(jq -r '.action' <<<"$esc_decision")"
              case "$esc_judgement" in
                stuck|progressing)
                  journal_append "$project" "review round $review_round for $active judged $esc_judgement: $(jq -c '.reasons' <<<"$esc_judged"); next step: $esc_action ($(jq -r '.reason // ""' <<<"$esc_decision"))" ;;
              esac
              if [ "$(jq -r '.overruled // false' <<<"$esc_decision")" = "true" ]; then
                escalation_event_add "$project" overrule "$review_round" "$(jq -r '.reason' <<<"$esc_decision")" null null
                escalation_consume_overrule "$project"
              fi
              case "$esc_action" in
                raise|handover)
                  escalation_take_step "$project" "$active" "$esc_decision" "$review_round" "$(jq -r '.why // "stuck"' <<<"$esc_decision")" "$review_out" ||
                    die_json "escalation_failed" "cannot record the escalation step for $active"
                  ;;
                report)
                  chat_message_add "$project" escalation "$active" \
                    "Change $active is judged stuck in review round $review_round ($(jq -c '.reasons' <<<"$esc_judged")). The project has no levels, so nothing is raised automatically." \
                    "Look at the findings; boss status shows them. [levels] in boss.toml would raise the effort first." "" "escalation:$active:$review_round:report" '{}' || true
                  ;;
                ask)
                  escalation_ask "$project" "$active" "$(jq -r '.why' <<<"$esc_decision")" "$review_round"
                  if question_pause "$project" "$active" review; then outcome="worker_question"; else outcome="${PAUSE_OUTCOME:-stopped}"; fi
                  stop_loop=1
                  break
                  ;;
              esac
            fi
          fi
          if [ "$review_verdict" = "clean" ]; then
            budget_override_clear_kind "$project" "review_findings" "clean review"
            set_state_phase "$project" archive
          elif [ "$review_verdict" = "findings" ]; then
            if [ "$review_from_resume" -ne 1 ] && [ "$window_round" -ge "$effective_review" ] 2>/dev/null; then
              local review_at review_sha_at review_result review_context extra_rounds
              review_at="$(now_iso)"
              extra_rounds="$(state_read_json "$project" | jq -r '.budget_overrides.review_findings.extra_rounds // 0')"
              review_sha_at="$(printf '%s' "${review_out:-}" | jq -r '.reviewed_sha // empty' 2>/dev/null || true)"
              review_result="$(jq -nc --arg change "$active" --argjson f "$review_findings" --argjson r "$review_round" --argjson wr "$window_round" \
                --argjson limit "$effective_review" --argjson base "$max_review" --argjson extra "$extra_rounds" --arg at "$review_at" --arg sha "$review_sha_at" \
                '{status: "review_findings", change: $change, findings: $f, review_round: $r, window_round: $wr, limit: $limit, max_review_rounds: $limit, base_limit: $base, extra_rounds: $extra, effective_limit: $limit, reviewed_sha: (if $sha == "" then null else $sha end), at: $at}')"
              if grant_unattended_window "$project" "$queue_run_id" review_findings "$review_result"; then continue; fi
              if [ "$(escalation_ladder_length "$project" "$active")" -gt 0 ]; then
                escalation_ask "$project" "$active" round_limit "$review_round"
                if question_pause "$project" "$active" review; then outcome="worker_question"; else outcome="${PAUSE_OUTCOME:-stopped}"; fi
                stop_loop=1
                break
              fi
              review_context="$(jq -nc --arg change "$active" --argjson f "$review_findings" --argjson r "$review_round" --argjson wr "$window_round" \
                --argjson base "$max_review" --argjson extra "$extra_rounds" --argjson effective "$effective_review" --arg at "$review_at" --arg sha "$review_sha_at" \
                '{budget_kind: "review", counter: $wr, window_round: $wr, configured_limit: $base, base_limit: $base,
                  extra_rounds: $extra, effective_limit: $effective, pending_fix_kind: "review_findings",
                  change: $change, review_round: $r, reviewed_sha: (if $sha == "" then null else $sha end),
                  findings: $f, at: $at}')"
              if pause_change "$project" "after $window_round review round(s) in the current window still had findings ($window_round/$effective_review)" "$review_result" "$review_context"; then
                state_update "$project" '
                  .pending_fix = {kind: "review_findings", change: $change, findings: $f, review_round: $r, window_round: $wr, limit: $limit, base_limit: $base, extra_rounds: $extra, effective_limit: $limit, reviewed_sha: (if $sha == "" then null else $sha end), at: $at}
                  | .review_checkpoint = null | .updated_at = $at
                ' --arg change "$active" --argjson f "$review_findings" --argjson r "$review_round" --argjson wr "$window_round" \
                  --argjson limit "$effective_review" --argjson base "$max_review" --argjson extra "$extra_rounds" --arg at "$review_at" --arg sha "$review_sha_at"
                journal_append "$project" "budget pause for $active: review window $window_round/$effective_review exhausted; effective limit max_review_rounds=$effective_review (base=$max_review extra=$extra_rounds)"
                outcome="review_findings"
              else
                outcome="${PAUSE_OUTCOME:-stopped}"
              fi
              stop_loop=1
              break
            fi
            apply_runner="$(resolve_role_runner "$project" apply "$runner_name" "$active")" || exit 1
            if [ "$checkpoint_state" != "fix_settled" ]; then
              quota_preflight_for_runner "$project" "$apply_runner" "pre_start" "$active" "review"
              gate_rc=$?
              if [ "$gate_rc" -eq 2 ]; then
                outcome="stopped"
                stop_loop=1
                break
              fi
              if [ "$gate_rc" -ne 0 ] && [ "$gate_rc" -ne 3 ]; then exit 1; fi
              local finding_text fix_prompt esc_prefix
              finding_text="$(escalation_findings_text "$project")"
              [ -n "$finding_text" ] || finding_text="$(printf '%s' "$review_findings" | jq -r '.[]? | if type == "string" then . else tostring end')"
              test_cmd="$(config_test_command "$project" 2>/dev/null || true)"
              fix_prompt="$(compose_review_fix_prompt "$project" "$active" "$finding_text" "$test_cmd")"
              if esc_prefix="$(escalation_prompt_prefix "$project" "$active" "$(compose_apply_prompt "$project" "$active" "$apply_runner" "$branch" "$test_cmd")")"; then
                fix_prompt="$esc_prefix$fix_prompt"
                escalation_handover_done "$project"
              fi
              fix_prompt="$(question_answer_prompt "$project" "$active" review_fix "$fix_prompt" "$apply_runner" || printf '%s' "$fix_prompt")"
              worker_turn_note "$project" "$active" review_fix apply
              journal_append "$project" "returning review findings for $active to the apply worker"
              local review_fix_rc=0
              if [ "$resume_kind" = "review_findings" ]; then mark_policy_fix_dispatch "$project"; fi
              state_update "$project" '
                if .review_checkpoint.state == "pending" then .review_checkpoint.state = "dispatching" else . end
              ' || die_json "review_state_failed" "cannot record the review fix dispatch"
              model_result="$(exec 8>&-; run_worker_captured "$project" run_apply_prompt "$project" "$active" "$apply_runner" "$fix_prompt" "$runner_name")" || review_fix_rc=$?
              if [ "$review_fix_rc" -ne 0 ]; then
                if [ "$review_fix_rc" -eq 5 ]; then
                  quota_limit_gate "$project" "$(quota_runner_kind "$apply_runner")" "$active" "review"
                  limit_rc=$?
                  [ "$limit_rc" -ne 0 ] || state_update "$project" '(if .review_checkpoint.state? == "dispatching" then .review_checkpoint.state = "pending" else . end)'
                  if [ "$limit_rc" -eq 2 ]; then outcome="stopped"; stop_loop=1; break; fi
                  if [ "$limit_rc" -ne 0 ]; then exit 1; fi
                  continue
                fi
                pause_worker_turn_failure "$project" "$active" "$phase" "$review_fix_rc" "apply"
                outcome="$WORKER_FAILURE_OUTCOME"
                stop_loop=1
                break
              fi
              questions_mark_delivered "$project" "$active" review_fix
              if turn_raised_question "$project" "$active"; then continue; fi
              state_update "$project" '
                if .review_checkpoint.state == "dispatching" then .review_checkpoint.state = "fix_settled" else . end
                | if .resume_dispatch.source == "project_policy" then
                    .resume_dispatch = null | .review_checkpoint = {state:"fix_settled"}
                  else . end
              ' || die_json "review_state_failed" "cannot record the settled review fix"
            fi
            quota_post_turn_gate "$project" "$(quota_runner_kind "$apply_runner")" "$active" "review"
            gate_rc=$?
            if [ "$gate_rc" -eq 2 ]; then
              outcome="stopped"
              stop_loop=1
              break
            fi
            if [ "$gate_rc" -eq 1 ]; then exit 1; fi
            if [ "$(state_read_json "$project" | jq -r '.model.status // empty')" = "mismatch" ]; then
              local mismatch_json mismatch_result mismatch_detail mismatch_reason
              mismatch_json="$(state_read_json "$project" | jq -c '.model')"
              mismatch_detail="$(model_mismatch_detail_text "$mismatch_json")"
              mismatch_reason="on model mismatch during review fix${mismatch_detail:+: $mismatch_detail}"
              mismatch_result="$(jq -nc --arg change "$active" --arg phase "review" --arg reason "$mismatch_reason" --argjson m "$mismatch_json" --arg at "$(now_iso)" \
                '{status: "model_mismatch", change: $change, phase: $phase, reason: $reason, model: $m, at: $at}')"
              if pause_change "$project" "$mismatch_reason" "$mismatch_result" "$mismatch_result"; then
                outcome="model_mismatch"
              else
                outcome="${PAUSE_OUTCOME:-stopped}"
              fi
              stop_loop=1
              break
            fi
            if [ "$gate_rc" -eq 3 ]; then
              set_state_phase "$project" test
              continue
            fi
            set_state_phase "$project" test
          else
            local unverifiable_result
            unverifiable_result="$(jq -nc --arg change "$active" --arg v "$review_verdict" --arg at "$(now_iso)" \
              '{status: "review_unverifiable", change: $change, verdict: $v, at: $at}')"
            if pause_change "$project" "because the review produced no valid verdict ($review_verdict)" "$unverifiable_result" "$unverifiable_result"; then
              outcome="review_unverifiable"
            else
              outcome="${PAUSE_OUTCOME:-stopped}"
            fi
            stop_loop=1
            break
          fi
          ;;
        archive)
          local archive_result archive_rc=0 archive_err next_after base_before
          if ! dirty_guard_check_and_pause "$project" "before archive" "$active"; then
            outcome="$DIRTY_GUARD_OUTCOME"
            stop_loop=1
            break
          fi
          base_before="$(git -C "$project" rev-parse --verify -q "refs/heads/$base" || true)"
          if lanes_mode "$project" && merge_conflict_pending "$project"; then
            # A conflict from an earlier run (or a retry): the worker gets it again.
            archive_rc=21
          else
            archive_result="$(exec 8>&-; archive_change_and_merge "$project" "$active" "$branch" "$base")" || archive_rc=$?
          fi
          if [ "$archive_rc" -eq 20 ]; then
            journal_append "$project" "the merged state of $active failed the gate; the failure goes to the worker, then review runs again"
            set_state_phase "$project" test
            continue
          fi
          if [ "$archive_rc" -eq 21 ]; then
            local mc_runner mc_prompt mc_rc=0 mc_why mc_files mc_result
            mc_runner="$(resolve_role_runner "$project" apply "$runner_name" "$active")" || exit 1
            quota_preflight_for_runner "$project" "$mc_runner" "pre_start" "$active" "archive"
            gate_rc=$?
            if [ "$gate_rc" -eq 2 ]; then outcome="stopped"; stop_loop=1; break; fi
            if [ "$gate_rc" -ne 0 ] && [ "$gate_rc" -ne 3 ]; then exit 1; fi
            mc_prompt="$(merge_conflict_prompt "$project" "$active")"
            mc_prompt="$(question_answer_prompt "$project" "$active" merge_conflict "$mc_prompt" "$mc_runner" || printf '%s' "$mc_prompt")"
            worker_turn_note "$project" "$active" merge_conflict apply
            journal_append "$project" "giving the merge conflict of $active to its apply worker"
            model_result="$(exec 8>&-; run_worker_captured "$project" run_apply_prompt "$project" "$active" "$mc_runner" "$mc_prompt" "$runner_name")" || mc_rc=$?
            if [ "$mc_rc" -ne 0 ]; then
              if [ "$mc_rc" -eq 5 ]; then
                quota_limit_gate "$project" "$(quota_runner_kind "$mc_runner")" "$active" "archive"
                limit_rc=$?
                if [ "$limit_rc" -eq 2 ]; then outcome="stopped"; stop_loop=1; break; fi
                if [ "$limit_rc" -ne 0 ]; then exit 1; fi
                continue
              fi
              pause_worker_turn_failure "$project" "$active" "$phase" "$mc_rc" "apply"
              outcome="$WORKER_FAILURE_OUTCOME"
              stop_loop=1
              break
            fi
            questions_mark_delivered "$project" "$active" merge_conflict
            if turn_raised_question "$project" "$active"; then continue; fi
            quota_post_turn_gate "$project" "$(quota_runner_kind "$mc_runner")" "$active" "archive"
            gate_rc=$?
            if [ "$gate_rc" -eq 2 ]; then outcome="stopped"; stop_loop=1; break; fi
            if [ "$gate_rc" -eq 1 ]; then exit 1; fi
            if mc_why="$(merge_conflict_finish "$project" "$active")"; then
              state_update "$project" '.resume_dispatch = null | .pending_fix = null | .apply_fix_rounds = 0 | .updated_at = $at' --arg at "$(now_iso)"
              set_state_phase "$project" test
              continue
            fi
            mc_files="$(state_read_json "$project" | jq -c '.merge.conflict.files // []')"
            mc_result="$(jq -nc --arg change "$active" --arg why "$mc_why" --argjson files "$mc_files" \
              --arg tip "$(state_read_json "$project" | jq -r '.merge.conflict.base_commit // ""')" --arg at "$(now_iso)" \
              '{status: "merge_conflict", change: $change, reason: $why, files: $files, base_commit: $tip, at: $at}')"
            if pause_change "$project" "because the merge conflict of $active is not resolved: $mc_why" "$mc_result" "$mc_result"; then
              outcome="merge_conflict"
            else
              outcome="${PAUSE_OUTCOME:-stopped}"
            fi
            stop_loop=1
            break
          fi
          if [ "$archive_rc" -ne 0 ]; then
            local archive_fail_result fail_status="archive_failed"
            archive_err="$archive_result"
            archive_fail_result="$(jq -nc --arg change "$active" --arg error "$archive_err" --arg at "$(now_iso)" --arg st "$fail_status" \
              '{status: $st, change: $change, error: $error, at: $at}')"
            if pause_change "$project" "because the archive of $active failed: $archive_err" "$archive_fail_result" "$archive_fail_result"; then
              outcome="$fail_status"
            else
              outcome="${PAUSE_OUTCOME:-stopped}"
            fi
            stop_loop=1
            break
          fi
          close_worker_tabs "$project"
          if project_is_lane "$project"; then lane_json_update "$project" '.done_at = $at' --arg at "$(now_iso)" || true; fi
          plan_ahead_note_archive "$project" "$active" "$base_before" || true
          archived_json="$(printf '%s' "$archived_json" | jq -c --argjson r "$archive_result" '. + [$r]')"
          archived_count=$((archived_count + 1))
          next_after="$(queue_next_change "$project")"
          budget_overrides_clear_all "$project" "archive"
          state_update "$project" '
            .active_change = null
            | .phase = null
            | .branch = null
            | .base_branch = null
            | .active = null
            | .change_runners = null
            | .escalation = null
            | .workers = {}
            | .worker = null
            | .review_worker = null
            | .plan_worker = null
            | .apply_fix_rounds = 0
            | .review_window_shas = []
            | .budget_overrides = {}
            | .pending_fix = null
            | .resume_dispatch = null
            | .status = "idle"
            | .paused = false
            | .stop_requested = false
            | .quota_resume = null
            | .phase_started_at = null
            | .derived_from_goal = false
            | .worker_turn = null
            | del(.merge, .area_wait)
            | .archived_total = ((.archived_total // 0) + 1)
            | .next_change = (if $n == "" then null else $n end)
            | .last_result = $r
            | if $id != "" and .queue_run.id == $id then
                .queue_run.archived |= (if any(.[]; .change == $r.change) then . else . + [$r] end)
              else . end
            | .updated_at = $at
          ' --argjson r "$archive_result" --arg n "$next_after" --arg id "$queue_run_id" --arg at "$(now_iso)" ||
            die_json "archive_state_failed" "cannot record the archived change $active"
          journal_append "$project" "archived change $active; merged into ${base:-base}; branch cleaned up"
          event_emit "$project" "change-archived" "$active" "archive" "archived" "" \
            "archived change $active; merged into ${base:-base}; branch cleaned up" "$archive_result" \
            "$(printf '%s' "$archive_result" | jq -r '.commit // .archive // "archived"' 2>/dev/null || true)" || true
          summary_store "$project" "$active" "$base_before" "$archive_result" "$project_state" ||
            log "warning: could not store the summary of $active"
          change_done=1
          break
          ;;
        done)
          change_done=1
          break
          ;;
        *)
          die_json "invalid_state_phase" "unknown phase '$phase' in $(state_file_for "$project")"
          ;;
      esac
    done
    if [ "$stop_loop" -eq 1 ]; then
      break
    fi
    if [ "$change_done" -eq 1 ]; then
      if [ "$max_changes" -gt 0 ] && [ "$archived_count" -ge "$max_changes" ]; then
        outcome="finished"
        break
      fi
      continue
    fi
    break
  done

  local final_state final_status active_out phase_out branch_out next_out final_cfg final_quota
  local final_limits final_effective_limits final_budgets final_pending final_effective_runners
  final_state="$(state_read_json "$project")"
  final_limits="$(printf '%s' "$limits_json")"
  final_effective_limits="$(operator_request_effective_limits_json "$final_limits" "$final_state")"
  final_pending="$(printf '%s' "$final_state" | jq -c '.pending_request // null')"
  final_budgets="$(printf '%s' "$final_state" | jq -c --argjson limits "$final_effective_limits" '
    {apply_fix_rounds: (.apply_fix_rounds // 0),
     max_apply_fix_rounds: $limits.max_apply_fix_rounds,
     review_window_rounds: ((.review_window_shas // []) | unique | length),
     max_review_rounds: $limits.max_review_rounds}')"
  final_status="$(printf '%s' "$final_state" | jq -r '.status // "idle"')"
  active_out="$(printf '%s' "$final_state" | jq -r '.active_change // .active.change // empty')"
  phase_out="$(printf '%s' "$final_state" | jq -r '.phase // empty')"
  branch_out="$(printf '%s' "$final_state" | jq -r '.branch // empty')"
  next_out="$(printf '%s' "$final_state" | jq -r '.next_change // empty')"
  if [ -n "$active_out" ] && [ "$next_out" = "$active_out" ]; then
    next_out=""
  fi
  if [ -n "$queue_run_id" ]; then
    archived_json="$(jq -c --arg id "$queue_run_id" 'if .queue_run.id == $id then .queue_run.archived else [] end' <<<"$final_state")"
    [ -n "$next_out" ] || next_out="$(next_change_for_excluding "$project" "$active_out" queue)"
  else
    [ -n "$next_out" ] || next_out="$(next_change_for_excluding "$project" "$active_out")"
  fi
  final_cfg="$(config_json "$project" 2>/dev/null || printf '{}')"
  final_quota="$(quota_overview_json "$project" "$final_state" "$final_cfg" 2>/dev/null || printf '{}')"
  if [ -n "$active_out" ]; then
    final_effective_runners="$(effective_runners_json "$project" "$active_out" "$runner_name" 2>/dev/null || printf '{}')"
  elif [ -n "$run_effective_runners" ]; then
    final_effective_runners="$run_effective_runners"
  else
    final_effective_runners="$(effective_runners_json "$project" "" "$runner_name" 2>/dev/null || printf '{}')"
  fi
  [ -n "$final_effective_runners" ] || final_effective_runners='{}'
  if [ "${outcome:-}" != "pending_operator_request" ]; then
    journal_append "$project" "loop run ended: ${outcome:-done}"
  fi
  operator_request_notice_stderr "$project" "$final_pending" "$final_limits" "$final_effective_limits"
  heartbeat_ticker_stop
  # Without a supervisor nobody retries, so an undeliverable message is notified now.
  [ "${BOSS_SUPERVISED:-0}" = "1" ] || chat_deliver "$project" final || true
  run_lock_release "$project"
  jq -nc --arg project "$project" --arg status "$final_status" \
    --arg outcome "${outcome:-done}" --arg active "$active_out" --arg phase "$phase_out" \
    --arg branch "$branch_out" --arg next "$next_out" \
    --argjson archived "$archived_json" \
    --argjson s "$final_state" \
    --argjson quota "$final_quota" \
    --argjson limits "$final_limits" \
    --argjson effective_limits "$final_effective_limits" \
    --argjson budgets "$final_budgets" \
    --argjson effective_runners "$final_effective_runners" \
    '{project: $project, status: $status, outcome: $outcome,
      paused: ($s.paused // false),
      effective_runners: $effective_runners,
      active_change: (if $active == "" then null else $active end),
      phase: (if $phase == "" then null else $phase end),
      branch: (if $branch == "" then null else $branch end),
      worker: ($s.worker // null),
      last_test: ($s.last_test // null),
      last_review: ($s.last_review // null),
      last_result: ($s.last_result // null),
      model: ($s.model // null),
      limits: $limits,
      effective_limits: $effective_limits,
      budget_overrides: ($s.budget_overrides // {}),
      budgets: $budgets,
      pending_fix: ($s.pending_fix // null),
      pending_request: ($s.pending_request // null),
      last_request: ($s.last_request // null),
      open_questions: [($s.questions // [])[] | select(.answer == null)],
      parked: [($s.parked // [])[] | {change, parked_at}],
      quota: $quota,
      waiting_quota: ($quota.waiting_quota // false),
      resume_at: ($quota.resume_at // null),
      resume_at_iso: ($quota.resume_at_iso // null),
      quota_wait: ($quota.quota_wait // null),
      next_change: (if $next == "" then null else $next end),
      archived: $archived, changes_archived: $archived}'
}
