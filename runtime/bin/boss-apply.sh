#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-apply -- native Herdr worker starts: dispatch, session and plan start.
# Contains only function definitions; nothing runs when this file is sourced.

record_worker_state() {
  local project="$1" key="$2" worker="$3" runner="$4" role="$5"
  local started_at started_ms session_id session_source kind full_worker fingerprint
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  started_at="$(printf '%s' "$worker" | jq -r '.started_at // empty')"
  [ -n "$started_at" ] || started_at="$(now_iso)"
  started_ms="$(printf '%s' "$worker" | jq -r '.started_ms // empty')"
  case "$started_ms" in ''|*[!0-9]*) started_ms="$(iso_to_ms "$started_at" 2>/dev/null || now_ms)" ;; esac
  session_id="$(printf '%s' "$worker" | jq -r '.session_id // empty')"
  session_source="$(printf '%s' "$worker" | jq -r '.session_source // empty')"
  if [ -z "$session_id" ] && [ "$kind" != "opencode" ]; then
    session_id="$(agent_session_of "$(printf '%s' "$worker" | jq -r '.pane_id')")"
    [ -n "$session_id" ] && session_source="herdr"
  elif [ -n "$session_id" ] && [ -z "$session_source" ]; then
    if [ "$kind" = "opencode" ]; then
      session_source="opencode"
    else
      session_source="herdr"
    fi
  fi
  fingerprint="$(runner_config_fingerprint "$runner")"
  full_worker="$(printf '%s' "$worker" | jq -c --arg role "$role" --arg started "$started_at" \
    --argjson started_ms "$started_ms" --arg fingerprint "$fingerprint" \
    --arg sid "$session_id" --arg src "$session_source" --argjson runner "$runner" '
    . + {role: $role,
         started_at: $started,
         started_ms: $started_ms,
         config_fingerprint: $fingerprint,
         session_id: (if $sid == "" then null else $sid end),
         session_source: (if $src == "" then null else $src end),
         runner_model: ($runner.model // null),
         effort: (if ($runner.effort // "") == "" then .effort else $runner.effort end),
         model: {declared: ($runner.model // null),
                 effort_declared: (if ($runner.effort // "") == "" then null else $runner.effort end),
                 status: "pending", confirmed: null, source: null}}')"
  state_update "$project" '
    .workers = ((.workers // {}) + {($k): $w})
    | (if $k == "boss" then .boss_worker = $w else .worker = $w end)
    | (if $k == "review" then .review_worker = $w
       elif $k == "plan" then .plan_worker = $w
       elif $k == "boss" then .boss_worker = $w
       else . end)
    | .updated_at = $at
  ' --arg k "$key" --argjson w "$full_worker" --arg at "$(now_iso)"
  printf '%s\n' "$full_worker"
}

# ensure_role_worker <project> <key> <role> <runner-json> <label> <agent> <cwd>
# -- reuse the recorded worker when its tab/agent is still live and its runner
# matches; otherwise create a fresh native Herdr tab. Prints worker JSON.
ensure_role_worker() {
  local project="$1" key="$2" role="$3" runner="$4" label="$5" agent="$6" cwd="$7"
  local state existing="" worker="" old_runner old_tab old_pane runner_name kind started_ms started_at
  local new_fp old_fp
  runner_name="$(printf '%s' "$runner" | jq -r '.name // empty')"
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  new_fp="$(runner_config_fingerprint "$runner")"
  state="$(state_read_json "$project")"
  existing="$(printf '%s' "$state" | jq -c --arg k "$key" '.workers[$k] // empty')"
  if [ -n "$existing" ] && [ "$existing" != "null" ]; then
    old_runner="$(printf '%s' "$existing" | jq -r '.runner // empty')"
    old_tab="$(printf '%s' "$existing" | jq -r '.tab_id // empty')"
    old_pane="$(printf '%s' "$existing" | jq -r '.pane_id // empty')"
    old_fp="$(printf '%s' "$existing" | jq -r '.config_fingerprint // empty')"
    if [ "$old_runner" = "$runner_name" ] && [ -n "$old_fp" ] && [ "$old_fp" = "$new_fp" ] \
      && { tab_is_live "$old_tab" || [ -n "$(agent_state_of "$old_pane")" ]; }; then
      worker="$existing"
    else
      close_tab "$old_tab"
    fi
  fi
  if [ -n "$worker" ]; then
    if [ "$kind" = "opencode" ] && [ -z "$(worker_opencode_session_id "$worker")" ]; then
      started_ms="$(printf '%s' "$worker" | jq -r '.started_ms // empty')"
      if [ -z "$started_ms" ] || ! printf '%s' "$started_ms" | grep -qE '^[0-9]+$'; then
        started_at="$(printf '%s' "$worker" | jq -r '.started_at // empty')"
        started_ms="$(iso_to_ms "$started_at" 2>/dev/null || printf 0)"
      fi
      worker="$(opencode_worker_backfill "$project" "$key" "$worker" "$cwd" "$started_ms" "$BOSS_OPENCODE_SESSION_WAIT_MS" 2>/dev/null || true)"
      [ -n "$worker" ] || worker="$existing"
    fi
    # Reuse always updates the role record and points .worker at this role.
    state_update "$project" '
      .workers = ((.workers // {}) + {($k): ((.workers[$k] // {}) + $w)})
      | (if $k == "boss" then .boss_worker = .workers[$k] else .worker = .workers[$k] end)
      | (if $k == "review" then .review_worker = .workers[$k]
         elif $k == "plan" then .plan_worker = .workers[$k]
         elif $k == "boss" then .boss_worker = .workers[$k]
         else . end)
      | .updated_at = $at
    ' --arg k "$key" --argjson w "$worker" --arg at "$(now_iso)"
    worker="$(state_read_json "$project" | jq -c --arg k "$key" '.workers[$k]')"
  else
    worker="$(exec 8>&-; start_worker_tab "$project" "$role" "$runner" "$label" "$agent" "$cwd")" || exit 1
    worker="$(record_worker_state "$project" "$key" "$worker" "$runner" "$role")"
  fi
  printf '%s\n' "$worker"
}

cmd_session() {
  local project_name="" runner_name="" arg project runner kind agent worker
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --runner) runner_name="${1:-}"; shift ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) usage_error "unexpected argument: $arg" ;;
    esac
  done
  project="$(resolve_project "$project_name")"
  runner="$(resolve_role_runner "$project" boss "$runner_name")" || exit 1
  kind="$(printf '%s' "$runner" | jq -r '.kind')"
  agent="$(role_agent_name boss "$(basename "$project")")"
  worker="$(exec 8>&-; start_worker_tab "$project" boss "$runner" "boss" "$agent" "$project")" || exit 1
  jq -nc --arg project "$project" --arg status "started" \
    --arg runner "$(printf '%s' "$runner" | jq -r '.name')" --arg kind "$kind" \
    --argjson w "$worker" \
    '{project: $project, workspace_id: $w.workspace_id, workspace: $w.workspace_id,
      agent: $w.agent, runner: $runner, kind: $kind,
      pane_id: $w.pane_id, tab_id: $w.tab_id, status: $status,
      model: $w.model, effort: $w.effort}'
}

cmd_plan() {
  local sub="${1:-}"
  [ -n "$sub" ] && shift
  if [ "$sub" != "start" ]; then
    usage_error "usage: boss plan start <scope> [--project <path>] [--runner <name>] [--prompt <text>] [--json]"
  fi
  local scope="" project_name="" runner_name="" prompt="" json_only=0 arg
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --runner) runner_name="${1:-}"; shift ;;
      --prompt) prompt="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) if [ -z "$scope" ]; then scope="$arg"; else usage_error "unexpected argument: $arg"; fi ;;
    esac
  done
  [ -n "$scope" ] || usage_error "usage: boss plan start <scope> [--project <path>] [--runner <name>] [--prompt <text>] [--json]"
  local project runner kind plan_prompt agent worker prompt_start_ms sid
  project="$(resolve_project "$project_name")"
  runner="$(resolve_role_runner "$project" plan "$runner_name" "$scope")" || exit 1
  kind="$(printf '%s' "$runner" | jq -r '.kind')"
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  run_lock_acquire "$project"
  if quota_manual_block "$project" "$runner" "pre_start" "$scope" "explore"; then
    quota_manual_blocked_json "$project" "$scope" | jq -c --arg scope "$scope" --arg runner "$(printf '%s' "$runner" | jq -r '.name')" --arg kind "$kind" \
      '. + {scope: $scope, role: "plan", runner: $runner, kind: $kind}'
    return 0
  fi
  plan_prompt="$(plan_prompt_for "$kind" "$scope" "$prompt")" || exit 1
  agent="$(role_agent_name plan "$scope")"
  worker="$(exec 8>&-; start_worker_tab "$project" plan "$runner" "plan-$(normalize_name "$scope")" "$agent" "$project")" || exit 1
  sid="$(worker_opencode_session_id "$worker")"
  prompt_start_ms="$(now_ms)"
  local plan_prompt_rc=0
  send_prompt "$agent" "$plan_prompt" "$kind" "$project" "$sid" "$prompt_start_ms" \
    "$runner" "$project" plan \
    "$(printf '%s' "$worker" | jq -r '.session_id // empty')" \
    "$(printf '%s' "$worker" | jq -r '.started_at // empty')" || plan_prompt_rc=$?
  if [ "$plan_prompt_rc" -ne 0 ]; then
    exit "$plan_prompt_rc"
  fi
  if [ -n "${BOSS_LAST_PROMPT_SENT_MS:-}" ]; then prompt_start_ms="$BOSS_LAST_PROMPT_SENT_MS"; fi
  jq -nc --arg project "$project" --arg status "started" --arg scope "$scope" \
    --arg runner "$(printf '%s' "$runner" | jq -r '.name')" --arg kind "$kind" \
    --argjson w "$worker" --arg plan_prompt "$plan_prompt" \
    '{project: $project, scope: $scope, role: "plan", status: $status,
      runner: $runner, kind: $kind, agent: $w.agent, pane_id: $w.pane_id,
      tab_id: $w.tab_id, workspace_id: $w.workspace_id,
      model: $w.model, effort: $w.effort, prompt: $plan_prompt}'
}

worker_apply_prompt_text() {
  local project="$1" change="$2" runner="$3" branch="$4" test_cmd="$5"
  compose_apply_prompt "$project" "$change" "$runner" "$branch" "$test_cmd"
}

cmd_dispatch() {
  local change="" project_name="" runner_name="" note="" no_wait=0 arg
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --runner) runner_name="${1:-}"; shift ;;
      --note) note="$(one_line "${1:-}")"; shift ;;
      --no-wait) no_wait=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) if [ -z "$change" ]; then change="$arg"; else usage_error "unexpected argument: $arg"; fi ;;
    esac
  done
  [ -n "$change" ] || usage_error "usage: boss dispatch <change> [--project <path>] [--runner <name>] [--note <text>] [--no-wait]"
  local project runner kind branch state active base_branch started_at test_cmd prompt agent worker worker_started worker_session worker_wait_sid session_result model_result model_json
  project="$(resolve_project "$project_name")"
  git_repo_check "$project"
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  run_lock_acquire "$project"
  runner="$(resolve_role_runner "$project" apply "$runner_name" "$change")" || exit 1
  kind="$(printf '%s' "$runner" | jq -r '.kind')"
  state="$(state_read_json "$project")"
  active="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty')"
  if [ -n "$active" ] && [ "$active" != "$change" ]; then
    die_json "active_change_exists" "change '$active' is already active in $project; one change runs at a time (queue '$change' or stop the active change first)" \
      "$(jq -nc --arg active "$active" --arg refused "$change" --arg phase "$(printf '%s' "$state" | jq -r '.phase // "unknown"')" \
        '{active_change: $active, refused_change: $refused, phase: $phase, status: "refused"}')"
  fi
  if [ "$active" = "$change" ]; then
    jq -nc --arg change "$change" --arg project "$project" --arg status "already_running" \
      --argjson s "$state" \
      '{change: $change, project: $project, status: $status,
        active_change: $s.active_change, phase: $s.phase, branch: $s.branch,
        worker: ($s.worker // null)}'
    return 0
  fi
  if quota_manual_block "$project" "$runner" "pre_start" "$change" "apply"; then
    quota_manual_blocked_json "$project" "$change"
    return 0
  fi
  local dirty_guard dirty_kind dirty_paths dirty_err
  dirty_guard="$(dirty_guard_result_json "$project")"
  dirty_kind="$(printf '%s' "$dirty_guard" | jq -r '.kind // "error"')"
  case "$dirty_kind" in
    clean) ;;
    error)
      dirty_err="$(printf '%s' "$dirty_guard" | jq -r '.error // "working-tree snapshot failed"')"
      die_json "snapshot_error" "cannot inspect the working tree of $project: $dirty_err" \
        "$(jq -nc --arg error "$dirty_err" '{snapshot_error: $error}')"
      ;;
    *)
      dirty_paths="$(printf '%s' "$dirty_guard" | jq -c '.paths // []')"
      die_json "dirty_workspace" "unrelated uncommitted files in $project; commit, stash or remove them before dispatching a new change" \
        "$(jq -nc --argjson paths "$dirty_paths" '{paths: $paths}')"
      ;;
  esac
  ensure_project_ignores "$project"
  base_branch="$(git_current_branch "$project")"
  if [ -z "$base_branch" ] || printf '%s' "$base_branch" | grep -q '^boss/'; then
    base_branch="$(printf '%s' "$state" | jq -r '.base_branch // empty')"
  fi
  if [ -z "$base_branch" ]; then
    if git_branch_exists "$project" main; then base_branch="main"
    elif git_branch_exists "$project" master; then base_branch="master"
    else die_json "base_branch_unknown" "cannot determine a base branch in $project; check out a base branch before dispatching"
    fi
  fi
  local dispatch_runners dispatch_runner_source
  dispatch_runners="$(change_runners_snapshot_json "$project" "$change")" || exit 1
  branch="$(git_ensure_change_branch "$project" "$change" "$base_branch")" || exit 1
  started_at="$(now_iso)"
  agent="$(apply_agent_name "$change")"
  test_cmd="$(config_test_command "$project" 2>/dev/null || true)"
  prompt="$(worker_apply_prompt_text "$project" "$change" "$runner" "$branch" "$test_cmd")"
  [ -n "$note" ] && prompt="$prompt"$'\n'"$note"
  budget_overrides_clear_all "$project" "new change"
  state_update "$project" '
    .version = 1
    | .active_change = $change
    | .phase = "apply"
    | .branch = $branch
    | .base_branch = $base
    | .status = "running"
    | .paused = false
    | .stop_requested = false
    | .pause_reason = null
    | .quota_wait = null
    | .quota_resume = null
    | .started_at = $started
    | .phase_started_at = $started
    | .updated_at = $started
    | .agent_policy = {change: $change, retries: {}, extra_rounds_used: {},
        occurrence_retries: {}, wakeups: ((.agent_policy // {}).wakeups // {}),
        last_decision: ((.agent_policy // {}).last_decision // null),
        last_heartbeat: ((.agent_policy // {}).last_heartbeat // null)}
    | .next_change = null
    | .change_runners = $runners
    | .workers = (if ((.workers // {}).boss // null) != null then {boss: .workers.boss} else {} end)
    | .worker = null
    | .review_worker = null
    | .plan_worker = null
    | .boss_worker = (.boss_worker // (.workers.boss // null))
    | .apply_fix_rounds = 0
    | .review_window_shas = []
    | .budget_overrides = {}
    | .pending_fix = null
    | .resume_dispatch = null
    | .last_test = null
    | .last_review = null
    | .model = null
    | .model_pin = null
    | .prompt_failure = null
    | .derived_from_goal = false
    | .active ={
        change: $change, phase: "apply", branch: $branch, base_branch: $base,
        started_at: $started, phase_started_at: $started, worker: null,
        last_test: null, last_review: null,
        owned_paths: [], owned_fingerprints: {}
      }
    | .last_result = {status: "dispatched", change: $change, at: $started}
  ' --arg change "$change" --arg branch "$branch" --arg base "$base_branch" --arg started "$started_at" --argjson runners "$dispatch_runners"
  if printf '%s' "$(queue_list_json "$project")" | jq -e --arg c "$change" 'any(.[]; .change == $c)' >/dev/null 2>&1; then
    queue_set_status "$project" "$change" active
  else
    queue_add_change "$project" "$change" active
  fi
  dispatch_runner_source="$(runner_source_for "$project" apply "$(printf '%s' "$runner" | jq -r '.name')" "$change" "$runner_name")"
  journal_append "$project" "dispatched apply for change $change on branch $branch (runner $(printf '%s' "$runner" | jq -r '.name'), source $dispatch_runner_source)"
  event_emit "$project" "change-started" "$change" "apply" "dispatched" "" \
    "dispatched apply for change $change on branch $branch" \
    "$(jq -nc --arg change "$change" --arg branch "$branch" --arg base "$base_branch" --arg source "$dispatch_runner_source" \
      '{change: $change, branch: $branch, base_branch: $base, source: $source}')" || true
  worker="$(exec 8>&-; ensure_role_worker "$project" apply apply "$runner" "$change" "$agent" "$project")" || exit 1
  worker_started="$(printf '%s' "$worker" | jq -r '.started_at // empty')"
  [ -n "$worker_started" ] || worker_started="$started_at"
  worker_session="$(printf '%s' "$worker" | jq -r '.session_id // empty')"
  worker_wait_sid="$(worker_opencode_session_id "$worker")"
  local prompt_start_ms prompt_rc=0 wait_rc=0 session_source
  prompt_start_ms="$(now_ms)"
  state_begin_worker_turn "$project"
  send_prompt "$(printf '%s' "$worker" | jq -r '.agent')" "$prompt" "$kind" "$project" "$worker_wait_sid" "$prompt_start_ms" \
    "$runner" "$project" apply "$worker_session" "$worker_started" || prompt_rc=$?
  if [ "$prompt_rc" -ne 0 ]; then
    state_finish_worker_turn "$project"
    exit "$prompt_rc"
  fi
  if [ -n "${BOSS_LAST_PROMPT_SENT_MS:-}" ]; then prompt_start_ms="$BOSS_LAST_PROMPT_SENT_MS"; fi
  if [ "$kind" = "opencode" ]; then
    worker="$(opencode_worker_backfill "$project" apply "$worker" "$project" "$prompt_start_ms" "$BOSS_OPENCODE_SESSION_WAIT_MS" 2>/dev/null || true)"
    worker_wait_sid="$(worker_opencode_session_id "$worker")"
  fi
  model_result="null"
  if [ "$no_wait" -ne 1 ]; then
    wait_worker_settle "$(printf '%s' "$worker" | jq -r '.agent')" "" "$kind" "$worker_wait_sid" "$prompt_start_ms" "$project" || wait_rc=$?
    state_finish_worker_turn "$project"
    if [ "$wait_rc" -eq 2 ]; then
      die_json "worker_settle_unavailable" "OpenCode worker for $change could not be bound to a readable session timing record; the turn may still be running"
    elif [ "$wait_rc" -ne 0 ]; then
      die_json "worker_settle_timeout" "worker for $change did not settle; the turn may still be running"
    fi
    local worker_pane session_id
    worker_pane="$(printf '%s' "$worker" | jq -r '.pane_id')"
    session_id="$worker_session"
    session_source="herdr"
    if [ "$kind" = "opencode" ]; then
      session_id="$worker_wait_sid"
      session_source="opencode"
    fi
    [ -n "$session_id" ] || session_id="$(agent_session_of "$worker_pane")"
    if [ -n "$session_id" ]; then
      state_update_worker_session "$project" apply "$session_id" "$session_source"
    fi
    model_result="$(verify_worker_model "$project" apply "$runner" "$worker_started" "$session_id")" || model_result="null"
  fi
  state="$(state_read_json "$project")"
  journal_append "$project" "apply worker $(printf '%s' "$worker" | jq -r '.agent') started for $change (kind $(printf '%s' "$runner" | jq -r '.kind'))"
  jq -nc --arg change "$change" --arg project "$project" --arg status "started" \
    --arg runner "$(printf '%s' "$runner" | jq -r '.name')" \
    --arg kind "$(printf '%s' "$runner" | jq -r '.kind')" \
    --arg branch "$branch" --argjson w "$worker" \
    --argjson model_result "$model_result" --argjson state "$state" \
    --argjson wait "$([ "$no_wait" -eq 1 ] && printf false || printf true)" \
    '{change: $change, project: $project, status: $status,
      runner: $runner, kind: $kind, transport: "herdr",
      agent: $w.agent, pane_id: $w.pane_id, tab_id: $w.tab_id,
      workspace_id: $w.workspace_id, branch: $branch,
      model: ($state.model // $w.model), worker_model: $w.model,
      effort: $w.effort,
      manual: true, supervised: false,
      hint: "one-shot manual apply start; use boss supervise or boss run for autonomous phases",
      waited: $wait, model_verification: $model_result,
      active_change: $state.active_change, phase: $state.phase}'
}

# run_exploration <project> <change> <runner-json> <branch> -- prompt a plan
# worker to create or update the change artifacts, wait, and verify its model.
run_exploration() {
  local project="$1" change="$2" runner="$3" branch="$4"
  local kind prompt agent worker worker_started worker_session worker_wait_sid session_id model_result resume_note
  kind="$(printf '%s' "$runner" | jq -r '.kind')"
  prompt="$(compose_explore_prompt "$kind" "$change")"
  resume_note="$(quota_resume_note_for "$project" "explore")"
  if [ -n "$resume_note" ]; then prompt="$prompt"$'\n'"$resume_note"; fi
  agent="$(role_agent_name plan "$change")"
  local prompt_start_ms wait_rc=0 session_source prompt_rc=0
  worker="$(exec 8>&-; ensure_role_worker "$project" plan plan "$runner" "plan-$(normalize_name "$change")" "$agent" "$project")" || exit 1
  worker_session="$(printf '%s' "$worker" | jq -r '.session_id // empty')"
  worker_started="$(printf '%s' "$worker" | jq -r '.started_at // empty')"
  worker_wait_sid="$(worker_opencode_session_id "$worker")"
  state_update "$project" '.phase = "explore" | .status = "running" | .paused = false | .active.phase = "explore" | .updated_at = $at' --arg at "$(now_iso)"
  local plan_runner_name plan_runner_source
  plan_runner_name="$(printf '%s' "$runner" | jq -r '.name')"
  plan_runner_source="$(runner_source_for "$project" plan "$plan_runner_name" "$change")"
  journal_append "$project" "exploration started for $change (plan worker $(printf '%s' "$worker" | jq -r '.agent'), runner $plan_runner_name, source $plan_runner_source)"
  prompt_start_ms="$(now_ms)"
  state_begin_worker_turn "$project"
  send_prompt "$(printf '%s' "$worker" | jq -r '.agent')" "$prompt" "$kind" "$project" "$worker_wait_sid" "$prompt_start_ms" \
    "$runner" "$project" plan "$worker_session" "$worker_started" || prompt_rc=$?
  if [ "$prompt_rc" -ne 0 ]; then
    state_finish_worker_turn "$project"
    return "$prompt_rc"
  fi
  if [ -n "${BOSS_LAST_PROMPT_SENT_MS:-}" ]; then prompt_start_ms="$BOSS_LAST_PROMPT_SENT_MS"; fi
  if [ "$kind" = "opencode" ]; then
    worker="$(opencode_worker_backfill "$project" plan "$worker" "$project" "$prompt_start_ms" "$BOSS_OPENCODE_SESSION_WAIT_MS" 2>/dev/null || true)"
    worker_wait_sid="$(worker_opencode_session_id "$worker")"
  fi
  wait_worker_settle "$(printf '%s' "$worker" | jq -r '.agent')" "" "$kind" "$worker_wait_sid" "$prompt_start_ms" "$project" || wait_rc=$?
  state_finish_worker_turn "$project"
  if [ "$wait_rc" -eq 2 ]; then return 2; fi
  if [ "$wait_rc" -ne 0 ]; then return 3; fi
  session_id="$worker_session"
  session_source="herdr"
  if [ "$kind" = "opencode" ]; then
    session_id="$worker_wait_sid"
    session_source="opencode"
  fi
  [ -n "$session_id" ] || session_id="$(agent_session_of "$(printf '%s' "$worker" | jq -r '.pane_id')")"
  if [ -n "$session_id" ]; then
    state_update_worker_session "$project" plan "$session_id" "$session_source"
  fi
  model_result="$(verify_worker_model "$project" plan "$runner" "$worker_started" "$session_id")" || model_result="null"
  printf '%s\n' "$model_result"
}

# run_apply_prompt <project> <change> <runner-json> <prompt> -- send one prompt
# to the active apply worker, wait for the answer and verify its model. Prints
# the adapter result JSON.
run_apply_prompt() {
  local project="$1" change="$2" runner="$3" prompt="$4" explicit_runner="${5:-}"
  local kind agent worker worker_started worker_session worker_wait_sid session_id model_result
  local current_phase resume_note apply_runner_name apply_runner_source
  kind="$(printf '%s' "$runner" | jq -r '.kind')"
  current_phase="$(state_read_json "$project" | jq -r '.phase // "apply"')"
  resume_note="$(quota_resume_note_for "$project" "$current_phase")"
  if [ -n "$resume_note" ]; then prompt="$prompt"$'\n'"$resume_note"; fi
  agent="$(apply_agent_name "$change")"
  local prompt_start_ms wait_rc=0 session_source prompt_rc=0
  worker="$(exec 8>&-; ensure_role_worker "$project" apply apply "$runner" "$change" "$agent" "$project")" || exit 1
  worker_session="$(printf '%s' "$worker" | jq -r '.session_id // empty')"
  worker_started="$(printf '%s' "$worker" | jq -r '.started_at // empty')"
  worker_wait_sid="$(worker_opencode_session_id "$worker")"
  apply_runner_name="$(printf '%s' "$runner" | jq -r '.name')"
  apply_runner_source="$(runner_source_for "$project" apply "$apply_runner_name" "$change" "$explicit_runner")"
  journal_append "$project" "apply worker $(printf '%s' "$worker" | jq -r '.agent') started for $change (apply runner $apply_runner_name, source $apply_runner_source, kind $kind)"
  prompt_start_ms="$(now_ms)"
  state_begin_worker_turn "$project"
  send_prompt "$(printf '%s' "$worker" | jq -r '.agent')" "$prompt" "$kind" "$project" "$worker_wait_sid" "$prompt_start_ms" \
    "$runner" "$project" apply "$worker_session" "$worker_started" || prompt_rc=$?
  if [ "$prompt_rc" -ne 0 ]; then
    state_finish_worker_turn "$project"
    return "$prompt_rc"
  fi
  if [ -n "${BOSS_LAST_PROMPT_SENT_MS:-}" ]; then prompt_start_ms="$BOSS_LAST_PROMPT_SENT_MS"; fi
  if [ "$kind" = "opencode" ]; then
    worker="$(opencode_worker_backfill "$project" apply "$worker" "$project" "$prompt_start_ms" "$BOSS_OPENCODE_SESSION_WAIT_MS" 2>/dev/null || true)"
    worker_wait_sid="$(worker_opencode_session_id "$worker")"
  fi
  wait_worker_settle "$(printf '%s' "$worker" | jq -r '.agent')" "" "$kind" "$worker_wait_sid" "$prompt_start_ms" "$project" || wait_rc=$?
  state_finish_worker_turn "$project"
  if [ "$wait_rc" -eq 2 ]; then return 2; fi
  if [ "$wait_rc" -ne 0 ]; then return 3; fi
  session_id="$worker_session"
  session_source="herdr"
  if [ "$kind" = "opencode" ]; then
    session_id="$worker_wait_sid"
    session_source="opencode"
  fi
  [ -n "$session_id" ] || session_id="$(agent_session_of "$(printf '%s' "$worker" | jq -r '.pane_id')")"
  if [ -n "$session_id" ]; then
    state_update_worker_session "$project" apply "$session_id" "$session_source"
  fi
  model_result="$(verify_worker_model "$project" apply "$runner" "$worker_started" "$session_id")" || model_result="null"
  printf '%s\n' "$model_result"
}

artifacts_ready() {
  local project="$1" change="$2" dir
  dir="$project/openspec/changes/$change"
  [ -f "$dir/proposal.md" ] || return 1
  [ -f "$dir/design.md" ] || return 1
  [ -f "$dir/tasks.md" ] || return 1
  if [ -d "$dir/specs" ] && find "$dir/specs" -type f -name '*.md' 2>/dev/null | grep -q .; then
    return 0
  fi
  [ -f "$dir/specs.md" ]
}

artifacts_ready_json() {
  local project="$1" change="$2" dir
  dir="$project/openspec/changes/$change"
  jq -nc --arg dir "$dir" \
    --argjson proposal "$([ -f "$dir/proposal.md" ] && printf true || printf false)" \
    --argjson specs "$([ -d "$dir/specs" ] && find "$dir/specs" -type f -name '*.md' 2>/dev/null | grep -q . && printf true || ([ -f "$dir/specs.md" ] && printf true || printf false))" \
    --argjson design "$([ -f "$dir/design.md" ] && printf true || printf false)" \
    --argjson tasks "$([ -f "$dir/tasks.md" ] && printf true || printf false)" \
    '{dir: $dir, proposal: $proposal, specs: $specs, design: $design, tasks: $tasks,
      ready: ($proposal and $specs and $design and $tasks)}'
}
