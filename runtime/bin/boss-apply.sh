#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-apply -- native Herdr worker starts: dispatch and plan start.
# Contains only function definitions; nothing runs when this file is sourced.

record_worker_state() {
  local project="$1" key="$2" worker="$3" runner="$4" role="$5"
  local started_at started_ms session_id session_source kind full_worker fingerprint core_fingerprint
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
  core_fingerprint="$(runner_core_fingerprint "$runner")"
  full_worker="$(printf '%s' "$worker" | jq -c --arg role "$role" --arg started "$started_at" \
    --argjson started_ms "$started_ms" --arg fingerprint "$fingerprint" --arg core "$core_fingerprint" \
    --arg sid "$session_id" --arg src "$session_source" --argjson runner "$runner" '
    . + {role: $role,
         started_at: $started,
         started_ms: $started_ms,
         config_fingerprint: $fingerprint,
         config_core_fingerprint: $core,
         session_id: (if $sid == "" then null else $sid end),
         session_source: (if $src == "" then null else $src end),
         runner_model: ($runner.model // null),
         effort: (if ($runner.effort // "") == "" then .effort else $runner.effort end),
         model: {declared: ($runner.model // null),
                 effort_declared: (if ($runner.effort // "") == "" then null else $runner.effort end),
                 status: "pending", confirmed: null, source: null}}')"
  state_update "$project" '
    .workers = ((.workers // {}) + {($k): $w})
    | .worker = $w
    | (if $k == "review" then .review_worker = $w
       elif $k == "plan" then .plan_worker = $w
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
  local new_fp old_fp old_core new_core raised=0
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
    old_core="$(printf '%s' "$existing" | jq -r '.config_core_fingerprint // empty')"
    new_core="$(runner_core_fingerprint "$runner")"
    if [ "$old_runner" = "$runner_name" ] && [ -n "$old_fp" ] && [ "$old_fp" = "$new_fp" ] \
      && { tab_is_live "$old_tab" || [ -n "$(agent_state_of "$old_pane")" ]; }; then
      worker="$existing"
    elif [ "$old_runner" = "$runner_name" ] && [ -n "$old_core" ] && [ "$old_core" = "$new_core" ] \
      && { tab_is_live "$old_tab" || [ -n "$(agent_state_of "$old_pane")" ]; }; then
      # Only the effort differs: the same session continues with the new effort.
      local raise_rc=0
      agent="$(jq -r --arg a "$agent" '.agent // $a' <<<"$existing")"
      worker="$(worker_raise_effort "$project" "$key" "$role" "$runner" "$label" "$agent" "$cwd" "$existing")" || raise_rc=$?
      if [ "$raise_rc" -eq 4 ]; then exit 4; fi
      if [ "$raise_rc" -eq 0 ]; then
        raised=1
        existing="$worker"
        journal_append "$project" "effort of the $role worker raised to $(runner_effort_value "$runner") in the same session ($(jq -r '.session_id // "session unknown"' <<<"$worker"))"
      else
        journal_append "$project" "the $role session cannot continue with the new effort; a fresh worker takes over"
        worker=""
        close_tab "$old_tab"
      fi
    else
      close_tab "$old_tab"
    fi
  fi
  if [ -n "$worker" ] && [ "$raised" -eq 1 ] && [ "$kind" != "opencode" ]; then
    : # worker_raise_effort recorded the restarted process as the role worker
  elif [ -n "$worker" ]; then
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
      | .worker = .workers[$k]
      | (if $k == "review" then .review_worker = .workers[$k]
         elif $k == "plan" then .plan_worker = .workers[$k]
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
  agent="$(jq -r --arg a "$agent" '.agent // $a' <<<"$worker")"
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
    | .next_change = null
    | .change_runners = $runners
    | .workers = {}
    | .worker_turn = null
    | .worker = null
    | .review_worker = null
    | .plan_worker = null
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
  # A one-shot dispatch that does not wait leaves the worker running after this
  # command ends, so no slot can follow the turn; it takes none (see README).
  [ "$no_wait" -eq 1 ] || worker_slot_enter "$project" || exit 9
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
    if [ "$wait_rc" -ne 0 ]; then
      worker_turn_rc_die "$wait_rc" "worker for $change"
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

# --- planning: explore turn, answers, propose turn ---------------------------
#
# The planning of a change is a sequence of turns in one worker session. The
# step is kept in the state (.plan) so that a restart between the turns goes on
# where it stopped:
#   explore  -> clarify (when the turn ended without a clear result)
#            -> propose -> correct (when openspec validate reports errors)
#   recheck  after the base changed while the plan was made ahead.

plan_step_of() {
  state_read_json "$1" | jq -r --arg c "$2" 'if (.plan.change // "") == $c and (.plan.done // false | not) then (.plan.step // "explore") else "explore" end'
}

# plan_update <project> <change> <jq-filter-on-the-plan> [jq args...] -- change
# the plan record of <change>; a record of another change is replaced.
plan_update() {
  local project="$1" change="$2" filter="$3"
  shift 3
  state_update "$project" '
    .plan = ((if (.plan.change // "") == $plan_change and (.plan.done // false | not) then .plan
              else {change: $plan_change, step: "explore", repeats: {}, proof: {}, rounds: 0, done: false} end)
             | '"$filter"')
    | .planned_changes = (((.planned_changes // []) + [$plan_change]) | unique)
    | .updated_at = $plan_at' --arg plan_change "$change" --arg plan_at "$(now_iso)" "$@"
}

plan_set_step() { plan_update "$1" "$2" '.step = $plan_step' --arg plan_step "$3"; }

plan_turn_what() {
  case "$1" in explore|clarify) printf 'explore\n' ;; *) printf 'propose\n' ;; esac
}

# plan_in_progress <project> <change> -- a plan of this change is under way.
plan_in_progress() {
  state_read_json "$1" | jq -e --arg c "$2" '(.plan.change // "") == $c and (.plan.done // false | not)' >/dev/null 2>&1
}

# plan_validate <project> <change> -- run openspec validate. Prints its output
# and fails when the change is invalid. Without openspec on the PATH nothing can
# be checked; that is no error.
plan_validate() {
  local project="$1" change="$2" out rc=0
  command -v openspec >/dev/null 2>&1 || { printf 'openspec is not available; the validation was skipped\n'; return 0; }
  out="$(cd "$project" && openspec validate "$change" 2>&1)" || rc=$?
  printf '%s\n' "$out"
  return "$rc"
}

# plan_explore_verdict <project> <change> -- what the explore turn ended with:
# questions (open ones), nothing_open (the explicit statement),
# unverifiable (no readable session record) or unclear, also for an empty answer.
plan_explore_verdict() {
  local project="$1" change="$2" state answer derived
  if [ "$(questions_open_json "$project" "$change")" != "[]" ]; then printf 'questions\n'; return 0; fi
  state="$(state_read_json "$project")"
  answer="$(jq -r '.last_turn.detail.last_answer // ""' <<<"$state")"
  derived="$(jq -r '.last_turn.derived // false' <<<"$state")"
  if [ "$derived" = "true" ]; then printf 'unverifiable\n'; return 0; fi
  if [ "$(python3 "$(boss_turn_py)" nothing-open <<<"$answer" 2>/dev/null)" = "true" ]; then
    printf 'nothing_open\n'
  else
    printf 'unclear\n'
  fi
}

# plan_worker_alive <project> <key> <runner-json> -- the recorded worker of the
# key could be reused (same runner settings, tab or agent still live).
plan_worker_alive() {
  local project="$1" key="$2" runner="$3" existing
  existing="$(state_read_json "$project" | jq -c --arg k "$key" '.workers[$k] // empty')"
  [ -n "$existing" ] && [ "$existing" != "null" ] || return 1
  [ "$(jq -r '.runner // ""' <<<"$existing")" = "$(jq -r '.name // ""' <<<"$runner")" ] || return 1
  [ "$(jq -r '.config_fingerprint // ""' <<<"$existing")" = "$(runner_config_fingerprint "$runner")" ] || return 1
  tab_is_live "$(jq -r '.tab_id // ""' <<<"$existing")" || [ -n "$(agent_state_of "$(jq -r '.pane_id // ""' <<<"$existing")")" ]
}

plan_clarify_prompt() {
  local kind="$1" change="$2"
  printf 'Your explore turn for change "%s" ended without questions and without the sentence "Nothing is open.".\n' "$change"
  printf 'Raise every open question with boss ask, or end your turn with the sentence "Nothing is open.". Do not write code or change artifacts.\n'
  worker_question_instruction "$change"
}

plan_correct_prompt() {
  local project="$1" kind="$2" change="$3" root="${4:-plan}" errors
  errors="$(state_read_json "$project" | jq -r --arg r "$root" '.[$r].validation_errors // ""' | tail -c 3000)"
  printf 'openspec validate rejected the change "%s". Correct the artifacts in openspec/changes/%s/ so that it passes, and write nothing outside that directory.\n' "$change" "$change"
  printf 'Validation output:\n%s\n' "$errors"
  worker_question_instruction "$change"
  printf 'End your turn when the change is valid.\n'
}

plan_recheck_prompt() {
  local project="$1" kind="$2" change="$3" root="${4:-plan}" note
  note="$(state_read_json "$project" | jq -r --arg r "$root" '.[$r].recheck_note // ""')"
  printf 'The change "%s" was planned before the change below was finished. Check whether it still fits, update openspec/changes/%s/ where needed, and write nothing outside that directory.\n' "$change" "$change"
  printf '%s\n' "$note"
  worker_question_instruction "$change"
  printf 'End your turn when the plan is current.\n'
}

# run_exploration <project> <change> <runner-json> <branch> -- one planning turn
# of the recorded step: prompt a plan worker, wait, check which skill ran and
# verify the model.
run_exploration() {
  local project="$1" change="$2" runner="$3" branch="$4"
  local kind prompt agent worker worker_started worker_session worker_wait_sid session_id model_result resume_note
  local step what handover="" skill proof
  kind="$(printf '%s' "$runner" | jq -r '.kind')"
  step="$(plan_step_of "$project" "$change")"
  what="$(plan_turn_what "$step")"
  case "$step" in
    clarify) prompt="$(plan_clarify_prompt "$kind" "$change")" ;;
    correct) prompt="$(plan_correct_prompt "$project" "$kind" "$change")" ;;
    recheck) prompt="$(plan_recheck_prompt "$project" "$kind" "$change")" ;;
    propose)
      plan_worker_alive "$project" plan "$runner" || handover=1
      prompt="$(compose_propose_prompt "$project" "$kind" "$change" "$handover")"
      ;;
    *) prompt="$(compose_explore_prompt "$kind" "$change")" ;;
  esac
  if [ "$step" = "explore" ] || [ "$step" = "propose" ]; then
    if [ "$(state_read_json "$project" | jq -r --arg s "$step" '.plan.repeats[$s] // 0')" -ge 1 ] 2>/dev/null; then
      skill="$(skill_name_for "$kind" "$step")"
      prompt="$prompt"$'\n'"The skill $skill did not run in your last turn. Start this turn by invoking it."
    fi
  fi
  resume_note="$(quota_resume_note_for "$project" "explore")"
  if [ -n "$resume_note" ]; then prompt="$prompt"$'\n'"$resume_note"; fi
  if [ "$step" = "propose" ] || [ "$step" = "correct" ] || [ "$step" = "recheck" ]; then
    prompt="$(question_answer_prompt "$project" "$change" propose "$prompt" "$runner" || printf '%s' "$prompt")"
  else
    prompt="$(question_answer_prompt "$project" "$change" explore "$prompt" "$runner" || printf '%s' "$prompt")"
  fi
  worker_turn_note "$project" "$change" "$what" plan
  agent="$(role_agent_name plan "$change")"
  local prompt_start_ms wait_rc=0 session_source prompt_rc=0
  worker="$(exec 8>&-; ensure_role_worker "$project" plan plan "$runner" "plan-$(normalize_name "$change")" "$agent" "$project")" || exit 1
  worker_session="$(printf '%s' "$worker" | jq -r '.session_id // empty')"
  worker_started="$(printf '%s' "$worker" | jq -r '.started_at // empty')"
  worker_wait_sid="$(worker_opencode_session_id "$worker")"
  state_update "$project" '.phase = "explore" | .status = "running" | .paused = false | .active.phase = "explore" | .updated_at = $at' --arg at "$(now_iso)"
  plan_update "$project" "$change" '.' || true
  local plan_runner_name plan_runner_source
  plan_runner_name="$(printf '%s' "$runner" | jq -r '.name')"
  plan_runner_source="$(runner_source_for "$project" plan "$plan_runner_name" "$change")"
  journal_append "$project" "exploration started for $change (plan worker $(printf '%s' "$worker" | jq -r '.agent'), runner $plan_runner_name, source $plan_runner_source, step $step)"
  prompt_start_ms="$(now_ms)"
  worker_slot_enter "$project" || return 9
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
  if [ "$wait_rc" -ne 0 ]; then return "$(worker_turn_rc_map "$wait_rc")"; fi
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
  if [ "$step" = "explore" ] || [ "$step" = "propose" ]; then
    skill="$(skill_name_for "$kind" "$step")"
    proof="$(skill_proof_for "$kind" "$session_id" "$prompt_start_ms" "$skill")"
    plan_update "$project" "$change" '.proof[$plan_step] = $plan_proof' --arg plan_step "$step" --arg plan_proof "$proof" || true
    journal_append "$project" "skill $skill in the $step turn of $change: $proof"
  fi
  model_result="$(verify_worker_model "$project" plan "$runner" "$worker_started" "$session_id")" || model_result="null"
  printf '%s\n' "$model_result"
}

# --- planning ahead ---------------------------------------------------------
#
# While a change is built, tested or reviewed, the next queued change is planned
# in a second plan worker (key "ahead"). Its turns run beside the apply worker;
# the loop only looks at them between its own phases (plan_ahead_advance), so
# the state machine is: sent -> (questions) -> sent -> ... -> ready | failed.
# A failure never stops the run: the change is then planned the normal way.

plan_ahead_enabled() {
  project_is_lane "$1" && return 1
  config_workers_json "$1" 2>/dev/null | jq -e '.plan_ahead == true' >/dev/null 2>&1
}

plan_ahead_get() {
  state_read_json "$1" | jq -r --arg f "$2" '.plan_ahead[$f] // empty'
}

plan_ahead_update() {
  local project="$1" filter="$2"
  shift 2
  state_update "$project" '.plan_ahead = ((.plan_ahead // {}) | '"$filter"') | .updated_at = $ahead_at' --arg ahead_at "$(now_iso)" "$@"
}

# The ahead worker lives in .plan_ahead.worker, so that the run's own cleanup of
# .workers does not close it; it is put into .workers.ahead while it is used.
plan_ahead_worker_load() {
  state_update "$1" 'if (.plan_ahead.worker // null) != null then .workers.ahead = .plan_ahead.worker else . end'
}
plan_ahead_worker_store() {
  state_update "$1" '
    (if (.workers.ahead // null) != null then .plan_ahead.worker = .workers.ahead else . end)
    | del(.workers.ahead)
    | (if (.workers.apply // null) != null then .worker = .workers.apply else . end)'
}

plan_ahead_close_worker() {
  local project="$1" tab
  plan_ahead_slot_release
  tab="$(state_read_json "$project" | jq -r '.plan_ahead.worker.tab_id // empty')"
  [ -z "$tab" ] || close_tab "$tab"
  state_update "$project" 'if .plan_ahead != null then .plan_ahead.worker = null else . end' 2>/dev/null || true
}

# plan_ahead_candidate <project> <active> -- the next queued change when it
# needs planning: not the active one, not a draft of the operator that is held
# back, and not complete already.
plan_ahead_candidate() {
  local project="$1" active="$2" change
  while IFS= read -r change; do
    [ -n "$change" ] && [ "$change" != "$active" ] || continue
    plan_held_back "$project" "$change" && continue
    artifacts_ready "$project" "$change" && return 0
    printf '%s\n' "$change"
    return 0
  done < <(queue_candidates_json "$project" | jq -r '.[]' 2>/dev/null)
  return 0
}

plan_ahead_fail() {
  local project="$1" change="$2" reason="$3"
  plan_ahead_slot_release
  plan_ahead_update "$project" '.status = "failed" | .reason = $r' --arg r "$reason" || true
  journal_append "$project" "planning ahead for $change stopped: $reason; it will be planned when its turn comes"
}

# plan_ahead_send <project> <change> <step> -- send the prompt of one step; the
# turn runs while the loop goes on.
plan_ahead_send() {
  local project="$1" change="$2" step="$3" runner kind prompt agent worker sid started session sent_ms handover="" skill answered
  plan_ahead_slot_take "$project" "$change" || { plan_ahead_slot_busy "$project" "$change" "$step"; return 1; }
  runner="$(resolve_role_runner "$project" plan "" "$change" 2>/dev/null)" || { plan_ahead_fail "$project" "$change" "no plan runner"; return 1; }
  kind="$(printf '%s' "$runner" | jq -r '.kind')"
  plan_ahead_worker_load "$project"
  case "$step" in
    explore) prompt="$(compose_explore_prompt "$kind" "$change")" ;;
    clarify) prompt="$(plan_clarify_prompt "$kind" "$change")" ;;
    correct) prompt="$(plan_correct_prompt "$project" "$kind" "$change" plan_ahead)" ;;
    recheck) prompt="$(plan_recheck_prompt "$project" "$kind" "$change" plan_ahead)" ;;
    propose)
      answered="$(state_read_json "$project" | jq -c --arg c "$change" '[(.questions // [])[] | select(.change == $c and .what == "propose" and .answer != null and .delivered_at == null)]')"
      if [ "$answered" != "[]" ]; then
        prompt="$(printf 'The questions about change "%s" were answered:\n' "$change"; jq -r '.[] | "\nQuestion \(.id): \(.question)\nAnswer (\(.answer.source)): \(.answer.choice)" + (if (.answer.reason // "") != "" then "\nReason: \(.answer.reason)" else "" end)' <<<"$answered"; printf '\nContinue the propose turn and follow these answers.\n'; worker_question_instruction "$change"; printf 'End your turn when all four artifacts are written.\n')"
      else
        plan_worker_alive "$project" ahead "$runner" || handover=1
        prompt="$(compose_propose_prompt "$project" "$kind" "$change" "$handover")"
      fi
      ;;
  esac
  if [ "$step" = "explore" ] || [ "$step" = "propose" ]; then
    if [ "$(state_read_json "$project" | jq -r --arg s "$step" '.plan_ahead.repeats[$s] // 0')" -ge 1 ] 2>/dev/null; then
      skill="$(skill_name_for "$kind" "$step")"
      prompt="$prompt"$'\n'"The skill $skill did not run in your last turn. Start this turn by invoking it."
    fi
  fi
  agent="$(role_agent_name plan "ahead-$change")"
  worker="$(exec 8>&-; ensure_role_worker "$project" ahead plan "$runner" "plan-ahead-$(normalize_name "$change")" "$agent" "$project")" || { plan_ahead_worker_store "$project"; plan_ahead_fail "$project" "$change" "the plan worker could not start"; return 1; }
  session="$(printf '%s' "$worker" | jq -r '.session_id // empty')"
  started="$(printf '%s' "$worker" | jq -r '.started_at // empty')"
  sid="$(worker_opencode_session_id "$worker")"
  sent_ms="$(now_ms)"
  if ! send_prompt "$(printf '%s' "$worker" | jq -r '.agent')" "$prompt" "$kind" "$project" "$sid" "$sent_ms" \
       "$runner" "$project" plan "$session" "$started" 8>&-; then
    plan_ahead_worker_store "$project"
    plan_ahead_fail "$project" "$change" "the prompt could not be delivered"
    return 1
  fi
  if [ -n "${BOSS_LAST_PROMPT_SENT_MS:-}" ]; then sent_ms="$BOSS_LAST_PROMPT_SENT_MS"; fi
  if [ "$kind" = "opencode" ]; then
    worker="$(opencode_worker_backfill "$project" ahead "$worker" "$project" "$sent_ms" "$BOSS_OPENCODE_SESSION_WAIT_MS" 2>/dev/null || printf '%s' "$worker")"
  fi
  plan_ahead_worker_store "$project"
  plan_ahead_update "$project" '
    (if (.change // "") == $c then . else {repeats: {}, proof: {}, rounds: 0} end)
    + {change: $c, step: $s, status: "sent", sent_ms: ($ms | tonumber), runner: $runner}' \
    --arg c "$change" --arg s "$step" --arg ms "$sent_ms" --arg runner "$(printf '%s' "$runner" | jq -r '.name')" || true
  state_update "$project" '.planned_changes = (((.planned_changes // []) + [$c]) | unique)' --arg c "$change" || true
  journal_append "$project" "planning ahead: $step turn for $change started beside the running change"
  return 0
}

# plan_ahead_collect <project> -- wait for the turn that was sent (it has usually
# ended long ago), judge it and send the next step.
plan_ahead_collect() {
  local project="$1" change step runner kind worker agent sid sent_ms wait_rc=0 proof skill verdict reps val val_rc=0 state session_id
  state="$(state_read_json "$project")"
  change="$(jq -r '.plan_ahead.change // empty' <<<"$state")"
  step="$(jq -r '.plan_ahead.step // empty' <<<"$state")"
  sent_ms="$(jq -r '.plan_ahead.sent_ms // 0' <<<"$state")"
  [ -n "$change" ] && [ -n "$step" ] || return 0
  runner="$(resolve_role_runner "$project" plan "" "$change" 2>/dev/null)" || { plan_ahead_fail "$project" "$change" "no plan runner"; return 1; }
  kind="$(printf '%s' "$runner" | jq -r '.kind')"
  plan_ahead_worker_load "$project"
  worker="$(state_read_json "$project" | jq -c '.workers.ahead // empty')"
  if [ -z "$worker" ]; then plan_ahead_fail "$project" "$change" "the plan worker is gone"; return 1; fi
  agent="$(printf '%s' "$worker" | jq -r '.agent')"
  sid="$(worker_opencode_session_id "$worker")"
  worker_turn_note "$project" "$change" "$(plan_turn_what "$step")" plan
  wait_worker_settle "$agent" "" "$kind" "$sid" "$sent_ms" "$project" || wait_rc=$?
  state_update "$project" '.worker_turn = null' 2>/dev/null || true
  plan_ahead_slot_release
  if [ "$wait_rc" -ne 0 ]; then
    plan_ahead_worker_store "$project"
    plan_ahead_fail "$project" "$change" "the $step turn did not finish cleanly (outcome ${BOSS_TURN_OUTCOME:-unknown})"
    return 1
  fi
  session_id="$(printf '%s' "$worker" | jq -r '.session_id // empty')"
  [ "$kind" != "opencode" ] || session_id="$sid"
  [ -n "$session_id" ] || session_id="$(agent_session_of "$(printf '%s' "$worker" | jq -r '.pane_id')")"
  if [ "$step" = "explore" ] || [ "$step" = "propose" ]; then
    skill="$(skill_name_for "$kind" "$step")"
    proof="$(skill_proof_for "$kind" "$session_id" "$sent_ms" "$skill")"
    plan_ahead_update "$project" '.proof[$s] = $p' --arg s "$step" --arg p "$proof" || true
    journal_append "$project" "skill $skill in the $step turn of $change (planned ahead): $proof"
    if [ "$proof" = "not_run" ]; then
      reps="$(state_read_json "$project" | jq -r --arg s "$step" '.plan_ahead.repeats[$s] // 0')"
      plan_ahead_worker_store "$project"
      if [ "$reps" -lt 1 ]; then
        plan_ahead_update "$project" '.repeats[$s] = 1' --arg s "$step" || true
        plan_ahead_send "$project" "$change" "$step"
        return 0
      fi
      plan_ahead_fail "$project" "$change" "the skill of the $step turn did not run"
      return 1
    fi
  fi
  plan_ahead_worker_store "$project"
  case "$step" in
    explore|clarify)
      verdict="$(plan_explore_verdict "$project" "$change")"
      case "$verdict" in
        questions)
          plan_ahead_update "$project" '.status = "questions" | .step = "propose"' || true
          journal_append "$project" "planning ahead for $change raised questions; the operator is asked while the current change goes on"
          ;;
        nothing_open|unverifiable)
          plan_ahead_update "$project" '.step = "propose"' || true
          plan_ahead_send "$project" "$change" propose
          ;;
        *)
          reps="$(state_read_json "$project" | jq -r '.plan_ahead.repeats.result // 0')"
          if [ "$reps" -lt 1 ]; then
            plan_ahead_update "$project" '.repeats.result = 1' || true
            plan_ahead_send "$project" "$change" clarify
          else
            plan_ahead_fail "$project" "$change" "the explore turn ended without a clear result"
          fi
          ;;
      esac
      ;;
    *)
      if [ "$(questions_open_json "$project" "$change")" != "[]" ]; then
        plan_ahead_update "$project" '.status = "questions"' || true
        return 0
      fi
      state_update "$project" '.questions |= map(if .change == $c and .answer != null and .delivered_at == null and (.what == "explore" or .what == "propose") then .delivered_at = $at else . end)' \
        --arg c "$change" --arg at "$(now_iso)" || true
      if ! artifacts_ready "$project" "$change"; then
        plan_ahead_fail "$project" "$change" "the propose turn did not write all four artifacts"
        return 1
      fi
      val="$(plan_validate "$project" "$change")" || val_rc=$?
      if [ "$val_rc" -ne 0 ]; then
        reps="$(state_read_json "$project" | jq -r '.plan_ahead.rounds // 0')"
        if [ "$reps" -ge 2 ]; then
          plan_ahead_fail "$project" "$change" "openspec validate still rejects it after two corrections"
          return 1
        fi
        plan_ahead_update "$project" '.rounds = ((.rounds // 0) + 1) | .validation_errors = $e' --arg e "$val" || true
        plan_ahead_send "$project" "$change" correct
        return 0
      fi
      plan_ahead_update "$project" '.status = "ready" | .step = "done"' || true
      journal_append "$project" "plan for $change is ready (made ahead)"
      event_emit "$project" "plan-ready" "$change" "plan" "ready" "" "plan for $change is ready (made ahead)" '{"ahead":true}' || true
      ;;
  esac
  return 0
}

# plan_ahead_advance <project> <active> -- between two phases of the running
# change: collect a finished planning turn, send the next one, or start planning
# the next queued change.
plan_ahead_advance() {
  local project="$1" active="$2" status change next
  plan_ahead_enabled "$project" || return 0
  status="$(plan_ahead_get "$project" status)"
  change="$(plan_ahead_get "$project" change)"
  case "$status" in
    sent)
      # The running change never waits for a planning turn that still works.
      [ "$(agent_state_of "$(state_read_json "$project" | jq -r '.plan_ahead.worker.pane_id // empty')")" != "working" ] || return 0
      plan_ahead_collect "$project" || true
      ;;
    questions)
      if [ "$(questions_open_json "$project" "$change")" = "[]" ]; then
        plan_ahead_send "$project" "$change" propose || true
      fi
      ;;
    waiting_slot) plan_ahead_send "$project" "$change" "$(plan_ahead_get "$project" step)" || true ;;
  esac
  status="$(plan_ahead_get "$project" status)"
  case "$status" in sent|questions|waiting_slot) return 0 ;; esac
  next="$(plan_ahead_candidate "$project" "$active")"
  [ -n "$next" ] || return 0
  change="$(plan_ahead_get "$project" change)"
  # One try per change; a failed or finished plan of the same change stays as it is.
  if [ "$change" = "$next" ] && [ -n "$status" ]; then return 0; fi
  [ -z "$change" ] || plan_ahead_close_worker "$project"
  plan_ahead_update "$project" '{change: $c, step: "explore", status: "sent", repeats: {}, proof: {}, rounds: 0}' --arg c "$next" || true
  plan_ahead_send "$project" "$next" explore || true
}

plan_ahead_ready() {
  state_read_json "$1" | jq -e --arg c "$2" '.plan_ahead.change == $c and .plan_ahead.status == "ready" and ((.plan_ahead.base_changed // false) | not)' >/dev/null 2>&1
}

# plan_ahead_adopt_done <project> <change> -- the plan made ahead is the plan.
plan_ahead_adopt_done() {
  local project="$1" change="$2"
  plan_ahead_close_worker "$project"
  state_update "$project" '
    .plan = {change: $c, step: "done", done: true, ahead: true, proof: (.plan_ahead.proof // {}), repeats: {}, rounds: 0}
    | .plan_ahead = null | .updated_at = $at' --arg c "$change" --arg at "$(now_iso)" || true
}

# plan_ahead_adopt <project> <change> -- the change becomes active: finish what
# the plan worker is doing, then either keep its ready plan or go on with its
# steps in the normal planning of the loop.
plan_ahead_adopt() {
  local project="$1" change="$2" n=0 status step note
  [ "$(plan_ahead_get "$project" change)" = "$change" ] || return 0
  while [ "$(plan_ahead_get "$project" status)" = "sent" ] && [ "$n" -lt 6 ]; do
    plan_ahead_collect "$project" || true
    n=$((n + 1))
  done
  status="$(plan_ahead_get "$project" status)"
  step="$(plan_ahead_get "$project" step)"
  if [ "$status" = "ready" ] && [ "$(plan_ahead_get "$project" base_changed)" != "true" ]; then return 0; fi
  # Not ready (or outdated): the worker goes on in the normal planning.
  note="$(plan_ahead_get "$project" recheck_note)"
  if [ "$status" = "ready" ]; then
    step="recheck"
  elif [ "$status" = "failed" ]; then
    plan_ahead_close_worker "$project"
    state_update "$project" '.plan_ahead = null' || true
    return 0
  fi
  state_update "$project" '
    .plan = {change: $c, step: $s, done: false, ahead: true, proof: (.plan_ahead.proof // {}), repeats: (.plan_ahead.repeats // {}),
             rounds: (.plan_ahead.rounds // 0), recheck_note: $note, validation_errors: (.plan_ahead.validation_errors // "")}
    | (if (.plan_ahead.worker // null) != null then .workers.plan = (.plan_ahead.worker + {role: "plan"}) | .plan_worker = .workers.plan else . end)
    | .plan_ahead = null
    | .planned_changes = (((.planned_changes // []) + [$c]) | unique)
    | .updated_at = $at' --arg c "$change" --arg s "${step:-explore}" --arg note "$note" --arg at "$(now_iso)" || true
  journal_append "$project" "the plan of $change made ahead is not ready; planning goes on with step ${step:-explore}"
}

# plan_ahead_note_archive <project> <archived-change> <base-before> -- the archived
# change may have altered what the planned one relies on: the same capability, or
# a file that the plan names. The plan session then checks the plan.
plan_ahead_note_archive() {
  local project="$1" archived="$2" base_before="$3" next status dir adir caps_next caps_done overlap="" file files n=0
  next="$(plan_ahead_get "$project" change)"
  status="$(plan_ahead_get "$project" status)"
  [ -n "$next" ] && [ "$next" != "$archived" ] || return 0
  case "$status" in sent|questions|ready) ;; *) return 0 ;; esac
  dir="$project/openspec/changes/$next"
  adir="$(ls -d "$project"/openspec/changes/archive/*-"$archived" 2>/dev/null | head -n 1 || true)"
  caps_next="$(ls "$dir/specs" 2>/dev/null || true)"
  caps_done="$(ls "$adir/specs" 2>/dev/null || true)"
  if [ -n "$caps_next" ] && [ -n "$caps_done" ]; then
    overlap="$(comm -12 <(printf '%s\n' "$caps_next" | sort) <(printf '%s\n' "$caps_done" | sort) | tr '\n' ' ')"
    [ -z "$overlap" ] || overlap="specs of $(printf '%s' "$overlap" | sed 's/ $//; s/ /, /g')"
  fi
  if [ -z "$overlap" ] && [ -n "$base_before" ] && [ -d "$dir" ]; then
    files="$(git -C "$project" diff --name-only "$base_before" HEAD 2>/dev/null | grep -v '^openspec/' | head -n 300 || true)"
    while IFS= read -r file; do
      [ -n "$file" ] || continue
      if grep -rqF -- "$file" "$dir" 2>/dev/null; then overlap="${overlap}${overlap:+, }$file"; n=$((n + 1)); [ "$n" -lt 5 ] || break; fi
    done <<<"$files"
  fi
  [ -n "$overlap" ] || return 0
  plan_ahead_update "$project" '.base_changed = true | .recheck_note = $n' \
    --arg n "The finished change \"$archived\" altered what this plan relies on: $overlap." || true
  journal_append "$project" "the plan of $next made ahead relies on what $archived changed ($overlap); its plan session checks it"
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
  worker_slot_enter "$project" || return 9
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
  if [ "$wait_rc" -ne 0 ]; then return "$(worker_turn_rc_map "$wait_rc")"; fi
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
