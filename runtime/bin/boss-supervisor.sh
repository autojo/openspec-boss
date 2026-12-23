#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-supervisor -- foreground supervisor around the serial boss loop.

SUPERVISOR_LOCK_HELD=0
BOSS_SUPERVISOR_LOCK_PROJECT=""
BOSS_SUPERVISOR_TRAP_PROJECT=""

supervisor_lock_path_for() { printf '%s/.boss/supervisor.lock\n' "$1"; }
supervisor_state_file_for() { printf '%s/.boss/supervisor.json\n' "$1"; }
supervisor_stop_file_for() { printf '%s/.boss/supervisor.stop\n' "$1"; }
supervisor_log_file_for() { printf '%s/.boss/supervisor.log\n' "$1"; }

supervisor_lock_acquire() {
  local project="$1" lock d pid i=0
  lock="$(supervisor_lock_path_for "$project")"
  mkdir -p "$(dirname "$lock")" 2>/dev/null || true
  if command -v flock >/dev/null 2>&1; then
    exec 7<>"$lock" || die_json "supervisor_lock_unavailable" "cannot open supervisor lock $lock"
    if ! flock -n 7 2>/dev/null; then
      exec 7>&- || true
      die_json "supervisor_locked" "another boss supervisor holds the lock for $project"
    fi
    printf '%s\n' "$$" >"$lock" 2>/dev/null || true
    SUPERVISOR_LOCK_HELD=1
    BOSS_SUPERVISOR_LOCK_PROJECT="$project"
    return 0
  fi
  d="$lock.d"
  while ! mkdir "$d" 2>/dev/null; do
    pid="$(cat "$d/pid" 2>/dev/null || true)"
    case "$pid" in
      ''|*[!0-9]*) ;;
      *)
        if ! kill -0 "$pid" 2>/dev/null; then
          rm -rf "$d" 2>/dev/null || true
          continue
        fi
        ;;
    esac
    i=$((i + 1))
    [ "$i" -lt 20 ] || die_json "supervisor_locked" "another boss supervisor holds the lock for $project"
    sleep 0.05 2>/dev/null || sleep 1
  done
  printf '%s\n' "$$" >"$d/pid" 2>/dev/null || true
  SUPERVISOR_LOCK_HELD=1
  BOSS_SUPERVISOR_LOCK_PROJECT="$project"
}

supervisor_lock_release() {
  local project="${1:-${BOSS_SUPERVISOR_LOCK_PROJECT:-}}" d pid
  if command -v flock >/dev/null 2>&1; then
    exec 7>&- || true
  elif [ -n "$project" ]; then
    d="$(supervisor_lock_path_for "$project").d"
    pid="$(cat "$d/pid" 2>/dev/null || true)"
    if [ -z "$pid" ] || [ "$pid" = "$$" ]; then
      rm -rf "$d" 2>/dev/null || true
    fi
  fi
  SUPERVISOR_LOCK_HELD=0
  BOSS_SUPERVISOR_LOCK_PROJECT=""
}

supervisor_lock_held() {
  local project="$1" lock d pid
  lock="$(supervisor_lock_path_for "$project")"
  if command -v flock >/dev/null 2>&1; then
    [ -f "$lock" ] || return 1
    if flock -n "$lock" -c : >/dev/null 2>&1; then
      return 1
    fi
    return 0
  fi
  d="$lock.d"
  [ -d "$d" ] || return 1
  pid="$(cat "$d/pid" 2>/dev/null || true)"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null
}

supervisor_state_read_raw() {
  local file
  file="$(supervisor_state_file_for "$1")"
  if [ -f "$file" ] && jq -e 'type == "object"' "$file" >/dev/null 2>&1; then
    jq -c '.' "$file" 2>/dev/null || printf 'null\n'
  else
    printf 'null\n'
  fi
}

supervisor_state_read_json() {
  local raw
  raw="$(supervisor_state_read_raw "$1")"
  [ "$raw" = "null" ] && printf '{}\n' || printf '%s\n' "$raw"
}

supervisor_state_update() {
  local project="$1" filter="$2"
  shift 2
  local file tmp rc=0
  file="$(supervisor_state_file_for "$project")"
  mkdir -p "$(dirname "$file")" 2>/dev/null || true
  tmp="$(mktemp "${file}.XXXXXX" 2>/dev/null)" || tmp="${file}.$$.tmp"
  if [ -f "$file" ] && jq -e 'type == "object"' "$file" >/dev/null 2>&1; then
    jq "$@" "$filter" "$file" >"$tmp" 2>/dev/null || rc=1
  else
    printf '{}\n' | jq "$@" "$filter" >"$tmp" 2>/dev/null || rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    mv "$tmp" "$file" 2>/dev/null || rc=1
  fi
  [ "$rc" -eq 0 ] && rm -f "$tmp" 2>/dev/null
  return "$rc"
}

supervisor_log_append() {
  local project="$1" text="$2" file
  file="$(supervisor_log_file_for "$project")"
  mkdir -p "$(dirname "$file")" 2>/dev/null || true
  printf '%s %s\n' "$(now_iso)" "$(one_line "$text")" >>"$file" 2>/dev/null || true
}

supervisor_overview_json() {
  local project="$1" raw pid recorded live=false stale=false status
  raw="$(supervisor_state_read_raw "$project")"
  if [ "$raw" = "null" ]; then
    jq -nc '{status: "stopped", recorded_status: null, running: false, live: false, stale: false,
      pid: null, started_at: null, updated_at: null, child_pid: null, child_mode: null,
      child_outcome: null, child_exit_code: null, waiting_request_id: null,
      retry_attempt: 0, next_retry_at: null, last_error: null, stop_reason: null}'
    return 0
  fi
  pid="$(printf '%s' "$raw" | jq -r '.pid // empty' 2>/dev/null || true)"
  case "$pid" in
    ''|*[!0-9]*) ;;
    *)
      if kill -0 "$pid" 2>/dev/null && supervisor_lock_held "$project"; then
        live=true
      fi
      ;;
  esac
  recorded="$(printf '%s' "$raw" | jq -r '.status // "stopped"' 2>/dev/null || printf stopped)"
  if [ "$live" = "true" ]; then
    status="$recorded"
    if supervisor_stop_requested "$project" "$(jq -r '.stop_baseline // ""' <<<"$raw")"; then status="stopping"; fi
  elif [ "$recorded" = "stopped" ] || [ "$recorded" = "failed" ] || [ "$recorded" = "queue_drained" ]; then
    status="$recorded"
  else
    status="stale"
    stale=true
  fi
  printf '%s' "$raw" | jq -c \
    --arg status "$status" --argjson live "$live" --argjson stale "$stale" '
    . + {status: $status, recorded_status: (.status // null),
         running: $live, live: $live, stale: $stale,
         pid: (.pid // null), child_pid: (.child_pid // null),
         child_mode: (.child_mode // null), child_outcome: (.child_outcome // null),
         child_exit_code: (.child_exit_code // null),
         waiting_request_id: (.waiting_request_id // null),
         retry_attempt: (.retry_attempt // 0),
         next_retry_at: (.next_retry_at // null),
         last_error: (.last_error // null), stop_reason: (.stop_reason // null)}'
}

supervisor_stop_requested() {
  local project="$1" baseline="${2-${BOSS_SUPERVISOR_STOP_BASELINE:-}}" token
  token="$(supervisor_stop_token "$project")"
  [ -n "$token" ] && [ "$token" != "$baseline" ]
}

supervisor_stop_token() {
  cat "$(supervisor_stop_file_for "$1")" 2>/dev/null || true
}

supervisor_record_stop() {
  local file tmp
  file="$(supervisor_stop_file_for "$1")"
  tmp="$(mktemp "${file}.XXXXXX")" || return 1
  printf '%s-%s-%s\n' "$(now_ms)" "$$" "$RANDOM" >"$tmp" && mv "$tmp" "$file"
}

supervisor_sleep_ms() {
  local project="$1" ms="${2:-1000}" deadline
  case "$ms" in ''|*[!0-9]*|0) ms=0 ;; esac
  [ "$ms" -gt 0 ] || return 0
  deadline=$(( $(now_ms) + ms ))
  while [ "$(now_ms)" -lt "$deadline" ]; do
    if supervisor_stop_requested "$project"; then
      return 0
    fi
    if [ $(( deadline - $(now_ms) )) -gt 100 ]; then
      sleep 0.1 2>/dev/null || sleep 1
    else
      sleep 0.05 2>/dev/null || sleep 1
    fi
  done
}

supervisor_iso_after_ms() {
  local ms="$1"
  python3 - "$ms" <<'PY' 2>/dev/null || printf '%s' "$(( $(date +%s) + (ms + 999) / 1000 ))"
import datetime, sys
ms = max(0, int(sys.argv[1]))
dt = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(milliseconds=ms)
print(dt.replace(microsecond=0).isoformat().replace("+00:00", "Z"))
PY
}

supervisor_has_work() {
  local project="$1" state="$2" active next derived
  active="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty' 2>/dev/null || true)"
  [ -n "$active" ] && return 0
  next="$(queue_next_change "$project" 2>/dev/null || true)"
  [ -n "$next" ] && return 0
  if [ -n "$(goal_text_of "$project" 2>/dev/null || true)" ]; then
    derived="$(goal_derived_change "$project" 2>/dev/null || true)"
    [ -n "$derived" ] && return 0
  fi
  return 1
}

SUPERVISOR_AGENT_JOB_PID=""
SUPERVISOR_AGENT_JOB_PROJECT=""
SUPERVISOR_AGENT_JOB_EVENT=""
SUPERVISOR_AGENT_JOB_OUT=""
SUPERVISOR_AGENT_JOB_ERR=""

supervisor_agent_job_running() {
  local pid="${SUPERVISOR_AGENT_JOB_PID:-}"
  [ -n "$pid" ] || return 1
  jobs -pr 2>/dev/null | grep -qx "$pid"
}

supervisor_agent_job_stop() {
  local pid="${SUPERVISOR_AGENT_JOB_PID:-}" i=0
  [ -n "$pid" ] || return 0
  # The job is started in its own session/process group; terminate the whole
  # group so herdr/hook children do not outlive the handler or retain locks.
  kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  while supervisor_agent_job_running && [ "$i" -lt 20 ]; do
    sleep 0.05 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  if supervisor_agent_job_running; then
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  # Clean up any group descendants left after the leader exited.
  kill -KILL -- "-$pid" 2>/dev/null || true
  rm -f "${SUPERVISOR_AGENT_JOB_OUT:-}" "${SUPERVISOR_AGENT_JOB_ERR:-}" 2>/dev/null || true
  SUPERVISOR_AGENT_JOB_PID=""
  SUPERVISOR_AGENT_JOB_PROJECT=""
  SUPERVISOR_AGENT_JOB_EVENT=""
  SUPERVISOR_AGENT_JOB_OUT=""
  SUPERVISOR_AGENT_JOB_ERR=""
  return 0
}

supervisor_agent_job_poll() {
  local project="$1" pid="${SUPERVISOR_AGENT_JOB_PID:-}" rc=0 ws="" at event_type reason err_tail=""
  local out_file="${SUPERVISOR_AGENT_JOB_OUT:-}" err_file="${SUPERVISOR_AGENT_JOB_ERR:-}"
  local eid="${SUPERVISOR_AGENT_JOB_EVENT:-}"
  [ -n "$pid" ] || return 0
  if supervisor_agent_job_running; then
    return 0
  fi
  wait "$pid" 2>/dev/null || rc=$?
  ws="$(agent_wakeup_status "$project" "$eid" 2>/dev/null || true)"
  if [ -z "$ws" ]; then
    at="$(now_iso)"
    reason="handler failed (exit $rc)"
    if [ -f "$err_file" ]; then
      err_tail="$(tail -n 2 "$err_file" 2>/dev/null | tr '\r\n\t' '   ' | sed -e 's/[[:space:]]\{2,\}/ /g' -e 's/^ //' -e 's/ $//' | cut -c1-200 || true)"
      [ -n "$err_tail" ] && reason="$reason: $err_tail"
    fi
    event_type="$(event_read_by_id "$project" "$eid" 2>/dev/null | jq -r '.type // empty' 2>/dev/null || true)"
    state_update "$project" '
      . as $s | ($s.agent_policy // {}) as $p
      | .agent_policy = ($p + {
          wakeups: (($p.wakeups // {}) + {($eid): {status: "failed", at: $at,
            event_type: (if $et == "" then null else $et end), request_id: null,
            reason: $reason}})
        })
    ' --arg eid "$eid" --arg at "$at" --arg et "$event_type" --arg reason "$reason" 2>/dev/null || true
    journal_append "$project" "boss-agent fallback for event $eid: $reason; pending operator request remains unanswered"
  fi
  rm -f "$out_file" "$err_file" 2>/dev/null || true
  SUPERVISOR_AGENT_JOB_PID=""
  SUPERVISOR_AGENT_JOB_PROJECT=""
  SUPERVISOR_AGENT_JOB_EVENT=""
  SUPERVISOR_AGENT_JOB_OUT=""
  SUPERVISOR_AGENT_JOB_ERR=""
  SUPERVISOR_AGENT_EVENTS_SIG=""
  SUPERVISOR_AGENT_PROCESSED=1
  return 0
}

supervisor_agent_tick() {
  local project="$1" cfg agent_cfg enabled boss_runner state pending candidates eid runtime_bin out_file err_file
  local events_file events_sig now_tick
  SUPERVISOR_AGENT_PROCESSED=0
  if [ -n "${SUPERVISOR_AGENT_JOB_PID:-}" ]; then
    supervisor_agent_job_poll "$project" || true
    return 0
  fi
  events_file="$(event_file_for "$project")"
  [ -f "$events_file" ] || return 0
  cfg="$(config_json "$project" 2>/dev/null)" || return 0
  agent_cfg="$(config_agent_json "$project" "$cfg" 2>/dev/null || printf '{}')"
  enabled="$(printf '%s' "$agent_cfg" | jq -r '.enabled // false' 2>/dev/null || printf false)"
  boss_runner="$(printf '%s' "$agent_cfg" | jq -r '.boss_runner // empty' 2>/dev/null || true)"
  if [ "$enabled" != "true" ] && [ -n "$boss_runner" ]; then return 0; fi
  events_sig="$(stat -c '%Y:%s' "$events_file" 2>/dev/null || wc -c <"$events_file" 2>/dev/null || printf 0)"
  now_tick="$(now_ms)"
  if [ "${SUPERVISOR_AGENT_EVENTS_SIG:-}" = "$events_sig" ] && [ $(( now_tick - ${SUPERVISOR_AGENT_TICK_MS:-0} )) -lt 1000 ]; then
    return 0
  fi
  SUPERVISOR_AGENT_EVENTS_SIG="$events_sig"
  SUPERVISOR_AGENT_TICK_MS="$now_tick"
  state="$(state_read_json "$project")"
  pending="$(printf '%s' "$state" | jq -c '.pending_request // null' 2>/dev/null || printf null)"
  candidates="$(events_jsonl_to_array "$events_file" | jq -r --argjson state "$state" --argjson pending "$pending" '
    ($pending // null) as $p
    | ($p != null and (($p.status // "") != "answered") and (($p.answer // null) == null)) as $has_pending
    | ($p.id // "") as $pid
    | ($state.agent_policy.wakeups // {}) as $w
    | ($state.active_change // $state.active.change // "") as $active_change
    | ($active_change != "" and ($p == null) and (($state.paused // false) != true) and (($state.quota_wait // null) == null)) as $active_ok
    | [ .[]
        | select(($w[.id] // null) == null)
        | select(
            (.type == "turn-heartbeat" and $active_ok and ((.change // "") == $active_change))
            or ((.type == "request-created" or .type == "model-mismatch" or .type == "supervisor-failed")
                and $has_pending
                and (((.request_id // "") == "") or ((.request_id // "") == $pid))
                and (($w | to_entries | map(select(.value.request_id == $pid)) | length) == 0)))
      ]
    | sort_by(.id | ltrimstr("ev-") | tonumber? // 0)
    | .[0].id // empty' 2>/dev/null || true)"
  [ -n "$candidates" ] || return 0
  eid="$candidates"
  SUPERVISOR_AGENT_PROCESSED=1
  runtime_bin="${BOSS_RUNTIME_BIN:-boss}"
  out_file="$(mktemp "${TMPDIR:-/tmp}/boss-agent-out.XXXXXX" 2>/dev/null || mktemp)" || out_file="/dev/null"
  err_file="$(mktemp "${TMPDIR:-/tmp}/boss-agent-err.XXXXXX" 2>/dev/null || mktemp)" || err_file="/dev/null"
  BOSS_EVENT_SOURCE=supervisor python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' \
    bash "$runtime_bin" agent handle "$eid" --project "$project" --json \
    >"$out_file" 2>"$err_file" 7>&- 8>&- 9>&- &
  SUPERVISOR_AGENT_JOB_PID=$!
  SUPERVISOR_AGENT_JOB_PROJECT="$project"
  SUPERVISOR_AGENT_JOB_EVENT="$eid"
  SUPERVISOR_AGENT_JOB_OUT="$out_file"
  SUPERVISOR_AGENT_JOB_ERR="$err_file"
  SUPERVISOR_AGENT_EVENTS_SIG=""
  return 0
}

supervisor_extract_result_json() {
  local file="$1" line json=""
  [ -f "$file" ] || { printf '\n'; return 0; }
  while IFS= read -r line; do
    if [ -n "$line" ] && printf '%s' "$line" | jq -e 'type == "object"' >/dev/null 2>&1; then
      json="$line"
    fi
  done <"$file"
  printf '%s\n' "$json"
}

supervisor_report_lock_wait() {
  local project="$1" already_logged="$2" pid
  pid="$(run_lock_owner "$project")" || pid=null
  supervisor_state_update "$project" '
    .status = "waiting_run_lock" | .child_pid = null | .child_mode = null
    | .waiting_request_id = null | .next_retry_at = null
    | .lock_owner_pid = $pid | .last_error = "run_locked" | .updated_at = $at
  ' --argjson pid "$pid" --arg at "$(now_iso)" || true
  [ "$already_logged" -eq 0 ] || return 0
  journal_append "$project" "supervisor waiting for the project run lock (run_locked)"
  supervisor_log_append "$project" "waiting for run lock (owner pid ${pid/null/unknown})"
}

supervisor_signal_stop() {
  cmd_stop --project "$BOSS_SUPERVISOR_TRAP_PROJECT" >/dev/null
}

supervisor_finish_stop() {
  local project="$1"
  supervisor_agent_job_stop 2>/dev/null || true
  # A child can exit before a test descendant releases the inherited run
  # lock. Keep reporting stopping until the project owner has settled.
  while run_lock_held "$project"; do sleep 0.1; done
  supervisor_state_update "$project" '
    .status = "stopped" | .child_pid = null | .waiting_request_id = null
    | .child_mode = null | .next_retry_at = null | .stop_reason = "operator_stop" | .updated_at = $at
  ' --arg at "$(now_iso)" || return 1
  journal_append "$project" "supervisor stopped (operator_stop)"
  supervisor_log_append "$project" "supervisor stopped operator_stop"
  event_emit "$project" "supervisor-stopped" "" "" "stopped" "" "supervisor stopped (operator_stop)" \
    '{"reason":"operator_stop"}' "operator_stop:$(supervisor_stop_token "$project")" || true
}

supervisor_child_failure_retry() {
  local project="$1" retry_attempt="$2" max_retries="$3" base_ms="$4" max_ms="$5"
  local error="$6" delay next_at at retry_attempt_next
  retry_attempt_next=$((retry_attempt + 1))
  at="$(now_iso)"
  if [ "$retry_attempt_next" -gt "$max_retries" ]; then
    supervisor_state_update "$project" '
      .status = "failed" | .child_pid = null | .retry_attempt = $attempt
      | .next_retry_at = null | .last_error = $error | .updated_at = $at
    ' --argjson attempt "$retry_attempt_next" --arg error "$error" --arg at "$at" 2>/dev/null || true
    journal_append "$project" "supervisor failed after $retry_attempt_next failed child attempt(s) (max retries $max_retries): $error"
    supervisor_log_append "$project" "supervisor failed after $retry_attempt_next attempt(s): $error"
    event_emit "$project" "supervisor-failed" "" "" "failed" "" \
      "supervisor failed after $retry_attempt_next failed child attempt(s): $error" \
      "$(jq -nc --arg error "$error" --argjson attempts "$retry_attempt_next" --argjson max "$max_retries" \
        '{error: $error, attempts: $attempts, max_retries: $max}')" \
      "${error}:${retry_attempt_next}" || true
    supervisor_agent_job_stop 2>/dev/null || true
    return 1
  fi
  delay=$(( base_ms << (retry_attempt_next - 1) ))
  if [ "$delay" -gt "$max_ms" ] || [ "$delay" -lt "$base_ms" ]; then
    delay="$max_ms"
  fi
  [ "$delay" -gt 0 ] || delay=1
  next_at="$(supervisor_iso_after_ms "$delay")"
  supervisor_state_update "$project" '
    .status = "backoff" | .child_pid = null | .retry_attempt = $attempt
    | .next_retry_at = $next | .last_error = $error | .updated_at = $at
  ' --argjson attempt "$retry_attempt_next" --arg next "$next_at" --arg error "$error" --arg at "$at" 2>/dev/null || true
  journal_append "$project" "supervisor retry $retry_attempt_next/$max_retries scheduled in ${delay}ms after child failure: $error"
  supervisor_log_append "$project" "retry $retry_attempt_next/$max_retries in ${delay}ms after: $error"
  RETRY_DELAY_MS="$delay"
  RETRY_ATTEMPT="$retry_attempt_next"
  return 2
}

cmd_supervise() {
  local project_name="" arg project state pending pending_status pending_id answer_present
  local mode out_file err_file child_pid child_rc result_json result_outcome
  local err_tail err_text retry_attempt=0 wait_logged_id="" idle_logged=0 lock_wait_logged=0
  local poll_ms retry_base_ms retry_max_ms max_retries delay next_override at
  local child_outcome child_mode child_started_ms supervision_mode="continuous"
  local queue_run_id="${BOSS_QUEUE_LAUNCH_ID:-}"
  [ -z "$queue_run_id" ] || supervision_mode="queue"
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) usage_error "unexpected argument: $arg" ;;
    esac
  done
  project="$(resolve_project "$project_name")"
  BOSS_EVENT_SOURCE="supervisor"
  export BOSS_SUPERVISOR_STOP_BASELINE="${BOSS_SUPERVISOR_STOP_BASELINE-$(supervisor_stop_token "$project")}"
  local raw_poll="${BOSS_SUPERVISOR_POLL_MS:-1000}"
  local raw_base="${BOSS_SUPERVISOR_RETRY_BASE_MS:-1000}"
  local raw_max="${BOSS_SUPERVISOR_RETRY_MAX_MS:-60000}"
  local raw_retries="${BOSS_SUPERVISOR_MAX_RETRIES:-5}"
  case "$raw_poll" in ''|*[!0-9]*|0) poll_ms=1000 ;; *) poll_ms="$raw_poll" ;; esac
  case "$raw_base" in ''|*[!0-9]*|0) retry_base_ms=1000 ;; *) retry_base_ms="$raw_base" ;; esac
  case "$raw_max" in ''|*[!0-9]*|0) retry_max_ms=60000 ;; *) retry_max_ms="$raw_max" ;; esac
  case "$raw_retries" in ''|*[!0-9]*) max_retries=5 ;; *) max_retries="$raw_retries" ;; esac
  if [ "$retry_max_ms" -lt "$retry_base_ms" ]; then retry_max_ms="$retry_base_ms"; fi
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  supervisor_lock_acquire "$project" || exit 1
  BOSS_SUPERVISOR_TRAP_PROJECT="$project"
  BOSS_RUNTIME_BIN="${BOSS_RUNTIME_BIN:-}"
  [ -n "$BOSS_RUNTIME_BIN" ] || BOSS_RUNTIME_BIN="boss"
  at="$(now_iso)"
  supervisor_state_update "$project" '
    . = {status: "running", mode: $mode, run_id: (if $id == "" then null else $id end),
         launch_id: (if $launch == "" then null else $launch end), stop_baseline: $stop,
         pid: $pid, started_at: $at, updated_at: $at,
         child_pid: null, child_mode: null, child_outcome: null, child_exit_code: null,
         waiting_request_id: null, retry_attempt: 0, next_retry_at: null,
         last_error: null, stop_reason: null}
  ' --argjson pid "$$" --arg at "$at" --arg mode "$supervision_mode" --arg id "$queue_run_id" \
    --arg launch "${BOSS_QUEUE_START_ID:-}" --arg stop "$BOSS_SUPERVISOR_STOP_BASELINE" ||
    { supervisor_lock_release "$project"; exit 1; }
  journal_append "$project" "supervisor started (pid $$)"
  supervisor_log_append "$project" "supervisor started pid=$$ project=$project"
  trap 'supervisor_signal_stop' INT TERM HUP
  while :; do
    if supervisor_stop_requested "$project"; then
      supervisor_finish_stop "$project"
      return $?
    fi
    supervisor_agent_tick "$project" || true
    state="$(state_read_json "$project")"
    pending="$(printf '%s' "$state" | jq -c '.pending_request // null' 2>/dev/null || printf 'null')"
    if [ -n "$pending" ] && [ "$pending" != "null" ]; then
      pending_status="$(printf '%s' "$pending" | jq -r '.status // "pending"' 2>/dev/null || printf pending)"
      pending_id="$(printf '%s' "$pending" | jq -r '.id // empty' 2>/dev/null || true)"
      answer_present="$(printf '%s' "$pending" | jq -r '(.answer // null) != null' 2>/dev/null || printf false)"
      if [ "$pending_status" = "answered" ] || [ "$answer_present" = "true" ]; then
        mode="resume"
        wait_logged_id=""
        idle_logged=0
      else
        if [ "$wait_logged_id" != "$pending_id" ]; then
          at="$(now_iso)"
          supervisor_state_update "$project" '
            .status = "waiting_request" | .waiting_request_id = $id | .child_pid = null
            | .child_mode = null | .next_retry_at = null | .updated_at = $at
          ' --arg id "$pending_id" --arg at "$at" 2>/dev/null || true
          journal_append "$project" "supervisor waiting for operator request $pending_id (no child running)"
          supervisor_log_append "$project" "waiting for operator request $pending_id"
          wait_logged_id="$pending_id"
          idle_logged=0
        fi
        supervisor_agent_tick "$project" || true
        supervisor_sleep_ms "$project" "$poll_ms"
        continue
      fi
    else
      wait_logged_id=""
      if [ "$supervision_mode" = "queue" ] || supervisor_has_work "$project" "$state"; then
        idle_logged=0
        mode="run"
      else
        if [ "$idle_logged" -ne 1 ]; then
          at="$(now_iso)"
          supervisor_state_update "$project" '
            .status = "idle" | .child_mode = null | .waiting_request_id = null
            | .child_pid = null | .next_retry_at = null | .last_error = null | .updated_at = $at
          ' --arg at "$at" 2>/dev/null || true
          journal_append "$project" "supervisor idle: no active change, pending request, or queued/goal work"
          supervisor_log_append "$project" "idle; watching for queued/goal work"
          idle_logged=1
        fi
        supervisor_sleep_ms "$project" "$poll_ms"
        continue
      fi
    fi

    if run_lock_held "$project"; then
      if [ "$lock_wait_logged" -eq 0 ]; then
        supervisor_report_lock_wait "$project" 0
        lock_wait_logged=1
      fi
      supervisor_sleep_ms "$project" "$poll_ms"
      continue
    fi
    supervisor_stop_requested "$project" && continue
    if [ "$mode" = "resume" ]; then
      journal_append "$project" "supervisor detected answer for operator request $pending_id; starting boss resume automatically"
      supervisor_log_append "$project" "answer detected for request $pending_id; launching boss resume"
    fi
    out_file="$(mktemp "${TMPDIR:-/tmp}/boss-supervisor-out.XXXXXX" 2>/dev/null || mktemp)" || out_file="/dev/null"
    err_file="$(mktemp "${TMPDIR:-/tmp}/boss-supervisor-err.XXXXXX" 2>/dev/null || mktemp)" || err_file="/dev/null"
    child_started_ms="$(now_ms)"
    BOSS_SUPERVISED=1 BOSS_QUEUE_RUN_ID="$queue_run_id" \
      python3 "$(boss_process_py)" supervisor-child "$BOSS_RUNTIME_BIN" "$mode" --project "$project" --json \
      >"$out_file" 2>"$err_file" 7>&- 8>&- 9>&- &
    child_pid=$!
    at="$(now_iso)"
    supervisor_state_update "$project" '
      .status = "running" | .child_pid = $pid | .child_mode = $mode
      | .waiting_request_id = (if $mode == "resume" then $id else null end)
      | .next_retry_at = null | .last_error = null | .lock_owner_pid = null | .updated_at = $at
    ' --argjson pid "$child_pid" --arg mode "$mode" --arg id "${pending_id:-}" --arg at "$at" 2>/dev/null || true
    # A trapped signal interrupts Bash's wait before the child has exited.
    # Poll while the child runs so active-turn heartbeats and serialized
    # boss-agent wakeups keep flowing instead of blocking until child exit.
    local last_hook_ms=0 now_hook_ms hook_ms=1000 hbs
    hbs="$(config_agent_json "$project" 2>/dev/null | jq -r '.heartbeat_s // 600' 2>/dev/null || printf 600)"
    case "$hbs" in ''|*[!0-9]*|0) hbs=600 ;; esac
    [ "$hbs" -le 2 ] && hook_ms=200
    while :; do
      now_hook_ms="$(now_ms)"
      if [ "$last_hook_ms" -eq 0 ] || [ $((now_hook_ms - last_hook_ms)) -ge "$hook_ms" ]; then
        last_hook_ms="$now_hook_ms"
        heartbeat_tick "$project" "$child_pid" "$child_started_ms" || true
        supervisor_agent_tick "$project" || true
      fi
      if jobs -pr 2>/dev/null | grep -qx "$child_pid"; then
        sleep 0.05 2>/dev/null || sleep 1
        continue
      fi
      wait "$child_pid"
      child_rc=$?
      [ "$child_rc" -gt 128 ] && kill -0 "$child_pid" 2>/dev/null || break
    done
    local drain_i=0 drain_processed=1
    while [ "$drain_i" -lt 10 ]; do
      SUPERVISOR_AGENT_PROCESSED=0
      supervisor_agent_tick "$project" || true
      [ "${SUPERVISOR_AGENT_PROCESSED:-0}" -eq 1 ] || break
      drain_i=$((drain_i + 1))
    done
    result_json="$(supervisor_extract_result_json "$out_file")"
    result_outcome="$(printf '%s' "$result_json" | jq -r '.outcome // empty' 2>/dev/null || true)"
    err_text="$(cat "$err_file" 2>/dev/null || true)"
    rm -f "$out_file" "$err_file" 2>/dev/null || true
    if [ "$child_rc" -ne 0 ] &&
       printf '%s\n' "$err_text" | jq -Rs -e 'split("\n") | any(try (fromjson | .error == "run_locked") catch false)' >/dev/null 2>&1; then
      supervisor_report_lock_wait "$project" "$lock_wait_logged"
      lock_wait_logged=1
      supervisor_sleep_ms "$project" "$poll_ms"
      continue
    fi
    lock_wait_logged=0
    err_tail="$(printf '%s\n' "$err_text" | tail -n 20 | tr '\r\n\t' '   ' | sed -e 's/[[:space:]]\{2,\}/ /g' -e 's/^ //' -e 's/ $//')"
    [ -n "$err_tail" ] && supervisor_log_append "$project" "child stderr: ${err_tail:0:1200}"
    at="$(now_iso)"
    supervisor_state_update "$project" '
      .child_pid = null | .child_outcome = (if $o == "" then null else $o end)
      | .child_exit_code = $rc | .last_error = null | .updated_at = $at
    ' --arg o "$result_outcome" --argjson rc "$child_rc" --arg at "$at" 2>/dev/null || true
    journal_append "$project" "supervisor child ($mode) exited code $child_rc outcome ${result_outcome:-none}"
    supervisor_log_append "$project" "child mode=$mode exited=$child_rc outcome=${result_outcome:-none} duration_ms=$(( $(now_ms) - child_started_ms ))"
    if supervisor_stop_requested "$project"; then
      supervisor_finish_stop "$project"
      return $?
    fi
    if [ "$child_rc" -ne 0 ] || [ -z "$result_json" ]; then
      local child_error
      if [ "$result_outcome" != "" ]; then
        child_error="$result_outcome"
      else
        child_error="exit_${child_rc}"
        [ -n "$err_tail" ] && child_error="$child_error: ${err_tail:0:240}"
      fi
      local retry_rc=0
      supervisor_child_failure_retry "$project" "$retry_attempt" "$max_retries" "$retry_base_ms" "$retry_max_ms" "$child_error" || retry_rc=$?
      if [ "$retry_rc" -eq 1 ]; then
        return 1
      fi
      retry_attempt="${RETRY_ATTEMPT:-$retry_attempt}"
      delay="${RETRY_DELAY_MS:-$retry_base_ms}"
      supervisor_sleep_ms "$project" "$delay"
      continue
    fi
    retry_attempt=0
    case "$result_outcome" in
      queue_drained)
        supervisor_agent_job_stop 2>/dev/null || true
        supervisor_state_update "$project" '
          .status = "queue_drained" | .child_mode = null | .retry_attempt = 0
          | .archived_count = $count | .updated_at = $at
        ' --argjson count "$(jq '.archived | length' <<<"$result_json")" --arg at "$(now_iso)"
        event_emit "$project" "queue-drained" "" "" "queue_drained" "" \
          "queue drained ($(jq '.archived | length' <<<"$result_json") archived)" \
          "$(jq -nc --arg id "$queue_run_id" --argjson count "$(jq '.archived | length' <<<"$result_json")" \
            '{run_id: (if $id == "" then null else $id end), archived_count: $count}')" \
          "${queue_run_id:-}:$(jq '.archived | length' <<<"$result_json")" || true
        return $?
        ;;
      stopped)
        supervisor_agent_job_stop 2>/dev/null || true
        at="$(now_iso)"
        supervisor_state_update "$project" '
          .status = "stopped" | .child_pid = null | .waiting_request_id = null
          | .child_mode = null | .next_retry_at = null | .stop_reason = "operator_stop" | .updated_at = $at
        ' --arg at "$at" 2>/dev/null || true
        journal_append "$project" "supervisor stopped: child outcome stopped"
        supervisor_log_append "$project" "supervisor stopped child=stopped"
        event_emit "$project" "supervisor-stopped" "" "" "stopped" "" \
          "supervisor stopped: child outcome stopped" '{"reason":"stopped"}' "child_stopped:$(now_iso)" || true
        return 0
        ;;
      operator_inspect)
        supervisor_agent_job_stop 2>/dev/null || true
        at="$(now_iso)"
        supervisor_state_update "$project" '
          .status = "stopped" | .child_pid = null | .waiting_request_id = null
          | .child_mode = null | .next_retry_at = null | .stop_reason = "operator_inspect" | .updated_at = $at
        ' --arg at "$at" 2>/dev/null || true
        journal_append "$project" "supervisor stopped: operator chose inspect; project remains paused"
        supervisor_log_append "$project" "supervisor stopped child=operator_inspect"
        event_emit "$project" "supervisor-stopped" "" "" "operator_inspect" "" \
          "supervisor stopped: operator chose inspect; project remains paused" \
          '{"reason":"operator_inspect"}' "operator_inspect:$at" || true
        return 0
        ;;
      pending_operator_request|no_next_change|finished|idle|"")
        # Let the next loop iteration inspect persisted state/request/work.
        if [ "$result_outcome" = "no_next_change" ] || [ "$result_outcome" = "finished" ] || [ "$result_outcome" = "idle" ]; then
          idle_logged=0
        fi
        if [ "$result_outcome" = "pending_operator_request" ]; then
          wait_logged_id=""
        fi
        continue
        ;;
      *)
        state="$(state_read_json "$project")"
        pending="$(printf '%s' "$state" | jq -c '.pending_request // null' 2>/dev/null || printf 'null')"
        if [ -n "$pending" ] && [ "$pending" != "null" ]; then
          # An actionable stop created a request; wait for the operator answer.
          retry_attempt=0
          continue
        fi
        local retry_rc2=0
        supervisor_child_failure_retry "$project" "$retry_attempt" "$max_retries" "$retry_base_ms" "$retry_max_ms" "unexpected_outcome:${result_outcome}" || retry_rc2=$?
        if [ "$retry_rc2" -eq 1 ]; then
          return 1
        fi
        retry_attempt="${RETRY_ATTEMPT:-$retry_attempt}"
        supervisor_sleep_ms "$project" "${RETRY_DELAY_MS:-$retry_base_ms}"
        continue
        ;;
    esac
  done
}
