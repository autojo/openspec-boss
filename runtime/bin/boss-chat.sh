#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-chat -- the chat session as boss: binding, inbox messages, worker
# questions, parking of unanswered changes and change summaries.

chat_file_for() { printf '%s/.boss/chat.json\n' "$(project_home "$1")"; }
chat_waiter_dir_for() { printf '%s/.boss/chat-waiters\n' "$(project_home "$1")"; }
summary_file_for() { printf '%s/.boss/summaries/%s.json\n' "$(project_home "$1")" "$(normalize_name "$2")"; }

chat_int_env() {
  case "${1:-}" in ''|*[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac
}

# chat_now_s -- clock for question ages; tests set BOSS_CHAT_NOW.
chat_now_s() {
  case "${BOSS_CHAT_NOW:-}" in ''|*[!0-9]*) date +%s ;; *) printf '%s\n' "$BOSS_CHAT_NOW" ;; esac
}

inbox_py() {
  local py
  py="$(boss_state_py)" || return 1
  python3 "$py" "$@"
}

# --- binding ---------------------------------------------------------------

chat_binding_json() {
  local file
  file="$(chat_file_for "$1")"
  [ -f "$file" ] && jq -ce 'select(type == "object" and (.id // "") != "")' "$file" 2>/dev/null || printf 'null\n'
}

chat_binding_update() {
  local project="$1" filter="$2" file tmp
  shift 2
  file="$(chat_file_for "$project")"
  [ -f "$file" ] || return 1
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  if jq "$@" "$filter" "$file" >"$tmp" 2>/dev/null; then mv "$tmp" "$file"; else rm -f "$tmp"; return 1; fi
}

# chat_refuse_worker <project> -- a worker never acts as the boss session. Memory
# plugins can start a turn in a new worker before its task arrives; the model
# then took the project for its own boss run. A pane counts as a worker only
# while Herdr shows the recorded agent name there, because pane ids are reused.
chat_refuse_worker() {
  local pane="${HERDR_PANE_ID:-}" home dirs dir name="" agent
  [ -n "$pane" ] || return 0
  home="$(project_home "$1")"
  dirs="$home
$(lane_names "$home" | while IFS= read -r name; do lane_project_for_change "$home" "$name"; done)"
  while IFS= read -r dir; do
    [ -n "$dir" ] && [ -f "$(state_file_for "$dir")" ] || continue
    agent="$(jq -r --arg p "$pane" '[.workers[]?, .worker | select(type == "object" and .pane_id == $p) | .agent // empty][0] // empty' \
      "$(state_file_for "$dir")" 2>/dev/null || true)"
    [ -n "$agent" ] || continue
    [ -n "$name" ] || name="$(herdr_raw agent get "$pane" | jq -r '.result.agent.name // empty' 2>/dev/null || true)"
    [ "$agent" = "$name" ] || continue
    die_json "worker_session" "this session is the worker $agent, not the boss session; do not start, attach or read the inbox here, end your turn and wait for the task"
  done <<<"$dirs"
}

# chat_bind <project> -- bind the calling Herdr pane. A shell pane or a call
# from outside Herdr gives a binding without push target.
chat_bind() {
  local project="$1" pane="${HERDR_PANE_ID:-}" out="" kind="" session="" workspace="" old tmp file
  if [ -n "$pane" ]; then
    out="$(herdr_raw agent get "$pane")" || out=""
    kind="$(jq -r '.result.agent.agent // .result.agent.agent_session.agent // empty' <<<"$out" 2>/dev/null || true)"
    session="$(jq -r '.result.agent.agent_session.value // empty' <<<"$out" 2>/dev/null || true)"
    workspace="$(jq -r '.result.agent.workspace_id // empty' <<<"$out" 2>/dev/null || true)"
    [ -n "$kind" ] || pane=""
  fi
  old="$(chat_binding_json "$project")"
  file="$(chat_file_for "$project")"
  mkdir -p "$(dirname "$file")" || return 1
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  jq -nc --arg id "chat-$(now_ms)-$$" --arg pane "$pane" --arg kind "$kind" --arg session "$session" \
    --arg ws "$workspace" --arg at "$(now_iso)" --argjson old "$old" '
    def n: if . == "" then null else . end;
    # Binding the same session again keeps its id, so nothing is sent twice.
    {id: (if $old != null and $pane != "" and $old.pane_id == $pane and $old.session_id == ($session | n)
          then $old.id else $id end),
     pane_id: ($pane | n), kind: ($kind | n), session_id: ($session | n),
     workspace_id: ($ws | n), bound_at: $at, gone_notified: false,
     supervisor_tab: ($old.supervisor_tab // null), supervisor_pane: ($old.supervisor_pane // null)}' >"$tmp" &&
    mv "$tmp" "$file" || { rm -f "$tmp"; return 1; }
  if [ -n "$pane" ]; then
    journal_append "$project" "chat session bound: $kind in pane $pane"
  else
    journal_append "$project" "chat session bound without push target (no agent session in a Herdr pane)"
  fi
}

CHAT_PROBE=""
CHAT_PROBE_SESSION=""
# chat_session_probe <project> -- set CHAT_PROBE to none (no push target),
# gone, idle, working, blocked or unknown. Only a definite "not found" from
# Herdr or another harness in the pane counts as gone.
chat_session_probe() {
  local project="$1" binding pane kind out code
  CHAT_PROBE="none"
  CHAT_PROBE_SESSION=""
  binding="$(chat_binding_json "$project")"
  pane="$(jq -r '.pane_id // empty' <<<"$binding")"
  [ -n "$pane" ] || return 0
  kind="$(jq -r '.kind // empty' <<<"$binding")"
  if ! out="$(herdr_raw agent get "$pane")"; then
    code="$(jq -r '.error.code // empty' <<<"$out" 2>/dev/null || true)"
    case "$code" in
      *not_found*) CHAT_PROBE="gone" ;;
      *) CHAT_PROBE="unknown" ;;
    esac
    return 0
  fi
  if [ -n "$kind" ] && [ "$(jq -r '.result.agent.agent // empty' <<<"$out" 2>/dev/null)" != "$kind" ]; then
    CHAT_PROBE="gone"
    return 0
  fi
  CHAT_PROBE_SESSION="$(jq -r '.result.agent.agent_session.value // empty' <<<"$out" 2>/dev/null || true)"
  case "$(jq -r '.result.agent.agent_status // empty' <<<"$out" 2>/dev/null)" in
    idle|done) CHAT_PROBE="idle" ;;
    working) CHAT_PROBE="working" ;;
    blocked) CHAT_PROBE="blocked" ;;
    *) CHAT_PROBE="unknown" ;;
  esac
}

chat_notify() {
  local project="$1" body="$2"
  (exec 7>&- 8>&- 9>&-; run_with_deadline 10 herdr notification show "Boss: $(basename "$project")" \
    --body "$body" --sound request) >/dev/null 2>&1
}

# chat_session_gone <project> -- true when a bound session was closed. Shows
# one Herdr notification that names the project.
chat_session_gone() {
  local project="$1"
  # A lane never probes the chat session; it reads what the supervisor of the
  # checkout recorded, so that it holds at the next step boundary too.
  if project_is_lane "$project"; then lane_home_waits_for_chat "$project"; return $?; fi
  chat_session_probe "$project"
  if [ "$CHAT_PROBE" != "gone" ]; then
    if [ "$(chat_binding_json "$project" | jq -r '.gone_notified // false')" = "true" ]; then
      chat_binding_update "$project" '.gone_notified = false' || true
      journal_append "$project" "bound chat session is reachable again"
    fi
    return 1
  fi
  if [ "$(chat_binding_json "$project" | jq -r '.gone_notified // false')" != "true" ]; then
    chat_binding_update "$project" '.gone_notified = true' || true
    journal_append "$project" "bound chat session is closed; no further step starts until boss attach"
    chat_notify "$project" "The chat session of project $(basename "$project") is closed. Work waits after the current step. Open a session there and run: boss attach" || true
  fi
  return 0
}

# chat_hold <project> -- record that the loop waits for a chat session.
chat_hold() {
  state_update "$1" '.status = "waiting_chat_session" | .updated_at = $at' --arg at "$(now_iso)"
  journal_append "$1" "loop waits for a bound chat session at phase $(state_read_json "$1" | jq -r '.phase // "none"')"
}

# --- messages --------------------------------------------------------------

# chat_message_add <project> <kind> <change> <text> <action> <request-id>
#                  <dedupe-key> [<data-json>] -- store one message.
chat_message_add() {
  local project="$1" data="${8:-}"
  [ -n "$data" ] || data='{}'
  inbox_py inbox-add "$project" "$(jq -nc --arg kind "$2" --arg change "$3" --arg text "$4" \
    --arg action "$5" --arg request "$6" --arg key "$7" --argjson data "$data" \
    '{kind: $kind, change: $change, text: $text, action: $action, request_id: $request,
      dedupe_key: $key, data: $data}')" >/dev/null || {
    log "warning: could not store the $2 message for $project"
    return 1
  }
}

chat_messages_text() {
  jq -r '
    .[] | "[\(.id)] \(.kind)" + (if .change then " (change \(.change))" else "" end) +
      " at \(.at)\n\(.text)" + (if .action != "" then "\nNext: \(.action)" else "" end) + "\n"' <<<"$1"
}

# chat_request_message <project> <request-json> -- one message per request.
chat_request_message() {
  local project="$1" req="$2" kind change id text action key msg_kind="decision_needed" data
  id="$(jq -r '.id' <<<"$req")"
  kind="$(jq -r '.kind' <<<"$req")"
  change="$(jq -r '.change // empty' <<<"$req")"
  if [ "$kind" = "worker_question" ]; then
    msg_kind="worker_question"
    key="questions:$(jq -r '[.context.questions[].id] | join(",")' <<<"$req")"
    text="$(jq -r '(if (.context.questions[0].what // "") == "escalation" then "The boss asks about the change:\n" else "The \(.phase // "") worker asks:\n" end) + ([.context.questions[] |
      "\(.id) [\(.category)] \(.question)" +
      ([.options | to_entries[] | "\n  \(.key + 1). \(.value)"] | join("")) +
      "\n  Recommendation: \(.recommendation // "none")"] | join("\n"))' <<<"$req")"
    action="Answer each question by its id: boss answer <question-id> <option number or text> --source operator, or --source chat-boss --reason <why> where you may decide."
    data="$(jq -c '{questions: .context.questions}' <<<"$req")"
  else
    key="request:$id"
    text="$(jq -r '(if .kind == "standstill" then "The worker in phase \(.phase // "-") stands still, but was not stopped (standstill)"
      else "The loop stopped at phase \(.phase // "-") (\(.kind))" end) + " \(.reason)" +
      (if .context.cause.remedy then "\nRemedy: \(.context.cause.remedy)" else "" end) +
      (if (.context.cause.harness_error // null) != null then "\nHarness error: \(.context.cause.harness_error | tojson)" else "" end) +
      (if (.context.cause.worker_output // "") != "" then "\nLast worker output:\n\(.context.cause.worker_output)" else "" end) +
      "\nChoices:" + ([.choices[]? | "\n  \(.id): \(.description // .label)"] | join(""))' <<<"$req")"
    action="Decide with: boss answer $id <choice> --source chat-boss --reason <why>, or --source operator for a choice the operator made."
    data="$(jq -c '{kind: .kind, choices: [.choices[]?.id], cause: (.context.cause // null)}' <<<"$req")"
  fi
  chat_message_add "$project" "$msg_kind" "$change" "$text" "$action" "$id" "$key" "$data"
}

chat_waiter_live() {
  local project="$1" pane="$2" file pid
  for file in "$(chat_waiter_dir_for "$project")"/*; do
    [ -f "$file" ] || continue
    pid="${file##*/}"
    if ! kill -0 "$pid" 2>/dev/null; then
      rm -f "$file"
      continue
    fi
    [ "$(cat "$file" 2>/dev/null)" = "$pane" ] && return 0
  done
  return 1
}

# chat_deliver <project> [final] -- offer undelivered messages to the bound
# session. Codex gets one combined `codex queue` prompt when it is idle; the
# other harnesses read the inbox themselves with `boss inbox --wait`. Nothing
# is ever typed into the pane. With "final" the caller exits and cannot retry.
chat_deliver() {
  local project="$1" final="${2:-}" binding id pane kind messages ids text why="" out after stale queued_ids
  project_is_lane "$project" && return 0
  binding="$(chat_binding_json "$project")"
  pane="$(jq -r '.pane_id // empty' <<<"$binding")"
  [ -n "$pane" ] || return 0
  id="$(jq -r '.id' <<<"$binding")"
  kind="$(jq -r '.kind // empty' <<<"$binding")"
  messages="$(inbox_py inbox-list "$project" 2>/dev/null | jq -c --arg id "$id" 'map(select(.delivered_to != $id))' 2>/dev/null || printf '[]')"
  [ "$messages" != "[]" ] && [ -n "$messages" ] || return 0
  chat_session_probe "$project"
  # chat_session_gone reports a closed session; a running turn reads later.
  [ "$CHAT_PROBE" != "gone" ] || return 0
  if [ "$CHAT_PROBE" = "blocked" ]; then
    why="it shows a dialog"
  elif [ "$kind" = "codex" ]; then
    [ "$CHAT_PROBE" != "working" ] || [ "$final" = "final" ] || return 0
    text="Boss messages for $project. Handle every message with the boss skill, then acknowledge it with: boss inbox --ack <id> --project $project

$(chat_messages_text "$messages")"
    if [ -n "$CHAT_PROBE_SESSION" ] &&
       out="$( (exec 7>&- 8>&- 9>&-; run_with_deadline 20 codex queue --thread "$CHAT_PROBE_SESSION" --message "$text") 2>&1)"; then
      queued_ids="$(jq -r '.[].id' <<<"$messages")"
      # shellcheck disable=SC2086  # message ids contain no spaces
      inbox_py inbox-mark "$project" delivered "$id" $queued_ids >/dev/null
      journal_append "$project" "delivered $(jq length <<<"$messages") message(s) to the bound codex session"
      return 0
    fi
    why="codex queue failed: $(one_line "${out:-no session id}")"
  else
    chat_waiter_live "$project" "$pane" && return 0
    [ "$CHAT_PROBE" != "working" ] || return 0
    why="no boss inbox --wait is running there"
  fi
  # Give a session that just finished its turn time to start waiting again.
  after="$(chat_int_env "${BOSS_CHAT_NOTIFY_AFTER_S:-}" 30)"
  [ "$final" != "final" ] || after=0
  stale="$(jq -r --argjson now "$(date +%s)" --argjson after "$after" '
    .[] | select(.notified_at == null and ($now - (.id | split("-") | last | tonumber)) >= $after) | .id' <<<"$messages")"
  [ -n "$stale" ] || return 0
  chat_notify "$project" "$(jq length <<<"$messages") message(s) wait in project $(basename "$project"): the chat session cannot be woken because ${why:0:200}. Ask it to run: boss inbox" || true
  # shellcheck disable=SC2086  # message ids contain no spaces
  inbox_py inbox-mark "$project" notified "" $stale >/dev/null
  journal_append "$project" "messages kept in the inbox: $why"
}

CHAT_TICK_AT=0
CHAT_TICK_GONE=1
CHAT_DERIVE_AT=0
# chat_tick <project> -- supervisor hook: deadline answers, delivery and the
# closed-session check, throttled. Returns 0 while the bound session is gone.
chat_tick() {
  local project="$1" now
  if project_is_lane "$project"; then
    # Cheap: the supervisor of the checkout recorded whether the session is gone.
    lane_home_waits_for_chat "$project" && return 0
    return 1
  fi
  now="$(now_ms)"
  if [ $((now - CHAT_TICK_AT)) -ge "$(chat_int_env "${BOSS_CHAT_POLL_MS:-}" 3000)" ]; then
    CHAT_TICK_AT="$now"
    questions_apply_deadline "$project" || true
    if [ $((now - CHAT_DERIVE_AT)) -ge 30000 ]; then
      CHAT_DERIVE_AT="$now"
      goal_derive_check "$project" || true
    fi
    chat_deliver "$project" || true
    if chat_session_gone "$project"; then CHAT_TICK_GONE=0; else CHAT_TICK_GONE=1; fi
  fi
  return "$CHAT_TICK_GONE"
}

chat_queue_empty_message() {
  local project="$1" state count
  project_is_lane "$project" && return 0
  lanes_busy "$project" && return 0
  state="$(state_read_json "$project")"
  jq -e '((.parked // []) | length) == 0 and (.pending_request // null) == null' <<<"$state" >/dev/null || return 0
  count="$(jq -r '.archived_total // 0' <<<"$state")"
  chat_message_add "$project" queue_empty "" \
    "The queue has no more work. $count change(s) have been finished in this project." \
    "Tell the operator, or add the next change with: boss queue add <change>" "" "queue-empty:$count"
}

chat_status_json() {
  local project="$1" binding unhandled
  binding="$(chat_binding_json "$project")"
  chat_session_probe "$project"
  unhandled="$(inbox_py inbox-list "$project" 2>/dev/null | jq length 2>/dev/null || printf 0)"
  jq -nc --argjson b "$binding" --arg probe "$CHAT_PROBE" --argjson n "${unhandled:-0}" '
    {bound: ($b != null), kind: $b.kind, pane_id: $b.pane_id, session_id: $b.session_id,
     bound_at: $b.bound_at,
     reachable: (if $probe == "none" then false elif $probe == "gone" then false
                 elif $probe == "unknown" then null else true end),
     session_state: (if $b == null or $probe == "none" then null else $probe end),
     unhandled_messages: $n}'
}

cmd_inbox() {
  local project_name="" json_only=0 wait=0 all=0 ack=0 arg project messages binding pane file
  local -a ids=()
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      --wait) wait=1 ;;
      --all) all=1 ;;
      --ack) ack=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) [ "$ack" -eq 1 ] || usage_error "unexpected argument: $arg"; ids+=("$arg") ;;
    esac
  done
  project="$(resolve_project "$project_name")"
  chat_refuse_worker "$project"
  if [ "$ack" -eq 1 ]; then
    local result unknown
    [ "${#ids[@]}" -gt 0 ] || usage_error "usage: boss inbox --ack <message-id>... [--project <path>] [--json]"
    result="$(inbox_py inbox-mark "$project" handled "${BOSS_ACK_SOURCE:-chat}" "${ids[@]}")" ||
      die_json "inbox_write_failed" "cannot update the inbox of $project"
    unknown="$(jq -r '.unknown | join(", ")' <<<"$result")"
    [ -z "$unknown" ] || die_json "message_not_found" "no message with id $unknown in $project"
    if [ "$json_only" -eq 1 ]; then
      jq -c '{status: "handled", ids: [.changed[].id]}' <<<"$result"
    else
      printf 'handled: %s\n' "${ids[*]}"
    fi
    return 0
  fi
  pane="${HERDR_PANE_ID:-}"
  if [ "$wait" -eq 1 ]; then
    file="$(chat_waiter_dir_for "$project")/$$"
    mkdir -p "$(dirname "$file")" && printf '%s\n' "$pane" >"$file" ||
      die_json "inbox_wait_failed" "cannot register the waiting session in $project"
    trap 'rm -f "'"$file"'"; release_project_lock_on_exit' EXIT
  fi
  while :; do
    binding="$(chat_binding_json "$project")"
    if [ "$wait" -eq 1 ] && [ -n "$pane" ] &&
       [ "$(jq -r --arg p "$pane" '.pane_id != null and .pane_id != $p' <<<"$binding")" = "true" ]; then
      if [ "$json_only" -eq 1 ]; then
        jq -nc '{status: "rebound", messages: []}'
      else
        printf 'another session is bound to this project now; stop waiting here\n'
      fi
      return 0
    fi
    if [ "$all" -eq 1 ] && [ "$wait" -eq 0 ]; then
      messages="$(inbox_py inbox-list "$project" all)" || die_json "inbox_read_failed" "cannot read the inbox of $project"
    else
      messages="$(inbox_py inbox-list "$project")" || die_json "inbox_read_failed" "cannot read the inbox of $project"
    fi
    if [ "$wait" -eq 0 ] || [ "$messages" != "[]" ]; then break; fi
    sleep_ms "$(chat_int_env "${BOSS_INBOX_POLL_MS:-}" 1000)"
  done
  if [ "$messages" != "[]" ] && [ "$binding" != "null" ] && [ "$(jq -r '.pane_id // empty' <<<"$binding")" = "$pane" ]; then
    # shellcheck disable=SC2046  # message ids contain no spaces
    inbox_py inbox-mark "$project" delivered "$(jq -r '.id' <<<"$binding")" $(jq -r '.[].id' <<<"$messages") >/dev/null || true
  fi
  if [ "$json_only" -eq 1 ]; then
    jq -nc --arg project "$project" --argjson m "$messages" '{project: $project, status: "ok", messages: $m}'
  elif [ "$messages" = "[]" ]; then
    printf 'no unhandled messages\n'
  else
    chat_messages_text "$messages"
    printf 'Acknowledge a handled message with: boss inbox --ack <id>\n'
  fi
}

chat_binding_note() {
  jq -r '
    if .pane_id == null then
      "No push target: this is no agent session in a Herdr pane. Messages stay readable with: boss inbox"
    elif .kind == "codex" then "Messages are queued into this Codex session."
    elif .kind == "claude" or .kind == "opencode" then
      "Run in the background and start it again after each wake: boss inbox --wait"
    else "Unknown harness \(.kind): messages cause a Herdr notification only. Read them with: boss inbox" end' <<<"$1"
}

# chat_supervisor_launch <project> -- run boss supervise in its own Herdr tab,
# or detached when Herdr has no tab for it. Prints herdr or detached.
chat_supervisor_launch() {
  local project="$1" binding tab pane ws created cmd
  binding="$(chat_binding_json "$project")"
  # The supervisor of a project never inherits a queue run: with one, no change
  # would run in its own worktree.
  cmd="$(printf 'env -u BOSS_QUEUE_RUN_ID -u BOSS_QUEUE_LAUNCH_ID bash %q supervise --project %q' "$BOSS_RUNTIME_BIN" "$project")"
  if [ "${HERDR_ENV:-}" = "1" ] && command -v herdr >/dev/null 2>&1; then
    tab="$(jq -r '.supervisor_tab // empty' <<<"$binding")"
    pane="$(jq -r '.supervisor_pane // empty' <<<"$binding")"
    if [ -z "$pane" ] || ! tab_is_live "$tab"; then
      pane=""
      ws="$(jq -r '.workspace_id // empty' <<<"$binding")"
      [ -n "$ws" ] || ws="$(ensure_workspace "$project" "$(basename "$project")" 2>/dev/null)" || ws=""
      if [ -n "$ws" ] && created="$(herdr_raw tab create --workspace "$ws" --cwd "$project" --label "Boss" --no-focus)"; then
        pane="$(jq -r '.result.root_pane.pane_id // empty' <<<"$created")"
        tab="$(jq -r '.result.tab.tab_id // .result.root_pane.tab_id // empty' <<<"$created")"
      fi
    fi
    if [ -n "$pane" ] && herdr_raw pane run "$pane" "$cmd" >/dev/null; then
      chat_binding_update "$project" '.supervisor_tab = $t | .supervisor_pane = $p' --arg t "$tab" --arg p "$pane" || true
      printf 'herdr\n'
      return 0
    fi
  fi
  python3 - "$BOSS_RUNTIME_BIN" "$project" <<'PY' || return 1
import os, subprocess, sys
binary, project = sys.argv[1:3]
env = {k: v for k, v in os.environ.items() if k not in ("BOSS_QUEUE_RUN_ID", "BOSS_QUEUE_LAUNCH_ID")}
with open(project + "/.boss/supervisor-start.log", "w") as log:
    subprocess.Popen(["bash", binary, "supervise", "--project", project], cwd=project, env=env,
                     start_new_session=True, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
PY
  printf 'detached\n'
}

cmd_start() {
  local project_name="" json_only=0 arg project status="already_running" launched="" waited=0 limit binding out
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
  config_json "$project" >/dev/null || exit 1
  resolve_role_runner "$project" apply "" "" >/dev/null || exit 1
  git_repo_check "$project"
  chat_refuse_worker "$project"
  chat_bind "$project" || die_json "chat_bind_failed" "cannot record the chat session for $project"
  if ! supervisor_lock_held "$project"; then
    status="started"
    launched="$(chat_supervisor_launch "$project")" || die_json "supervisor_start_failed" "cannot start boss supervise for $project"
    limit="$(chat_int_env "${BOSS_START_WAIT_MS:-}" 15000)"
    until supervisor_lock_held "$project"; do
      [ "$waited" -lt "$limit" ] || die_json "supervisor_start_failed" \
        "boss supervise did not start within ${limit}ms; look at the Boss tab or $project/.boss/supervisor-start.log"
      sleep_ms 200
      waited=$((waited + 200))
    done
  fi
  binding="$(chat_binding_json "$project")"
  out="$(jq -nc --arg project "$project" --arg status "$status" --arg launched "$launched" --argjson b "$binding" \
    --arg note "$(chat_binding_note "$binding")" --argjson chat "$(chat_status_json "$project")" '
    {project: $project, status: $status, supervisor: (if $launched == "" then "existing" else $launched end),
     supervisor_tab: $b.supervisor_tab, push_target: ($b.pane_id != null), chat: $chat, note: $note}')"
  if [ "$json_only" -eq 1 ]; then
    printf '%s\n' "$out"
  else
    jq -r '"boss \(.status) for \(.project) (supervisor: \(.supervisor))", .note' <<<"$out"
  fi
}

cmd_attach() {
  local project_name="" json_only=0 arg project binding messages running=false open out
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
  chat_refuse_worker "$project"
  chat_bind "$project" || die_json "chat_bind_failed" "cannot record the chat session for $project"
  binding="$(chat_binding_json "$project")"
  messages="$(inbox_py inbox-list "$project")" || die_json "inbox_read_failed" "cannot read the inbox of $project"
  if [ "$messages" != "[]" ] && [ "$(jq -r '.pane_id // empty' <<<"$binding")" != "" ]; then
    # shellcheck disable=SC2046  # message ids contain no spaces
    inbox_py inbox-mark "$project" delivered "$(jq -r '.id' <<<"$binding")" $(jq -r '.[].id' <<<"$messages") >/dev/null || true
  fi
  open="$(questions_open_json "$project" "")"
  supervisor_lock_held "$project" && running=true
  out="$(jq -nc --arg project "$project" --argjson b "$binding" --argjson m "$messages" --argjson q "$open" \
    --argjson running "$running" --arg note "$(chat_binding_note "$binding")" '
    {project: $project, status: "attached", push_target: ($b.pane_id != null), kind: $b.kind, pane_id: $b.pane_id,
     supervisor_running: $running, messages: $m, open_questions: $q, note: $note}')"
  if [ "$json_only" -eq 1 ]; then
    printf '%s\n' "$out"
    return 0
  fi
  jq -r '"this session is now the boss of \(.project)", .note,
    (if .supervisor_running then empty else "The supervisor is not running; start it with: boss start" end)' <<<"$out"
  [ "$messages" = "[]" ] || chat_messages_text "$messages"
  jq -r '.open_questions[]? | "open question \(.id) (change \(.change), \(.category)): \(.question)"' <<<"$out"
}

# --- worker questions ------------------------------------------------------

# questions_open_json <project> <change> -- unanswered questions, of one change
# or of all changes when <change> is empty.
questions_open_json() {
  state_read_json "$1" | jq -c --arg c "$2" '[(.questions // [])[] | select(.answer == null and ($c == "" or .change == $c))]'
}

# worker_turn_note <project> <change> <what> <role> -- remember which turn runs
# so that a question can return to the same place.
worker_turn_note() {
  state_update "$1" '.worker_turn = {change: $c, what: $w, role: $r, at: $at}' \
    --arg c "$2" --arg w "$3" --arg r "$4" --arg at "$(now_iso)"
}

cmd_ask() {
  local project_name="" json_only=0 arg project question="" category="" recommend="" options='[]' change=""
  local state id seq active="" worker manual=false record
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      --category) category="${1:-}"; [ $# -gt 0 ] && shift ;;
      --option) options="$(jq -c --arg o "${1:-}" '. + [$o]' <<<"$options")"; [ $# -gt 0 ] && shift ;;
      --recommend) recommend="${1:-}"; [ $# -gt 0 ] && shift ;;
      --change) change="${1:-}"; [ $# -gt 0 ] && shift ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) [ -z "$question" ] || usage_error "unexpected argument: $arg"; question="$arg" ;;
    esac
  done
  [ -n "$question" ] || usage_error "usage: boss ask \"<question>\" --category technical|product|irreversible [--option <text>]... [--recommend <option number or text>] [--change <change>] [--project <path>]"
  # An unknown category must not let the session decide something it may not.
  case "$category" in technical|product|irreversible) ;; *) category="product" ;; esac
  project="$(resolve_project "$project_name")"
  state="$(state_read_json "$project")"
  active="$(jq -r '.active_change // .active.change // empty' <<<"$state")"
  if [ -z "$active" ] || { [ -n "$change" ] && [ "$change" != "$active" ]; }; then
    # A worker outside the loop (boss plan start) names its change itself.
    [ -n "$change" ] || die_json "no_active_change" "no change is active in $project; name one with --change <change>"
    manual=true
    worker="$(jq -nc --arg p "${HERDR_PANE_ID:-}" '{pane_id: (if $p == "" then null else $p end)}')"
  else
    change="$active"
    worker="$(jq -c '(.worker_turn.role // "") as $r | (.workers[$r] // .worker // {}) | {pane_id, tab_id, session_id, agent}' <<<"$state")"
  fi
  record="$(jq -nc --arg change "$change" --arg q "$question" --arg cat "$category" --argjson options "$options" \
    --arg rec "$recommend" --arg at "$(now_iso)" --argjson at_s "$(chat_now_s)" --argjson manual "$manual" --argjson worker "$worker" '
    {change: $change, category: $cat, question: $q, options: $options,
     recommendation: (if $rec == "" then null
       elif ($rec | test("^[0-9]+$")) and ($rec | tonumber) >= 1 and ($rec | tonumber) <= ($options | length)
       then $options[($rec | tonumber) - 1] else $rec end),
     asked_at: $at, asked_at_s: $at_s, manual: $manual, worker: $worker, answer: null, delivered_at: null}')"
  state_update "$project" '
    ((.question_seq // 0) + 1) as $n
    | .question_seq = $n
    | (($q.manual and (.plan_ahead.change // "") == $q.change)) as $ahead
    | ($q + {id: ("q-\($lp)\($n)-\($q.asked_at_s)"), token: $token, phase: (if $q.manual then "plan" else .phase end),
             ahead: $ahead,
             what: (if $ahead then (.plan_ahead.step | if . == "explore" or . == "clarify" then "explore" else "propose" end) else (.worker_turn.what // "apply") end),
             role: (if $ahead then "plan" else (.worker_turn.role // "apply") end)}) as $new
    | .questions = ((.questions // []) + [$new])
    | .updated_at = $q.asked_at
  ' --argjson q "$record" --arg token "$$-$(now_ms)" --arg lp "$(lane_id_part "$project")" ||
    die_json "state_write_failed" "could not record the question in $project"
  record="$(state_read_json "$project" | jq -c --arg q "$question" --arg c "$change" '[.questions[] | select(.question == $q and .change == $c)] | last')"
  id="$(jq -r '.id // empty' <<<"$record")"
  [ -n "$id" ] || die_json "state_write_failed" "could not record the question in $project"
  journal_append "$project" "worker question $id ($category) for $change: $question"
  if [ "$manual" = "true" ]; then
    chat_request_message "$project" "$(jq -nc --argjson q "$record" '{id: $q.id, kind: "worker_question", change: $q.change, phase: "plan", context: {questions: [$q]}}')" || true
  fi
  if [ "$json_only" -eq 1 ]; then
    jq -nc --argjson q "$record" '{status: "asked", id: $q.id, category: $q.category, change: $q.change}'
  else
    printf 'question %s recorded as %s. Raise further questions if needed, then end your turn; the answer arrives in this session.\n' "$id" "$category"
  fi
}

# turn_raised_question <project> <change> -- true when the settled turn left
# open questions. The interrupted dispatch is reopened, so that the answer is
# not mistaken for a prompt with unknown delivery.
turn_raised_question() {
  local project="$1" change="$2"
  [ "$(questions_open_json "$project" "$change")" != "[]" ] || return 1
  state_update "$project" '
    (if (.resume_dispatch | type) == "object" then del(.resume_dispatch.delivery) else . end)
    | (if .review_checkpoint.state? == "dispatching" then .review_checkpoint.state = "pending" else . end)'
}

# question_pause <project> <change> <phase> -- turn the open questions of the
# active change into one operator request.
question_pause() {
  local project="$1" change="$2" phase="$3" open result
  open="$(questions_open_json "$project" "$change")"
  result="$(jq -nc --arg change "$change" --arg phase "$phase" --argjson q "$open" --arg at "$(now_iso)" \
    '{status: "worker_question", change: $change, phase: $phase, questions: $q, at: $at}')"
  pause_change "$project" "because the worker asks: $(jq -r '[.[] | "\(.id) \(.question)"] | join("; ")' <<<"$open")" "$result" "$result"
}

# questions_answered <project> <change> <what> -- answered questions whose
# answer has not reached the worker yet; fails when there are none.
questions_answered() {
  state_read_json "$1" | jq -ce --arg c "$2" --arg w "$3" '
    [(.questions // [])[] | select(.change == $c and .what == $w and .answer != null and .delivered_at == null)]
    | select(length > 0)'
}

questions_mark_delivered() {
  local project="$1" change="$2" what="$3"
  questions_answered "$project" "$change" "$what" >/dev/null || return 0
  state_update "$project" '
    .questions |= map(if .change == $c and .what == $w and .answer != null and .delivered_at == null
      then .delivered_at = $at else . end)' --arg c "$change" --arg w "$what" --arg at "$(now_iso)"
}

# question_answer_prompt <project> <change> <what> <original-prompt> <runner> -- prompt
# that carries answers back. The session that asked gets only question and
# answer; a new session also gets the original prompt as handover.
question_answer_prompt() {
  local project="$1" change="$2" what="$3" original="$4" runner="${5:-null}" answered pane tab current role alive=0
  answered="$(questions_answered "$project" "$change" "$what")" || return 1
  role="$(jq -r '.[0].role' <<<"$answered")"
  pane="$(jq -r '.[0].worker.pane_id // empty' <<<"$answered")"
  tab="$(jq -r '.[0].worker.tab_id // empty' <<<"$answered")"
  # ensure_role_worker replaces a worker whose runner settings changed.
  current="$(state_read_json "$project" | jq -r --arg r "$role" --argjson runner "$runner" \
    --arg fp "$(runner_config_fingerprint "$runner")" '
      .workers[$r] // {} | select(.runner == $runner.name and .config_fingerprint == $fp) | .pane_id // empty')"
  if [ -n "$pane" ] && [ "$pane" = "$current" ] && { tab_is_live "$tab" || [ -n "$(agent_state_of "$pane")" ]; }; then
    alive=1
  fi
  if [ "$alive" -ne 1 ]; then
    [ -z "$original" ] || printf '%s\n\n' "$original"
    printf 'Handover: an earlier worker session for change "%s" is gone. Its work so far is in this checkout; look at git status and git diff before you continue, and do not start over.\n' "$change"
    printf 'That worker had raised the questions below.\n'
  fi
  printf 'The questions about change "%s" were answered:\n' "$change"
  jq -r '.[] | "\nQuestion \(.id): \(.question)\nAnswer (\(.answer.source)): \(.answer.choice)" +
    (if (.answer.reason // "") != "" then "\nReason: \(.answer.reason)" else "" end)' <<<"$answered"
  printf '\nContinue your work where you stopped and follow these answers. The rules of the earlier prompt still apply.\n'
  worker_question_instruction
  printf 'End your turn when done or blocked.\n'
}

# question_store_answer <project> <question-id> <choice> <source> <reason> --
# record one answer. The request of the active or parked change counts as
# answered once all of its questions are.
question_store_answer() {
  local project="$1" id="$2" choice="$3" source="$4" reason="$5" at change rid
  at="$(now_iso)"
  state_update "$project" '
    {choice: $c, source: $s, reason: (if $r == "" then null else $r end), answered_at: $at} as $a
    | .questions |= map(if .id == $id and .answer == null then .answer = $a else . end)
    | ([.questions[] | select(.answer == null) | .id]) as $open
    | (if .pending_request.kind? == "worker_question" and .pending_request.answer == null
         and all(.pending_request.context.questions[]; .id as $q | $open | index($q) == null)
       then .pending_request.status = "answered"
         | .pending_request.answer = {choice: "answered", source: $s, answered_at: $at}
       else . end)
    | .updated_at = $at
  ' --arg id "$id" --arg c "$choice" --arg s "$source" --arg r "$reason" --arg at "$at" || return 1
  change="$(state_read_json "$project" | jq -r --arg id "$id" '.questions[] | select(.id == $id) | .change')"
  journal_append "$project" "question $id answered: $choice (source $source${reason:+, reason: $reason})"
  event_emit "$project" "question-answered" "$change" "" "$source" "$id" "question $id answered: $choice (source $source)" \
    "$(jq -nc --arg c "$choice" --arg s "$source" --arg r "$reason" '{choice: $c, source: $s, reason: $r}')" || true
  chat_questions_handled "$project" "$source"
}

# chat_questions_handled <project> <source> -- a question message is handled
# once every question in it is answered.
chat_questions_handled() {
  local project="$1" source="$2" open ids
  open="$(questions_open_json "$project" "")"
  ids="$(inbox_py inbox-list "$project" | jq -r --argjson open "$open" '
    ($open | map(.id)) as $o | .[] | select(.kind == "worker_question")
    | select(all(.data.questions[]?; .id as $q | $o | index($q) == null)) | .id')"
  # shellcheck disable=SC2086  # message ids contain no spaces
  [ -z "$ids" ] || inbox_py inbox-mark "$project" handled "$source" $ids >/dev/null
}

# answer_question <project> <id> <choice> <source> <reason> <json-only> --
# validate and record the answer to one worker question.
answer_question() {
  local project="$1" id="$2" choice="$3" source="$4" reason="$5" json_only="$6" q stored resolved already=false category
  q="$(state_read_json "$project" | jq -c --arg id "$id" '[(.questions // [])[] | select(.id == $id)] | first // null')"
  if [ "$q" = "null" ]; then
    if [ "$(questions_open_json "$project" "")" = "[]" ] && ! state_read_json "$project" | jq -e '.pending_request != null' >/dev/null; then
      die_json "no_pending_request" "no question or operator request is open for $project" "$(jq -nc --arg id "$id" '{request_id: $id}')"
    fi
    die_json "request_not_found" "no open question with id '$id' in $project" "$(jq -nc --arg id "$id" '{request_id: $id}')"
  fi
  if ! resolved="$(jq -er --arg c "$choice" '
      if ($c | test("^[0-9]+$")) and (.options | length) > 0 then .options[($c | tonumber) - 1 | if . < 0 then 1e6 else . end] else $c end' <<<"$q")"; then
    die_json "invalid_request_choice" "question $id has no option $choice" \
      "$(jq -c --arg id "$id" --arg c "$choice" '{request_id: $id, choice: $c, choices: .options}' <<<"$q")"
  fi
  category="$(jq -r '.category' <<<"$q")"
  stored="$(jq -r '.answer.choice // empty' <<<"$q")"
  if [ -n "$stored" ]; then
    [ "$stored" = "$resolved" ] || die_json "request_already_answered" "question $id was already answered with '$stored'" \
      "$(jq -nc --arg id "$id" --arg s "$stored" --arg c "$resolved" '{request_id: $id, answered_choice: $s, requested_choice: $c}')"
    already=true
  else
    answer_authority_check "$project" "$id" "$category" "$source" "$reason"
    question_store_answer "$project" "$id" "$resolved" "$source" "$reason" ||
      die_json "state_write_failed" "could not record the answer for question $id in $project"
    # A question of a plan made ahead is answered with the propose prompt.
    if [ "$(jq -r '.manual' <<<"$q")" = "true" ] && [ "$(jq -r '.ahead // false' <<<"$q")" != "true" ]; then question_answer_manual "$project" "$id"; fi
  fi
  q="$(state_read_json "$project" | jq -c --arg id "$id" '.questions[] | select(.id == $id)')"
  if [ "$json_only" -eq 1 ]; then
    jq -nc --arg project "$project" --argjson q "$q" --argjson already "$already" '
      {project: $project, status: "answered", request_id: $q.id, choice: $q.answer.choice, source: $q.answer.source,
       reason: $q.answer.reason, change: $q.change, already_answered: $already, question: $q}'
  elif [ "$already" = "true" ]; then
    printf 'already answered: %s %s\n' "$id" "$resolved"
  else
    printf 'answered: %s %s (a running supervisor continues change %s)\n' "$id" "$resolved" "$(jq -r '.change' <<<"$q")"
  fi
}

# answer_authority_check <project> <id> <category> <source> <reason> -- who may
# decide what. This guards against mistakes; the source is not proof.
answer_authority_check() {
  local project="$1" id="$2" category="$3" source="$4" reason="$5" extra
  [ "$source" = "chat-boss" ] || return 0
  extra="$(jq -nc --arg id "$id" --arg c "$category" '{request_id: $id, category: $c}')"
  if [ "$category" = "irreversible" ]; then
    die_json "operator_decision_required" "$id is irreversible; only the operator may answer it (--source operator)" "$extra"
  fi
  if [ "$(config_questions_json "$project" | jq -r '.technical_decisions')" = "operator" ]; then
    die_json "operator_decision_required" "this project leaves every decision to the operator; relay the operator's choice with --source operator" "$extra"
  fi
  [ -n "$reason" ] || die_json "reason_required" "an answer with source chat-boss needs --reason <why>" "$extra"
}

# question_answer_manual <project> <id> -- a worker outside the loop has no run
# that delivers the answer, so it is prompted directly.
question_answer_manual() {
  local project="$1" id="$2" q pane text
  q="$(state_read_json "$project" | jq -c --arg id "$id" '.questions[] | select(.id == $id)')"
  pane="$(jq -r '.worker.pane_id // empty' <<<"$q")"
  text="$(jq -r '"Your question \(.id) was answered.\nQuestion: \(.question)\nAnswer (\(.answer.source)): \(.answer.choice)" +
    (if .answer.reason then "\nReason: \(.answer.reason)" else "" end) + "\nContinue your work where you stopped."' <<<"$q")"
  if [ -n "$pane" ] && herdr_raw agent prompt "$pane" "$text" >/dev/null; then
    state_update "$project" '.questions |= map(if .id == $id then .delivered_at = $at else . end)' --arg id "$id" --arg at "$(now_iso)"
  else
    printf 'warning: the answer is stored, but the worker of %s could not be prompted; pass it on in its tab\n' "$id" >&2
  fi
}

# questions_apply_deadline <project> -- with unanswered = "deadline", answer
# overdue product questions with their recommendation.
questions_apply_deadline() {
  local project="$1" cfg due line id rec minutes
  state_read_json "$project" | jq -e 'any((.questions // [])[]; .answer == null)' >/dev/null 2>&1 || return 0
  cfg="$(config_questions_json "$project")" || return 1
  [ "$(jq -r '.unanswered' <<<"$cfg")" = "deadline" ] || return 0
  minutes="$(jq -r '.deadline_min' <<<"$cfg")"
  due="$(questions_open_json "$project" "" | jq -c --argjson now "$(chat_now_s)" --argjson s "$((minutes * 60))" '
    .[] | select(.category == "product" and (.recommendation // "") != "" and ($now - .asked_at_s) >= $s)')"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    id="$(jq -r '.id' <<<"$line")"
    rec="$(jq -r '.recommendation' <<<"$line")"
    question_store_answer "$project" "$id" "$rec" "deadline" "not answered within $minutes minutes; followed the recommendation"
  done <<<"$due"
}

# --- parking ---------------------------------------------------------------

chat_other_work_ready() {
  local project="$1" active="$2" queued
  # With parallel changes the lanes take the other work; nothing is parked.
  if lanes_mode "$project"; then return 1; fi
  [ -z "$(parked_ready_change "$project")" ] || return 0
  queued="$(next_change_for_excluding "$project" "$active" queue)"
  [ -z "$queued" ] || return 0
  # The runtime derives nothing from the goal; the chat session queues it.
  return 1
}

# question_park_due <project> [timing] -- true when the active change waits for the
# operator and the project rule says that the queue goes on without it.
question_park_due() {
  local project="$1" cfg state open active now
  state="$(state_read_json "$project")"
  jq -e '.pending_request.kind? == "worker_question" and .pending_request.answer == null
    and .pending_request.park_failed_at == null' <<<"$state" >/dev/null 2>&1 || return 1
  active="$(jq -r '.active_change // empty' <<<"$state")"
  cfg="$(config_questions_json "$project")" || return 1
  now="$(chat_now_s)"
  # Technical questions the session may decide itself never park a change.
  open="$(questions_open_json "$project" "$active" | jq -c --argjson cfg "$cfg" \
    'map(select(.category != "technical" or $cfg.technical_decisions == "operator"))')"
  [ "$open" != "[]" ] || return 1
  if [ "$(jq -r '.unanswered' <<<"$cfg")" = "deadline" ]; then
    jq -e --argjson now "$now" --argjson s "$(($(jq -r '.deadline_min' <<<"$cfg") * 60))" \
      'any(.[]; ($now - .asked_at_s) >= $s)' <<<"$open" >/dev/null
    return
  fi
  # A short grace lets the session answer from goal or specs before the switch.
  jq -e --argjson now "$now" --argjson s "$(chat_int_env "${BOSS_PARK_GRACE_S:-}" 120)" \
    'any(.[]; ($now - .asked_at_s) >= $s)' <<<"$open" >/dev/null || return 1
  [ "${2:-}" = "timing" ] || chat_other_work_ready "$project" "$active"
}

# parked_ready_change <project> -- first parked change without open questions.
parked_ready_change() {
  state_read_json "$1" | jq -r '
    [(.questions // [])[] | select(.answer == null) | .change] as $open
    | [(.parked // [])[] | .change | select(. as $c | $open | index($c) == null)] | first // empty'
}

# State that belongs to one change and travels with it while it is parked.
PARK_KEYS='["phase","branch","base_branch","started_at","phase_started_at","change_runners","workers","worker","review_worker","plan_worker","apply_fix_rounds","review_window_shas","budget_overrides","pending_fix","resume_dispatch","review_checkpoint","last_test","last_review","review_last","model","model_pin","derived_from_goal","active","unattended_budget","worker_turn","plan","escalation"]'

# queue_file_set_aside <project> <copy> -- the queue belongs to the checkout,
# not to a branch: keep its text and make the tracked file clean for a switch.
queue_file_set_aside() {
  local project="$1" copy="$2" file="$1/openspec/queue.md"
  rm -f "$copy"
  [ -f "$file" ] || return 0
  cp "$file" "$copy" || return 1
  if git -C "$project" cat-file -e HEAD:openspec/queue.md 2>/dev/null; then
    git -C "$project" checkout -q HEAD -- openspec/queue.md 2>/dev/null
  else
    git -C "$project" rm -q --cached --ignore-unmatch openspec/queue.md >/dev/null 2>&1
    rm -f "$file"
  fi
}

# ignore_file_set_aside <project> -- drop the uncommitted boss lines from
# .gitignore, which would block a branch switch. Other edits stay untouched.
ignore_file_set_aside() {
  local project="$1" file="$1/.gitignore" own committed
  [ -f "$file" ] || return 0
  own="$(grep -vxF -e '.boss/' -e 'boss.toml' "$file" || true)"
  committed="$(git -C "$project" show HEAD:.gitignore 2>/dev/null | grep -vxF -e '.boss/' -e 'boss.toml' || true)"
  [ "$own" = "$committed" ] || return 0
  if git -C "$project" cat-file -e HEAD:.gitignore 2>/dev/null; then
    git -C "$project" checkout -q HEAD -- .gitignore 2>/dev/null
  else
    rm -f "$file"
  fi
}

queue_file_put_back() {
  local project="$1" copy="$2"
  [ -f "$copy" ] || return 0
  mkdir -p "$project/openspec" && cat "$copy" >"$project/openspec/queue.md" && rm -f "$copy"
}

# park_active_change <project> -- keep the unfinished work in a commit on the
# change branch and free the checkout. On failure the change stays active and
# the chat session is told the cause.
park_active_change() {
  local project="$1" state change branch base tip sha="" cause="" guard copy at rid
  state="$(state_read_json "$project")"
  change="$(jq -r '.active_change' <<<"$state")"
  branch="$(jq -r '.branch' <<<"$state")"
  base="$(jq -r '.base_branch' <<<"$state")"
  copy="$(state_dir_for "$project")/queue.parking"
  at="$(now_iso)"
  tip="$(git -C "$project" rev-parse HEAD 2>/dev/null)" || cause="cannot read the change branch"
  if [ -z "$cause" ]; then
    guard="$(dirty_guard_result_json "$project")"
    case "$(jq -r '.kind' <<<"$guard")" in
      clean) ;;
      dirty) cause="unrelated uncommitted files: $(jq -r '.paths | join(", ")' <<<"$guard")" ;;
      *) cause="$(jq -r '.error // "working-tree snapshot failed"' <<<"$guard")" ;;
    esac
  fi
  if [ -z "$cause" ]; then
    queue_file_set_aside "$project" "$copy" || cause="cannot set openspec/queue.md aside"
    if [ -z "$cause" ] && ! sha="$(git_commit_all "$project" "chore(boss): parked $change (unfinished, waits for an answer)" "$change")"; then
      cause="the commit was rejected: $(git_commit_error_text "$project")"
      git -C "$project" reset -q >/dev/null 2>&1 || true
    fi
    [ "$sha" != "$tip" ] || sha=""
    if [ -z "$cause" ] && ! guard="$(git -C "$project" checkout -q "$base" 2>&1)"; then
      cause="cannot check out $base: $(one_line "$guard")"
      [ -z "$sha" ] || git -C "$project" reset -q "$tip" >/dev/null 2>&1 || true
    fi
    queue_file_put_back "$project" "$copy"
    ensure_project_ignores "$project"
  fi
  rid="$(jq -r '.pending_request.id' <<<"$state")"
  if [ -n "$cause" ]; then
    state_update "$project" '.pending_request.park_failed_at = $at | .pending_request.park_error = $cause | .updated_at = $at' \
      --arg at "$at" --arg cause "$cause"
    journal_append "$project" "change $change was not parked and stays active: $cause"
    chat_message_add "$project" standstill "$change" \
      "Change $change could not be parked and stays active, so the queue waits. Cause: $cause" \
      "Remove the cause or get the open question answered." "" "park-failed:$rid" || true
    return 1
  fi
  state_update "$project" '
    . as $s
    | .parked = ((.parked // []) + [{change: $c, parked_at: $at, commit: (if $sha == "" then null else $sha end), tip: $tip,
        request: $s.pending_request, state: ($s | with_entries(select(.key | IN($keys[]))))}])
    | .last_request = ($s.pending_request + {status: "parked"})
    | .pending_request = null
    | .status = "idle" | .paused = false
    | .last_result = {status: "parked", change: $c, at: $at}
    | .updated_at = $at' --arg c "$change" --arg at "$at" --arg sha "$sha" --arg tip "$tip" --argjson keys "$PARK_KEYS" &&
    state_clear_active_change "$project" || die_json "state_write_failed" "cannot record the parked change $change"
  queue_set_status "$project" "$change" parked
  journal_append "$project" "parked change $change on $branch${sha:+ at ${sha:0:7}}; its question stays open and the queue continues"
  event_emit "$project" "change-parked" "$change" "" "parked" "$rid" "parked change $change; its question stays open" || true
}

# state_clear_active_change <project> -- reset everything that belongs to the
# change which leaves the checkout.
state_clear_active_change() {
  state_update "$1" '
    .active_change = null | .phase = null | .branch = null | .base_branch = null | .active = null
    | .change_runners = null | .workers = {} | .worker = null | .review_worker = null | .plan_worker = null
    | .apply_fix_rounds = 0 | .review_window_shas = [] | .budget_overrides = {} | .pending_fix = null
    | .resume_dispatch = null | .review_checkpoint = null | .quota_resume = null | .phase_started_at = null | .escalation = null
    | .worker_turn = null | .derived_from_goal = false'
}

# unpark_change <project> <change> -- bring a parked change back at its stored
# phase and undo the parking commit, so that the final history stays clean.
unpark_change() {
  local project="$1" change="$2" entry branch base tip copy err subject
  entry="$(state_read_json "$project" | jq -c --arg c "$change" 'first(.parked[] | select(.change == $c))')"
  branch="$(jq -r '.state.branch' <<<"$entry")"
  base="$(jq -r '.state.base_branch' <<<"$entry")"
  tip="$(jq -r '.tip' <<<"$entry")"
  copy="$(state_dir_for "$project")/queue.parking"
  queue_file_set_aside "$project" "$copy"
  ignore_file_set_aside "$project"
  if ! err="$(git -C "$project" checkout -q "$branch" 2>&1)"; then
    queue_file_put_back "$project" "$copy"
    ensure_project_ignores "$project"
    die_json "branch_checkout_failed" "cannot check out the parked branch $branch: $(one_line "$err")"
  fi
  # Without own commits the change continues on the current base branch, so that
  # it is built and tested on what was finished meanwhile. A conflict keeps the
  # old base; the merge at archive time then reports it.
  if git -C "$project" merge-base --is-ancestor "$tip" "$base" 2>/dev/null; then
    git -C "$project" -c user.name="${BOSS_GIT_AUTHOR_NAME:-boss}" -c user.email="${BOSS_GIT_AUTHOR_EMAIL:-boss@localhost}" \
      rebase -q "$base" >/dev/null 2>&1 || git -C "$project" rebase --abort >/dev/null 2>&1 || true
  fi
  state_update "$project" '
    first(.parked[] | select(.change == $c)) as $p
    | . + $p.state
    | .active_change = $c
    | .parked |= map(select(.change != $c))
    | .last_request = ($p.request + {status: "consumed", resolution: "answered", resolved_at: $at})
    | .status = "running" | .paused = false
    | .last_result = {status: "unparked", change: $c, at: $at}
    | .updated_at = $at' --arg c "$change" --arg at "$(now_iso)" ||
    die_json "state_write_failed" "cannot restore the parked change $change"
  # Undoing the commit makes the parked files dirty again; they are own work.
  state_begin_worker_turn "$project"
  subject="$(git -C "$project" log -1 --format=%s 2>/dev/null)"
  case "$subject" in
    "chore(boss): parked $change "*) git -C "$project" reset -q HEAD~1 || die_json "unpark_failed" "cannot undo the parking commit on $branch" ;;
  esac
  state_finish_worker_turn "$project"
  queue_file_put_back "$project" "$copy"
  ensure_project_ignores "$project"
  queue_set_status "$project" "$change" active
  journal_append "$project" "resumed parked change $change at phase $(jq -r '.state.phase' <<<"$entry")"
  event_emit "$project" "change-resumed" "$change" "$(jq -r '.state.phase' <<<"$entry")" "resumed" "" "resumed parked change $change" || true
}

# --- change summaries ------------------------------------------------------

# summary_store <project> <change> <base-before> <archive-result> <state> --
# write the facts of an archived change and create its message.
summary_store() {
  local project="$1" change="$2" base_before="$3" result="$4" state="$5" file archive implements="" commits open_tasks="[]" summary
  file="$(summary_file_for "$project" "$change")"
  mkdir -p "$(dirname "$file")" || return 1
  archive="$(jq -r '.archive // empty' <<<"$result")"
  if [ -f "$archive/proposal.md" ]; then
    implements="$(awk '/^## /{on = ($0 ~ /^## What Changes/)} on && !/^## /' "$archive/proposal.md" | sed -e '/./,$!d')"
    [ -n "$implements" ] || implements="$(head -c 2000 "$archive/proposal.md")"
  fi
  [ ! -f "$archive/tasks.md" ] || open_tasks="$(grep -E '^[[:space:]]*[-*] \[ \]' "$archive/tasks.md" | jq -Rsc 'split("\n") | map(select(length > 0) | sub("^\\s*[-*] \\[ \\] "; ""))')"
  commits="$(git -C "$project" log --reverse --format='%h%x09%s' "$base_before..$(jq -r '.commit // "HEAD"' <<<"$result")" 2>/dev/null |
    jq -Rsc 'split("\n") | map(select(length > 0) | split("\t") | {sha: .[0], subject: .[1]})')"
  summary="$(jq -nc --arg change "$change" --arg implements "$implements" --argjson commits "${commits:-[]}" \
    --argjson tasks "$open_tasks" --argjson result "$result" --argjson s "$state" --argjson esc "$(escalation_summary_json "$state")" --arg at "$(now_iso)" \
    --argjson now "$(date +%s)" --argjson started "$(($(iso_to_ms "$(jq -r '.started_at // empty' <<<"$state")" 2>/dev/null || printf 0) / 1000))" '
    ($s.last_review // {}) as $r
    | {change: $change, finished_at: $at, started_at: $s.started_at,
       duration_s: (if $started > 0 then $now - $started else null end),
       implements: $implements, branch: $result.branch, base_branch: $result.base_branch, merged: $result.merged,
       commits: $commits,
       tests: (if $s.last_test == null then null else
         ($s.last_test | {result, count, failed, command, log, tested_sha}) end),
       review: {result: ($r.result // "skipped"), rounds: ($r.round // 0), reviewer: ($r.reviewer // null)},
       escalation: $esc,
       open_notes: ([$tasks[] | "open task: " + .]
         + (if ($r.result // "") == "findings" then [$r.findings[]? | "review finding: " + tostring] else [] end)
         + [($esc.accepted_cosmetic // [])[] | .findings[]? | "accepted \(.kind // "cosmetic") finding: " + (.text // tostring)]
         + [($s.questions // [])[] | select(.change == $change and .answer == null) | "unanswered question: " + .question]),
       decisions: ([($s.questions // [])[] | select(.change == $change and .answer != null)
           | {id, category, question, choice: .answer.choice, source: .answer.source, reason: .answer.reason, at: .answer.answered_at}]
         + [($s.decisions // [])[] | select(.change == $change) | del(.change)] | sort_by(.at))}')" || return 1
  printf '%s\n' "$summary" >"$file.tmp" && mv "$file.tmp" "$file" || return 1
  state_update "$project" '
    .questions = [(.questions // [])[] | select(.change != $c)]
    | .decisions = [(.decisions // [])[] | select(.change != $c)]' --arg c "$change"
  chat_message_add "$project" change_finished "$change" "$(summary_text "$summary")" \
    "Tell the operator in plain language what was built, tested and decided. Read it again with: boss summary $change" \
    "" "finished:$change:$(jq -r '.commit // "archived"' <<<"$result")" "$(jq -nc --argjson s "$summary" '{summary: $s}')"
}

summary_text() {
  jq -r '
    "Change \(.change) is finished" + (if .duration_s then " after \((.duration_s / 60) | ceil) min" else "" end) + ".",
    "Implements:", (.implements | if . == "" then "  (no proposal text found)" else . end),
    "Commits:", (.commits[]? | "  \(.sha) \(.subject)"),
    (if .tests then "Tests: \(.tests.result), \(.tests.count // 0) executed, \(.tests.failed // 0) failed" else "Tests: none recorded" end),
    "Review: \(.review.result), \(.review.rounds) round(s)",
    (if .escalation then "Level: \(.escalation.level // "none") (\(.escalation.origin // "?"): \(.escalation.reason // ""))" else empty end),
    (.escalation.steps[]? | "Escalation: \(.type) in round \(.round): \(.reason)" +
      (if .from and .to and (.type == "raise" or .type == "handover")
       then " (from \(.from.runner // "?")" + (if (.from.effort // "") != "" then "@\(.from.effort)" else "" end)
         + " to \(.to.runner // "?")" + (if (.to.effort // "") != "" then "@\(.to.effort)" else "" end) + ")" else "" end)),
    (if (.open_notes | length) > 0 then "Open notes:", (.open_notes[] | "  - \(.)") else "Open notes: none" end),
    (if (.decisions | length) > 0 then "Decisions:", (.decisions[] |
      "  - \(.question): \(.choice) (source \(.source)" + (if .reason then ", reason: \(.reason)" else "" end) + ")")
     else "Decisions: none" end)' <<<"$1"
}

cmd_summary() {
  local project_name="" json_only=0 change="" arg project file
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) [ -z "$change" ] || usage_error "unexpected argument: $arg"; change="$arg" ;;
    esac
  done
  [ -n "$change" ] || usage_error "usage: boss summary <change> [--project <path>] [--json]"
  project="$(resolve_project "$project_name")"
  file="$(summary_file_for "$project" "$change")"
  [ -f "$file" ] || die_json "summary_not_found" "no summary is stored for change $change in $project"
  if [ "$json_only" -eq 1 ]; then cat "$file"; else summary_text "$(cat "$file")"; fi
}
