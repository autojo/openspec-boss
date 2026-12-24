#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-doctor -- read-only project configuration and native harness preflight.

doctor_check_json() {
  jq -nc --arg id "$1" --arg s "$2" --arg h "$3" \
    '{id: $id, status: $s, hint: (if $h == "" then null else $h end)}'
}

doctor_add() {
  doctor_check_json "$1" "$2" "$3" >>"${DOCTOR_TMP:-/dev/null}"
}

cmd_doctor() {
  local project_name="" want_json=0 fix=0 arg project
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) want_json=1 ;;
      --fix) fix=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) usage_error "unexpected argument: $arg" ;;
    esac
  done
  project="$(resolve_project "$project_name")"
  DOCTOR_TMP="$(mktemp)" || die_json "state_write" "cannot create a temporary file"
  local cfg='{}' cfg_ok=0 config_path err_file
  config_path="$(project_config_path "$project")"
  if [ ! -f "$config_path" ]; then
    doctor_add project_config fail "no project boss.toml at $config_path; run 'boss init --project $project' (no global boss.toml is read or created)"
  else
    err_file="$(mktemp)"
    if cfg="$(config_json "$project" 2>"$err_file")"; then
      cfg_ok=1
      doctor_add project_config ok ""
    else
      local err_msg
      err_msg="$(jq -r '.message // empty' "$err_file" 2>/dev/null || true)"
      [ -n "$err_msg" ] || err_msg="$(head -n 1 "$err_file" 2>/dev/null || true)"
      doctor_add project_config fail "${err_msg:-invalid project boss.toml}"
    fi
    rm -f "$err_file"
  fi
  if command -v git >/dev/null 2>&1 && git -C "$project" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if git -C "$project" ls-files --error-unmatch -- boss.toml >/dev/null 2>&1; then
      doctor_add config_tracked warn "boss.toml is tracked by Git; it is operator-owned and should be gitignored (add boss.toml to .gitignore and remove it from the index); boss doctor changed no file"
    else
      doctor_add config_tracked ok ""
    fi
  else
    doctor_add config_tracked ok "not a Git checkout; the tracked-config check is skipped"
  fi
  if command -v openspec >/dev/null 2>&1; then
    doctor_add openspec_cli ok ""
  else
    doctor_add openspec_cli fail "install OpenSpec ('openspec') and put it on PATH"
  fi
  local have_herdr=0
  if command -v herdr >/dev/null 2>&1; then
    have_herdr=1
    doctor_add herdr_cli ok ""
  else
    doctor_add herdr_cli fail "install Herdr and put 'herdr' on PATH"
  fi
  local dep_missing=""
  command -v jq >/dev/null 2>&1 || dep_missing="$dep_missing jq"
  command -v python3 >/dev/null 2>&1 || dep_missing="$dep_missing python3"
  command -v git >/dev/null 2>&1 || dep_missing="$dep_missing git"
  if [ -z "$dep_missing" ]; then
    doctor_add dependencies ok ""
  else
    doctor_add dependencies fail "install:$dep_missing"
  fi

  if [ "$cfg_ok" -eq 1 ]; then
    local test_cmd review_name
    test_cmd="$(printf '%s' "$cfg" | jq -r '.tests.command // empty')"
    if [ -n "$test_cmd" ]; then
      doctor_add test_command ok "command: $test_cmd"
    else
      doctor_add test_command warn "no test command configured; add [tests] command = \"...\" to boss.toml"
    fi
    review_name="$(printf '%s' "$cfg" | jq -r '.roles.review // .review.runner // empty')"
    if [ -n "$review_name" ]; then
      doctor_add review_runner ok "review runner: $review_name"
    else
      doctor_add review_runner ok "independent review is disabled (no review runner configured)"
    fi
    doctor_add roles ok "plan=$(printf '%s' "$cfg" | jq -r '.roles.plan // "-"') apply=$(printf '%s' "$cfg" | jq -r '.roles.apply // "-"') review=$(printf '%s' "$cfg" | jq -r '.roles.review // .review.runner // "-"')"
    local retired_key retired_hint
    while IFS=$'\t' read -r retired_key retired_hint; do
      [ -n "$retired_key" ] || continue
      doctor_add "retired:$retired_key" warn "$retired_key in boss.toml is ignored since the boss agent was removed; $retired_hint; boss doctor changed no file"
    done < <(config_retired_keys "$project")
    local limits_desc
    limits_desc="$(config_limits_json "$project" "$cfg" 2>/dev/null | jq -r '"max_apply_fix_rounds=\(.max_apply_fix_rounds); max_review_rounds=\(.max_review_rounds)"' 2>/dev/null || true)"
    [ -n "$limits_desc" ] || limits_desc="cannot resolve [limits] configuration"
    if [ -n "${BOSS_AGENT_SETTLE_TIMEOUT_MS:-}" ]; then
      doctor_add settle_timeout_variable warn "BOSS_AGENT_SETTLE_TIMEOUT_MS has no effect any more; a worker turn has no fixed maximum, set [workers] standstill_min in boss.toml instead"
    fi
    doctor_add limits ok "$limits_desc"
    local same_model
    while IFS=$'\t' read -r same_model; do
      [ -n "$same_model" ] || continue
      doctor_add "same_model:${same_model%% *}" warn "$same_model; a reviewer that is the builder's own model tends to repeat its blind spots; this does not stop a run, boss doctor changed no file"
    done < <(printf '%s' "$cfg" | jq -r '
      . as $c
      | def model($n): (($c.runners // {})[$n].model // null);
      def roleview: ($c.roles // {}) as $r
        | {apply: ($r.apply // null), review: ($r.review // ($c.review // {}).runner // null)};
      [ ( roleview as $r
          | if $r.apply != null and $r.review != null and model($r.apply) != null and model($r.apply) == model($r.review)
            then "roles: apply runner \($r.apply) and review runner \($r.review) use the same model \(model($r.apply))" else empty end ),
        ( ($c.levels // {}) | to_entries[] | .key as $l | .value as $lv
          | ($lv.review // roleview.review) as $v
          | ($lv.apply // [])[] | split("@")[0] as $a
          | if $v != null and model($a) != null and model($a) == model($v)
            then "level \($l): apply step \($a) and review runner \($v) use the same model \(model($a))" else empty end )
      ] | unique | .[]')

    local queue_json qchange qrole qrunner queue_valid=1 queue_count=0 queue_issues="" queue_configured="" queue_id
    queue_json="$(queue_list_json "$project")"
    while IFS=$'\t' read -r qchange qrole qrunner; do
      [ -n "$qchange" ] || continue
      queue_count=$((queue_count + 1))
      queue_id="queue_runner:${qchange}:${qrole}"
      if printf '%s' "$cfg" | jq -e --arg n "$qrunner" '(.runners // {}) | has($n)' >/dev/null 2>&1; then
        doctor_add "$queue_id" ok "queue override $qrole=$qrunner"
      else
        queue_configured="$(printf '%s' "$cfg" | jq -r '(.runners // {}) | keys | join(", ") | if . == "" then "(none)" else . end')"
        doctor_add "$queue_id" fail "queue change '$qchange' role '$qrole' names unknown runner '$qrunner'; configured runners: $queue_configured; boss doctor changed no file"
        queue_valid=0
        queue_issues="${queue_issues}${queue_issues:+, }${qchange}:${qrole}=${qrunner}"
      fi
    done < <(printf '%s' "$queue_json" | jq -r '.[] | select((.runners // {}) | length > 0) | .change as $c | .runners | to_entries[] | select(.key != "level") | [$c, .key, (.value | tostring)] | @tsv')
    if [ "$queue_valid" -eq 1 ]; then
      if [ "$queue_count" -eq 0 ]; then
        doctor_add queue_runners ok "no queue runner overrides"
      else
        doctor_add queue_runners ok "$queue_count queue runner override(s) name configured runners"
      fi
    else
      doctor_add queue_runners fail "unknown queue override runner(s): $queue_issues; boss doctor changed no file"
    fi

    local kinds="" kind status_out bad_kinds="" bad_runner="" name rjson rkind
    status_out=""
    if [ "$have_herdr" -eq 1 ]; then
      status_out="$(herdr integration status 2>/dev/null || true)"
    fi
    while IFS=$'\t' read -r name rkind; do
      [ -n "$name" ] || continue
      kinds="${kinds}${kinds:+ }$rkind"
      if command -v "$rkind" >/dev/null 2>&1; then
        doctor_add "${rkind}_runner:${name}" ok ""
      else
        doctor_add "${rkind}_runner:${name}" fail "install the $rkind CLI on PATH"
        bad_runner="$bad_runner $rkind"
      fi
      if [ "$rkind" = "codex" ]; then
        if [ "$have_herdr" -eq 1 ]; then
          if printf '%s\n' "$status_out" | grep -q '^codex: current'; then
            doctor_add "codex_integration:${name}" ok ""
          else
            if printf '%s\n' "$status_out" | grep -q '^codex:'; then
              doctor_add "codex_integration:${name}" fail "codex integration is not current; run 'herdr integration install codex'"
            else
              doctor_add "codex_integration:${name}" fail "no codex integration (unknown); run 'herdr integration install codex'"
            fi
          fi
        else
          doctor_add "codex_integration:${name}" fail "no codex integration (unknown); install herdr first"
        fi
        rjson="$(printf '%s' "$cfg" | jq -c --arg n "$name" '.runners[$n]')"
        if codex_args_have_bypass_control "$rjson" >/dev/null 2>&1; then
          doctor_add "codex_bypass:${name}" ok "sets the explicit Codex bypass flag or an explicit sandbox/approval flag in args; boss doctor changed no file and never edits ~/.codex/config.toml"
        else
          doctor_add "codex_bypass:${name}" warn "Codex starts in bypass mode (--dangerously-bypass-approvals-and-sandbox); the command-pattern deny list is not enforced for Codex and ~/.codex/config.toml is never edited; boss doctor changed no file"
        fi
      fi
      if [ "$rkind" = "claude" ]; then
        local claude_apply claude_legacy=0 claude_has_skill=0
        claude_apply="$(printf '%s' "$cfg" | jq -r --arg n "$name" '.runners[$n].apply // empty')"
        [ -n "$claude_apply" ] || claude_apply="$(apply_template_for claude)"
        case "$claude_apply" in *"/opsx:"*) claude_legacy=1 ;; esac
        case "$claude_apply" in *openspec-apply-change*) claude_has_skill=1 ;; esac
        if [ "$claude_legacy" -eq 1 ] || [ "$claude_has_skill" -eq 0 ]; then
          if [ "$claude_legacy" -eq 1 ]; then
            doctor_add "claude_apply_spelling:${name}" warn "Claude runner '${name}' apply template '${claude_apply}' uses a legacy /opsx: spelling; expected /openspec-apply-change {change}; boss doctor changed no file"
          else
            doctor_add "claude_apply_spelling:${name}" warn "Claude runner '${name}' apply template '${claude_apply}' does not mention openspec-apply-change; expected /openspec-apply-change {change}; boss doctor changed no file"
          fi
        else
          doctor_add "claude_apply_spelling:${name}" ok "apply template: ${claude_apply}"
        fi
      fi
      if [ "$rkind" = "opencode" ]; then
        local opencode_apply opencode_legacy=0 opencode_has_skill=0
        opencode_apply="$(printf '%s' "$cfg" | jq -r --arg n "$name" '.runners[$n].apply // empty')"
        [ -n "$opencode_apply" ] || opencode_apply="$(apply_template_for opencode)"
        case "$opencode_apply" in *"/opsx-"*|*"/opsx:"*) opencode_legacy=1 ;; esac
        case "$opencode_apply" in *openspec-apply-change*) opencode_has_skill=1 ;; esac
        if [ "$opencode_legacy" -eq 1 ] || [ "$opencode_has_skill" -eq 0 ]; then
          if [ "$opencode_legacy" -eq 1 ]; then
            doctor_add "opencode_apply_spelling:${name}" warn "OpenCode runner '${name}' apply template '${opencode_apply}' uses a legacy /opsx- or /opsx: spelling; expected /openspec-apply-change {change}; boss doctor changed no file"
          else
            doctor_add "opencode_apply_spelling:${name}" warn "OpenCode runner '${name}' apply template '${opencode_apply}' does not mention openspec-apply-change; expected /openspec-apply-change {change}; boss doctor changed no file"
          fi
        else
          doctor_add "opencode_apply_spelling:${name}" ok "apply template: ${opencode_apply}"
        fi
      fi
    done < <(printf '%s' "$cfg" | jq -r '(.runners // {}) | to_entries[] | "\(.key)\t\(.value.kind // "")"')

    local quota_kind quota_eval quota_status quota_hint quota_kinds quota_cfg
    quota_cfg="$(config_quota_json "$project" "$cfg" 2>/dev/null || true)"
    quota_kinds="$(printf '%s' "$cfg" | jq -r '[(.runners // {})[] | .kind // empty | select(. == "claude" or . == "codex")] | unique[]')"
    while IFS= read -r quota_kind; do
      [ -n "$quota_kind" ] || continue
      quota_eval="$(quota_evaluate_kind_json "$project" "$quota_kind" "$quota_cfg" "" 2>/dev/null || true)"
      if ! printf '%s' "$quota_eval" | jq -e 'type == "object"' >/dev/null 2>&1; then
        doctor_add "quota_${quota_kind}" warn "cannot evaluate $quota_kind quota source; boss doctor changed no file"
        continue
      fi
      local qstatus qelig qsource qobserved qstale qresume qhint qblockdesc qsummary
      qelig="$(printf '%s' "$quota_eval" | jq -r '.eligibility // "unknown"')"
      qstatus="$(printf '%s' "$quota_eval" | jq -r '.status // "unknown"')"
      qsource="$(printf '%s' "$quota_eval" | jq -r '.source // "unknown"')"
      qobserved="$(printf '%s' "$quota_eval" | jq -r '.observed_at // "never"')"
      qstale="$(printf '%s' "$quota_eval" | jq -r '.stale // false')"
      qresume="$(printf '%s' "$quota_eval" | jq -r '.resume_at_iso // .resume_at // "unknown"')"
      if [ "$qelig" = "unknown" ] || [ "$qstatus" = "unknown" ]; then
        qhint="$(printf '%s' "$quota_eval" | jq -r '(.warnings // [])[0] // "quota source is unavailable"')"
        doctor_add "quota_${quota_kind}" warn "$qhint (source: $qsource; boss doctor changed no file)"
      elif [ "$qstale" = "true" ]; then
        qhint="$(printf '%s' "$quota_eval" | jq -r '(.warnings // [])[0] // "quota source is stale"')"
        doctor_add "quota_${quota_kind}" warn "$qhint (observed $qobserved, source: $qsource; boss doctor changed no file)"
      elif [ "$qelig" = "blocked" ]; then
        qblockdesc="$(printf '%s' "$quota_eval" | jq -r '(.blocking_windows // []) | map("\(.window // "window") \(.used_percent // "?")% (threshold \(.threshold_percent // "?")%)") | join(", ")')"
        doctor_add "quota_${quota_kind}" warn "quota is blocked: ${qblockdesc:-unknown window}; reset $qresume; source: $qsource; boss doctor changed no file"
      elif [ "$(printf '%s' "$quota_eval" | jq -r '(.warnings // []) | length')" -gt 0 ]; then
        qhint="$(printf '%s' "$quota_eval" | jq -r '(.warnings // [])[0] // "quota warning"')"
        doctor_add "quota_${quota_kind}" warn "$qhint (observed $qobserved, source: $qsource; boss doctor changed no file)"
      else
        qsummary="$(printf '%s' "$quota_eval" | jq -r '(.windows // {}) | "5h \(.five_hour.used_percent // "?")%, week \(.week.used_percent // "?")%"')"
        doctor_add "quota_${quota_kind}" ok "source: $qsource; observed $qobserved; $qsummary; boss doctor changed no file"
      fi
    done <<< "$quota_kinds"
    local usage_guard_path="$HOME/.claude/hooks/usage-guard.sh"
    if [ -e "$usage_guard_path" ]; then
      doctor_add usage_guard ok "legacy Claude hook present at $usage_guard_path (informational; boss does not modify it; retire or narrow it once boss quota handling is active)"
    else
      doctor_add usage_guard ok "no legacy Claude usage-guard.sh hook at $usage_guard_path (informational)"
    fi

    if [ "$have_herdr" -eq 1 ] && [ -n "$kinds" ]; then
      for kind in $(printf '%s\n' $kinds | sort -u); do
        printf '%s\n' "$status_out" | grep -q "^$kind: current" || bad_kinds="$bad_kinds $kind"
      done
      if [ -z "$bad_kinds" ]; then
        doctor_add herdr_integration ok ""
      else
        doctor_add herdr_integration fail "run 'herdr integration install <kind>' for:$bad_kinds"
      fi
      if [ -n "$(find_workspace_for_repo "$project" 2>/dev/null || true)" ]; then
        doctor_add workspace ok ""
      else
        doctor_add workspace warn "no Herdr workspace for $project yet; a worker start will create one"
      fi
    else
      doctor_add herdr_integration warn "cannot check Herdr integrations without herdr"
      doctor_add workspace warn "cannot check the workspace without herdr"
    fi
    if [ -z "$bad_runner" ]; then
      doctor_add runner_path ok ""
    else
      doctor_add runner_path fail "put the runner on PATH:$bad_runner"
    fi
  fi
  local suite_json suite_desc
  suite_json="$(suite_lock_state_json)"
  suite_desc="$(printf '%s' "$suite_json" | jq -r 'if .enabled then (if .held then "on (held)" else "on (free)" end) else "off" end' 2>/dev/null || printf unknown)"
  doctor_add suite_lock ok "$suite_desc"
  machine_doctor_check
  doctor_lane_check "$project"
  if [ -w "$project" ]; then
    doctor_add write_access ok ""
  else
    doctor_add write_access fail "project directory $project is not writable"
  fi

  local checks overall json
  checks="$(jq -s '.' "$DOCTOR_TMP")"
  rm -f "$DOCTOR_TMP"
  if [ "$(printf '%s' "$checks" | jq '[.[] | select(.status == "fail")] | length')" -gt 0 ]; then
    overall="fail"
  elif [ "$(printf '%s' "$checks" | jq '[.[] | select(.status == "warn")] | length')" -gt 0 ]; then
    overall="warn"
  else
    overall="ok"
  fi
  json="$(jq -nc --arg project "$project" --arg status "$overall" --argjson checks "$checks" \
    '{project: $project, status: $status, checks: $checks, changed_files: false}')"
  if [ "$want_json" -eq 1 ]; then
    printf '%s\n' "$json"
    return 0
  fi
  printf 'project: %s\n' "$project"
  printf '%s' "$checks" | jq -r '.[] | "\(.id): \(.status)" + (if .hint then " -- " + .hint else "" end)'
  printf 'overall: %s\n' "$overall"
  printf '%s\n' "$json"
  return 0
}
