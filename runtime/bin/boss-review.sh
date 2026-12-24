#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-review -- optional independent review stage and review worker starts.

review_runner_configured() {
  local project="$1" change="${2:-}" pair name
  pair="$(role_runner_name_and_source "$project" review "" "$change" 2>/dev/null || true)"
  name="${pair%%$'\t'*}"
  [ -n "$name" ] || return 1
  printf '%s\n' "$name"
}

review_files_for() {
  local project="$1" sha="$2"
  printf '%s/reviews/%s-independent.json\t%s/reviews/%s-independent.md\n' "$project" "$sha" "$project" "$sha"
}

# review_read_verdict <project> <change> <sha> -- read the review verdict JSON.
# Prefers the expected reviews/<sha>-independent.json, then the newest valid
# reviews/*.json or .boss/review.json for this change/sha.
review_read_verdict() {
  local project="$1" change="$2" sha="$3" expected file found="" verdict
  expected="$project/reviews/$sha-independent.json"
  local -a candidates=()
  candidates+=("$expected")
  candidates+=("$project/.boss/review.json")
  if [ -d "$project/reviews" ]; then
    while IFS= read -r file; do
      [ -n "$file" ] && candidates+=("$file")
    done < <(ls -t "$project"/reviews/*.json 2>/dev/null || true)
  fi
  for file in "${candidates[@]}"; do
    [ -f "$file" ] || continue
    if jq -e 'type == "object" and (.verdict == "clean" or .verdict == "findings")' "$file" >/dev/null 2>&1; then
      local rsha
      rsha="$(jq -r '.reviewed_sha // empty' "$file" 2>/dev/null || true)"
      if [ -n "$rsha" ] && [ "$rsha" != "$sha" ] && [ "$file" != "$expected" ]; then
        continue
      fi
      found="$file"
      break
    fi
  done
  if [ -z "$found" ]; then
    jq -nc --arg file "$expected" --arg change "$change" \
      '{verdict: "missing", findings: [], reviewed_sha: null, file: $file, change: $change}'
    return 0
  fi
  verdict="$(jq -c --arg change "$change" --arg default_file "$expected" --arg file "$found" '
    {verdict: .verdict,
     findings: (if (.findings | type) == "array" then .findings else [] end),
     earlier: (if (.earlier | type) == "array" then .earlier else [] end),
     reviewed_sha: (.reviewed_sha // null),
     file: $file,
     change: $change}' "$found" 2>/dev/null)"
  if [ -z "$verdict" ]; then
    verdict="$(jq -nc --arg file "$expected" --arg change "$change" \
      '{verdict: "missing", findings: [], reviewed_sha: null, file: $file, change: $change}')"
  fi
  printf '%s\n' "$verdict"
}

review_write_findings() {
  local project="$1" change="$2" findings_json="$3" round="$4" dir file
  dir="$project/openspec/changes/$change"
  [ -d "$dir" ] || dir="$(ls -d "$project"/openspec/changes/archive/*-"$change" 2>/dev/null | head -n 1 || true)"
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  file="$dir/review-findings.md"
  {
    printf '# Review findings (round %s)\n\n' "$round"
    printf '%s\n' "$findings_json" | jq -r '.[]? | if type == "string" then "- " + . elif type == "object" and (.id // "") != "" then "- [" + .id + "] (" + (.kind // "behaviour") + ") " + (.description // .text // tostring) else "- " + (tostring) end'
  } >"$file" 2>/dev/null || true
}

review_checkpoint_matches_verdict() {
  local result="$1" file sha
  file="$(jq -er '.file' <<<"$result")" || return 1
  sha="$(jq -er '.reviewed_sha' <<<"$result")" || return 1
  [ -f "$file" ] && jq -e --arg sha "$sha" --argjson result "$result" '
    .reviewed_sha == $sha and .verdict == $result.verdict and
    (.findings // []) == $result.findings
  ' "$file" >/dev/null 2>&1
}

review_checkpoint_save() {
  local project="$1" change="$2" runner="$3" result="$4" session
  jq -e '.model_status == "confirmed" and (.verdict == "clean" or .verdict == "findings")' <<<"$result" >/dev/null ||
    return 0
  review_checkpoint_matches_verdict "$result" || return 0
  session="$(state_read_json "$project" | jq -r '.workers.review.session_id // empty')"
  [ -n "$session" ] || return 0
  state_update "$project" '
    .review_checkpoint = {state: "pending", change: $change, runner: $runner, session: $session, result: $result}
  ' --arg change "$change" --arg runner "$(jq -r '.name' <<<"$runner"):$(runner_config_fingerprint "$runner")" \
    --arg session "$session" --argjson result "$result"
}

review_checkpoint_read() {
  local project="$1" change="$2" runner="$3" sha result
  sha="$(git -C "$project" rev-parse HEAD)" || return 1
  result="$(state_read_json "$project" | jq -ce --arg c "$change" --arg sha "$sha" \
    --arg runner "$(jq -r '.name' <<<"$runner"):$(runner_config_fingerprint "$runner")" '
    .workers.review.session_id as $session | .review_checkpoint |
    select(.state == "pending" and .change == $c and .runner == $runner and
           .session == $session and .result.reviewed_sha == $sha) | .result
  ')" || return 1
  review_checkpoint_matches_verdict "$result" || return 1
  printf '%s\n' "$result"
}

review_evidence_stamp() {
  python3 -c 'from pathlib import Path; import sys; f=Path(sys.argv[1]).stat(); print(f.st_ino, f.st_mtime_ns, f.st_ctime_ns, f.st_size)' "$1" 2>/dev/null
}

# review_worker_turn <project> <change> <runner-json> [stale-file] [explicit-runner]
# -- prompt the configured reviewer for the committed HEAD, wait, verify its
# model and read the verdict.
review_worker_turn() {
  local project="$1" change="$2" runner="$3"
  local sha kind agent worker worker_started worker_session worker_wait_sid session_id model_result verdict round window_round findings_json result file md prompt resume_note
  local prompt_start_ms wait_rc=0 session_source prev_shas prompt_rc=0 stale_file="${4:-}" stale_stamp="" explicit_runner="${5:-}" gate_evidence="" details_json=""
  sha="$(git -C "$project" rev-parse HEAD 2>/dev/null || true)"
  [ -n "$sha" ] || sha="unknown"
  kind="$(printf '%s' "$runner" | jq -r '.kind')"
  if [ -n "$stale_file" ]; then stale_stamp="$(review_evidence_stamp "$stale_file")" || stale_stamp=""; fi
  IFS=$'\t' read -r file md <<<"$(review_files_for "$project" "$sha")"
  mkdir -p "$project/reviews" 2>/dev/null || true
  gate_evidence="$(review_gate_evidence_for "$project" "$sha" "$change" 2>/dev/null || true)"
  prompt="$(review_prompt_for "$change" "$project" "$sha" "${file#"$project"/}" "${md#"$project"/}" "$gate_evidence" "$(escalation_previous_findings "$project")" "$(lanes_mode "$project" && state_read_json "$project" | jq -r '.base_branch // empty' || true)")"
  resume_note="$(quota_resume_note_for "$project" "review")"
  if [ -n "$resume_note" ]; then prompt="$prompt"$'\n'"$resume_note"; fi
  prompt="$(question_answer_prompt "$project" "$change" review "$prompt" "$runner" || printf '%s' "$prompt")"
  worker_turn_note "$project" "$change" review review
  agent="$(role_agent_name review "$change")"
  worker="$(exec 8>&-; ensure_role_worker "$project" review review "$runner" "review-$(normalize_name "$change")" "$agent" "$project")" || exit 1
  worker_session="$(printf '%s' "$worker" | jq -r '.session_id // empty')"
  worker_started="$(printf '%s' "$worker" | jq -r '.started_at // empty')"
  worker_wait_sid="$(worker_opencode_session_id "$worker")"
  local review_runner_name review_runner_source
  review_runner_name="$(printf '%s' "$runner" | jq -r '.name')"
  review_runner_source="$(runner_source_for "$project" review "$review_runner_name" "$change" "$explicit_runner")"
  journal_append "$project" "review round for $change at $sha started (reviewer $review_runner_name, source $review_runner_source)"
  prompt_start_ms="$(now_ms)"
  worker_slot_enter "$project" || return 9
  send_prompt "$(printf '%s' "$worker" | jq -r '.agent')" "$prompt" "$kind" "$project" "$worker_wait_sid" "$prompt_start_ms" \
    "$runner" "$project" review "$worker_session" "$worker_started" || prompt_rc=$?
  if [ "$prompt_rc" -ne 0 ]; then
    worker_slot_leave
    return "$prompt_rc"
  fi
  if [ -n "${BOSS_LAST_PROMPT_SENT_MS:-}" ]; then prompt_start_ms="$BOSS_LAST_PROMPT_SENT_MS"; fi
  if [ "$kind" = "opencode" ]; then
    worker="$(opencode_worker_backfill "$project" review "$worker" "$project" "$prompt_start_ms" "$BOSS_OPENCODE_SESSION_WAIT_MS" 2>/dev/null || true)"
    worker_wait_sid="$(worker_opencode_session_id "$worker")"
  fi
  wait_worker_settle "$(printf '%s' "$worker" | jq -r '.agent')" "" "$kind" "$worker_wait_sid" "$prompt_start_ms" "$project" || wait_rc=$?
  worker_slot_leave
  if [ "$wait_rc" -ne 0 ]; then return "$(worker_turn_rc_map "$wait_rc")"; fi
  session_id="$worker_session"
  session_source="herdr"
  if [ "$kind" = "opencode" ]; then
    session_id="$worker_wait_sid"
    session_source="opencode"
  fi
  [ -n "$session_id" ] || session_id="$(agent_session_of "$(printf '%s' "$worker" | jq -r '.pane_id')")"
  if [ -n "$session_id" ]; then
    state_update_worker_session "$project" review "$session_id" "$session_source"
  fi
  model_result="$(verify_worker_model "$project" review "$runner" "$worker_started" "$session_id")" || model_result="null"
  if [ "$(questions_open_json "$project" "$change")" != "[]" ]; then
    # The reviewer waits for an answer: no verdict and no counted round.
    jq -nc --arg sha "$sha" --arg reviewer "$review_runner_name" --argjson model_result "$model_result" \
      '{verdict: "question", result: "question", findings: [], file: null, reviewed_sha: $sha, reviewer: $reviewer,
        round: null, window_round: null, model_status: ($model_result.status // "unverifiable"), model_verification: $model_result}'
    return 0
  fi
  verdict="$(review_read_verdict "$project" "$change" "$sha")"
  if [ -n "$stale_stamp" ] && [ "$(jq -r '.file' <<<"$verdict")" = "$stale_file" ] &&
     [ "$(review_evidence_stamp "$stale_file")" = "$stale_stamp" ]; then
    verdict="$(jq -c '.verdict = "missing" | .findings = []' <<<"$verdict")"
  fi
  verdict="$(escalation_carry_open "$project" "$verdict")" || return 1
  result="$(printf '%s' "$verdict" | jq -r '.verdict')"
  findings_json="$(printf '%s' "$verdict" | jq -c '.findings // []')"
  details_json="$(escalation_review_details "$(printf '%s' "$verdict" | jq -c '{findings: (.findings // []), earlier: (.earlier // [])}')")" || details_json='{"findings":[],"earlier":[]}'
  round="$(state_read_json "$project" | jq -r '(.last_review.round // 0) + 1' 2>/dev/null || printf 1)"
  prev_shas="$(state_read_json "$project" | jq -c '.review_window_shas // []' 2>/dev/null || printf '[]')"
  window_round="$(printf '%s' "$prev_shas" | jq -r --arg sha "$sha" 'if index($sha) == null then length + 1 else length end')"
  if [ "$result" = "findings" ]; then
    review_write_findings "$project" "$change" "$findings_json" "$round"
  fi
  state_update "$project" '
    .last_review = {
      result: $result,
      verdict: $result,
      findings: $findings,
      details: $details.findings,
      earlier: $details.earlier,
      reviewer: $reviewer,
      reviewer_runner: $runner,
      model: $model_declared,
      model_status: $model_status,
      model_actual: (if $model_actual == "" then null else $model_actual end),
      effort_declared: (if $effort_declared == "" then null else $effort_declared end),
      effort_status: (if $effort_status == "" then null else $effort_status end),
      effort_actual: (if $effort_actual == "" then null else $effort_actual end),
      model_switched: $model_switched,
      reviewed_sha: $sha,
      review_file: $file,
      review_md: $md,
      round: $round,
      window_round: $window_round,
      at: $at
    }
    | .review_last = .last_review
    | .review_window_shas = (((.review_window_shas // []) + [$sha]) | unique)
    | .updated_at = $at
    | (if (.active | type) == "object" then .active.last_review = .last_review else . end)
  ' --arg result "$result" --argjson findings "$findings_json" --argjson details "$details_json" \
    --arg reviewer "$(printf '%s' "$runner" | jq -r '.name')" \
    --arg runner "$(printf '%s' "$runner" | jq -r '.name')" \
    --arg model_declared "$(printf '%s' "$runner" | jq -r '.model // empty')" \
    --arg model_status "$(printf '%s' "$model_result" | jq -r '.status // "unverifiable"')" \
    --arg model_actual "$(printf '%s' "$model_result" | jq -r '.model // empty')" \
    --arg effort_declared "$(runner_effort_value "$runner")" \
    --arg effort_status "$(printf '%s' "$model_result" | jq -r '.effort_status // empty')" \
    --arg effort_actual "$(printf '%s' "$model_result" | jq -r '.effort // empty')" \
    --argjson model_switched "$(printf '%s' "$model_result" | jq -c '.model_switched // []' 2>/dev/null || printf '[]')" \
    --arg sha "$sha" --arg file "$file" --arg md "$md" \
    --argjson round "$round" --argjson window_round "$window_round" --arg at "$(now_iso)" \
    8>&- || true
  jq -nc --arg verdict "$result" --argjson findings "$findings_json" --argjson details "$details_json" \
    --arg file "$(printf '%s' "$verdict" | jq -r '.file // empty')" \
    --arg sha "$sha" --argjson model_result "$model_result" \
    --arg reviewer "$(printf '%s' "$runner" | jq -r '.name')" \
    --argjson round "$round" --argjson window_round "$window_round" \
    '{verdict: $verdict, result: $verdict, findings: $findings, details: $details.findings,
      earlier: $details.earlier, file: $file,
      reviewed_sha: $sha, reviewer: $reviewer, round: $round,
      window_round: $window_round,
      model_status: ($model_result.status // "unverifiable"),
      model_verification: $model_result}'
}

cmd_review() {
  local sub="" change="" project_name="" runner_name="" json_only=0 arg
  if [ $# -gt 0 ]; then
    case "$1" in
      start) sub="start"; shift ;;
    esac
  fi
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --runner) runner_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) if [ -z "$change" ]; then change="$arg"; else usage_error "unexpected argument: $arg"; fi ;;
    esac
  done
  [ -n "$change" ] || usage_error "usage: boss review [start] <change> [--project <path>] [--runner <name>] [--json]"
  local project runner configured verdict out
  project="$(resolve_project "$project_name")"
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  run_lock_acquire "$project"
  if [ -n "$runner_name" ]; then
    runner="$(resolve_runner_json "$project" "$runner_name")" || exit 1
  else
    configured="$(review_runner_configured "$project" "$change" 2>/dev/null || true)"
    if [ -z "$configured" ]; then
      if [ "$sub" = "start" ]; then
        die_json "review_runner_missing" "no review runner is configured for $project; add roles.review = \"<runner>\" to boss.toml"
      fi
      out="$(jq -nc --arg change "$change" --arg project "$project" \
        '{change: $change, project: $project, status: "skipped", result: "skipped", reason: "no_review_runner", findings: []}')"
      if [ "$json_only" -eq 1 ]; then printf '%s\n' "$out"; else printf 'review skipped: no review runner configured\n'; fi
      return 0
    fi
    runner="$(resolve_role_runner "$project" review "" "$change") || exit 1"
  fi
  if quota_manual_block "$project" "$runner" "pre_start" "$change" "review"; then
    quota_manual_blocked_json "$project" "$change" | jq -c --arg kind "$(printf '%s' "$runner" | jq -r '.kind')" \
      --arg runner "$(printf '%s' "$runner" | jq -r '.name')" --arg sub "$sub" \
      '. + {role: "review", kind: $kind, runner: $runner, agent: ("review-" + (.change // "")), verdict: null, findings: []}'
    return 0
  fi
  local review_rc=0
  verdict="$(exec 8>&-; review_worker_turn "$project" "$change" "$runner" "" "$runner_name")" || review_rc=$?
  if [ "$review_rc" -eq 2 ] || [ "$review_rc" -ge 3 ] && [ "$review_rc" -ne 4 ]; then
    worker_turn_rc_die "$([ "$review_rc" -eq 3 ] && printf 1 || printf '%s' "$review_rc")" "review worker for $change"
  elif [ "$review_rc" -ne 0 ]; then
    exit 1
  fi
  if [ "$sub" = "start" ]; then
    jq -nc --arg change "$change" --arg project "$project" --arg status "started" \
      --arg runner "$(printf '%s' "$runner" | jq -r '.name')" \
      --arg kind "$(printf '%s' "$runner" | jq -r '.kind')" \
      --argjson w "$verdict" \
      '{change: $change, project: $project, status: $status, role: "review",
        runner: $runner, kind: $kind, agent: ("review-" + $change),
        verdict: $w.verdict, verdict_file: $w.file, findings: $w.findings,
        reviewed_sha: $w.reviewed_sha, model_status: $w.model_status,
        model_verification: $w.model_verification}'
  else
    if [ "$json_only" -eq 1 ]; then
      jq -nc --arg change "$change" --arg project "$project" --argjson w "$verdict" \
        '{change: $change, project: $project} + $w'
    else
      printf 'review %s: %s (%s)\n' "$change" "$(printf '%s' "$verdict" | jq -r '.verdict')" "$(printf '%s' "$verdict" | jq -r '.file')"
    fi
  fi
}
