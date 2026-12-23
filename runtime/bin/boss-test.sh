#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-test -- the project test command and the shared heavy-run lock.

cmd_test() {
  local change="" project_name="" json_only=0 arg project out rc result timeout_s exit_code
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) if [ -z "$change" ]; then change="$arg"; else usage_error "unexpected argument: $arg"; fi ;;
    esac
  done
  project="$(resolve_project "$project_name")"
  mkdir -p "$(state_dir_for "$project")" 2>/dev/null || true
  run_lock_acquire "$project"
  out="$(exec 8>&-; test_gate_execute "$project" "$change" test)" || rc=$?
  rc="${rc:-0}"
  if [ -z "$out" ]; then
    exit "$rc"
  fi
  result="$(printf '%s' "$out" | jq -r '.result')"
  if [ -f "$(state_file_for "$project")" ]; then
    state_update "$project" '.last_test = $t | (if (.active | type) == "object" then .active.last_test = $t else . end) | .updated_at = $at' \
      --argjson t "$out" --arg at "$(now_iso)" 2>/dev/null || true
  fi
  if [ "$json_only" -eq 1 ]; then
    printf '%s\n' "$out"
  else
    printf 'test: %s (executed %s, failed %s, exit %s)\n' \
      "$result" "$(printf '%s' "$out" | jq -r '.count')" \
      "$(printf '%s' "$out" | jq -r '.failed')" \
      "$(printf '%s' "$out" | jq -r '.exit_code')"
    printf 'log: %s\n' "$(printf '%s' "$out" | jq -r '.log')"
  fi
  case "$result" in
    pass) return 0 ;;
    timeout) return 124 ;;
    *) return 1 ;;
  esac
}

cmd_run_locked() {
  local project_name="" json_only=0 arg project log rc result command_str="" a
  local -a cmd=()
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --)
        while [ $# -gt 0 ]; do cmd+=("$1"); shift; done
        break
        ;;
      --*) usage_error "unknown option: $arg" ;;
      *)
        cmd+=("$arg")
        while [ $# -gt 0 ]; do cmd+=("$1"); shift; done
        break
        ;;
    esac
  done
  [ "${#cmd[@]}" -gt 0 ] || usage_error "usage: boss run-locked [--project <path>] [--json] -- <command...>"
  project="$(resolve_project "$project_name")"
  for a in "${cmd[@]}"; do
    command_str="${command_str}${command_str:+ }$(printf '%q' "$a")"
  done
  suite_lock_acquire "$project" "" "$command_str" "${BOSS_SUITE_LOCK_TIMEOUT_S:-3600}" "" 8>&- || exit 1
  log="$(test_log_file "project" "run-locked")"
  [ -n "$log" ] || log="/dev/null"
  ( cd "$project" && exec 8>&- 9>&-; "${cmd[@]}" ) >"$log" 2>&1
  rc=$?
  suite_lock_release
  if [ "$rc" -eq 0 ]; then result="pass"; else result="fail"; fi
  if [ "$json_only" -eq 1 ]; then
    jq -nc --arg result "$result" --arg command "$command_str" --arg root "$project" \
      --arg log "$log" --argjson exit_code "$rc" \
      '{result: $result, command: $command, root: $root, log: $log, exit_code: $exit_code}'
  else
    tail -n 40 "$log" 2>/dev/null || true
  fi
  return "$rc"
}
