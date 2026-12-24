#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-machine -- limits for all projects on this machine and the slots that
# enforce them (the work is done by runtime/lib/boss_slots.py).
#
# A slot is held by a small holder process (boss_slots.py hold) that is a child
# of the shell that asked for it. The holder owns the only descriptor of the
# lock (never inherited by other processes) and ends, and so frees the slot,
# when its parent ends or is killed, however many children the parent has.

boss_slots_py() { boss_py_file boss_slots.py; }

machine_limits_json() {
  local py
  py="$(boss_slots_py)" && python3 "$py" limits 2>/dev/null && return 0
  printf '%s\n' '{"file":null,"status":"missing","error":null,"limits":{"workers":2,"changes_per_project":1,"test_runs":1},"sources":{"workers":"default","changes_per_project":"default","test_runs":"default"}}'
}

# machine_status_json [<project>] -- limits, usage and the waits of one project.
machine_status_json() {
  local py out
  py="$(boss_slots_py)" && out="$(python3 "$py" status ${1:+--project "$1"} 2>/dev/null)" && [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
  jq -nc --argjson m "$(machine_limits_json)" '{machine: $m, slots: {}, waiting: [], waiting_here: []}'
}

# machine_limit <workers|changes_per_project|test_runs> -- the limit in effect.
machine_limit() {
  machine_limits_json | jq -r --arg k "$1" '.limits[$k]'
}

# machine_status_for <project> -- the compact block shown in boss status.
machine_status_for() {
  machine_status_json "${1:-}" | jq -c '
    {limits: .machine.limits, file: .machine.file, config: .machine.status, error: .machine.error,
     used: ((.slots // {}) | with_entries(.value = .value.used)),
     waiting: [(.waiting_here // [])[] | {type, change, project, since, label}]}' 2>/dev/null || printf '{}\n'
}

cmd_machine() {
  local json_only=0 arg sub="" report key value
  local -a updates=()
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --json) json_only=1 ;;
      -h|--help) usage ;;
      set) if [ -z "$sub" ]; then sub="set"; else usage_error "unexpected argument: $arg"; fi ;;
      show) if [ -z "$sub" ]; then sub="show"; else usage_error "unexpected argument: $arg"; fi ;;
      --*) usage_error "unknown option: $arg" ;;
      *)
        [ "$sub" = "set" ] || usage_error "unexpected argument: $arg"
        case "$arg" in
          *=*) updates+=("$arg") ;;
          *)
            key="$arg"; value="${1:-}"
            [ $# -gt 0 ] || usage_error "usage: boss machine set <workers|changes_per_project|test_runs> <n>"
            shift
            updates+=("$key=$value")
            ;;
        esac
        ;;
    esac
  done
  if [ "$sub" = "set" ]; then
    [ "${#updates[@]}" -gt 0 ] || usage_error "usage: boss machine set <workers|changes_per_project|test_runs> <n> [...]"
    report="$(python3 "$(boss_slots_py)" set "${updates[@]}")" || {
      die_json "$(jq -r '.code // "invalid_machine_config"' <<<"$report")" "$(jq -r '.error // "cannot write the machine file"' <<<"$report")"
    }
    journal_machine_change "${updates[*]}"
  else
    report="$(machine_status_json)"
  fi
  report="$(machine_status_json)"
  if [ "$json_only" -eq 1 ]; then
    printf '%s\n' "$report"
    return 0
  fi
  jq -r --arg set "$sub" '
    def src($k): (.machine.sources[$k] // "default");
    .machine as $m
    | ("machine limits (" + (if $m.status == "ok" then $m.file elif $m.status == "missing" then "no machine file, defaults" else "invalid machine file, defaults" end) + ")"),
      (if $m.error then "error: \($m.error.code): \($m.error.message)" else empty end),
      "workers: \($m.limits.workers) (\(src("workers"))), \(.slots.worker.used // 0) running, \((.slots.worker.waiting // []) | length) waiting",
      "changes per project: \($m.limits.changes_per_project) (\(src("changes_per_project")))",
      "test runs: \($m.limits.test_runs) (\(src("test_runs"))), \(.slots.test.used // 0) running, \((.slots.test.waiting // []) | length) waiting",
      (.waiting[]? | "waiting for a \(.type) slot: project \(.project // "?") change \(.change // "-") since \(.since // "?")")' <<<"$report"
}

journal_machine_change() {
  # The machine file is shared by all projects; a change is logged to the host log only.
  log "machine limits changed: $1"
}

# --- slots held by this shell -------------------------------------------------

BOSS_SLOT_LIST=""

slot_rank() { case "$1" in merge) printf 1 ;; test) printf 2 ;; worker) printf 3 ;; *) printf 4 ;; esac; }

slot_var_pid() { eval "printf '%s' \"\${BOSS_SLOT_PID_$1:-}\""; }

slot_holder_alive() {
  local pid="$1"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null &&
    case "$(ps -o command= -p "$pid" 2>/dev/null)" in *boss_slots.py*) return 0 ;; esac
  return 1
}

# slot_held <label> -- this shell holds the slot with that label.
slot_held() {
  case "$1" in ''|*[!A-Za-z0-9]*) return 1 ;; esac
  slot_holder_alive "$(slot_var_pid "$1")"
}

# slot_wait_guard <type> -- a shell that waits for a slot must not hold another
# one that ranks the same or later: rank is merge < test < worker. Slots that
# were taken as passive (planning ahead) never wait for anything and do not count.
slot_wait_guard() {
  local type="$1" entry held_label held_type
  for entry in $BOSS_SLOT_LIST; do
    held_label="${entry%%:*}"; held_type="${entry#*:}"; held_type="${held_type%%:*}"
    case "$entry" in *:passive) continue ;; esac
    slot_held "$held_label" || continue
    [ "$held_type" != "$type" ] || continue
    if [ "$(slot_rank "$held_type")" -ge "$(slot_rank "$type")" ]; then
      log "refusing to wait for a $type slot while holding a $held_type slot (deadlock rule)"
      return 1
    fi
  done
  return 0
}

# slot_acquire <label> <type> <project> <change> [<wait_s>] [<reserve>] [<scope>] [passive] [<cancel-fn>]
#   wait_s 0 tries once and never waits; a negative number waits without end.
#   <cancel-fn> is a shell function that is called about twice a second while
#   waiting; when it succeeds the wait ends (the request leaves the queue).
#   rc 0 acquired (or already held under this label), 1 no slot, 2 error,
#   3 cancelled while waiting, 4 refused by the deadlock rule.
slot_acquire() {
  local label="$1" type="$2" project="$3" change="${4:-}" wait_s="${5:-0}" reserve="${6:-0}" scope="${7:-}" mode="${8:-}" cancel_fn="${9:-}"
  local py ready pid="" status ticks=0
  case "$label" in ''|*[!A-Za-z0-9]*) return 2 ;; esac
  py="$(boss_slots_py)" || return 2
  slot_held "$label" && return 0
  if [ "$wait_s" != "0" ] && [ "$mode" != "passive" ]; then slot_wait_guard "$type" || return 4; fi
  ready="$(mktemp "${TMPDIR:-/tmp}/boss-slot.XXXXXX")" || return 2
  python3 "$py" hold --type "$type" --scope "$scope" --project "$project" --change "$change" --label "$label" \
    --wait "$wait_s" --reserve "$reserve" --ready "$ready" --owner-pid "${BASHPID:-$$}" >/dev/null 8>&- 9>&- &
  pid=$!
  while [ ! -s "$ready" ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.05 2>/dev/null || sleep 1
    ticks=$((ticks + 1))
    if [ -n "$cancel_fn" ] && [ $((ticks % 10)) -eq 0 ] && "$cancel_fn"; then
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      rm -f "$ready"
      return 3
    fi
  done
  status="$(jq -r '.status // empty' "$ready" 2>/dev/null || true)"
  rm -f "$ready"
  if [ "$status" = "acquired" ]; then
    eval "BOSS_SLOT_PID_$label=\"\$pid\""
    BOSS_SLOT_LIST="$BOSS_SLOT_LIST $label:$type${mode:+:$mode}"
    return 0
  fi
  wait "$pid" 2>/dev/null || true
  case "$status" in busy|cancelled) return 1 ;; *) return 2 ;; esac
}

# slot_release <label> -- give the slot back; harmless when it is not held.
slot_release() {
  local label="$1" pid i=0 entry rest=""
  case "$label" in ''|*[!A-Za-z0-9]*) return 0 ;; esac
  pid="$(slot_var_pid "$label")"
  if slot_holder_alive "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
      i=$((i + 1)); sleep 0.1 2>/dev/null || sleep 1
    done
  fi
  eval "unset BOSS_SLOT_PID_$label"
  for entry in $BOSS_SLOT_LIST; do
    [ "${entry%%:*}" = "$label" ] || rest="$rest $entry"
  done
  BOSS_SLOT_LIST="$rest"
  return 0
}

# --- worker turns -------------------------------------------------------------

# worker_slot_enter <project> -- called when a worker turn begins (before its
# prompt is sent). The turn waits here for a free worker slot; the wait is
# visible in boss status and is not a standstill, because no turn has started
# yet. Returns 0 with a slot (or without one when the slot machinery itself is
# unavailable) and 9 when a stop was requested during the wait: the caller then
# sends no prompt and ends the turn like a failed start.
BOSS_SLOT_CANCEL_PROJECT=""
slot_stop_wanted() {
  declare -F stop_requested_now >/dev/null 2>&1 && stop_requested_now "$BOSS_SLOT_CANCEL_PROJECT"
}

worker_slot_enter() {
  local project="$1" change rc waited_from limit
  slot_held turn && return 0
  change="$(state_read_json "$project" 2>/dev/null | jq -r '.active_change // .active.change // empty' 2>/dev/null || true)"
  rc=0
  slot_acquire turn worker "$project" "$change" 0 0 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) ;;
    *) log "worker slot unavailable (rc $rc); the turn goes on without one"; return 0 ;;
  esac
  limit="$(machine_limit workers 2>/dev/null || printf '?')"
  journal_append "$project" "waiting for a free worker slot (limit $limit for all projects)"
  waited_from="$(date +%s)"
  BOSS_SLOT_CANCEL_PROJECT="$project"
  rc=0
  slot_acquire turn worker "$project" "$change" -1 0 "" "" slot_stop_wanted || rc=$?
  case "$rc" in
    0) journal_append "$project" "worker slot free after $(( $(date +%s) - waited_from ))s" ;;
    3)
      journal_append "$project" "stop requested while waiting for a worker slot; no prompt was sent"
      return 9
      ;;
    *)
      journal_append "$project" "no worker slot could be taken (error $rc) after $(( $(date +%s) - waited_from ))s; the turn goes on without one"
      ;;
  esac
  return 0
}

worker_slot_leave() {
  slot_release turn
}

# plan_ahead_slot_take <project> <change> -- planning ahead never waits and
# keeps one slot free for the running change; without one it happens later.
plan_ahead_slot_take() {
  slot_held ahead && return 0
  slot_acquire ahead worker "$1" "$2" 0 1 "" passive
}

# plan_ahead_slot_busy <project> <change> <step> -- no free slot: keep the step
# and try again at the next phase boundary of the running change.
plan_ahead_slot_busy() {
  local project="$1" change="$2" step="$3" before
  before="$(plan_ahead_get "$project" status)"
  plan_ahead_update "$project" '(if (.change // "") == $c then . else {repeats: {}, proof: {}, rounds: 0} end) + {change: $c, step: $s, status: "waiting_slot"}' \
    --arg c "$change" --arg s "$step" || true
  [ "$before" = "waiting_slot" ] ||
    journal_append "$project" "planning ahead for $change waits for a free worker slot; the running change is not held up"
}

plan_ahead_slot_release() {
  slot_release ahead
}

# --- doctor and status --------------------------------------------------------

machine_doctor_check() {
  local json
  json="$(machine_limits_json)"
  case "$(jq -r '.status' <<<"$json")" in
    ok) doctor_add machine_limits ok "$(jq -r '"workers \(.limits.workers), changes per project \(.limits.changes_per_project), test runs \(.limits.test_runs) from \(.file)"' <<<"$json")" ;;
    missing) doctor_add machine_limits ok "no machine file; defaults: $(jq -r '"workers \(.limits.workers), changes per project \(.limits.changes_per_project), test runs \(.limits.test_runs)"' <<<"$json")" ;;
    *) doctor_add machine_limits warn "$(jq -r '.error.message' <<<"$json"); the default limits apply" ;;
  esac
}
