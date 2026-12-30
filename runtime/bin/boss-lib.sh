#!/usr/bin/env bash
# shellcheck disable=SC2034  # this file defines globals the other runtime files read.
# Shared helpers for the boss runtime (bin/boss and its command modules).
# Sourced, never executed directly. Comments and messages are in English.

set -u

BOSS_VERSION="3.0.8"

# Private per-process cache file for the validated project configuration.
# runtime/bin/boss creates it with mktemp (mode 0600) and removes it on exit;
# config_json validates it against the current boss.toml mtime.
BOSS_CONFIG_CACHE_FILE="${BOSS_CONFIG_CACHE_FILE:-}"

# Host-level state root for logs, the shared suite lock and test logs. Project
# configuration and project loop state stay inside the project (.boss/).
BOSS_STATE_DIR="${BOSS_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/openspec-boss}"
BOSS_LOCKS_DIR="$BOSS_STATE_DIR/locks"
BOSS_LOGS_DIR="$BOSS_STATE_DIR/logs"

BOSS_AGENT_START_TIMEOUT_MS="${BOSS_AGENT_START_TIMEOUT_MS:-120000}"
BOSS_AGENT_BUSY_RETRY_MS="${BOSS_AGENT_BUSY_RETRY_MS:-30000}"
BOSS_AGENT_TUI_TIMEOUT_MS="${BOSS_AGENT_TUI_TIMEOUT_MS:-60000}"
BOSS_AGENT_PROMPT_TIMEOUT_MS="${BOSS_AGENT_PROMPT_TIMEOUT_MS:-90000}"
BOSS_AGENT_PROMPT_GRACE_MS="${BOSS_AGENT_PROMPT_GRACE_MS:-10000}"
BOSS_AGENT_PROMPT_RETRY_S="${BOSS_AGENT_PROMPT_RETRY_S:-2}"
BOSS_RUNNER_READY_TIMEOUT_MS="${BOSS_RUNNER_READY_TIMEOUT_MS:-90000}"
BOSS_SUITE_LOCK_TIMEOUT_S="${BOSS_SUITE_LOCK_TIMEOUT_S:-3600}"
BOSS_TEST_TIMEOUT_S="${BOSS_TEST_TIMEOUT_S:-}"
BOSS_MAX_APPLY_FIX_ROUNDS="${BOSS_MAX_APPLY_FIX_ROUNDS:-}"
BOSS_MAX_REVIEW_ROUNDS="${BOSS_MAX_REVIEW_ROUNDS:-}"
# A new session took up to 7 s to be listed on a loaded Raspberry Pi.
BOSS_OPENCODE_SESSION_WAIT_MS="${BOSS_OPENCODE_SESSION_WAIT_MS:-15000}"
BOSS_OPENCODE_LATE_SESSION_WAIT_MS="${BOSS_OPENCODE_LATE_SESSION_WAIT_MS:-120000}"
BOSS_CODEX_SETTLE_QUIET_MS="${BOSS_CODEX_SETTLE_QUIET_MS:-15000}"
BOSS_CODEX_SETTLE_POLL_MS="${BOSS_CODEX_SETTLE_POLL_MS:-500}"
BOSS_ARTIFACT_GUARD_TIMEOUT_MS="${BOSS_ARTIFACT_GUARD_TIMEOUT_MS:-180000}"
BOSS_ARTIFACT_GUARD_POLL_MS="${BOSS_ARTIFACT_GUARD_POLL_MS:-500}"
BOSS_LAST_PROMPT_NONCE=""
BOSS_LAST_PROMPT_SENT_MS=""
BOSS_OPENCODE_SETTLE_DIAGNOSTIC=""
BOSS_OPENCODE_SETTLE_PATH=""
BOSS_CODEX_SETTLE_DIAGNOSTIC=""
BOSS_OPENCODE_ENV_DEFAULT='OPENCODE_CONFIG_CONTENT={"permission":"allow"}'
BOSS_LOG_FILE="${BOSS_LOG_FILE:-}"
BOSS_OPENCODE_MAJOR="${BOSS_OPENCODE_MAJOR:-}"

# --- basic helpers -------------------------------------------------------

now_iso() { date '+%Y-%m-%dT%H:%M:%S%z'; }

iso_to_ms() {
  local iso="${1:-}" out=""
  [ -n "$iso" ] || return 1
  out="$(python3 - "$iso" <<'PY' 2>/dev/null || true
import datetime, sys
try:
    dt = datetime.datetime.fromisoformat(sys.argv[1])
    if dt.tzinfo is None:
        dt = dt.astimezone()
    print(int(dt.timestamp() * 1000))
except Exception:
    pass
PY
)"
  case "$out" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$out"
}

now_ms() {
  local out
  # Not "date +%s%3N": uutils date (Ubuntu 26.04) drops leading zeros of the
  # milliseconds, which moves about one time in ten into the future.
  if [ -n "${EPOCHREALTIME:-}" ]; then
    out="${EPOCHREALTIME//[!0-9]/}"
    printf '%s\n' "${out%???}"
    return 0
  fi
  out="$(date +%s%N 2>/dev/null || true)"
  case "$out" in
    *[!0-9]*|"") printf '%s\n' "$(( $(date +%s) * 1000 ))" ;;
    *) printf '%s\n' "${out%??????}" ;;
  esac
}

log() {
  local line
  line="$(now_iso) $*"
  if [ -n "$BOSS_LOG_FILE" ]; then
    printf '%s\n' "$line" >>"$BOSS_LOG_FILE" 2>/dev/null || true
  else
    printf '%s\n' "$line" >&2
  fi
}

die_json() {
  local code="$1" msg="$2" extra="${3:-}"
  prompt_error_json "$code" "$msg" "$extra"
  exit 1
}

# prompt_error_json <code> <message> [<extra-json>] -- print the standard JSON
# error object to stderr without exiting, for callers that must clean up state.
prompt_error_json() {
  local code="$1" msg="$2" extra="${3:-}"
  if [ -n "$extra" ] && printf '%s' "$extra" | jq -e . >/dev/null 2>&1; then
    jq -nc --arg code "$code" --arg msg "$msg" --argjson extra "$extra" \
      '{error: $code, message: $msg} + $extra' >&2
  else
    jq -nc --arg code "$code" --arg msg "$msg" '{error: $code, message: $msg}' >&2
  fi
}

usage_error() {
  local msg="$1" json
  json="$(jq -nc --arg m "$msg" '{error: "usage", message: $m}' 2>/dev/null || printf '{"error":"usage","message":"%s"}' "$msg")"
  printf '%s\n' "$json" >&2
  exit 2
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die_json "missing_dependency" "required command '$1' not found in PATH"
}

one_line() { printf '%s' "${1:-}" | tr '\n\r\t' '   ' | sed -e 's/[[:space:]]\{2,\}/ /g' -e 's/^ //' -e 's/ $//'; }

normalize_name() {
  printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' \
    | sed -e 's/[^a-z0-9_-]/-/g' -e 's/-\{2,\}/-/g' -e 's/^-//' -e 's/-$//'
}

sha1_hex() {
  local text="${1:-}" h=""
  if command -v sha1sum >/dev/null 2>&1; then
    h="$(printf '%s' "$text" | sha1sum | cut -d' ' -f1)"
  elif command -v shasum >/dev/null 2>&1; then
    h="$(printf '%s' "$text" | shasum -a 1 | cut -d' ' -f1)"
  elif command -v python3 >/dev/null 2>&1; then
    h="$(printf '%s' "$text" | python3 -c 'import sys, hashlib; sys.stdout.write(hashlib.sha1(sys.stdin.buffer.read()).hexdigest())' 2>/dev/null || true)"
  elif command -v openssl >/dev/null 2>&1; then
    h="$(printf '%s' "$text" | openssl dgst -sha1 | sed 's/^.*= //')"
  fi
  [ -n "$h" ] || die_json "missing_dependency" "no SHA1 tool available"
  printf '%s' "$h"
}

expand_home() {
  local p="${1:-}"
  # shellcheck disable=SC2088  # the case patterns are literal tilde prefixes
  case "$p" in
    "~") printf '%s\n' "$HOME" ;;
    "~/"*) printf '%s/%s\n' "$HOME" "${p:2}" ;;
    *) printf '%s\n' "$p" ;;
  esac
}

resolve_path() {
  local p="$1" dir base
  if command -v realpath >/dev/null 2>&1; then
    realpath "$p" 2>/dev/null && return 0
  fi
  case "$p" in
    /*) ;;
    *) p="$PWD/$p" ;;
  esac
  dir="$(dirname "$p")"
  base="$(basename "$p")"
  if [ -d "$dir" ]; then
    printf '%s/%s\n' "$(cd "$dir" && pwd -P)" "$base"
  else
    printf '%s\n' "$p"
  fi
}

canonical_path() {
  local p
  p="$(expand_home "${1:-}")"
  [ -n "$p" ] || p="$PWD"
  if [ -e "$p" ]; then
    if command -v python3 >/dev/null 2>&1; then
      python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$p" 2>/dev/null && return 0
    fi
    ( cd "$(dirname "$p")" 2>/dev/null && printf '%s/%s\n' "$(pwd -P)" "$(basename "$p")" ) && return 0
  fi
  printf '%s\n' "$p"
}

run_with_deadline() {
  local secs="$1" rc
  shift
  case "$secs" in ''|*[!0-9]*) secs=300 ;; esac
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 5 "$secs" "$@"
    rc=$?
    [ "$rc" -eq 137 ] && rc=124
    return "$rc"
  fi
  if command -v gtimeout >/dev/null 2>&1; then
    gtimeout -k 5 "$secs" "$@"
    rc=$?
    [ "$rc" -eq 137 ] && rc=124
    return "$rc"
  fi
  if [ "$secs" -eq 0 ] 2>/dev/null; then
    "$@"
    return $?
  fi
  python3 - "$secs" "$@" <<'PY'
import os, signal, subprocess, sys
secs = int(sys.argv[1])
proc = subprocess.Popen(sys.argv[2:], start_new_session=True)
try:
    proc.wait(timeout=secs)
except subprocess.TimeoutExpired:
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            break
        try:
            proc.wait(timeout=5)
            break
        except subprocess.TimeoutExpired:
            continue
    sys.exit(124)
rc = proc.returncode
sys.exit(rc if rc >= 0 else 128 - rc)
PY
}

boss_py_file() {
  local name="$1" d
  for d in "${BIN_DIR:-}" "$(dirname "${BASH_SOURCE[0]}")" "$(dirname "${BASH_SOURCE[0]}")/../lib"; do
    if [ -n "$d" ] && [ -f "$d/$name" ]; then
      printf '%s\n' "$d/$name"
      return 0
    fi
  done
  return 1
}

boss_state_py() { boss_py_file boss_state.py; }
boss_model_py() { boss_py_file boss_model.py; }
boss_quota_py() { boss_py_file boss_quota.py; }
boss_process_py() { boss_py_file boss_process.py; }
boss_turn_py() { boss_py_file boss_turn.py; }
boss_escalation_py() { boss_py_file boss_escalation.py; }

# --- project and configuration ------------------------------------------

# resolve_project [<path>] -- print the canonical project root. An explicit
# path wins; without one the current checkout or Git root is used.
resolve_project() {
  local explicit="${1:-}" dir root found
  if [ -n "$explicit" ]; then
    dir="$(expand_home "$explicit")"
    [ -d "$dir" ] || die_json "project_invalid" "project path is not a directory: $explicit"
    dir="$(canonical_path "$dir")"
    if [ -f "$dir/boss.toml" ] || [ -d "$dir/openspec" ]; then
      printf '%s\n' "$dir"
      return 0
    fi
  else
    dir="$(canonical_path "$PWD")"
  fi
  root="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)"
  if [ -n "$root" ]; then
    root="$(canonical_path "$root")"
    if [ -f "$root/boss.toml" ] || [ -d "$root/openspec" ]; then
      printf '%s\n' "$root"
      return 0
    fi
  fi
  found="$dir"
  while [ -n "$found" ] && [ "$found" != "/" ]; do
    if [ -f "$found/boss.toml" ] || [ -d "$found/openspec" ]; then
      printf '%s\n' "$found"
      return 0
    fi
    found="$(dirname "$found")"
  done
  if [ -n "$root" ]; then
    printf '%s\n' "$root"
    return 0
  fi
  printf '%s\n' "$dir"
}

project_config_path() { printf '%s/boss.toml\n' "$1"; }

# config_json [<project>] -- parse and validate the project's boss.toml and
# print the compact JSON object. Never reads or writes a global config.
config_json() {
  local project="${1:-}" resolved path out rc
  resolved="$(resolve_project "$project")" || return 1
  path="$(project_config_path "$resolved")"
  if [ ! -f "$path" ]; then
    die_json "config_missing" "no project boss.toml at $path; run 'boss init --project $resolved' (no global boss.toml is read or created)"
  fi
  if [ -n "$resolved" ] && [ -n "${BOSS_CONFIG_CACHE_FILE:-}" ] && [ -f "$BOSS_CONFIG_CACHE_FILE" ] && [ ! -L "$BOSS_CONFIG_CACHE_FILE" ]; then
    if [ ! "$path" -nt "$BOSS_CONFIG_CACHE_FILE" ]; then
      local cached_project="" cached_json=""
      { IFS= read -r cached_project; IFS= read -r cached_json; } <"$BOSS_CONFIG_CACHE_FILE" 2>/dev/null || true
      if [ "$cached_project" = "$resolved" ] && [ -n "$cached_json" ]; then
        printf '%s\n' "$cached_json"
        return 0
      fi
    fi
  fi
  require_cmd python3
  out="$(python3 - "$path" 2>&1 <<'PY'
import json, sys
try:
    import tomllib
except ModuleNotFoundError:
    sys.exit("python3 >= 3.11 is required to read boss.toml (module tomllib missing)")
try:
    with open(sys.argv[1], "rb") as f:
        data = tomllib.load(f)
except Exception as exc:
    sys.exit("cannot parse %s: %s" % (sys.argv[1], exc))
LIMIT_DEFAULTS = {"max_apply_fix_rounds": 3, "max_review_rounds": 10, "escalate_after_rounds": 3,
                  "rounds_per_step": 2, "context_handover_percent": 85}
if isinstance(data, dict):
    q = data.get("quota")
    if isinstance(q, dict):
        q.setdefault("enabled", True)
        q.setdefault("five_hour_stop_percent", 90)
        q.setdefault("week_stop_percent", 97)
        q.setdefault("poll_s", 60)
        five = q.get("five_hour_stop_percent")
        week = q.get("week_stop_percent")
        for kind in ("claude", "codex"):
            if kind not in q:
                q[kind] = {"five_hour_stop_percent": five, "week_stop_percent": week}
            elif isinstance(q.get(kind), dict):
                q[kind].setdefault("five_hour_stop_percent", five)
                q[kind].setdefault("week_stop_percent", week)
    elif "quota" not in data:
        data["quota"] = {
            "enabled": True,
            "five_hour_stop_percent": 90,
            "week_stop_percent": 97,
            "poll_s": 60,
            "claude": {"five_hour_stop_percent": 90, "week_stop_percent": 97},
            "codex": {"five_hour_stop_percent": 90, "week_stop_percent": 97},
        }
    limits = data.get("limits")
    if isinstance(limits, dict):
        for key, value in LIMIT_DEFAULTS.items():
            limits.setdefault(key, value)
    elif "limits" not in data:
        data["limits"] = dict(LIMIT_DEFAULTS)
    unattended = data.setdefault("unattended", {})
    if isinstance(unattended, dict):
        for key in ("extra_test_fix_windows", "extra_review_windows"):
            unattended.setdefault(key, 0)
            if isinstance(unattended[key], float):
                sys.exit("unattended.%s must be a non-negative integer" % key)
    questions = data.setdefault("questions", {})
    if isinstance(questions, dict):
        questions.setdefault("unanswered", "park")
        questions.setdefault("deadline_min", 60)
        questions.setdefault("technical_decisions", "boss")
        if isinstance(questions["deadline_min"], float):
            sys.exit("questions.deadline_min must be a positive integer")
    chat = data.setdefault("chat", {})
    if isinstance(chat, dict):
        chat.setdefault("heartbeat_s", 600)
    workers = data.setdefault("workers", {})
    if isinstance(workers, dict):
        workers.setdefault("standstill_min", 20)
        workers.setdefault("long_turn_notice_min", 120)
        workers.setdefault("leftover_job_grace_min", 10)
        workers.setdefault("read_failure_min", 5)
        workers.setdefault("plan_ahead", True)
    # Keys of the removed boss agent are ignored; boss doctor names them.
    data.pop("agent", None)
    if isinstance(data.get("roles"), dict):
        data["roles"].pop("boss", None)
json.dump(data, sys.stdout, separators=(",", ":"))
PY
)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    die_json "config_invalid" "cannot parse $path: $out"
  fi
  validate_config_json "$out" "$path"
  if [ -n "$resolved" ] && [ -n "${BOSS_CONFIG_CACHE_FILE:-}" ] && [ -f "$BOSS_CONFIG_CACHE_FILE" ] && [ ! -L "$BOSS_CONFIG_CACHE_FILE" ]; then
    ( umask 077; printf '%s\n%s\n' "$resolved" "$out" >"$BOSS_CONFIG_CACHE_FILE" ) 2>/dev/null || true
  fi
  printf '%s\n' "$out"
}

# validate_config_json <json> <path> -- reject old global tables and invalid
# project schema before any command touches the project.
validate_config_json() {
  local cfg="$1" path="$2" bad first code msg
  bad="$(printf '%s' "$cfg" | jq -r '
    . as $c
    | def bad($code; $msg): $code + "\t" + $msg;
    def str: type == "string" and length > 0;
    def has_flag($f): (.args // []) | map(tostring)
      | any(.[]; . == $f or startswith($f + "="));
    def has_short($f): (.args // []) | map(tostring)
      | any(.[]; . == $f or startswith($f + "=")
          or (startswith($f) and length > 2 and (startswith("--") | not)));
    def config_has($k): (.args // []) | map(tostring) as $a
      | any(range(0; ($a | length));
          ($a[.] as $t
           | (($t == "-c" or $t == "--config")
              and (($a[. + 1] // "") | tostring | contains($k)))
             or (($t | startswith("-c=") or startswith("--config="))
                 and ($t | contains($k)))
             or (($t | startswith("-c")) and ($t | length > 2)
                 and (($t | startswith("--")) | not)
                 and ($t | contains($k)))));
    ( if ($c | type) != "object" then
        bad("invalid_project_config"; "boss.toml must be a TOML table")
      else empty end )
    , ( $c | keys[] as $k
      | select($k | IN("roles", "runners", "models", "tests", "review", "quota", "limits", "levels", "unattended", "questions", "chat", "workers", "parallel") | not)
      | if ($k | IN("projects", "profiles", "agents", "missions", "default",
                    "model_providers", "lessons", "journal")) then
          bad("legacy_config"; "old global setting \($k) is not accepted in project boss.toml; use project-local roles, runners, models and tests")
        else
          bad("invalid_project_config"; "unknown top-level setting \($k) in project boss.toml")
        end )
    , ( if (($c.runners // null) | type) != "object" or (($c.runners // {}) | length) == 0 then
          bad("invalid_project_config"; "project boss.toml must define at least one [runners.<name>] table")
        else empty end )
    , ( (($c.runners // {}) | to_entries[]
        | .key as $name | .value as $r
        | if ($r | type) != "object" then
            bad("invalid_runner"; "runners.\($name) must be a table")
          elif (($r.kind // "") | IN("codex", "claude", "opencode") | not) then
            if (($r.kind // "") == "") and (($r.start // "") == "acp") then
              bad("acp_removed"; "runner \($name) uses the removed ACP transport; use kind = \"codex\", \"claude\" or \"opencode\"")
            else
              bad("invalid_runner_kind"; "runner \($name) has invalid kind \($r.kind // "missing"); use codex, claude or opencode")
            end
          elif ($r | has("start")) and (($r.start | tostring) != "herdr") then
            if (($r.start | tostring) == "acp") then
              bad("acp_removed"; "runner \($name) uses start = \"acp\"; ACP was removed, use a native kind")
            else
              bad("invalid_runner_start"; "runner \($name) has invalid start \($r.start); use a native kind (start = \"herdr\" or omit start)")
            end
          elif ($r | has("command")) or ($r | has("mode")) or ($r | has("policy")) or ($r | has("isolate")) then
            bad("acp_removed"; "runner \($name) carries ACP-only fields (command/mode/policy/isolate); remove them and use the native kind")
          elif ($r.model != null) and (($r.model | type) != "string" or ($r.model | str | not)) then
            bad("invalid_runner_model"; "runner \($name) model must be a non-empty string")
          elif ($r.effort != null) and (($r.effort | type) != "string" or (($r.effort | test("^[A-Za-z0-9_.-]+$")) | not)) then
            bad("invalid_runner_model"; "runner \($name) has invalid effort \($r.effort); use low, medium, high, xhigh or the agent effort id")
          elif ($r.args != null) and ((($r.args | type) != "array") or any($r.args[]; type != "string")) then
            bad("invalid_runner_args"; "runner \($name) args must be a list of strings")
          elif ($r.env != null) and ((($r.env | type) != "array") or any($r.env[]; type != "string")) and (($r.env | type) != "object") then
            bad("invalid_runner_env"; "runner \($name) env must be a list of K=V strings or a table")
          elif ($r.commit != null) and (($r.commit | IN("explorer", "agent") | not)) then
            bad("invalid_runner_commit"; "runner \($name) has invalid commit policy \($r.commit); use explorer or agent")
          elif (($r.args // []) | map(tostring) | any(.[]; startswith("--fallback-model"))) then
            bad("model_fallback_configured"; "runner \($name) enables an agent-side fallback model; remove --fallback-model")
          elif ($r.model != null) and ($r | has_flag("--model") or has_short("-m")) then
            bad("invalid_runner_model"; "runner \($name) declares model and also passes a model flag in args")
          elif ($r.effort != null) and ($r | has_flag("--effort") or config_has("model_reasoning_effort")) then
            bad("invalid_runner_model"; "runner \($name) declares effort and also passes --effort or model_reasoning_effort in args")
          elif ($r.profile != null) and (($r.profile | type) != "string" or (($r.profile | test("[^[:space:]]")) | not)) then
            bad("invalid_runner_model"; "runner \($name) profile must be a non-empty string")
          elif ($r.profile != null) and ($r | has_flag("--profile") or has_short("-p")) then
            bad("invalid_runner_model"; "runner \($name) declares profile and also passes a profile flag in args")
          else empty end) )
    , ( if ($c | has("roles")) and (($c.roles | type) != "object") then
          bad("invalid_role_runner"; "roles must be a table mapping roles to runner names")
        else empty end )
    , ( (($c.roles // {}) | to_entries[]
        | .key as $role | .value as $n
        | if ($role | IN("plan", "apply", "review") | not) then
            bad("invalid_role"; "unknown role \($role); use plan, apply or review")
          elif ($n | type) != "string" or ($n | str | not) then
            bad("invalid_role_runner"; "role \($role) must name a runner")
          elif (($c.runners // {}) | has($n) | not) then
            bad("invalid_role_runner"; "role \($role) names unknown runner \($n)")
          else empty end) )
    , ( if ($c | has("review")) and (($c.review | type) != "object") then
          bad("invalid_project_config"; "review must be a table with an optional runner")
        elif ($c | has("review")) then
          ($c.review | to_entries[]
           | .key as $k | .value as $v
           | if ($k != "runner") then
               bad("invalid_project_config"; "unknown review setting \($k); use runner = \"<name>\"")
             elif ($v | type) != "string" or ($v | str | not) then
               bad("invalid_review_runner"; "review.runner must name a runner")
             elif (($c.runners // {}) | has($v) | not) then
               bad("invalid_review_runner"; "review.runner names unknown runner \($v)")
             else empty end)
        else empty end )
    , ( if ($c | has("tests")) and (($c.tests | type) != "object") then
          bad("invalid_project_config"; "tests must be a table with command and optional timeout_s")
        elif ($c | has("tests")) then
          ($c.tests | to_entries[]
           | .key as $k | .value as $v
           | if ($k | IN("command", "timeout_s", "suite_lock") | not) then
               if $k == "quota" then
                 bad("invalid_quota_config"; "quota must be a top-level [quota] table, not a tests setting")
               elif ($v | type) == "object" then
                 bad("legacy_config"; "tests.\($k) is not accepted; put command and timeout_s directly under [tests]")
               else
                 bad("invalid_project_config"; "unknown tests setting \($k); use command, timeout_s, suite_lock")
               end
             elif $k == "command" and (($v | type) != "string" or ($v | str | not)) then
               bad("invalid_test_command"; "tests.command must be a non-empty string")
             elif $k == "timeout_s" and (($v | type) != "number" or $v <= 0 or ($v | floor) != $v) then
               bad("invalid_test_timeout"; "tests.timeout_s must be a positive integer number of seconds")
             else empty end)
        else empty end )
    , ( if ($c | has("quota")) then
          if ($c.quota | type) != "object" then
            bad("invalid_quota_config"; "quota must be a table with enabled, five_hour_stop_percent, week_stop_percent, poll_s and optional claude/codex overrides")
          else
            ($c.quota | to_entries[]
             | .key as $k | .value as $v
             | if ($k | IN("enabled", "five_hour_stop_percent", "week_stop_percent", "poll_s", "claude", "codex") | not) then
                 bad("invalid_quota_config"; "unknown quota setting \($k); use enabled, five_hour_stop_percent, week_stop_percent, poll_s, claude or codex")
               elif $k == "enabled" and ($v | type) != "boolean" then
                 bad("invalid_quota_config"; "quota.enabled must be true or false")
               elif ($k == "five_hour_stop_percent" or $k == "week_stop_percent") and (($v | type) != "number" or $v < 1 or $v > 100 or ($v | floor) != $v) then
                 bad("invalid_quota_config"; "quota.\($k) must be an integer percentage in 1..100")
               elif $k == "poll_s" and (($v | type) != "number" or $v <= 0 or ($v | floor) != $v) then
                 bad("invalid_quota_config"; "quota.poll_s must be a positive integer number of seconds")
               elif ($k == "claude" or $k == "codex") and ($v | type) != "object" then
                 bad("invalid_quota_config"; "quota.\($k) must be a table with optional five_hour_stop_percent and week_stop_percent")
               elif ($k == "claude" or $k == "codex") then
                 ($v | to_entries[]
                  | .key as $ok | .value as $ov
                  | if ($ok | IN("five_hour_stop_percent", "week_stop_percent") | not) then
                      bad("invalid_quota_config"; "unknown quota.\($k) setting \($ok); use five_hour_stop_percent or week_stop_percent")
                    elif (($ov | type) != "number" or $ov < 1 or $ov > 100 or ($ov | floor) != $ov) then
                      bad("invalid_quota_config"; "quota.\($k).\($ok) must be an integer percentage in 1..100")
                    else empty end)
               else empty end)
          end
        else empty end )
    , ( if ($c | has("limits")) then
          if ($c.limits | type) != "object" then
            bad("invalid_limits_config"; "limits must be a table with max_apply_fix_rounds, max_review_rounds, escalate_after_rounds, rounds_per_step and context_handover_percent")
          else
            ($c.limits | to_entries[]
             | .key as $k | .value as $v
             | if ($k | IN("max_apply_fix_rounds", "max_review_rounds", "escalate_after_rounds", "rounds_per_step", "context_handover_percent") | not) then
                 bad("invalid_limits_config"; "unknown limits setting \($k); use max_apply_fix_rounds, max_review_rounds, escalate_after_rounds, rounds_per_step or context_handover_percent")
               elif (($v | type) != "number" or $v < 1 or ($v | floor) != $v) then
                 bad("invalid_limits_config"; "limits.\($k) must be a positive integer")
               elif $k == "context_handover_percent" and $v > 100 then
                 bad("invalid_limits_config"; "limits.context_handover_percent must be an integer from 1 to 100")
               else empty end)
          end
        else empty end )
    , ( if ($c.questions | type) != "object" then
          bad("invalid_questions_config"; "questions must be a table with unanswered, deadline_min and technical_decisions")
        else
          ($c.questions | to_entries[]
           | .key as $k | .value as $v
           | if ($k | IN("unanswered", "deadline_min", "technical_decisions") | not) then
               bad("invalid_questions_config"; "unknown questions setting \($k); use unanswered, deadline_min or technical_decisions")
             elif $k == "unanswered" and ($v | IN("park", "deadline") | not) then
               bad("invalid_questions_config"; "questions.unanswered must be park or deadline")
             elif $k == "technical_decisions" and ($v | IN("boss", "operator") | not) then
               bad("invalid_questions_config"; "questions.technical_decisions must be boss or operator")
             elif $k == "deadline_min" and (($v | type) != "number" or $v < 1 or ($v | floor) != $v) then
               bad("invalid_questions_config"; "questions.deadline_min must be a positive integer number of minutes")
             else empty end)
        end )
    , ( if ($c.chat | type) != "object" then
          bad("invalid_chat_config"; "chat must be a table with heartbeat_s and optional notify_command")
        else
          ($c.chat | to_entries[]
           | .key as $k | .value as $v
           | if ($k | IN("heartbeat_s", "notify_command") | not) then
               bad("invalid_chat_config"; "unknown chat setting \($k); use heartbeat_s or notify_command")
             elif $k == "heartbeat_s" and (($v | type) != "number" or $v < 1 or ($v | floor) != $v) then
               bad("invalid_chat_config"; "chat.heartbeat_s must be a positive integer")
             elif $k == "notify_command" and (($v | type) != "string" or ($v | str | not)) then
               bad("invalid_chat_config"; "chat.notify_command must be a non-empty command string")
             else empty end)
        end )
    , ( if ($c.workers | type) != "object" then
          bad("invalid_workers_config"; "workers must be a table")
        else
          ($c.workers | to_entries[]
           | .key as $k | .value as $v
           | if ($k | IN("standstill_min", "long_turn_notice_min", "leftover_job_grace_min", "read_failure_min", "plan_ahead") | not) then
               bad("invalid_workers_config"; "unknown workers setting \($k); use standstill_min, long_turn_notice_min, leftover_job_grace_min, read_failure_min or plan_ahead")
             elif $k == "plan_ahead" then
               (if ($v | type) != "boolean" then bad("invalid_workers_config"; "workers.plan_ahead must be true or false") else empty end)
             elif (($v | type) != "number" or $v < 1 or ($v | floor) != $v) then
               bad("invalid_workers_config"; "workers.\($k) must be a positive integer number of minutes")
             else empty end)
        end )
    , ( if ($c | has("parallel") | not) then empty
        elif ($c.parallel | type) != "object" then
          bad("invalid_parallel_config"; "parallel must be a table")
        else
          ($c.parallel | to_entries[]
           | .key as $k | .value as $v
           | if ($k | IN("max_changes", "setup", "worktree_dir") | not) then
               bad("invalid_parallel_config"; "unknown parallel setting \($k); use max_changes, setup or worktree_dir")
             elif $k == "max_changes" and (($v | type) != "number" or $v < 1 or ($v | floor) != $v) then
               bad("invalid_parallel_config"; "parallel.max_changes must be a positive integer")
             elif $k != "max_changes" and ($v | str | not) then
               bad("invalid_parallel_config"; "parallel.\($k) must be a non-empty string")
             else empty end)
        end )
    , ( if ($c.unattended | type) != "object" then
          bad("invalid_unattended_config"; "unattended must be a table")
        else
          ($c.unattended | to_entries[]
           | .key as $k | .value as $v
           | if ($k | IN("extra_test_fix_windows", "extra_review_windows") | not) then
               bad("invalid_unattended_config"; "unknown unattended setting \($k)")
             elif ($v | type) != "number" or $v < 0 or ($v | floor) != $v then
               bad("invalid_unattended_config"; "unattended.\($k) must be a non-negative integer")
             else empty end)
        end )
    , ( (($c.models // {}) | to_entries[]
        | .key as $k | .value as $v
        | if ($v | type) != "object" then
            bad("invalid_model_billing"; "model \($k) must be a table")
          elif ($v.billing != null) and (($v.billing | IN("free", "metered", "quota") | not)) then
            bad("invalid_model_billing"; "model \($k) has invalid billing \($v.billing); use free, metered or quota")
          elif ($v.provider != null) and (($v.provider | type) != "string" or ($v.provider | str | not)) then
            bad("invalid_model_billing"; "model \($k) provider must be a non-empty string")
          elif ($v.limit_usd != null) and (($v.limit_usd | type) != "number" or $v.limit_usd <= 0) then
            bad("invalid_model_limit"; "model \($k) limit_usd must be a positive number")
          elif ($v.limit_tokens != null) and (($v.limit_tokens | type) != "number" or $v.limit_tokens <= 0 or ($v.limit_tokens | floor) != $v.limit_tokens) then
            bad("invalid_model_limit"; "model \($k) limit_tokens must be a positive integer")
          elif ($v.expect != null) and ((($v.expect | type) != "array") or any($v.expect[]; type != "string")) then
            bad("invalid_model_billing"; "model \($k) expect must be a list of model ids")
          elif ($v.helpers != null) and ((($v.helpers | type) != "array") or any($v.helpers[]; type != "string")) then
            bad("invalid_model_billing"; "model \($k) helpers must be a list of globs")
          else empty end) )
  ' 2>/dev/null || true)"
  if [ -z "$bad" ] && printf '%s' "$cfg" | jq -e 'has("levels")' >/dev/null 2>&1; then
    bad="$(printf '%s' "$cfg" | python3 "$(boss_escalation_py)" validate 2>/dev/null || true)"
  fi
  if [ -n "$bad" ]; then
    first="$(printf '%s\n' "$bad" | head -n 1)"
    code="${first%%$'\t'*}"
    msg="${first#*$'\t'}"
    die_json "$code" "$msg"
  fi
}

config_test_command() {
  local project="$1" cfg
  cfg="$(config_json "$project")" || return 1
  printf '%s' "$cfg" | jq -r '.tests.command // empty'
}

config_test_timeout() {
  local project="$1" cfg val
  if [ -n "${BOSS_TEST_TIMEOUT_S:-}" ]; then
    val="$BOSS_TEST_TIMEOUT_S"
    case "$val" in ''|*[!0-9]*) val="" ;; esac
    if [ -n "$val" ] && [ "$val" -gt 0 ] 2>/dev/null; then
      printf '%s\n' "$val"
      return 0
    fi
    die_json "invalid_test_timeout" "BOSS_TEST_TIMEOUT_S must be a positive integer number of seconds"
  fi
  cfg="$(config_json "$project")" || return 1
  val="$(printf '%s' "$cfg" | jq -r 'if (.tests // {}) | has("timeout_s") then .tests.timeout_s else empty end')"
  case "$val" in ''|*[!0-9]*) val="" ;; esac
  if [ -n "$val" ] && [ "$val" -gt 0 ] 2>/dev/null; then
    printf '%s\n' "$val"
  elif printf '%s' "$cfg" | jq -e '(.tests // {}) | has("timeout_s")' >/dev/null 2>&1; then
    die_json "invalid_test_timeout" "tests.timeout_s must be a positive integer number of seconds"
  else
    printf '300\n'
  fi
}

config_review_runner_name() {
  local project="$1" cfg
  cfg="$(config_json "$project")" || return 1
  printf '%s' "$cfg" | jq -r '.roles.review // .review.runner // empty'
}

# config_quota_json [<project>] -- resolved quota settings with defaults
# applied. Accepts an already-parsed config JSON via the second argument to
# avoid reparsing boss.toml during a loop.
config_quota_json() {
  local project="$1" cfg="${2:-}"
  if [ -z "$cfg" ]; then
    cfg="$(config_json "$project")" || return 1
  fi
  printf '%s' "$cfg" | jq -c '
    (.quota // {}) as $q
    | ($q.five_hour_stop_percent // 90) as $five
    | ($q.week_stop_percent // 97) as $week
    | {
        enabled: (if ($q | has("enabled")) then $q.enabled else true end),
        five_hour_stop_percent: $five,
        week_stop_percent: $week,
        poll_s: ($q.poll_s // 60),
        claude: {
          five_hour_stop_percent: ($q.claude.five_hour_stop_percent // $five),
          week_stop_percent: ($q.claude.week_stop_percent // $week)
        },
        codex: {
          five_hour_stop_percent: ($q.codex.five_hour_stop_percent // $five),
          week_stop_percent: ($q.codex.week_stop_percent // $week)
        }
      }'
}

# config_retired_keys <project> -- print one line per ignored boss-agent key:
# <key><TAB><replacement>.
config_retired_keys() {
  local path
  path="$(project_config_path "$1")"
  [ -f "$path" ] || return 0
  python3 - "$path" <<'PY' 2>/dev/null || true
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)
roles, agent = data.get("roles"), data.get("agent")
if isinstance(roles, dict) and "boss" in roles:
    print("roles.boss\tremove it; the chat session that runs boss start is the boss")
if "agent" in data:
    agent = agent if isinstance(agent, dict) else {}
    hints = []
    if agent.get("enabled") is False:
        hints.append('set technical_decisions = "operator" in [questions] to keep every decision with the operator')
    for key in ("heartbeat_s", "notify_command"):
        if key in agent:
            hints.append("move %s to [chat]" % key)
    hints.append("remove [agent]; decisions are configured in [questions], heartbeat and notifier in [chat]")
    print("[agent]\t" + "; ".join(hints))
PY
}

# config_questions_json / config_chat_json <project> [<config-json>] -- the
# [questions] and [chat] tables with defaults applied.
config_questions_json() {
  local cfg="${2:-}"
  [ -n "$cfg" ] || cfg="$(config_json "$1")" || return 1
  jq -c '.questions' <<<"$cfg"
}

config_chat_json() {
  local cfg="${2:-}"
  [ -n "$cfg" ] || cfg="$(config_json "$1")" || return 1
  jq -c '.chat | {heartbeat_s, notify_command: (.notify_command // null)}' <<<"$cfg"
}

# config_workers_json <project> [<config-json>] -- the [workers] table with
# defaults applied.
config_workers_json() {
  local cfg="${2:-}"
  [ -n "$cfg" ] || cfg="$(config_json "$1")" || return 1
  jq -c '.workers' <<<"$cfg"
}

# worker_minutes_ms <project> <key> -- a [workers] value in milliseconds. The
# BOSS_WORKERS_<KEY>_MS override exists for tests only.
worker_minutes_ms() {
  local project="$1" key="$2" var val
  var="BOSS_WORKERS_$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')_MS"
  val="${!var:-}"
  case "$val" in ''|*[!0-9]*) val="" ;; esac
  if [ -z "$val" ]; then
    val="$(config_workers_json "$project" 2>/dev/null | jq -r --arg k "${key}_min" '(.[$k] // 0) * 60000' 2>/dev/null || true)"
    case "$val" in ''|*[!0-9]*|0) val="" ;; esac
  fi
  if [ -z "$val" ]; then
    case "$key" in
      standstill) val=1200000 ;; long_turn_notice) val=7200000 ;;
      leftover_job_grace) val=600000 ;; read_failure) val=300000 ;; *) val=1200000 ;;
    esac
  fi
  printf '%s\n' "$val"
}

# config_limits_json [<project>] [<config-json>] -- resolved loop limits with
# project defaults and per-process environment overrides applied.
config_limits_json() {
  local project="$1" cfg="${2:-}" apply_v review_v
  if [ -z "$cfg" ]; then
    cfg="$(config_json "$project")" || return 1
  fi
  apply_v="$(printf '%s' "$cfg" | jq -r '.limits.max_apply_fix_rounds // 3')"
  review_v="$(printf '%s' "$cfg" | jq -r '.limits.max_review_rounds // 10')"
  if [ -n "${BOSS_MAX_APPLY_FIX_ROUNDS:-}" ]; then
    case "$BOSS_MAX_APPLY_FIX_ROUNDS" in
      ''|*[!0-9]*|0) die_json "invalid_limits_config" "BOSS_MAX_APPLY_FIX_ROUNDS must be a positive integer" ;;
    esac
    apply_v="$BOSS_MAX_APPLY_FIX_ROUNDS"
  fi
  if [ -n "${BOSS_MAX_REVIEW_ROUNDS:-}" ]; then
    case "$BOSS_MAX_REVIEW_ROUNDS" in
      ''|*[!0-9]*|0) die_json "invalid_limits_config" "BOSS_MAX_REVIEW_ROUNDS must be a positive integer" ;;
    esac
    review_v="$BOSS_MAX_REVIEW_ROUNDS"
  fi
  printf '%s' "$cfg" | jq -c --argjson apply "$apply_v" --argjson review "$review_v" '
    {max_apply_fix_rounds: $apply, max_review_rounds: $review,
     escalate_after_rounds: (.limits.escalate_after_rounds // 3),
     rounds_per_step: (.limits.rounds_per_step // 2),
     context_handover_percent: (.limits.context_handover_percent // 85)}'
}

# engine_openspec_spelling <kind> <explore|propose|apply> -- canonical
# OpenSpec skill spelling table shared by prompt generation, apply templates
# and boss init. Returns non-zero for an unknown engine or command.
engine_openspec_spelling() {
  local kind="${1:-}" name="${2:-}"
  case "$kind" in
    claude)
      case "$name" in
        explore) printf '/openspec-explore\n' ;;
        propose) printf '/openspec-propose\n' ;;
        apply) printf '/openspec-apply-change {change}\n' ;;
        *) return 1 ;;
      esac
      ;;
    codex)
      case "$name" in
        explore) printf '$openspec-explore\n' ;;
        propose) printf '$openspec-propose\n' ;;
        apply) printf '$openspec-apply-change {change}\n' ;;
        *) return 1 ;;
      esac
      ;;
    opencode)
      case "$name" in
        explore) printf '/openspec-explore\n' ;;
        propose) printf '/openspec-propose\n' ;;
        apply) printf '/openspec-apply-change {change}\n' ;;
        *) return 1 ;;
      esac
      ;;
    *) return 1 ;;
  esac
}

apply_template_for() {
  local kind="${1:-}" engine="${2:-}" target
  target="${engine:-$kind}"
  case "$target" in
    claude|codex|opencode) engine_openspec_spelling "$target" apply ;;
    *) printf '/opsx-apply {change}\n' ;;
  esac
}

# --- levels: what the lib needs to resolve a runner -------------------------

escalation_py() { python3 "$(boss_escalation_py)" "$@"; }

# escalation_of <project> <change> -- the .escalation object of this change or {}.
escalation_of() {
  state_read_json "$1" | jq -c --arg c "$2" '(.escalation // {}) | if .change == $c then . else {} end'
}

# escalation_ladder_length <project> <change> -- number of steps of the ladder.
escalation_ladder_length() {
  escalation_of "$1" "$2" | jq -r '(.ladder // []) | length'
}

# escalation_level_runner <state-json> <role> <change> -- the runner the level of
# the change names for a role: the current step for apply, plan and review.
escalation_level_runner() {
  jq -r --arg r "$2" --arg c "$3" '
    (.escalation // {}) | select(.change == $c)
    | if $r == "apply" then (.ladder // [])[.step // 0].runner // empty
      elif $r == "plan" then .plan // empty
      elif $r == "review" then .review // empty
      else empty end' <<<"$1" 2>/dev/null || true
}

# escalation_runner_effort <project> <change> <runner-json> -- the runner with the
# effort of the current step, when that step uses this runner.
escalation_runner_effort() {
  local project="$1" change="$2" runner="$3" state
  [ -n "$change" ] || { printf '%s\n' "$runner"; return 0; }
  state="$(state_read_json "$project" 2>/dev/null)"
  jq -e 'type == "object"' <<<"$state" >/dev/null 2>&1 || state='{}'
  jq -c --argjson s "$state" --arg c "$change" '
    ($s.escalation // {}) as $e
    | if ($e.change // "") != $c then .
      else ($e.ladder // [])[$e.step // 0] as $step
        | if $step == null or $step.runner != .name or ($step.effort // "") == "" then .
          else .effort = $step.effort | (if (.variant // "") != "" then .variant = $step.effort else . end) end
      end' <<<"$runner"
}

# resolve_runner_json <project> <name> -- complete runner JSON with catalog
# metadata (expect, billing, provider, vendor, limits) attached.
resolve_runner_json() {
  local project="$1" name="$2" cfg runner
  cfg="$(config_json "$project")" || exit 1
  runner="$(printf '%s' "$cfg" | jq -c --arg n "$name" '(.runners[$n] // null)')"
  if [ "$runner" = "null" ]; then
    local configured
    configured="$(printf '%s' "$cfg" | jq -r '(.runners // {}) | keys | join(", ") | if . == "" then "(none)" else . end')"
    die_json "unknown_runner" "unknown runner '$name'; configured runners: $configured"
  fi
  printf '%s' "$runner" | jq -c --arg n "$name" --argjson cfg "$cfg" '
    . + {name: $n}
    | (if .model != null and ($cfg.models[.model] // null) != null then
         (. as $r | ($cfg.models[$r.model]) as $m
          | . + {expect: ($m.expect // []), billing: ($m.billing // null),
                 provider: ($m.provider // null), vendor: ($m.vendor // null),
                 limit_usd: ($m.limit_usd // null), limit_tokens: ($m.limit_tokens // null)})
       else (. + {expect: [], billing: null, provider: null, vendor: null,
                  limit_usd: null, limit_tokens: null}) end)'
}

# queue_entry_runners_json <project> <change> -- queue entry role overrides
queue_entry_runners_json() {
  local project="$1" change="$2" q
  if [ -z "$change" ]; then
    printf '{}\n'
    return 0
  fi
  q="$(queue_list_json "$project")"
  printf '%s' "$q" | jq -c --arg c "$change" '([.[] | select(.change == $c)][0].runners // {})'
}

# role_runner_name_and_source <project> <role> [<explicit-name>] [<change>]
# -- print "<name>\t<source>" with precedence explicit CLI > active change
# snapshot > queue entry override > project [roles]. Prints nothing when no
# runner is configured for the role.
role_runner_name_and_source() {
  local project="$1" role="$2" explicit="${3:-}" change="${4:-}"
  local cfg name state active snapshot snapshot_change snapshot_role snapshot_authoritative=0 override
  if [ -n "$explicit" ]; then
    printf '%s\tcli\n' "$explicit"
    return 0
  fi
  state="$(state_read_json "$project")"
  active="$(printf '%s' "$state" | jq -r '.active_change // .active.change // .change // empty')"
  [ -n "$change" ] || change="$active"
  if [ "$role" != "boss" ]; then
    snapshot="$(printf '%s' "$state" | jq -c '.change_runners // null')"
    if [ "$snapshot" != "null" ] && [ -n "$change" ]; then
      snapshot_change="$(printf '%s' "$snapshot" | jq -r '.change // empty')"
      if [ "$snapshot_change" = "$change" ]; then
        snapshot_role="$(printf '%s' "$snapshot" | jq -r --arg r "$role" '(.runners[$r] // .[$r]) // empty')"
        if [ -n "$snapshot_role" ]; then
          printf '%s\tqueue-snapshot\n' "$snapshot_role"
          return 0
        fi
        snapshot_authoritative=1
      fi
    fi
    if [ "$snapshot_authoritative" -eq 0 ] && [ -n "$change" ]; then
      override="$(queue_entry_runners_json "$project" "$change" | jq -r --arg r "$role" '.[$r] // empty')"
      if [ -n "$override" ]; then
        printf '%s\tqueue\n' "$override"
        return 0
      fi
    fi
    if [ -n "$change" ]; then
      override="$(escalation_level_runner "$state" "$role" "$change")"
      if [ -n "$override" ]; then
        printf '%s\tlevel\n' "$override"
        return 0
      fi
    fi
  fi
  cfg="$(config_json "$project")" || return 1
  name="$(printf '%s' "$cfg" | jq -r --arg r "$role" '
    .roles[$r] // (if $r == "review" then (.review.runner // "") else "" end) // ""')"
  if [ -z "$name" ]; then
    case "$role" in
      plan|boss) name="$(printf '%s' "$cfg" | jq -r '.roles.apply // empty')" ;;
    esac
  fi
  [ -n "$name" ] || return 0
  printf '%s\tdefault\n' "$name"
}

# resolve_role_runner <project> <role> [<explicit-name>] [<change>] -- print
# complete runner JSON for the role under queue/snapshot precedence.
resolve_role_runner() {
  local project="$1" role="$2" explicit="${3:-}" change="${4:-}" selection name
  selection="$(role_runner_name_and_source "$project" "$role" "$explicit" "$change")" || exit 1
  name="${selection%%$'\t'*}"
  [ -n "$name" ] || die_json "role_runner_missing" "no runner configured for role '$role' in $project/boss.toml"
  local resolved
  resolved="$(resolve_runner_json "$project" "$name")" || exit 1
  if [ "$role" = "apply" ]; then
    [ -n "$change" ] || change="$(state_read_json "$project" | jq -r '.active_change // .active.change // empty')"
    resolved="$(escalation_runner_effort "$project" "$change" "$resolved")" || exit 1
  fi
  printf '%s\n' "$resolved"
}

# change_queue_runners_validated_json <project> <change> -- validate every
# queue override runner name for the change against [runners] and print the
# compact role object. Unknown names fail with unknown_runner.
change_queue_runners_validated_json() {
  local project="$1" change="$2" q runners role name
  q="$(queue_list_json "$project")"
  runners="$(printf '%s' "$q" | jq -c --arg c "$change" '([.[] | select(.change == $c)][0].runners // {})')"
  while IFS=$'\t' read -r role name; do
    [ -n "$role" ] || continue
    case "$role" in plan|apply|review) ;; *) continue ;; esac
    resolve_runner_json "$project" "$name" >/dev/null || exit 1
  done < <(printf '%s' "$runners" | jq -r 'to_entries[] | [.key, (.value | tostring)] | @tsv')
  printf '%s' "$runners" | jq -c '{plan: .plan, apply: .apply, review: .review} | with_entries(select(.value != null))'
}

# change_runners_snapshot_json <project> <change> -- validated queue override
# snapshot for state.change_runners, including change name and source.
change_runners_snapshot_json() {
  local project="$1" change="$2" runners
  runners="$(change_queue_runners_validated_json "$project" "$change")" || return 1
  jq -nc --arg change "$change" --arg source "queue" --argjson runners "$runners" '
    {change: $change, source: $source, runners: $runners} + $runners'
}

# ensure_active_change_runners_snapshot <project> <change> -- snapshot runner
# overrides for an active change resumed from an older state without one, and
# clear/rebuild a snapshot left over from a different change.
ensure_active_change_runners_snapshot() {
  local project="$1" change="$2" state snap summary
  state="$(state_read_json "$project")"
  if printf '%s' "$state" | jq -e --arg c "$change" \
      '.change_runners | type == "object" and .change == $c' >/dev/null 2>&1; then
    return 0
  fi
  snap="$(change_runners_snapshot_json "$project" "$change")" || return 1
  state_update "$project" '.change_runners = $r | .updated_at = $at' \
    --argjson r "$snap" --arg at "$(now_iso)" || return 1
  summary="$(printf '%s' "$snap" | jq -r '.runners | to_entries | map("\(.key)=\(.value)") | join(" ") | if . == "" then "none" else . end')"
  journal_append "$project" "runner overrides snapshotted for $change (source queue): $summary"
}

# effective_runners_json <project> [<change>] [<explicit-apply>] -- effective
# runner and source per role for status/run reporting.
effective_runners_json() {
  local project="$1" change="${2:-}" explicit_apply="${3:-}" cfg state queue
  cfg="$(config_json "$project")" || return 1
  state="$(state_read_json "$project")"
  queue="$(queue_list_json "$project")"
  jq -nc --arg change "$change" --arg explicit_apply "$explicit_apply" \
    --argjson cfg "$cfg" --argjson s "$state" --argjson queue "$queue" '
    def resolve_role($role; $change; $explicit):
      if ($explicit // "") != "" then {runner: $explicit, source: "cli"}
      else
        ($s.change_runners // null) as $snap
        | (($snap | type) == "object" and $change != ""
           and (($snap.change // "") == $change)) as $snap_ok
        | (if $snap_ok then
             ((($snap.runners // {})[$role] // $snap[$role]) // null)
           else null end) as $snap_runner
        | (if ($snap_ok and $snap_runner != null) then
             {runner: $snap_runner, source: "queue-snapshot"}
           elif $snap_ok then null
           else
             (([$queue[] | select(.change == $change)][0].runners // {})[$role] // null) as $qrunner
             | if $change != "" and $qrunner != null
               then {runner: $qrunner, source: "queue"} else null end
           end) as $picked
        | if $picked != null then $picked
          else
            (($cfg.roles // {})[$role]
              // (if $role == "review" then ($cfg.review // {}).runner else null end)
              // (if $role == "plan" then ($cfg.roles // {}).apply else null end)
              // null) as $def
            | if $def != null and $def != ""
              then {runner: $def, source: "default"}
              else {runner: null, source: null} end
          end
      end;
    {
      plan: resolve_role("plan"; $change; null),
      apply: resolve_role("apply"; $change; $explicit_apply),
      review: resolve_role("review"; $change; null)
    }'
}

# runner_source_for <project> <role> <selected-name> [<change>] [<explicit>]
# -- source label for a selected runner in journal lines.
runner_source_for() {
  local project="$1" role="$2" selected="$3" change="${4:-}" explicit="${5:-}"
  local pair name source
  if [ -n "$explicit" ]; then
    printf 'cli\n'
    return 0
  fi
  pair="$(role_runner_name_and_source "$project" "$role" "" "$change" 2>/dev/null || true)"
  name="${pair%%$'\t'*}"
  source="${pair#*$'\t'}"
  if [ -n "$name" ] && [ "$name" = "$selected" ] && [ -n "$source" ]; then
    printf '%s\n' "$source"
  else
    printf 'default\n'
  fi
}

# runner_core_fingerprint <runner-json> -- the same hash without the effort, so
# that a raised effort is told apart from another model, agent or arguments.
runner_core_fingerprint() {
  runner_config_fingerprint "$(printf '%s' "$1" | jq -c '.effort = null | .variant = null')"
}

# runner_config_fingerprint <runner-json> -- stable hash of the native launch
# settings. Prompt/template fields are excluded so only runner changes that
# require a fresh native worker process force a tab restart.
runner_config_fingerprint() {
  local runner="$1" canonical
  canonical="$(printf '%s' "$runner" | jq -cS '
    {kind: (.kind // null),
     model: (.model // null),
     effort: (.effort // null),
     variant: (.variant // null),
     agent: (.agent // null),
     profile: (.profile // null),
     permission_mode: (.permission_mode // null),
     settings: (.settings // null),
     start: (.start // null),
     args: (.args // null),
     env: (.env // null),
     commit: (.commit // null)}' 2>/dev/null || printf '{}')"
  sha1_hex "$canonical"
}

sleep_ms() {
  local ms="${1:-0}"
  case "$ms" in ''|*[!0-9]*|0) return 0 ;; esac
  if [ "$ms" -ge 1000 ]; then
    sleep "$((ms / 1000))" 2>/dev/null || sleep 1
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys, time; time.sleep(float(sys.argv[1]) / 1000.0)' "$ms" 2>/dev/null || sleep 1
  else
    sleep 0.1 2>/dev/null || sleep 1
  fi
}

# --- runner argument builders -------------------------------------------

opencode_major_version() {
  if [ -n "${BOSS_OPENCODE_MAJOR:-}" ]; then
    printf '%s\n' "$BOSS_OPENCODE_MAJOR"
    return 0
  fi
  local out major
  out="$(opencode --version 2>/dev/null || true)"
  major="$(printf '%s' "$out" | sed -nE 's/^[^0-9]*([0-9]+).*/\1/p' | sed -n '1p')"
  case "${major:-}" in
    1|2) : ;;
    *)
      log "warning: cannot determine the OpenCode major version from 'opencode --version' (${out:-no output}); using the legacy inline permission path"
      major="unknown"
      ;;
  esac
  BOSS_OPENCODE_MAJOR="$major"
  printf '%s\n' "$major"
}

codex_args_have_bypass_control() {
  printf '%s' "$1" | jq -e '
    def has_flag($f): (.args // []) | map(tostring)
      | any(.[]; . == $f or startswith($f + "="));
    def has_short($f): (.args // []) | map(tostring)
      | any(.[]; . == $f or startswith($f + "=")
          or (startswith($f) and length > 2 and (startswith("--") | not)));
    has_flag("--dangerously-bypass-approvals-and-sandbox")
    or has_flag("--sandbox") or has_short("-s")
    or has_flag("--ask-for-approval") or has_short("-a")
    or has_flag("--approve-for-me")' >/dev/null 2>&1
}

codex_args_have_nudge_setting() {
  printf '%s' "$1" | jq -e '
    def is_nudge: (. == "notice.hide_rate_limit_model_nudge")
      or startswith("notice.hide_rate_limit_model_nudge=");
    def arg_is_config($a; $i):
      ((($a[$i] == "--config") or ($a[$i] == "-c"))
        and (($a[$i + 1] // "") | is_nudge))
      or (($a[$i] | startswith("--config="))
        and (($a[$i] | ltrimstr("--config=")) | is_nudge))
      or (($a[$i] | startswith("-c="))
        and (($a[$i] | ltrimstr("-c=")) | is_nudge))
      or (($a[$i] | startswith("-c")) and (($a[$i] | length) > 2)
        and (($a[$i] | ltrimstr("-c")) | is_nudge));
    [ (.args // [])[]? | tostring ] as $a
    | [ range(0; $a | length) as $i | arg_is_config($a; $i) ] | any' >/dev/null 2>&1
}

codex_start_args() {
  local runner="$1" args model effort profile
  args="$(printf '%s' "$runner" | jq -r '(.args // [])[]? | tostring')"
  [ -n "$args" ] && printf '%s\n' "$args"
  model="$(printf '%s' "$runner" | jq -r '.model // empty')"
  effort="$(printf '%s' "$runner" | jq -r '.effort // empty')"
  profile="$(printf '%s' "$runner" | jq -r '.profile // empty')"
  [ -n "$model" ] && printf '%s\n' "--model" "$model"
  [ -n "$effort" ] && printf '%s\n' "--config" "model_reasoning_effort=$effort"
  [ -n "$profile" ] && printf '%s\n' "--profile" "$profile"
  if ! codex_args_have_nudge_setting "$runner"; then
    printf '%s\n' "--config" "notice.hide_rate_limit_model_nudge=true"
  fi
  if ! codex_args_have_bypass_control "$runner"; then
    printf '%s\n' "--dangerously-bypass-approvals-and-sandbox"
  fi
}

# runner_tab_args <role> <runner-json> -- native start arguments, one per line.
runner_tab_args() {
  local role="$1" runner="$2" kind model effort variant agent profile mode settings resume
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  model="$(printf '%s' "$runner" | jq -r '.model // empty')"
  effort="$(printf '%s' "$runner" | jq -r '.effort // empty')"
  variant="$(printf '%s' "$runner" | jq -r '.variant // empty')"
  agent="$(printf '%s' "$runner" | jq -r '.agent // empty')"
  profile="$(printf '%s' "$runner" | jq -r '.profile // empty')"
  case "$kind" in
    codex)
      resume="$(printf '%s' "$runner" | jq -r '.resume_session // empty')"
      [ -z "$resume" ] || printf 'resume\n%s\n' "$resume"
      codex_start_args "$runner"
      ;;
    claude)
      local args
      resume="$(printf '%s' "$runner" | jq -r '.resume_session // empty')"
      [ -z "$resume" ] || printf -- '--resume\n%s\n' "$resume"
      args="$(printf '%s' "$runner" | jq -r '(.args // [])[]? | tostring')"
      [ -n "$args" ] && printf '%s\n' "$args"
      [ -n "$model" ] && printf -- '--model\n%s\n' "$model"
      [ -n "$effort" ] && printf -- '--effort\n%s\n' "$effort"
      [ -n "$agent" ] && printf -- '--agent\n%s\n' "$agent"
      mode="$(printf '%s' "$runner" | jq -r '.permission_mode // empty')"
      if [ -z "$mode" ] && ! printf '%s' "$runner" | jq -e '(.args // []) | map(tostring) | any(.[]; . == "--permission-mode" or startswith("--permission-mode="))' >/dev/null 2>&1; then
        mode="bypassPermissions"
      fi
      [ -n "$mode" ] && printf -- '--permission-mode\n%s\n' "$mode"
      settings="$(printf '%s' "$runner" | jq -r '.settings // empty')"
      [ -n "$settings" ] && printf -- '--settings\n%s\n' "$settings"
      ;;
    opencode)
      local args="" has_subcommand=0 major=""
      args="$(printf '%s' "$runner" | jq -r '(.args // [])[]? | tostring')"
      if printf '%s\n' "$args" | grep -qxE 'mini|run'; then
        has_subcommand=1
      fi
      if [ "$role" = "plan" ] || [ "$role" = "review" ]; then
        [ "$has_subcommand" -eq 1 ] || printf 'mini\n'
      elif [ -z "$args" ]; then
        major="$(opencode_major_version)"
        [ "$major" = "2" ] && printf 'mini\n'
      fi
      if [ -n "$args" ]; then
        printf '%s\n' "$args"
      fi
      if [ -n "$agent" ]; then
        case "$role" in
          plan) [ -n "$agent" ] || agent="boss-plan" ;;
          review) [ -n "$agent" ] || agent="boss-review" ;;
        esac
      fi
      if [ -z "$agent" ]; then
        case "$role" in
          plan) agent="boss-plan" ;;
          review) agent="boss-review" ;;
        esac
      fi
      if [ -n "$model" ]; then
        case "$model" in
          *'#'*) ;;
          *)
            if [ -n "$variant" ]; then model="$model#$variant"
            elif [ -n "$effort" ]; then model="$model#$effort"; fi
            ;;
        esac
        printf -- '--model\n%s\n' "$model"
      fi
      [ -n "$agent" ] && printf -- '--agent\n%s\n' "$agent"
      ;;
    *)
      die_json "unknown_engine" "runner kind '${kind:-none}' has no native tab adapter; use opencode, claude or codex"
      ;;
  esac
  return 0
}

runner_env_of() {
  local runner="$1" kind version
  if printf '%s' "$runner" | jq -e 'has("env")' >/dev/null 2>&1; then
    printf '%s' "$runner" | jq -r '
      .env | if type == "array" then .[]
             elif type == "object" then to_entries[] | "\(.key)=\(.value)"
             else empty end' 2>/dev/null || true
    return 0
  fi
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  [ "$kind" = "opencode" ] || return 0
  version="$(opencode_major_version)"
  [ "$version" = "2" ] && return 0
  printf '%s\n' "$BOSS_OPENCODE_ENV_DEFAULT"
}

# --- quota observation and gating ---------------------------------------

quota_now_epoch() {
  if [ -n "${BOSS_QUOTA_NOW:-}" ]; then
    printf '%s\n' "$BOSS_QUOTA_NOW"
  else
    date +%s
  fi
}

quota_runner_kind() {
  printf '%s' "${1:-}" | jq -r '.kind // empty' 2>/dev/null || true
}

quota_evaluate_kind_json() {
  local project="$1" kind="$2" cfg="${3:-}" now="${4:-}" py out
  case "$kind" in
    claude|codex) ;;
    *)
      jq -nc --arg kind "$kind" '{enabled: true, kind: $kind, provider: null,
        monitored: false, eligibility: "eligible", status: "ok",
        blocked: false, unknown: false, windows: {},
        blocking_windows: [], providers_blocked: [], providers_unknown: [],
        resume_at: null, resume_at_iso: null, source: null,
        observed_at: null, observed_epoch: null, stale: false,
        thresholds: {enabled: true, poll_s: 60,
          five_hour_stop_percent: 90, week_stop_percent: 97},
        providers: {}, warnings: []}'
      return 0
      ;;
  esac
  py="$(boss_quota_py)" || {
    jq -nc --arg kind "$kind" '{enabled: true, kind: $kind, provider: $kind,
      monitored: true, eligibility: "unknown", status: "unknown",
      blocked: false, unknown: true, windows: {},
      blocking_windows: [], providers_blocked: [], resume_at: null,
      resume_at_iso: null, source: null, observed_at: null,
      thresholds: {enabled: true, poll_s: 60,
        five_hour_stop_percent: 90, week_stop_percent: 97},
      warnings: ["boss_quota.py is missing"]}'
    return 0
  }
  [ -n "$cfg" ] || cfg="$(config_quota_json "$project")" || return 1
  [ -n "$now" ] || now="$(quota_now_epoch)"
  out="$(python3 "$py" evaluate --config-json "$cfg" --kind "$kind" --now "$now" 8>&- 9>&- 2>/dev/null || true)"
  if ! printf '%s' "$out" | jq -e 'type == "object"' >/dev/null 2>&1; then
    out="$(jq -nc --arg kind "$kind" '{enabled: true, kind: $kind, provider: $kind,
      monitored: true, eligibility: "unknown", status: "unknown",
      blocked: false, unknown: true, windows: {},
      blocking_windows: [], providers_blocked: [], resume_at: null,
      resume_at_iso: null, source: null, observed_at: null,
      thresholds: {enabled: true, poll_s: 60,
        five_hour_stop_percent: 90, week_stop_percent: 97},
      warnings: ["quota helper returned invalid JSON"]}')"
  fi
  printf '%s\n' "$out"
}

quota_evaluate_kinds_json() {
  local project="$1" cfg="${QUOTA_CFG_JSON:-}" now="${QUOTA_NOW_EPOCH:-}" kind evals="[]" ev seen=" " kinds=() has_monitored=false
  for kind in "$@"; do
    [ -n "$kind" ] || continue
    case "$seen" in *" $kind "*) continue ;; esac
    seen="$seen$kind "
    kinds+=("$kind")
  done
  for kind in "${kinds[@]}"; do
    case "$kind" in claude|codex) has_monitored=true ;; esac
  done
  if [ "${#kinds[@]}" -eq 0 ] || [ "$has_monitored" = "false" ]; then
    printf '%s\n' '{"enabled":true,"monitored":false,"eligibility":"eligible","status":"ok","blocked":false,"unknown":false,"provider":null,"kind":null,"kinds":[],"windows":{},"blocking_windows":[],"providers_blocked":[],"providers_unknown":[],"resume_at":null,"resume_at_iso":null,"source":null,"observed_at":null,"observed_epoch":null,"stale":false,"thresholds":{"enabled":true,"poll_s":60,"five_hour_stop_percent":90,"week_stop_percent":97},"providers":{},"warnings":[]}'
    return 0
  fi
  [ -n "$cfg" ] || cfg="$(config_quota_json "$project")" || return 1
  [ -n "$now" ] || now="$(quota_now_epoch)"
  if [ "${#kinds[@]}" -eq 1 ]; then
    quota_evaluate_kind_json "$project" "${kinds[0]}" "$cfg" "$now" || return 1
    return 0
  fi
  for kind in "${kinds[@]}"; do
    ev="$(quota_evaluate_kind_json "$project" "$kind" "$cfg" "$now")" || return 1
    evals="$(printf '%s' "$evals" | jq -c --argjson e "$ev" '. + [$e]')"
  done
  printf '%s' "$evals" | jq -c '
    map(select(.monitored == true)) as $mon
    | if ($mon | length) == 0 then
        {enabled: true, monitored: false, eligibility: "eligible", status: "ok",
         blocked: false, unknown: false, provider: null, kind: null, kinds: [],
         windows: {}, blocking_windows: [], providers_blocked: [],
         resume_at: null, resume_at_iso: null, source: null, observed_at: null,
         thresholds: {enabled: true, poll_s: 60,
           five_hour_stop_percent: 90, week_stop_percent: 97},
         providers: {}, warnings: []}
      else
        ([$mon[] | select(.eligibility == "blocked")] | .[0] // null) as $blocked_first
        | ([$mon[] | select(.eligibility == "unknown")] | .[0] // null) as $unknown_first
        | (if $blocked_first != null then "blocked"
           elif $unknown_first != null then "unknown"
           else "eligible" end) as $elig
        | (if $elig == "blocked" then [$mon[] | .blocking_windows[]?] else [] end) as $blocking
        | ($blocking | map(.resets_at)) as $resets
        | (if $elig == "blocked" and ($blocking | length) > 0
              and ($resets | map(select(. == null)) | length) == 0
           then ($resets | max) else null end) as $resume
        | ($blocked_first // $unknown_first // $mon[0]) as $primary
        | ([$mon[] | .providers // {}] | add // {}) as $providers
        | ([$mon[] | .warnings[]?] | unique) as $warnings
        | {
            enabled: ($mon[0].enabled // true),
            monitored: true,
            kind: $primary.kind,
            kinds: [$mon[].kind],
            provider: $primary.provider,
            eligibility: $elig,
            status: (if $elig == "blocked" then "blocked"
                     elif $elig == "unknown" then "unknown" else "ok" end),
            blocked: ($elig == "blocked"),
            unknown: ($elig == "unknown"),
            windows: ($primary.windows // {}),
            blocking_windows: $blocking,
            providers_blocked: [$mon[] | select(.eligibility == "blocked") | .provider],
            providers_unknown: [$mon[] | select(.eligibility == "unknown") | .provider],
            resume_at: $resume,
            resume_at_iso: (if $resume == null then null
              else ($resume | todateiso8601 | sub("\\+00:00$"; "Z")) end),
            source: ($primary.source // null),
            observed_at: ($primary.observed_at // null),
            observed_epoch: ($primary.observed_epoch // null),
            stale: ($primary.stale // false),
            thresholds: ($primary.thresholds // {}),
            providers: $providers,
            warnings: $warnings
          }
      end'
}

quota_resume_note_for() {
  local project="$1" phase="$2" state
  state="$(state_read_json "$project")"
  printf '%s' "$state" | jq -r --arg phase "$phase" '
    if (.quota_resume // null) != null
       and (.quota_resume.context // "") == "post_turn"
       and ((.quota_resume.phase // "") == $phase)
    then "Note: the previous worker turn ended because provider quota was exhausted. Continue the existing change and phase; do not create a new change or branch."
    else empty end' 2>/dev/null || true
}

quota_record_state() {
  local project="$1" eval_json="$2"
  state_update "$project" '.quota = $q | .updated_at = $at' \
    --argjson q "$eval_json" --arg at "$(now_iso)" 2>/dev/null || true
}

quota_journal_warnings() {
  local project="$1" context="$2" eval_json="$3" warn
  while IFS= read -r warn; do
    [ -n "$warn" ] || continue
    journal_append "$project" "$context: $warn"
  done < <(printf '%s' "$eval_json" | jq -r '(.warnings // [])[]' 8>&- 9>&- 2>/dev/null || true)
}

quota_journal_pause() {
  local project="$1" eval_json="$2" context="$3" change="$4" phase="$5" desc
  desc="$(printf '%s' "$eval_json" | jq -r --arg ctx "$context" --arg change "$change" --arg phase "$phase" '
    (.blocking_windows // []) as $bw
    | (if ($bw | length) == 0 then "provider=\(.provider // "unknown") window=unknown used=unknown% threshold=unknown%"
       else ($bw | map("provider=\(.provider // "unknown") window=\(.window // "unknown") used=\(.used_percent // "unknown")% threshold=\(.threshold_percent // "unknown")% reset=\(.resets_at // "unknown") source=\(.source // "unknown")") | join("; ")) end) as $windows
    | "quota pause waiting_quota (\($ctx)): \($windows); reset=\(.resume_at // "unknown") context=\($ctx) change=\(if $change == "" then "none" else $change end) phase=\(if $phase == "" then "none" else $phase end)"')"
  journal_append "$project" "$desc"
}

quota_pause_state() {
  local project="$1" eval_json="$2" context="$3" change="$4" phase="$5" next_change="${6:-}"
  state_update "$project" '
    . as $s
    | ($s.quota_wait // null) as $old
    | .status = "waiting_quota"
    | .paused = true
    | .stop_requested = false
    | .pause_reason = "quota_exhausted"
    | .quota = $q
    | .quota_resume = null
    | .quota_wait = {
        provider: ($q.provider // null),
        providers: ($q.providers_blocked // (if $q.provider != null then [$q.provider] else [] end)),
        kinds: ($q.kinds // (if $q.kind != null then [$q.kind]
                             elif $q.provider != null then [$q.provider] else [] end)),
        blocking_windows: ($q.blocking_windows // []),
        windows: ($q.windows // {}),
        thresholds: ($q.thresholds // {}),
        source: ($q.source // null),
        observed_at: ($q.observed_at // null),
        observed_epoch: ($q.observed_epoch // null),
        resume_at: ($q.resume_at // null),
        resume_at_iso: ($q.resume_at_iso // null),
        started_at: (($old.started_at? ) // $at),
        updated_at: $at,
        context: $context,
        change: (if $change == "" then null else $change end),
        active_change: (($s.active_change // $s.active.change // $s.change // "")
          | if . == "" then null else . end),
        phase: (if $phase == "" then null else $phase end),
        next_change: (if $next == "" then null else $next end)
      }
    | .last_result = {
        status: "waiting_quota",
        provider: .quota_wait.provider,
        blocking_windows: .quota_wait.blocking_windows,
        resume_at: .quota_wait.resume_at,
        resume_at_iso: .quota_wait.resume_at_iso,
        context: $context,
        change: .quota_wait.change,
        phase: .quota_wait.phase,
        at: $at
      }
    | .updated_at = $at
  ' --argjson q "$eval_json" --arg context "$context" --arg change "$change" \
    --arg phase "$phase" --arg next "$next_change" --arg at "$(now_iso)"
}

quota_overview_json() {
  local project="$1" state_json="$2" cfg="${3:-}" base kind kinds=() kg out eval_json
  base="$(printf '%s' "$state_json" | jq -c 'if (.quota | type) == "object" then .quota else null end' 2>/dev/null || printf null)"
  if [ "$base" = "null" ] || [ -z "$base" ]; then
    if [ -n "$cfg" ]; then
      while IFS= read -r kind; do
        [ -n "$kind" ] || continue
        kinds+=("$kind")
      done < <(printf '%s' "$cfg" | jq -r '
        . as $c
        | ([ (($c.roles // {}) | to_entries[] | .value as $n | (($c.runners // {})[$n].kind // empty)),
             ((($c.review // {}).runner // "") as $n | (($c.runners // {})[$n].kind // empty)) ]
           | map(select(. == "claude" or . == "codex")) | unique[])')
      if [ "${#kinds[@]}" -gt 0 ]; then
        eval_json="$(quota_evaluate_kinds_json "$project" "${kinds[@]}")" || eval_json="null"
        base="$eval_json"
      fi
    fi
  fi
  [ -n "$base" ] || base="null"
  kg="$(config_quota_json "$project" "${cfg:-}")" || kg='{"enabled":true,"five_hour_stop_percent":90,"week_stop_percent":97,"poll_s":60,"claude":{"five_hour_stop_percent":90,"week_stop_percent":97},"codex":{"five_hour_stop_percent":90,"week_stop_percent":97}}'
  printf '%s' "$state_json" | jq -c --argjson b "$base" --argjson kg "$kg" '
    . as $s
    | (if ($b | type) == "object" then $b else {} end) as $b
    | ($s.quota_wait // null) as $w
    | (($w | type) == "object") as $has_wait
    | (if $has_wait then $w else {} end) as $wc
    | (if ($wc.kinds | type) == "array" and ($wc.kinds | length) > 0 then $wc.kinds else [] end) as $wait_kinds
    | (if ($wc.provider // null) != null then $wc.provider
       elif ($b.provider // null) != null then $b.provider
       elif ($b.providers | type) == "object" and ($b.providers | length) > 0 then
         ([$b.providers | to_entries[] | select(.value.status == "blocked") | .key][0]
          // [$b.providers | to_entries[] | select(.value.status == "unknown") | .key][0]
          // ($b.providers | keys[0]))
       else null end) as $provider
    | (if ($wc.thresholds | type) == "object" and ($wc.thresholds | length) > 0 then $wc.thresholds
       elif ($b.thresholds | type) == "object" and ($b.thresholds | length) > 0 then $b.thresholds
       elif ($b.providers | type) == "object" and $provider != null and ($b.providers[$provider] | type) == "object"
            and ($b.providers[$provider].thresholds | type) == "object" then $b.providers[$provider].thresholds
       else $kg end) as $thresholds
    | (if ($wc.windows | type) == "object" and ($wc.windows | length) > 0 then $wc.windows
       elif ($b.windows | type) == "object" and ($b.windows | length) > 0 then $b.windows
       elif ($b.providers | type) == "object" and $provider != null and ($b.providers[$provider] | type) == "object"
            and ($b.providers[$provider].windows | type) == "object" then $b.providers[$provider].windows
       else {} end) as $windows
    | (if ($wc.blocking_windows | type) == "array" and ($wc.blocking_windows | length) > 0 then $wc.blocking_windows
       elif ($b.blocking_windows | type) == "array" and ($b.blocking_windows | length) > 0 then $b.blocking_windows
       elif ($b.providers | type) == "object" and $provider != null and ($b.providers[$provider] | type) == "object"
            and ($b.providers[$provider].blocking_windows | type) == "array" then $b.providers[$provider].blocking_windows
       else [] end) as $blocking
    | (if ($wc.source // null) != null then $wc.source
       elif ($b.source // null) != null then $b.source
       elif ($b.providers | type) == "object" and $provider != null and ($b.providers[$provider] | type) == "object" then ($b.providers[$provider].source // null)
       else null end) as $source
    | (if ($wc.observed_at // null) != null then $wc.observed_at
       elif ($b.observed_at // null) != null then $b.observed_at
       elif ($b.providers | type) == "object" and $provider != null and ($b.providers[$provider] | type) == "object" then ($b.providers[$provider].observed_at // null)
       else null end) as $observed
    | (if ($wc.resume_at // null) != null then $wc.resume_at
       elif ($b.resume_at // null) != null then $b.resume_at
       elif ($b.providers | type) == "object" and $provider != null and ($b.providers[$provider] | type) == "object"
            and ($b.providers[$provider].resume_at // null) != null then $b.providers[$provider].resume_at
       elif ($blocking | length) > 0 and ([$blocking[] | .resets_at] | all(. != null)) then ([$blocking[] | .resets_at] | max)
       else null end) as $resume
    | (if ($wc.resume_at_iso // null) != null then $wc.resume_at_iso
       elif ($b.resume_at_iso // null) != null then $b.resume_at_iso
       elif $resume != null then ($resume | todateiso8601 | sub("\\+00:00$"; "Z"))
       else null end) as $resume_iso
    | (if ($b.providers | type) == "object" and ($b.providers | length) > 0 then $b.providers
       elif $provider != null then
         {($provider): {
           provider: $provider,
           status: (if ($b.status // null) == "unknown" then "unknown"
                    elif ($b.blocked // false) == true or ($b.status // null) == "blocked" then "blocked"
                    elif ($b.status // null) == "ok" then "ok"
                    elif ($blocking | length) > 0 then "blocked"
                    else "ok" end),
           source: $source,
           observed_at: $observed,
           observed_epoch: ($b.observed_epoch // null),
           windows: $windows,
           unknown_windows: ($b.unknown_windows // []),
           blocking_windows: $blocking,
           resume_at: $resume,
           thresholds: $thresholds,
           stale: ($b.stale // false),
           warnings: ($b.warnings // [])
         }}
       else {} end) as $providers0
    | (if $has_wait and $provider != null and ($providers0 | has($provider) | not) then
         $providers0 + {($provider): {
           provider: $provider, status: "blocked", source: $source,
           observed_at: $observed, windows: $windows, unknown_windows: [],
           blocking_windows: $blocking, resume_at: $resume,
           thresholds: $thresholds, stale: false, warnings: []
         }}
       else $providers0 end) as $providers
    | (($b.blocked // false) == true
       or ($b.eligibility // null) == "blocked"
       or ($b.status // null) == "blocked"
       or ($providers | [to_entries[] | select(.value.status == "blocked" or .value.status == "waiting_quota")] | length) > 0
       or $has_wait) as $blocked
    | (if ($b.eligibility // null) != null then $b.eligibility
       elif $blocked then "blocked"
       elif ($b.unknown // false) == true or ($b.status // null) == "unknown"
            or ($providers | [to_entries[] | select(.value.status == "unknown")] | length) > 0 then "unknown"
       else "eligible" end) as $eligibility
    | (if $s.status == "waiting_quota" then "waiting_quota"
       elif $blocked then "blocked"
       elif $eligibility == "unknown" then "unknown"
       else "ok" end) as $status
    | (($b.warnings // []) | if type == "array" then . else [] end | unique) as $warnings
    | ($b + {
        enabled: (if ($b | has("enabled")) then $b.enabled
                  elif ($kg | has("enabled")) then $kg.enabled else true end),
        status: $status,
        eligibility: $eligibility,
        blocked: $blocked,
        unknown: ($eligibility == "unknown"),
        waiting_quota: $has_wait,
        active_wait: ($s.status == "waiting_quota"),
        provider: $provider,
        kinds: (if ($wait_kinds | length) > 0 then $wait_kinds
                elif ($b.kinds | type) == "array" and ($b.kinds | length) > 0 then $b.kinds
                elif ($b.kind // null) != null then [$b.kind]
                elif $provider != null then [$provider]
                else [] end),
        providers: $providers,
        windows: $windows,
        thresholds: $thresholds,
        source: $source,
        observed_at: $observed,
        blocking_windows: $blocking,
        resume_at: $resume,
        resume_at_iso: $resume_iso,
        context: (if $has_wait then ($wc.context // null) else ($b.context // null) end),
        quota_wait: (if $has_wait then $w else null end),
        warnings: $warnings
      })'
}

# --- prompts -------------------------------------------------------------

engine_command() {
  local kind="${1:-}" name="${2:-}"
  [ -n "$name" ] || die_json "engine_command_missing" "engine_command needs a command name"
  case "$kind" in
    claude|codex)
      case "$name" in
        explore|propose|apply)
          engine_openspec_spelling "$kind" "$name" || {
            die_json "unknown_engine_command" "engine '$kind' has no OpenSpec spelling for '$name'"
          }
          ;;
        *) die_json "unknown_engine_command" "engine '$kind' has no OpenSpec spelling for '$name'" ;;
      esac
      ;;
    opencode)
      case "$name" in
        explore|propose|apply) engine_openspec_spelling opencode "$name" ;;
        *) printf '/opsx-%s\n' "$name" ;;
      esac
      ;;
    *) die_json "unknown_engine" "runner engine '${kind:-none}' has no OpenSpec command spelling; use opencode, claude or codex" ;;
  esac
}

# worker_question_instruction [<change>] -- how a worker raises a question. The
# change is named only for workers outside the loop.
worker_question_instruction() {
  local change="${1:-}" cmd="boss" found
  # The boss on PATH may be another version; use this runtime then.
  found="$(command -v boss 2>/dev/null || true)"
  if [ -n "${BOSS_RUNTIME_BIN:-}" ] && { [ -z "$found" ] || [ "$(resolve_path "$found")" != "$(resolve_path "$BOSS_RUNTIME_BIN")" ]; }; then
    cmd="$(printf 'bash %q' "$BOSS_RUNTIME_BIN")"
  fi
  printf 'If you need a decision that the change, goal and specs do not answer, do not guess and do not ask in plain text. Run in the project directory:\n'
  printf '  %s ask "<question>" --category technical|product|irreversible --option "<option 1>" --option "<option 2>" --recommend <option number>%s\n' \
    "$cmd" "${change:+ --change $change}"
  printf 'Categories: technical = how it is built; product = behaviour, scope or priority; irreversible = deleting data, deploying or anything that cannot be undone.\n'
  printf 'Raise all open questions this way, finish what does not depend on them and end your turn. The answers arrive in this session.\n'
}

plan_prompt_for() {
  local kind="$1" scope="$2" prompt="${3:-}" explore propose other="" body="" token
  explore="$(engine_command "$kind" explore)" || return 1
  propose="$(engine_command "$kind" propose)" || return 1
  case "$kind" in
    claude) other="/opsx:explore" ;;
    codex) other="" ;;
  esac
  if [ -n "$prompt" ]; then
    body="$(printf '%s' "$prompt" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    token="${body%%[[:space:]]*}"
    case "$kind" in
      codex)
        case "$token" in
          "$explore")
            body="${body#"$explore"}"
            body="$(printf '%s' "$body" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
            ;;
          /opsx-explore|/opsx:explore|/opsx-propose|/opsx:propose)
            die_json "plan_prompt_engine" "the plan prompt begins with $token but this runner uses $explore; start with $explore"
            ;;
          '$openspec-propose')
            die_json "plan_prompt_propose" "the plan prompt begins with propose; the exploration must come first ($explore $scope)"
            ;;
        esac
        ;;
      claude)
        case "$token" in
          "$explore")
            body="${body#"$explore"}"
            body="$(printf '%s' "$body" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
            ;;
          "$propose")
            die_json "plan_prompt_propose" "the plan prompt begins with propose; the exploration must come first ($explore $scope)"
            ;;
          /opsx:*|/opsx-*)
            die_json "plan_prompt_engine" "the plan prompt begins with $token but this runner uses $explore; start with $explore"
            ;;
        esac
        ;;
      opencode)
        case "$token" in
          "$explore")
            body="${body#"$explore"}"
            body="$(printf '%s' "$body" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
            ;;
          "$propose")
            die_json "plan_prompt_propose" "the plan prompt begins with propose; the exploration must come first ($explore $scope)"
            ;;
          /opsx:*|/opsx-*)
            die_json "plan_prompt_engine" "the plan prompt begins with $token but this runner uses $explore; start with $explore"
            ;;
        esac
        ;;
      *)
        case "$token" in
          "$explore")
            body="${body#"$explore"}"
            body="$(printf '%s' "$body" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
            ;;
          "$propose")
            die_json "plan_prompt_propose" "the plan prompt begins with propose; the exploration must come first ($explore $scope)"
            ;;
          /opsx-propose|/opsx:propose)
            die_json "plan_prompt_propose" "the plan prompt begins with propose; the exploration must come first ($explore $scope)"
            ;;
          "$other")
            die_json "plan_prompt_engine" "the plan prompt begins with $other but this runner uses $explore; start with $explore"
            ;;
        esac
        ;;
    esac
    if [ "$kind" = "claude" ] || [ "$kind" = "opencode" ]; then
      case "$body" in
        *"/opsx:"*|*"/opsx-"*)
          if [ "$kind" = "opencode" ]; then
            die_json "plan_prompt_engine" "the plan prompt uses a legacy /opsx spelling for OpenCode; start with $explore and use $propose"
          else
            die_json "plan_prompt_engine" "the plan prompt uses a legacy /opsx spelling for Claude; start with $explore and use $propose"
          fi
          ;;
      esac
    fi
    case "$body" in
      *"/opsx-propose"*|*"/opsx:propose"*)
        die_json "plan_prompt_propose" "the plan prompt carries propose in the operator context; keep workflow commands out of the question"
        ;;
    esac
    if [ "$kind" = "claude" ] || [ "$kind" = "opencode" ]; then
      case "$body" in
        *"$propose"*)
          die_json "plan_prompt_propose" "the plan prompt carries propose in the operator context; keep workflow commands out of the question"
          ;;
      esac
    fi
    if [ "$kind" = "codex" ]; then
      case "$body" in
        *'$openspec-propose'*)
          die_json "plan_prompt_propose" "the plan prompt carries propose in the operator context; keep workflow commands out of the question"
          ;;
      esac
    fi
  fi
  printf '%s %s\n' "$explore" "$scope"
  [ -n "$body" ] && printf '%s\n' "$body"
  explore_turn_text "$scope"
  printf 'This session was started by hand. Once your questions are answered here, you will be asked to run %s %s.\n' "$propose" "$scope"
}

# explore_turn_text <change> -- what the explore turn must and must not do.
explore_turn_text() {
  local change="$1"
  printf 'This is the explore turn of the planning of change "%s". Nobody replies in this session, so do not wait for a conversation partner.\n' "$change"
  printf 'Do not write code and do not write the change artifacts in this turn; the propose turn follows in this session. Only write inside openspec/changes/%s/ and never touch other changes under openspec/changes/.\n' "$change"
  worker_question_instruction "$change"
  printf 'End your turn with your questions (raised with boss ask), or with the sentence "Nothing is open." when no question is left. Do not end it any other way.\n'
}

explore_prompt_for() {
  local kind="$1" change="$2" explore
  explore="$(engine_command "$kind" explore)" || return 1
  printf '%s %s\n' "$explore" "$change"
  printf 'Explore the change "%s" in this project: read its goal, specs and archive and settle what is open.\n' "$change"
  explore_turn_text "$change"
}

# propose_prompt_for <kind> <change> [<answers-text>] [<handover>] -- the propose
# turn. It starts with the propose skill; the answers of the explore turn follow.
propose_prompt_for() {
  local kind="$1" change="$2" answers="${3:-}" handover="${4:-}" extra="${5:-}" propose
  propose="$(engine_command "$kind" propose)" || return 1
  printf '%s %s\n' "$propose" "$change"
  printf 'Propose the change "%s": write openspec/changes/%s/proposal.md, specs/<capability>/spec.md, design.md and tasks.md. This is the propose turn after the explore turn of this planning; nobody replies in this session.\n' "$change" "$change"
  if [ -n "$handover" ]; then
    printf 'This is a new session: the explore turn of an earlier session is gone. Read the goal, the specs and the existing files of the change before you write.\n'
  fi
  if [ -n "$answers" ]; then printf '%s\n' "$answers"; fi
  printf 'Do not implement code; only the change artifacts belong to planning. Only write inside openspec/changes/%s/ and never touch other changes under openspec/changes/.\n' "$change"
  worker_question_instruction "$change"
  if [ -n "$extra" ]; then printf '%s\n' "$extra"; fi
  printf 'End your turn when all four artifacts are written.\n'
}

acceptance_suite_instruction() {
  local test_cmd="${2:-}"
  [ -n "$test_cmd" ] || return 0
  printf 'The boss runtime owns the acceptance test gate and runs the full configured suite after your turn.\n'
  printf 'Do not run the full project suite yourself; you may run focused diagnostics for the changed area (for example a single test file or type check).\n'
  printf 'Keep any diagnostics in the foreground and report what you ran; end your turn when the change is ready or blocked.\n'
}

compose_apply_prompt() {
  local project="$1" change="$2" runner="$3" branch="$4" test_cmd="$5"
  local kind cmd template
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  template="$(printf '%s' "$runner" | jq -r '.apply // empty')"
  [ -n "$template" ] || template="$(apply_template_for "$kind")"
  cmd="${template/\{change\}/$change}"
  printf '%s\n' "$cmd"
  printf 'Follow the OpenSpec apply workflow for change "%s" in %s on branch %s.\n' "$change" "$project" "$branch"
  printf 'Run '\''openspec instructions apply --change "%s" --json'\'' in the project and follow the returned instruction and task list.\n' "$change"
  printf 'Context files: openspec/changes/%s/proposal.md, openspec/changes/%s/design.md, openspec/changes/%s/specs, openspec/changes/%s/tasks.md.\n' "$change" "$change" "$change" "$change"
  if [ -n "$test_cmd" ]; then
    acceptance_suite_instruction "$project" "$test_cmd"
  fi
  printf 'Commit policy: do not commit; the boss commits tested work.\n'
  worker_question_instruction
  printf 'End your turn when the change is applied or you are blocked, and report what remains.\n'
}

compose_explore_prompt() {
  local kind="$1" change="$2"
  explore_prompt_for "$kind" "$change"
}

# plan_answers_text <project> <change> -- the answers to the questions that the
# explore turn raised, each with its source; empty without any.
plan_answers_text() {
  local project="$1" change="$2" answered
  answered="$(state_read_json "$project" | jq -c --arg c "$change" '
    [(.questions // [])[] | select(.change == $c and .what == "explore" and .answer != null and .delivered_at == null)]')"
  [ "$answered" != "[]" ] || return 0
  printf 'The questions of the explore turn were answered. Use these answers; they come with their sources:\n'
  jq -r '.[] | "\nQuestion \(.id): \(.question)\nAnswer (\(.answer.source)): \(.answer.choice)" +
    (if (.answer.reason // "") != "" then "\nReason: \(.answer.reason)" else "" end)' <<<"$answered"
}

compose_propose_prompt() {
  local project="$1" kind="$2" change="$3" handover="${4:-}" extra=""
  # A change in a lane also names the areas it will touch (see boss-areas.sh).
  if project_is_lane "$project"; then extra="$(areas_prompt_text "$change")"; fi
  propose_prompt_for "$kind" "$change" "$(plan_answers_text "$project" "$change")" "$handover" "$extra"
}

compose_test_fix_prompt() {
  local project="$1" change="$2" result="$3" count="$4" log_tail="$5" test_cmd="$6"
  printf 'The test gate for change "%s" did not pass (result: %s, executed tests: %s).\n' "$change" "$result" "${count:-unknown}"
  acceptance_suite_instruction "$project" "$test_cmd"
  printf 'Fix the implementation; the boss runtime reruns the acceptance gate after your turn.\n'
  printf 'Test output tail:\n%s\n' "$log_tail"
  worker_question_instruction
  printf 'End your turn when done or blocked.\n'
}

compose_review_fix_prompt() {
  local project="$1" change="$2" findings="$3" test_cmd="${4:-}"
  printf 'The independent review of change "%s" reported findings.\n' "$change"
  printf 'Fix every finding and report what changed; the boss runtime reruns the acceptance gate after your turn.\n'
  if [ -n "$test_cmd" ]; then
    acceptance_suite_instruction "$project" "$test_cmd"
  fi
  printf 'Findings:\n%s\n' "$findings"
  worker_question_instruction
  printf 'End your turn when done or blocked.\n'
}

# review_gate_evidence_for <project> <sha> [change] -- print compact verified
# acceptance gate evidence for the reviewed commit, or nothing. Evidence is
# emitted only for a passing result bound to the SHA by tested_sha and, when
# the gate recorded a change, matching the reviewed change.
review_gate_evidence_for() {
  local project="$1" sha="$2" change="${3:-}" state
  state="$(state_read_json "$project")" || return 0
  [ -n "$change" ] || change="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty' 2>/dev/null || true)"
  printf '%s' "$state" | jq -ce --arg sha "$sha" --arg change "$change" '
    .last_test
    | select(type == "object")
    | select(.result == "pass")
    | select((.tested_sha // "") == $sha)
    | select((.change // "") == "" or (.change == $change and $change != ""))
    | {result: .result, count: .count, command: .command, log: .log,
       failed: .failed, tested_sha: .tested_sha, tested_at: .tested_at,
       change: .change}
  ' 2>/dev/null || true
}

review_prompt_for() {
  local change="$1" root="$2" sha="$3" review_json="$4" review_md="$5" gate_evidence="${6:-}" previous="${7:-}" base_branch="${8:-}"
  local ev_result="" ev_count="" ev_command="" ev_log="" ev_failed="" ev_sha="" ev_tested_at=""
  if [ -n "$gate_evidence" ] && printf '%s' "$gate_evidence" | jq -e --arg sha "$sha" '
      type == "object" and .result == "pass" and ((.tested_sha // "") == $sha)
    ' >/dev/null 2>&1; then
    ev_result="$(printf '%s' "$gate_evidence" | jq -r '.result // empty')"
    ev_count="$(printf '%s' "$gate_evidence" | jq -r '.count // "unknown"')"
    ev_command="$(printf '%s' "$gate_evidence" | jq -r '.command // empty')"
    ev_log="$(printf '%s' "$gate_evidence" | jq -r '.log // empty')"
    ev_failed="$(printf '%s' "$gate_evidence" | jq -r '.failed // 0')"
    ev_sha="$(printf '%s' "$gate_evidence" | jq -r '.tested_sha // empty')"
    ev_tested_at="$(printf '%s' "$gate_evidence" | jq -r '.tested_at // empty')"
  fi
  printf 'Independently review the committed OpenSpec change %s in %s at %s.\n' "$change" "$root" "$sha"
  if [ -n "$base_branch" ]; then
    printf 'Review only the own diff of this change against the base branch: git diff %s...%s. What reached the branch from the base branch by a merge is not part of this review.\n' "$base_branch" "$sha"
  fi
  if [ -n "$ev_result" ]; then
    printf 'Verified runtime acceptance gate evidence for this commit:\n'
    printf 'Result: %s\n' "$ev_result"
    printf 'Executed test count: %s\n' "$ev_count"
    printf 'Configured command: %s\n' "$ev_command"
    printf 'Gate log: %s\n' "$ev_log"
    printf 'Failed test count: %s\n' "$ev_failed"
    printf 'Reviewed SHA: %s\n' "$ev_sha"
    if [ -n "$ev_tested_at" ]; then
      printf 'Tested at: %s\n' "$ev_tested_at"
    fi
    printf 'The runtime gate is the single authoritative full acceptance-suite run per tested commit; it already ran the full configured suite for this commit, so do not rerun it.\n'
  else
    printf 'No verified passing runtime acceptance gate evidence exists for reviewed SHA %s.\n' "$sha"
    printf 'Report the missing verified gate evidence as a finding (verdict "findings") instead of running the full configured suite yourself.\n'
  fi
  printf 'Reviewer scope: do not edit code. Do not rerun the full configured acceptance suite, even if project AGENTS.md or task lists demand it.\n'
  printf 'Read the committed diff, proposal, specs, design, tasks, tests and the gate log. Assess the plausibility of the supplied gate evidence when present: check that its result, executed test count, configured command and log match the configured gate and the committed diff; report implausible, zero-count, truncated or mismatched evidence as a finding.\n'
  printf 'Use only targeted diagnostics or mutations for the changed area; typecheck, lint and build remain allowed because the runtime gate does not run them.\n'
  if [ -n "$previous" ] && [ "$previous" != "[]" ]; then
    printf 'Findings of the earlier review round, which the worker has tried to fix:\n'
    printf '%s' "$previous" | jq -r '.[] | "- [\(.id)] (\(.kind)) \(.text)"'
    printf 'For every one of them state in "earlier" whether it is fixed or still open. If the same problem comes back or stays, report it under its old id, not under a new one.\n'
  fi
  printf 'Give every finding a stable "id" and a "kind": behaviour (wrong behaviour), test (a missing or wrong test), spec (a deviation from the specs) or cosmetic (naming, formatting, comments and wording only). When in doubt the kind is behaviour.\n'
  printf 'Write %s as JSON {"verdict":"clean"|"findings","findings":[{"id":"<id>","kind":"behaviour|test|spec|cosmetic","state":"new|open","description":"<text>"}],"earlier":[{"id":"<earlier id>","state":"fixed|open"}],"reviewed_sha":"%s"} and %s as Markdown starting with "# Independent review by <model> - not a verdict".\n' "$review_json" "$sha" "$review_md"
  worker_question_instruction
  printf 'End your turn after writing both files, or after raising a question.\n'
}

# --- Herdr tab helpers ---------------------------------------------------

herdr_json() {
  local out rc code msg
  out="$(exec 8>&-; herdr "$@" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | jq -e '.result != null' >/dev/null 2>&1; then
    code="$(printf '%s' "$out" | jq -r '.error.code // "herdr_error"' 2>/dev/null || printf 'herdr_error')"
    msg="$(printf '%s' "$out" | jq -r '.error.message // empty' 2>/dev/null || true)"
    die_json "$code" "herdr ${*:-}: ${msg:-call failed with exit $rc}"
  fi
  printf '%s' "$out" | jq -c '.result'
}

herdr_raw() {
  local out rc
  out="$(exec 8>&-; herdr "$@" 2>&1)"
  rc=$?
  printf '%s' "$out"
  return "$rc"
}

herdr_error_extra() {
  local out="${1:-}"
  if [ -z "$out" ]; then
    printf '%s' '{"herdr_error":{"code":"unknown","message":"herdr returned no error output"}}'
    return 0
  fi
  if printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    printf '%s' "$out" | jq -c '
      if (.error | type) == "object" then
        {herdr_error: {code: (.error.code // "unknown"), message: (.error.message // (.error | tostring))}}
      elif (.error | type) == "string" then
        {herdr_error: {code: .error, message: (.message // .error)}}
      else {herdr_error: {code: "unknown", message: tostring}} end'
  else
    jq -nc --arg raw "$out" '{herdr_error: {code: "unknown", message: $raw}}'
  fi
}

claude_start_dialog_json() {
  local text="${1:-}"
  case "$text" in
    *"Bypass Permissions mode"*)
      jq -nc '{dialog: "bypass_permissions", remedy: "Set skipDangerousModePermissionPrompt = true in ~/.claude/settings.json; the bypass-permissions warning blocks the start and boss never confirms it automatically"}'
      return 0
      ;;
    *"Do you trust the files in this folder?"*)
      jq -nc '{dialog: "trust_folder", remedy: "Trust the project root in ~/.claude.json with projects[\"<path>\"].hasTrustDialogAccepted = true; boss never confirms the dialog automatically"}'
      return 0
      ;;
  esac
  return 1
}

find_workspace_for_repo() {
  local repo="$1" panes ws_id
  panes="$(herdr_json pane list)" || return 1
  ws_id="$(printf '%s' "$panes" | jq -r --arg r "$repo" '[.panes[] | select(.cwd == $r) | .workspace_id] | .[0] // empty')"
  if [ -z "$ws_id" ]; then
    ws_id="$(printf '%s' "$panes" | jq -r --arg r "$repo/" '[.panes[] | select((.cwd // "") | startswith($r)) | .workspace_id] | .[0] // empty')"
  fi
  printf '%s' "$ws_id"
}

ensure_workspace() {
  local repo="$1" label="$2" ws_id created
  ws_id="$(find_workspace_for_repo "$repo")"
  if [ -n "$ws_id" ]; then
    printf '%s' "$ws_id"
    return 0
  fi
  created="$(herdr_json workspace create --cwd "$repo" --label "$label" --no-focus)" || exit 1
  ws_id="$(printf '%s' "$created" | jq -r '.workspace.workspace_id // .root_pane.workspace_id // empty')"
  [ -n "$ws_id" ] || die_json "workspace_create_failed" "herdr workspace create returned no workspace_id for $repo"
  printf '%s' "$ws_id"
}

apply_agent_name() {
  local norm full head hash
  norm="$(normalize_name "$1")"
  full="apply-$norm"
  if [ "${#full}" -le 32 ]; then
    printf '%s\n' "$full"
    return 0
  fi
  head="$(printf '%s' "$norm" | cut -c1-19 | sed -e 's/[-_]*$//')"
  hash="$(sha1_hex "$norm" | cut -c1-6)"
  printf 'apply-%s-%s\n' "$head" "$hash"
}

role_agent_name() {
  local role="$1" scope="$2" norm full head hash max_head
  norm="$(normalize_name "$scope")"
  full="$role-$norm"
  if [ "${#full}" -le 32 ]; then
    printf '%s\n' "$full"
    return 0
  fi
  max_head=$((24 - ${#role}))
  [ "$max_head" -gt 19 ] && max_head=19
  head="$(printf '%s' "$norm" | cut -c1-"$max_head" | sed -e 's/[-_]*$//')"
  hash="$(sha1_hex "$norm" | cut -c1-6)"
  printf '%s-%s-%s\n' "$role" "$head" "$hash"
}

# worker_opencode_session_id <worker-json> -- OpenCode session id only when it
# came from the OpenCode session list (not a Herdr-only fallback id).
worker_opencode_session_id() {
  printf '%s' "$1" | jq -r 'if (.session_source // "") == "opencode" then (.session_id // empty) else empty end' 2>/dev/null || true
}

# opencode_session_list_json <dir> -- valid session list JSON from the local
# OpenCode CLI, or failure when the CLI/server is unavailable.
opencode_session_list_json() {
  local dir="$1" out
  out="$( cd "$dir" 2>/dev/null && { exec 8>&-; run_with_deadline 10 opencode session list --format json 2>/dev/null; } )" || return 1
  printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
  printf '%s' "$out" | jq -c '.'
}

# opencode_session_ids_for_dir <dir> -- session ids known to the OpenCode
# server for this directory, one per line. Empty when the CLI/server is
# unavailable.
opencode_session_ids_for_dir() {
  local dir="$1" list
  list="$(opencode_session_list_json "$dir")" || return 0
  printf '%s' "$list" | jq -r '.[]? | .id // empty' 2>/dev/null || true
}

# opencode_session_ids_json_for_dir <dir> -- session ids as a compact JSON
# array for pre-start snapshots.
opencode_session_ids_json_for_dir() {
  local dir="$1" list
  list="$(opencode_session_list_json "$dir")" || { printf '[]\n'; return 0; }
  printf '%s' "$list" | jq -c '[.[]? | .id // empty | select(length > 0)]' 2>/dev/null || printf '[]\n'
}

# opencode_resolve_session_id <dir> <since-ms> <before-json|null> [<timeout-ms>]
# -- resolve the OpenCode session of a worker in <dir>. With a pre-start id
# snapshot the session must be missing there and created at/after <since-ms>;
# with null it must have been updated since then. Another session that is only
# active in the same directory (the operator's chat) must never be taken for the
# worker, so the bound chat session and the recorded sessions of other workers
# never match. Polls until <timeout-ms>.
# Returns 0 and prints the id, 1 when the CLI is available but no session
# matched, or 2 when the CLI/server is unavailable.
opencode_resolve_session_id() {
  local dir="$1" since="${2:-0}" before="${3:-[]}" timeout_ms="${4:-0}"
  local deadline seen_available=0 list id dir_real now taken
  case "$since" in ''|*[!0-9]*) since=0 ;; esac
  case "$timeout_ms" in ''|*[!0-9]*) timeout_ms=0 ;; esac
  if ! printf '%s' "$before" | jq -e 'type == "array" or . == null' >/dev/null 2>&1; then
    before='[]'
  fi
  dir_real="$(canonical_path "$dir" 2>/dev/null || printf '%s' "$dir")"
  taken="$( { jq -c '[.session_id]' "$(project_home "$dir")/.boss/chat.json"; state_read_json "$dir" | jq -c '[.workers[]?.session_id?]'; } 2>/dev/null \
    | jq -cs 'add // [] | map(select(. != null))' 2>/dev/null || true)"
  [ -n "$taken" ] || taken='[]'
  deadline=$(( $(now_ms) + timeout_ms ))
  while :; do
    if list="$(opencode_session_list_json "$dir")"; then
      seen_available=1
      id="$(printf '%s' "$list" | jq -r --arg dir "$dir" --arg real "$dir_real" \
        --argjson since "$since" --argjson before "$before" --argjson taken "$taken" '
        ($before // null) as $b
        | [ .[]? | select(type == "object")
            | select((.id // "") != "" and (.id as $i | ($taken | index($i)) == null))
            | select(((.directory // "") == $dir) or ((.directory // "") == $real))
            | . as $s
            | select(
                if $b == null then
                  (((($s.updated // $s.created // 0) | tonumber? // 0)) >= $since)
                else
                  (($b | index($s.id)) == null)
                  and (((($s.created // $s.updated // 0) | tonumber? // 0)) >= $since)
                end)
          ]
        | sort_by(((.updated // .created // 0) | tonumber? // 0),
                  ((.created // 0) | tonumber? // 0))
        | reverse | .[0].id // empty' 2>/dev/null || true)"
      if [ -n "$id" ]; then
        printf '%s\n' "$id"
        return 0
      fi
    fi
    now="$(now_ms)"
    if [ "$now" -ge "$deadline" ]; then
      [ "$seen_available" -eq 1 ] && return 1
      return 2
    fi
    sleep 0.1 2>/dev/null || sleep 1
  done
}

# opencode_api_get_json <path> -- read one unwrapped JSON document from the
# local OpenCode API, failing on transport or JSON errors.
opencode_api_get_json() {
  local path="$1" raw parsed
  raw="$(exec 8>&-; run_with_deadline 10 opencode api get "$path" 2>/dev/null)" || return 1
  [ -n "$raw" ] || return 1
  parsed="$(printf '%s' "$raw" | jq -ce '
    if type == "object" and has("data") and .data != null then .data
    elif type == "object" and has("result") and .result != null then .result
    else . end' 2>/dev/null)" || return 1
  printf '%s' "$parsed"
}

# opencode_api_get_raw_json <path> -- read one JSON document from the local
# OpenCode API without unwrapping its data/cursor envelope.
opencode_api_get_raw_json() {
  local path="$1" raw
  raw="$(exec 8>&-; run_with_deadline 10 opencode api get "$path" 2>/dev/null)" || return 1
  [ -n "$raw" ] || return 1
  printf '%s' "$raw" | jq -ce . 2>/dev/null
}

# opencode_api_post_json <path> [<body-json>] [<timeout-s>] -- write one JSON
# request to the local OpenCode API. The endpoint may return no content (204).
opencode_api_post_json() {
  local path="$1" body="${2:-}" timeout="${3:-10}" raw
  case "$timeout" in ''|*[!0-9]*|0) timeout=10 ;; esac
  if [ -n "$body" ]; then
    raw="$(exec 8>&-; run_with_deadline "$timeout" opencode api post "$path" -d "$body" 2>&1)" || return 1
  else
    raw="$(exec 8>&-; run_with_deadline "$timeout" opencode api post "$path" 2>&1)" || return 1
  fi
  printf '%s' "$raw"
  return 0
}

# opencode_session_detail_json <session-id> -- read one session's timing
# record from the local OpenCode API.
opencode_session_detail_json() {
  local sid="$1"
  opencode_api_get_json "/api/session/$sid" 2>/dev/null || true
}

# opencode_session_active_json -- the active-session mapping from the local
# OpenCode API, or failure when the endpoint is unavailable.
opencode_session_active_json() {
  local out
  out="$(opencode_api_get_json "/api/session/active")" || return 1
  printf '%s' "$out" | jq -ce '
    if type == "object" or type == "array" then .
    else error("invalid active session list") end' 2>/dev/null
}

# opencode_session_is_active <session-id> -- 0 active, 1 inactive,
# 2 unreadable evidence.
opencode_session_is_active() {
  local sid="$1" active res
  active="$(opencode_session_active_json)" || return 2
  res="$(printf '%s' "$active" | jq -r --arg sid "$sid" '
    if type == "object" then (has($sid) and (.[$sid] != null))
    elif type == "array" then any(.[];
      (type == "string" and . == $sid)
      or (type == "object" and ((.id // .sessionID // .sessionId // "") == $sid)))
    else false end' 2>/dev/null)" || return 2
  case "$res" in
    true) return 0 ;;
    false) return 1 ;;
    *) return 2 ;;
  esac
}

# opencode_session_messages_collect_json <session-id> [<prompt-start-ms>] [nonce]
# -- read session message history across bounded cursor pages. The API returns
# newest messages first with cursor.next pointing at older pages. Prints
# {messages, message_count, pages_read, history_capped}; fails when any page is
# unreadable rather than returning a silently truncated history.
opencode_session_messages_collect_json() {
  local sid="$1" prompt_start="${2:-0}" nonce="${3:-}"
  local limit="${BOSS_OPENCODE_MESSAGES_LIMIT:-200}"
  local max_pages="${BOSS_OPENCODE_MESSAGES_MAX_PAGES:-20}"
  case "$prompt_start" in ''|*[!0-9]*) prompt_start=0 ;; esac
  case "$limit" in ''|*[!0-9]*|0) limit=200 ;; esac
  [ "$limit" -le 200 ] || limit=200
  case "$max_pages" in ''|*[!0-9]*|0) max_pages=20 ;; esac
  local page=0 cursor="" path encoded raw page_json page_data next_cursor page_file
  local messages='[]' pages_read=0 capped=false stop=0
  while [ "$page" -lt "$max_pages" ]; do
    if [ -z "$cursor" ]; then
      path="/api/session/$sid/message?limit=$limit&order=desc"
    else
      encoded="$(printf '%s' "$cursor" | jq -sRr '@uri' 2>/dev/null || printf '%s' "$cursor")"
      path="/api/session/$sid/message?limit=$limit&cursor=$encoded"
    fi
    raw="$(opencode_api_get_raw_json "$path")" || return 1
    page_json="$(printf '%s' "$raw" | jq -ce '
      if type == "array" then {data: ., cursor: null}
      elif type == "object" and (.data | type) == "array" then
        {data: .data, cursor: (if (.cursor | type) == "object" then .cursor else null end)}
      elif type == "object" and (.result | type) == "array" then {data: .result, cursor: null}
      elif type == "object" and (.result | type) == "object" and (.result.data | type) == "array" then
        {data: .result.data, cursor: (if (.result.cursor | type) == "object" then .result.cursor else null end)}
      else error("invalid message list")
      end' 2>/dev/null)" || return 1
    page_data="$(printf '%s' "$page_json" | jq -c '.data')" || return 1
    page_file="$(mktemp "${TMPDIR:-/tmp}/boss-oc-page.XXXXXX" 2>/dev/null || mktemp)" || return 1
    printf '%s' "$page_data" >"$page_file" || { rm -f "$page_file"; return 1; }
    messages="$(printf '%s' "$messages" | jq -ce --slurpfile page "$page_file" '
      reduce ((. + $page[0])[]) as $m ({seen: {}, out: []};
        ($m | if type == "object" then (.id // null) else null end) as $id
        | if ($m | type) != "object" or $id == null or ($id | tostring) == "" then
            .out += [$m]
          elif (.seen[($id | tostring)] // false) then .
          else .seen[($id | tostring)] = true | .out += [$m]
          end)
      | .out' 2>/dev/null)" || { rm -f "$page_file"; return 1; }
    rm -f "$page_file"
    page=$((page + 1))
    pages_read=$page
    next_cursor="$(printf '%s' "$page_json" | jq -r '
      if (.cursor | type) == "object" then
        (.cursor.next // "" | if type == "string" then . else "" end)
      else "" end' 2>/dev/null || true)"
    if [ -n "$next_cursor" ] && [ "$page" -lt "$max_pages" ] &&
       { [ "$prompt_start" -gt 0 ] || [ -n "$nonce" ]; }; then
      if printf '%s' "$messages" | jq -e --argjson start "$prompt_start" --arg nonce "$nonce" '
        def ms: ((.time.created // .time.updated // .created // 0) | tonumber? // 0);
        def txt: (((.text // "") | tostring) + " " + ([.content[]? | select(type == "object" and .type == "text") | (.text // "")] | join(" ")));
        any(.[]?; type == "object"
          and ((($nonce != "") and .type == "user" and ((txt) | contains($nonce)))
               or (($start > 0) and ((ms) > 0) and ((ms) <= $start))))' >/dev/null 2>&1; then
        stop=1
      fi
    fi
    if [ -z "$next_cursor" ] || [ "$stop" -eq 1 ]; then
      break
    fi
    cursor="$next_cursor"
    if [ "$page" -ge "$max_pages" ]; then
      capped=true
      break
    fi
  done
  printf '%s' "$messages" | jq -ce --argjson pages "$pages_read" --argjson capped "$capped" '
    {messages: ., message_count: length, pages_read: $pages, history_capped: $capped}' 2>/dev/null
}

# opencode_session_messages_json <session-id> [<prompt-start-ms>] [nonce] --
# the session event/message transcript from the local OpenCode API, including
# idle markers. Keeps the historical array return shape for callers/stubs.
opencode_session_messages_json() {
  local sid="$1" collected
  collected="$(opencode_session_messages_collect_json "$sid" "${2:-0}" "${3:-}")" || return 1
  printf '%s' "$collected" | jq -ce 'if (.messages | type) == "array" then .messages else error("invalid message list") end' 2>/dev/null || return 1
}

# opencode_session_running_jobs_json <session-id> -- running background jobs
# owned by the session, or failure when the job list is unreadable.
opencode_session_running_jobs_json() {
  local sid="$1" out
  out="$(opencode_api_get_json "/api/experimental/job?sessionID=$sid&status=running")" || return 1
  printf '%s' "$out" | jq -ce '
    if type == "array" then .
    elif type == "object" and ((.jobs // null) | type) == "array" then .jobs
    else error("invalid job list") end
    | map(select(type == "object"))
    | map(select((.status // "running") == "running"))' 2>/dev/null
}

# opencode_session_running_job_count <session-id> -- print the running job
# count or fail when the job list is unreadable.
opencode_session_running_job_count() {
  local jobs count
  jobs="$(opencode_session_running_jobs_json "$1")" || return 1
  count="$(printf '%s' "$jobs" | jq -r 'length' 2>/dev/null)" || return 1
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$count"
}

# opencode_session_turn_evidence_json <session-id> <prompt-start-ms> [nonce] --
# infer prompt delivery and the first/next idle marker from the session log.
opencode_session_turn_evidence_json() {
  local sid="$1" prompt_start="${2:-0}" nonce="${3:-}" collected
  case "$prompt_start" in ''|*[!0-9]*) prompt_start=0 ;; esac
  collected="$(opencode_session_messages_collect_json "$sid" "$prompt_start" "$nonce")" || return 1
  opencode_evidence_from_collected "$collected" "$prompt_start" "$nonce"
}

# opencode_evidence_from_collected <collected-json> <prompt-start-ms> [nonce]
opencode_evidence_from_collected() {
  local collected="$1" prompt_start="${2:-0}" nonce="${3:-}"
  case "$prompt_start" in ''|*[!0-9]*) prompt_start=0 ;; esac
  printf '%s' "$collected" | jq -ce --argjson start "$prompt_start" --arg nonce "$nonce" '
    def ms: ((.time.created // .time.updated // .created // 0) | tonumber? // 0);
    def txt: (((.text // "") | tostring) + " " + ([.content[]? | select(type == "object" and .type == "text") | (.text // "")] | join(" ")));
    (.messages | map(select(type == "object"))) as $m
    | (.message_count // ($m | length)) as $count
    | (.pages_read // 0) as $pages
    | (.history_capped // false) as $capped
    | ([ $m[] | select(.type == "user")
         | {id: (.id // null), t: (ms), tag: (($nonce != "") and ((txt) | contains($nonce)))}
         | select(.tag or (.t >= $start))
       ] | sort_by(.t) | last) as $delivery
    | (if $delivery == null then
        {delivered: false, delivered_at: null, delivered_id: null, delivered_by: null,
         idle_at: null, idle_id: null, idle_outcome: null}
      else
        ([ $m[] | select(.type == "idle")
           | {id: (.id // null), t: (ms), outcome: (.outcome // null)}
           | select(.t >= $delivery.t)
         ] | sort_by(.t) | last) as $idle
        | {delivered: true, delivered_at: $delivery.t, delivered_id: $delivery.id,
           delivered_by: (if $delivery.tag then "tag" else "time" end),
           idle_at: ($idle.t // null), idle_id: ($idle.id // null),
           idle_outcome: ($idle.outcome // null)}
      end)
    + {message_count: $count, pages_read: $pages, history_capped: $capped}' 2>/dev/null
}


opencode_settle_diagnostic_make() {
  local reason="$1" sid="$2" active="${3:-}" jobs="${4:-}" delivered="${5:-}" delivered_at="${6:-}" idle_at="${7:-}" busy="${8:-}" idle="${9:-}" detail="${10:-}"
  local delivered_by="${11:-}" idle_outcome="${12:-}" outcome="${13:-}" message_count="${14:-}" pages_read="${15:-}" history_capped="${16:-}" elapsed_ms="${17:-}" fallback="${18:-}" prompt_start_ms="${19:-}" settled="${20:-}"
  jq -nc --arg reason "$reason" --arg sid "$sid" --arg active "$active" --arg jobs "$jobs" \
    --arg delivered "$delivered" --arg delivered_at "$delivered_at" --arg idle_at "$idle_at" \
    --arg busy "$busy" --arg idle "$idle" --arg detail "$detail" \
    --arg delivered_by "$delivered_by" --arg idle_outcome "$idle_outcome" --arg outcome "$outcome" \
    --arg message_count "$message_count" --arg pages_read "$pages_read" --arg history_capped "$history_capped" \
    --arg elapsed_ms "$elapsed_ms" --arg fallback "$fallback" --arg prompt_start_ms "$prompt_start_ms" --arg settled "$settled" '
    def val:
      if . == "" or . == "null" then null
      elif . == "true" then true
      elif . == "false" then false
      else (tonumber? // .) end;
    def sval:
      if . == "" or . == "null" then null else . end;
    {reason: $reason, session_id: (if $sid == "" then null else $sid end),
     active: ($active | val), running_jobs: ($jobs | val),
     delivered: ($delivered | val), delivered_at: ($delivered_at | val),
     delivered_by: ($delivered_by | sval), fallback: ($fallback | val),
     idle_at: ($idle_at | val), idle_outcome: ($idle_outcome | sval),
     outcome: ($outcome | sval), busy: ($busy | val), idle: ($idle | val),
     message_count: ($message_count | val), pages_read: ($pages_read | val),
     history_capped: ($history_capped | val), elapsed_ms: ($elapsed_ms | val),
     prompt_start_ms: ($prompt_start_ms | val), settled: ($settled | val)}
    + (if $detail != "" then {detail: $detail} else {} end)' 2>/dev/null ||
    printf '{"reason":"%s","session_id":"%s"}\n' "$reason" "$sid"
}

opencode_settle_diagnostic_journal_line() {
  local diag="${1:-}"
  [ -n "$diag" ] || return 0
  printf '%s' "$diag" | jq -r '
    def v: if . == null then "?" else tostring end;
    "OpenCode worker settle evidence: reason=\(.reason // "unknown") active=\(.active | v) jobs=\(.running_jobs | v) delivered=\(.delivered | v)" +
    (if .delivered_by != null then " delivered_by=\(.delivered_by)" else "" end) +
    (if .fallback != null then " fallback=\(.fallback)" else "" end) +
    " delivered_at=\(.delivered_at | v) idle_at=\(.idle_at | v) busy=\(.busy | v) idle=\(.idle | v)" +
    (if .outcome != null then " outcome=\(.outcome)" else "" end) +
    (if .idle_outcome != null then " idle_outcome=\(.idle_outcome)" else "" end) +
    (if .message_count != null then " messages=\(.message_count)" else "" end) +
    (if .pages_read != null then " pages=\(.pages_read)" else "" end) +
    (if .history_capped != null then " history_capped=\(.history_capped)" else "" end) +
    (if .elapsed_ms != null then " elapsed_ms=\(.elapsed_ms)" else "" end) +
    (if .settled != null then " settled=\(.settled)" else "" end)
  ' 2>/dev/null || true
}

opencode_settle_diagnostic_record() {
  local project="$1" diag="${2:-${BOSS_OPENCODE_SETTLE_DIAGNOSTIC:-}}" state_file
  [ -n "$project" ] || return 0
  state_file="$(state_file_for "$project")"
  [ -f "$state_file" ] || return 0
  printf '%s' "$diag" | jq -e 'type == "object"' >/dev/null 2>&1 || return 0
  state_update "$project" '.settle_diagnostic = $d | .updated_at = $at' \
    --argjson d "$diag" --arg at "$(now_iso)" 2>/dev/null || true
}

opencode_settle_diagnostic_clear() {
  local project="$1" state_file current
  [ -n "$project" ] || return 0
  state_file="$(state_file_for "$project")"
  [ -f "$state_file" ] || return 0
  current="$(state_read_json "$project" | jq -r 'if .settle_diagnostic == null then "null" else "present" end' 2>/dev/null || printf null)"
  [ "$current" = "present" ] || return 0
  state_update "$project" '.settle_diagnostic = null | .updated_at = $at' --arg at "$(now_iso)" 2>/dev/null || true
}

# opencode_settle_finish_success <project> -- record the settled evidence path
# in the journal. The delivery path clears the live wait diagnostic; the
# terminal-session fallback stores the settled evidence in settle_diagnostic.
opencode_settle_finish_success() {
  local project="$1" diag="${BOSS_OPENCODE_SETTLE_DIAGNOSTIC:-}" path="${BOSS_OPENCODE_SETTLE_PATH:-delivered}" line
  if [ "$path" = "terminal-session" ]; then
    opencode_settle_diagnostic_record "$project" "$diag"
  else
    opencode_settle_diagnostic_clear "$project"
  fi
  if [ -n "$project" ] && [ -d "$project/.boss" ] && [ -n "$diag" ]; then
    line="$(opencode_settle_diagnostic_journal_line "$diag")"
    [ -n "$line" ] && journal_append "$project" "$line"
  fi
}

# wait_opencode_idle_boundary <session-id> [<timeout-ms>] -- wait until an
# OpenCode session is idle and owns no running background job before a new
# Boss prompt is delivered. Returns 0 idle, 1 timeout, 2 unreadable evidence.
wait_opencode_idle_boundary() {
  local sid="$1" timeout="${2:-$(worker_minutes_ms "${3:-}" leftover_job_grace)}" cwd="${3:-}" target="${4:-}"
  local deadline first_deadline detail busy=null idle=null active_rc=2 job_count=null seen=0 diag cleared=0
  case "$timeout" in ''|*[!0-9]*) timeout=300000 ;; esac
  deadline=$(( $(now_ms) + timeout ))
  first_deadline=$(( $(now_ms) + 2000 ))
  while :; do
    detail="$(opencode_session_detail_json "$sid")"
    if printf '%s' "$detail" | jq -e --arg sid "$sid" '.id == $sid' >/dev/null 2>&1; then
      seen=1
      busy="$(printf '%s' "$detail" | jq -r '.time.busy // 0' 2>/dev/null || printf 0)"
      idle="$(printf '%s' "$detail" | jq -r '.time.idle // 0' 2>/dev/null || printf 0)"
      case "$busy" in ''|*[!0-9]*) busy=0 ;; esac
      case "$idle" in ''|*[!0-9]*) idle=0 ;; esac
      opencode_session_is_active "$sid"; active_rc=$?
      if [ "$active_rc" -eq 2 ]; then
        diag="$(opencode_settle_diagnostic_make "unreadable_active" "$sid" "null" "null" "null" "null" "null" "$busy" "$idle")"
        BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$diag"
        return 2
      fi
      if ! job_count="$(opencode_session_running_job_count "$sid")"; then
        diag="$(opencode_settle_diagnostic_make "unreadable_jobs" "$sid" "null" "null" "null" "null" "null" "$busy" "$idle")"
        BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$diag"
        return 2
      fi
      if [ "$active_rc" -eq 1 ] && [ "$job_count" -eq 0 ] && { [ "$busy" -eq 0 ] || [ "$idle" -ge "$busy" ]; }; then
        return 0
      fi
      diag="$(opencode_settle_diagnostic_make "preprompt_busy" "$sid" "$([ "$active_rc" -eq 0 ] && printf true || printf false)" "$job_count" "null" "null" "null" "$busy" "$idle")"
      BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$diag"
    elif [ "$(now_ms)" -ge "$first_deadline" ]; then
      diag="$(opencode_settle_diagnostic_make "session_unreadable" "$sid")"
      BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$diag"
      return 2
    fi
    if [ "$(now_ms)" -ge "$deadline" ] && [ "$cleared" -eq 0 ] && [ -n "$cwd" ] && [ -n "$target" ] &&
       [ "${job_count:-null}" != "null" ] && [ "${job_count:-0}" -gt 0 ] 2>/dev/null; then
      # A finished worker left a job behind that blocks the next prompt: end
      # what provably belongs to it, then give the session a moment.
      cleared=1
      if opencode_leftover_jobs_clear "$cwd" "$sid" "blocks the next prompt" ||
         worker_leftovers_clear "$cwd" "$target" "blocks the next prompt"; then
        deadline=$(( $(now_ms) + 15000 ))
      fi
    fi
    if [ "$(now_ms)" -ge "$deadline" ]; then
      if [ "$seen" -eq 0 ]; then
        diag="$(opencode_settle_diagnostic_make "session_unreadable" "$sid")"
        BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$diag"
        return 2
      fi
      diag="$(opencode_settle_diagnostic_make "preprompt_timeout" "$sid" \
        "$([ "$active_rc" -eq 0 ] && printf true || printf false)" "$job_count" "null" "null" "null" "$busy" "$idle")"
      BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$diag"
      log "warning: OpenCode session $sid did not become idle before prompting within ${timeout}ms"
      return 1
    fi
    sleep 0.5 2>/dev/null || sleep 1
  done
}

# opencode_session_advanced_since <dir> <session-id-or-empty> <since-ms> --
# true when the session timing or the project's latest session list shows
# activity at/after <since-ms>. Used only during prompt-delivery grace.
opencode_session_advanced_since() {
  local dir="$1" sid="$2" since="${3:-0}" detail busy idle list dir_real
  case "$since" in ''|*[!0-9]*) since=0 ;; esac
  if [ -n "$sid" ]; then
    detail="$(opencode_session_detail_json "$sid")"
    if printf '%s' "$detail" | jq -e --arg sid "$sid" '.id == $sid' >/dev/null 2>&1; then
      busy="$(printf '%s' "$detail" | jq -r '.time.busy // 0' 2>/dev/null || printf 0)"
      idle="$(printf '%s' "$detail" | jq -r '.time.idle // 0' 2>/dev/null || printf 0)"
      case "$busy" in ''|*[!0-9]*) busy=0 ;; esac
      case "$idle" in ''|*[!0-9]*) idle=0 ;; esac
      if [ "$busy" -ge "$since" ] || [ "$idle" -ge "$since" ]; then
        return 0
      fi
    fi
  fi
  [ -n "$dir" ] || return 1
  list="$(opencode_session_list_json "$dir")" || return 1
  dir_real="$(canonical_path "$dir" 2>/dev/null || printf '%s' "$dir")"
  printf '%s' "$list" | jq -e --arg dir "$dir" --arg real "$dir_real" \
    --arg sid "$sid" --argjson since "$since" '
    any(.[]?;
      type == "object"
      and ((.id // "") != "")
      and (((.directory // "") == $dir) or ((.directory // "") == $real))
      and (
        if $sid == "" then
          (((.updated // .created // 0) | tonumber? // 0) >= $since)
        else
          .id == $sid and (
            (((.updated // .created // 0) | tonumber? // 0) >= $since)
            or (((.created // 0) | tonumber? // 0) >= $since)
          )
        end
      )) ' >/dev/null 2>&1
}

# opencode_worker_backfill <project> <key> <worker-json> <cwd> <since-ms>
# [<timeout-ms>] -- resolve and persist an OpenCode session id for a worker
# when it is missing. Prints the (possibly updated) worker JSON and returns 0
# when a session id is known, 1 when the CLI is available but unresolved, or 2
# when the CLI/server is unavailable. The worker JSON is printed in all cases.
opencode_worker_backfill() {
  local project="$1" key="$2" worker="$3" cwd="$4" since="${5:-0}" timeout_ms="${6:-$BOSS_OPENCODE_SESSION_WAIT_MS}"
  local sid rc=0 before=null started
  sid="$(worker_opencode_session_id "$worker")"
  if [ -z "$sid" ]; then
    # The prompt may have found and recorded it after the caller read the worker.
    sid="$(state_read_json "$project" | jq -r --arg k "$key" --argjson w "$worker" '
      .workers[$k] | select(type == "object" and .kind == "opencode" and .pane_id == $w.pane_id and .agent == $w.agent
        and .started_ms == $w.started_ms) | .session_id // empty' 2>/dev/null || true)"
    [ -z "$sid" ] || worker="$(jq -c --arg sid "$sid" '.session_id = $sid | .session_source = "opencode"' <<<"$worker")"
  fi
  if [ -z "$sid" ]; then
    # The start time of the worker is the stronger evidence: its session was
    # created after it.
    started="$(jq -r '.started_ms // empty' <<<"$worker" 2>/dev/null || true)"
    case "$started" in ''|*[!0-9]*) ;; *) since="$started"; before='[]' ;; esac
    sid="$(opencode_resolve_session_id "$cwd" "$since" "$before" "$timeout_ms")" || rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$sid" ]; then
      worker="$(printf '%s' "$worker" | jq -c --arg sid "$sid" '.session_id = $sid | .session_source = "opencode"')"
      state_update_worker_session "$project" "$key" "$sid" "opencode"
    fi
  fi
  printf '%s\n' "$worker"
  if [ -n "$sid" ]; then
    return 0
  fi
  return "$rc"
}

# opencode_late_session_id <project> <agent> <cwd> -- a loaded machine lists a
# new session long after its worker looks ready. Look again right before the
# prompt, because a pinned runner without a session stops the change.
opencode_late_session_id() {
  local project="$1" agent="$2" cwd="$3" entry key worker
  entry="$(state_read_json "$project" | jq -c --arg a "$agent" \
    '[(.workers // {}) | to_entries[] | select(.value.agent? == $a)][0] // empty' 2>/dev/null || true)"
  [ -n "$entry" ] || return 0
  key="$(jq -r '.key' <<<"$entry")"
  worker="$(jq -c '.value' <<<"$entry")"
  worker="$(opencode_worker_backfill "$project" "$key" "$worker" "$cwd" 0 "$BOSS_OPENCODE_LATE_SESSION_WAIT_MS" 2>/dev/null || true)"
  worker_opencode_session_id "$worker"
}

# worker_start_failure_extra <herdr-output> <kind> <runner> <pane> <tab> --
# evidence of a failed start: Herdr error, visible output and a known dialog.
# Read before the tab is closed.
worker_start_failure_extra() {
  local text dialog
  text="$(exec 8>&-; herdr pane read "$4" --source visible --lines 15 2>/dev/null || true)"
  dialog="$(claude_start_dialog_json "$text" 2>/dev/null || true)"
  [ -n "$dialog" ] || dialog='{}'
  herdr_error_extra "$1" | jq -c --arg kind "$2" --arg runner "$3" --arg pane "$4" --arg tab "$5" \
    --arg tail "$(printf '%s' "$text" | grep -v '^[[:space:]]*$' | tail -n 15)" --argjson d "$dialog" \
    '. + {kind: $kind, runner: $runner, pane_id: $pane, tab_id: $tab, pane_tail: $tail} + $d'
}

# agent_name_elsewhere <agent> <cwd> -- Herdr agent names count for the whole
# machine. When an agent in another directory holds the name, print a name of
# its own for this directory; fail when the holder is ours or unknown.
agent_name_elsewhere() {
  local agent="$1" cwd="$2" holder own suffix
  holder="$(exec 8>&-; herdr agent get "$agent" 2>/dev/null | jq -r '.result.agent.cwd // empty' 2>/dev/null || true)"
  [ -n "$holder" ] || return 1
  holder="$(cd "$holder" 2>/dev/null && pwd -P || printf '%s' "$holder")"
  own="$(cd "$cwd" 2>/dev/null && pwd -P || printf '%s' "$cwd")"
  case "$holder/" in "$own"/*) return 1 ;; esac
  suffix="$(sha1_hex "$own:$agent" | cut -c1-6)"
  printf '%s-%s\n' "$(printf '%s' "$agent" | cut -c1-25 | sed -e 's/[-_]*$//')" "$suffix"
}

# start_worker_tab_once <project> <role> <runner-json> <label> <agent> <cwd>
# -- one native Herdr tab create/start/readiness attempt.
start_worker_tab_once() {
  local project="$1" role="$2" runner="$3" label="$4" agent="$5" cwd="$6"
  local kind runner_name model effort ws pane tab created env_line out rc code deadline started=0 msg extra
  local opencode_before="[]" opencode_session="" opencode_started_ms="" other_name=""
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  runner_name="$(printf '%s' "$runner" | jq -r '.name // empty')"
  model="$(printf '%s' "$runner" | jq -r '.model // empty')"
  effort="$(printf '%s' "$runner" | jq -r '.effort // empty')"
  [ -n "$kind" ] || die_json "invalid_runner_kind" "runner '$runner_name' has no native kind"
  if [ "$kind" = "opencode" ]; then
    opencode_before="$(opencode_session_ids_json_for_dir "$cwd")"
    opencode_started_ms="$(now_ms)"
  fi
  ws="$(ensure_workspace "$(project_home "$project")" "$(basename "$(project_home "$project")")")"
  local -a env_args=()
  while IFS= read -r env_line; do
    [ -n "$env_line" ] && env_args+=(--env "$env_line")
  done < <(runner_env_of "$runner")
  if [ "${#env_args[@]}" -gt 0 ]; then
    created="$(herdr_json tab create --workspace "$ws" --cwd "$cwd" --label "$label" --no-focus "${env_args[@]}")" || exit 1
  else
    created="$(herdr_json tab create --workspace "$ws" --cwd "$cwd" --label "$label" --no-focus)" || exit 1
  fi
  pane="$(printf '%s' "$created" | jq -r '.root_pane.pane_id // empty')"
  tab="$(printf '%s' "$created" | jq -r '.tab.tab_id // .root_pane.tab_id // empty')"
  [ -n "$pane" ] && [ -n "$tab" ] || die_json "tab_create_failed" "herdr tab create returned no pane/tab for $cwd"

  local -a agent_args=()
  while IFS= read -r out; do
    [ -n "$out" ] && agent_args+=("$out")
  done < <(runner_tab_args "$role" "$runner")

  deadline=$(( $(now_ms) + BOSS_AGENT_BUSY_RETRY_MS ))
  while :; do
    if [ "${#agent_args[@]}" -gt 0 ]; then
      out="$(exec 8>&-; herdr agent start "$agent" --kind "$kind" --pane "$pane" --timeout "$BOSS_AGENT_START_TIMEOUT_MS" -- "${agent_args[@]}" 2>&1)"
    else
      out="$(exec 8>&-; herdr agent start "$agent" --kind "$kind" --pane "$pane" --timeout "$BOSS_AGENT_START_TIMEOUT_MS" 2>&1)"
    fi
    rc=$?
    if [ "$rc" -eq 0 ]; then
      started=1
      break
    fi
    code="$(printf '%s' "$out" | jq -r '.error.code // ""' 2>/dev/null || true)"
    if [ "$code" = "agent_name_taken" ] && [ -z "$other_name" ] && other_name="$(agent_name_elsewhere "$agent" "$cwd")"; then
      log "agent name $agent is used in another directory; starting as $other_name"
      agent="$other_name"
      continue
    fi
    [ "$code" = "agent_pane_busy" ] || break
    [ "$(now_ms)" -lt "$deadline" ] || break
    log "agent start for $agent hit a busy pane; retrying"
    sleep 0.2 2>/dev/null || sleep 1
  done
  if [ "$started" -ne 1 ]; then
    extra="$(worker_start_failure_extra "$out" "$kind" "$runner_name" "$pane" "$tab")"
    herdr tab close "$tab" 8>&- >/dev/null 2>&1 || true
    code="$(printf '%s' "$out" | jq -r '.error.code // ""' 2>/dev/null || true)"
    msg="agent '$agent' failed to start: ${code:-exit_status}"
    die_json "agent_not_ready" "$msg$(jq -r '.remedy // empty | "; " + .' <<<"$extra") (pane $pane, tab $tab closed)" "$extra"
  fi

  # A fresh Codex can rest in "done" instead of "idle"; both take a prompt.
  if ! out="$(exec 8>&-; herdr agent wait "$agent" --until idle --until "done" --timeout "$BOSS_AGENT_TUI_TIMEOUT_MS" 2>&1)"; then
    extra="$(worker_start_failure_extra "$out" "$kind" "$runner_name" "$pane" "$tab")"
    herdr tab close "$tab" 8>&- >/dev/null 2>&1 || true
    die_json "agent_not_ready" "agent '$agent' not ready before prompting$(jq -r '.remedy // empty | "; " + .' <<<"$extra") (pane $pane)" "$extra"
  fi

  if [ "$kind" = "opencode" ]; then
    opencode_session="$(opencode_resolve_session_id "$cwd" "$opencode_started_ms" "$opencode_before" "$BOSS_OPENCODE_SESSION_WAIT_MS" || true)"
  fi

  jq -nc --arg workspace_id "$ws" --arg pane_id "$pane" --arg tab_id "$tab" \
    --arg agent "$agent" --arg role "$role" --arg kind "$kind" \
    --arg runner "$runner_name" --arg model "$model" --arg effort "$effort" \
    --arg sid "$opencode_session" --arg started_ms "${opencode_started_ms:-$(now_ms)}" \
    --arg src "$([ -n "$opencode_session" ] && printf opencode || true)" \
    '{workspace_id: $workspace_id, pane_id: $pane_id, tab_id: $tab_id,
      agent: $agent, role: $role, kind: $kind, runner: $runner,
      model: (if $model == "" then null else $model end),
      effort: (if $effort == "" then null else $effort end),
      session_id: (if $sid == "" then null else $sid end),
      session_source: (if $src == "" then null else $src end),
      started_ms: ($started_ms | tonumber? // null)}'
}

# start_worker_tab <project> <role> <runner-json> <label> <agent> <cwd> --
# bounded retry around a failed transient tab start/readiness attempt. Every
# failed attempt closes its tab inside start_worker_tab_once; no prompt is sent
# until a tab is ready. The final named error is propagated unchanged.
start_worker_tab() {
  local project="$1" role="$2" runner="$3" label="$4" agent="$5" cwd="$6"
  local retries="${BOSS_WORKER_START_RETRIES:-2}" delay_ms="${BOSS_WORKER_START_RETRY_MS:-1000}"
  local attempt=1 out err err_file rc code
  case "$retries" in ''|*[!0-9]*) retries=2 ;; esac
  case "$delay_ms" in ''|*[!0-9]*) delay_ms=1000 ;; esac
  while :; do
    err_file="$(mktemp "${TMPDIR:-/tmp}/boss-worker-start.XXXXXX" 2>/dev/null || mktemp)" || err_file="/dev/null"
    out="$(start_worker_tab_once "$project" "$role" "$runner" "$label" "$agent" "$cwd" 2>"$err_file")"
    rc=$?
    if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
      rm -f "$err_file" 2>/dev/null || true
      printf '%s\n' "$out"
      return 0
    fi
    err="$(cat "$err_file" 2>/dev/null || true)"
    rm -f "$err_file" 2>/dev/null || true
    code="$(printf '%s' "$err" | jq -r '.error // empty' 2>/dev/null || true)"
    if [ "$code" != "agent_not_ready" ] || [ "$attempt" -gt "$retries" ]; then
      [ -n "$err" ] && printf '%s\n' "$err" >&2
      return 1
    fi
    log "worker start for $agent failed (attempt $attempt/$((retries + 1))); retrying in ${delay_ms}ms"
    sleep_ms "$delay_ms"
    attempt=$((attempt + 1))
  done
}

agent_state_of() {
  local pane="$1" out
  out="$(exec 8>&-; herdr agent get "$pane" 2>/dev/null || true)"
  printf '%s' "$out" | jq -r '.result.agent.agent_status // empty' 2>/dev/null || true
}

agent_session_of() {
  local pane="$1" out
  out="$(exec 8>&-; herdr agent get "$pane" 2>/dev/null || true)"
  printf '%s' "$out" | jq -r '.result.agent.agent_session.value // .result.agent.agent_session.id // empty' 2>/dev/null || true
}

tab_is_live() {
  local tab="$1"
  [ -n "$tab" ] || return 1
  herdr tab get "$tab" 8>&- >/dev/null 2>&1
}

close_tab() {
  local tab="$1"
  [ -n "$tab" ] && [ "$tab" != "null" ] || return 0
  herdr tab close "$tab" 8>&- >/dev/null 2>&1 || true
}

pane_has_paste_placeholder() {
  local target="$1" pane visible
  pane="$(exec 8>&-; herdr agent get "$target" 2>/dev/null | jq -r '.result.agent.pane_id // empty' 2>/dev/null || true)"
  [ -n "$pane" ] || pane="$target"
  visible="$(exec 8>&-; herdr pane read "$pane" --source visible --lines 40 2>/dev/null || true)"
  printf '%s' "$visible" | grep -q '\[Pasted text'
}

pane_visible_contains() {
  local target="$1" needle="$2" pane visible
  [ -n "$needle" ] || return 1
  pane="$(exec 8>&-; herdr agent get "$target" 2>/dev/null | jq -r '.result.agent.pane_id // empty' 2>/dev/null || true)"
  [ -n "$pane" ] || pane="$target"
  visible="$(exec 8>&-; herdr pane read "$pane" --source visible --lines 60 2>/dev/null || true)"
  printf '%s' "$visible" | grep -Fq -- "$needle"
}

pane_visible_tail() {
  local target="$1" lines="${2:-20}" pane visible
  pane="$(exec 8>&-; herdr agent get "$target" 2>/dev/null | jq -r '.result.agent.pane_id // empty' 2>/dev/null || true)"
  [ -n "$pane" ] || pane="$target"
  visible="$(exec 8>&-; herdr pane read "$pane" --source visible --lines "$lines" 2>/dev/null || true)"
  printf '%s' "$visible" | tail -n "$lines" | head -c 2000
}

# codex_prompt_model_drift <project> <role> <runner-json> <started-at>
# <session-id> <target> <delivery-code> -- on a stalled/timed-out Codex
# prompt, compare the bound session model with the declared runner model.
# Prints a diagnostic JSON object, records prompt_failure state and returns 0
# only when the model drifted; otherwise returns 1 without changing state.
codex_prompt_model_drift() {
  local project="$1" role="$2" runner="$3" started_at="$4" session_id="$5" target="$6" code="$7"
  local declared result status tail
  [ -n "$project" ] && [ -n "$role" ] && [ -n "$runner" ] || return 1
  declared="$(printf '%s' "$runner" | jq -r '.model // empty' 2>/dev/null || true)"
  [ -n "$declared" ] || return 1
  [ -n "$session_id" ] || session_id="$(agent_session_of "$target")"
  result="$(verify_worker_model "$project" "$role" "$runner" "$started_at" "$session_id" 2>/dev/null || true)"
  status="$(printf '%s' "$result" | jq -r '.status // empty' 2>/dev/null || true)"
  [ "$status" = "mismatch" ] || return 1
  tail="$(pane_visible_tail "$target" 20)"
  if [ -f "$(state_file_for "$project")" ]; then
    state_update "$project" '
      .prompt_failure = {
        kind: "codex_model_drift",
        role: $role,
        delivery_error: $code,
        pane_tail: $tail,
        at: $at
      }
      | .updated_at = $at
    ' --arg role "$role" --arg code "$code" --arg tail "$tail" --arg at "$(now_iso)" 8>&- || true
  fi
  jq -nc --arg declared "$declared" --argjson model "$(printf '%s' "$result" | jq -c '.')" \
    --arg code "$code" --arg tail "$tail" \
    '{declared: $declared, actual: ($model.model // null), model: $model,
      delivery_error: $code, pane_tail: $tail}'
}

opencode_pin_failure_reply() {
  local agent="$1" sid="$2" pin_json="$3" project="$4" role="$5"
  local pin_err model_json extra pin_declared pin_actual pin_effort pin_effort_actual
  pin_err="$(printf '%s' "$pin_json" | jq -ce '.' 2>/dev/null || printf '{}')"
  if [ -n "$project" ]; then
    model_json="$(state_read_json "$project" | jq -c '.model // {}' 2>/dev/null || printf '{}')"
  else
    model_json='{}'
  fi
  extra="$(jq -nc --argjson pin "$pin_err" --argjson m "$model_json" --arg sid "$sid" --arg role "$role" '
    {model: $m, model_pin: $pin,
     session_id: (if $sid == "" then null else $sid end), role: $role}')"
  pin_declared="$(printf '%s' "$pin_err" | jq -r '.declared // empty' 2>/dev/null || true)"
  pin_actual="$(printf '%s' "$pin_err" | jq -r '.actual // empty' 2>/dev/null || true)"
  pin_effort="$(printf '%s' "$pin_err" | jq -r '.effort_declared // empty' 2>/dev/null || true)"
  pin_effort_actual="$(printf '%s' "$pin_err" | jq -r '.effort_actual // empty' 2>/dev/null || true)"
  log "OpenCode session ${sid:-unknown} model pin failed before prompting $agent (declared model ${pin_declared:-?} effort ${pin_effort:-?}, actual model ${pin_actual:-unverifiable} effort ${pin_effort_actual:-unverifiable})"
  prompt_error_json "model_mismatch" "OpenCode session ${sid:-unknown} model pin could not be verified or restored for $agent (declared model ${pin_declared:-?}, effort ${pin_effort:-?}; actual model ${pin_actual:-unverifiable}, effort ${pin_effort_actual:-unverifiable})" "$extra"
}

send_prompt() {
  local agent="$1" text="$2" kind="${3:-}" cwd="${4:-}" sid="${5:-}" prompt_start="${6:-}"
  local codex_runner="${7:-}" codex_project="${8:-}" codex_role="${9:-}"
  local codex_session_id="${10:-}" codex_started_at="${11:-}"
  local out rc code deadline wait_s now remaining rpc_timeout state
  local nonce send_text grace_deadline extra drift_json pre_rc=0 diag
  BOSS_LAST_PROMPT_SENT_MS=""
  TURN_SEND_RUNNER="$codex_runner"; TURN_SEND_ROLE="$codex_role"
  TURN_SEND_SESSION="$codex_session_id"; TURN_SEND_STARTED="$codex_started_at"
  nonce="boss-$(sha1_hex "$(now_ms)-$$-${RANDOM:-0}-$text" | cut -c1-16)"
  BOSS_LAST_PROMPT_NONCE="$nonce"
  send_text="$text

Delivery tag (ignore): $nonce"
  deadline=$(( $(now_ms) + BOSS_AGENT_PROMPT_TIMEOUT_MS ))
  case "$BOSS_AGENT_PROMPT_RETRY_S" in ''|*[!0-9]*) wait_s=2 ;; *) wait_s="$BOSS_AGENT_PROMPT_RETRY_S" ;; esac
  # OpenCode mini accepts the prompt immediately but keeps Herdr's agent
  # status at idle while the turn runs. Confirm the session is idle, verify
  # and restore the declared model pin through the OpenCode API, then deliver
  # through the API prompt endpoint so the TUI submit cannot switch the model
  # back to its local default selection.
  if [ "$kind" = "opencode" ]; then
    local pin_project pin_rc=0 pin_json prompt_body prompt_out prompt_rc prompt_id
    local oc_role="${codex_role:-apply}"
    pin_project="${codex_project:-$cwd}"
    if [ -z "$sid" ] && [ -n "$(jq -r '.model // empty' <<<"${codex_runner:-null}" 2>/dev/null || true)" ]; then
      sid="$(opencode_late_session_id "$pin_project" "$agent" "$cwd")"
    fi
    if [ -n "$sid" ]; then
      wait_opencode_idle_boundary "$sid" "${BOSS_OPENCODE_PREPROMPT_TIMEOUT_MS:-$(worker_minutes_ms "$cwd" leftover_job_grace)}" "$cwd" "$agent" || pre_rc=$?
      if [ "$pre_rc" -ne 0 ]; then
        diag="${BOSS_OPENCODE_SETTLE_DIAGNOSTIC:-}"
        opencode_settle_diagnostic_record "$cwd" "$diag"
        if [ "$pre_rc" -eq 1 ]; then
          log "OpenCode session $sid did not become idle before prompting"
          prompt_error_json "worker_settle_timeout" "OpenCode session $sid did not become idle before sending prompt to $agent" "$diag"
          return 8
        fi
        log "OpenCode session $sid settle evidence unreadable before prompting"
        prompt_error_json "worker_settle_unavailable" "OpenCode session $sid could not be read before sending prompt to $agent" "$diag"
        return 2
      fi
      opencode_settle_diagnostic_clear "$cwd"
      pin_json="$(opencode_prepare_prompt "$pin_project" "$oc_role" "$codex_runner" "$sid" 2>/dev/null)" || pin_rc=$?
      if [ "$pin_rc" -ne 0 ]; then
        opencode_pin_failure_reply "$agent" "$sid" "$pin_json" "$pin_project" "$oc_role"
        return 4
      fi
      BOSS_LAST_PROMPT_SENT_MS="$(now_ms)"
      prompt_id="msg_${nonce}"
      prompt_body="$(jq -nc --arg text "$send_text" --arg id "$prompt_id" \
        '{id: $id, text: $text, delivery: "queue", resume: true}')"
      prompt_out="$(exec 8>&-; BOSS_OPENCODE_PROMPT_AGENT="$agent" run_with_deadline 30 opencode api post "/api/session/$sid/prompt" -d "$prompt_body" 2>&1)"
      prompt_rc=$?
      if [ "$prompt_rc" -eq 0 ]; then
        return 0
      fi
      out="$prompt_out"
      rc=$prompt_rc
    else
      # A pinned runner fails closed when no bound session id is available.
      # Only unpinned runners may fall back to the TUI prompt path.
      pin_json="$(opencode_prepare_prompt "$pin_project" "$oc_role" "$codex_runner" "" 2>/dev/null)" || pin_rc=$?
      if [ "$pin_rc" -ne 0 ]; then
        opencode_pin_failure_reply "$agent" "" "$pin_json" "$pin_project" "$oc_role"
        return 4
      fi
      BOSS_LAST_PROMPT_SENT_MS="$(now_ms)"
      out="$(exec 8>&-; herdr agent prompt "$agent" "$send_text" 2>&1)"
      rc=$?
      if [ "$rc" -eq 0 ]; then
        return 0
      fi
    fi
    code="$(printf '%s' "$out" | jq -r '.error.code // "unknown"' 2>/dev/null || true)"
    case "$code" in
      timeout|agent_prompt_stalled)
        grace_deadline=$(( $(now_ms) + BOSS_AGENT_PROMPT_GRACE_MS ))
        while [ "$(now_ms)" -lt "$grace_deadline" ]; do
          sleep 0.2 2>/dev/null || sleep 1
          if pane_visible_contains "$agent" "$nonce"; then
            log "OpenCode prompt reported $code but its delivery tag is visible; treating it as accepted"
            return 0
          fi
          if opencode_session_advanced_since "$cwd" "$sid" "${prompt_start:-0}"; then
            log "OpenCode prompt reported $code but the session turn advanced; treating it as accepted"
            return 0
          fi
        done
        prompt_error_json "prompt_failed" "sending prompt to $agent failed: $code" \
          "$(herdr_error_extra "$out")"
        return 1
        ;;
      *)
        prompt_error_json "prompt_failed" "sending prompt to $agent failed: $code" \
          "$(herdr_error_extra "$out")"
        return 1
        ;;
    esac
  fi
  while :; do
    now="$(now_ms)"
    remaining=$(( deadline - now ))
    [ "$remaining" -gt 0 ] || break
    rpc_timeout="$remaining"
    [ "$rpc_timeout" -le 30000 ] || rpc_timeout=30000
    out="$(exec 8>&-; herdr agent prompt "$agent" "$send_text" --wait --until working --timeout "$rpc_timeout" 2>&1)"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      return 0
    fi
    code="$(printf '%s' "$out" | jq -r '.error.code // "unknown"' 2>/dev/null || true)"
    case "$code" in
      agent_blocked)
        now="$(now_ms)"
        remaining=$(( deadline - now ))
        [ "$remaining" -gt 0 ] || break
        [ "$wait_s" -gt 0 ] || wait_s=1
        [ $(( wait_s * 1000 )) -le "$remaining" ] || wait_s=$(( remaining / 1000 ))
        log "prompt was rejected before input ($code); retrying in ${wait_s}s"
        [ "$wait_s" -gt 0 ] && sleep "$wait_s"
        wait_s=$(( wait_s * 2 ))
        [ "$wait_s" -gt 15 ] && wait_s=15
        ;;
      timeout|agent_prompt_stalled)
        if pane_has_paste_placeholder "$agent"; then
          local enter_try=0 enter_state=""
          log "prompt reported $code with a paste placeholder visible; sending Enter"
          while [ "$enter_try" -lt 3 ]; do
            enter_try=$((enter_try + 1))
            herdr agent send-keys "$agent" enter 8>&- >/dev/null 2>&1 || true
            sleep 0.3 2>/dev/null || sleep 1
            enter_state="$(agent_state_of "$agent")"
            case "$enter_state" in
              working|blocked|done)
                log "paste placeholder accepted after Enter; agent state=$enter_state"
                return 0
                ;;
            esac
            if ! pane_has_paste_placeholder "$agent"; then
              return 0
            fi
          done
        fi
        state="$(agent_state_of "$agent")"
        case "$state" in
          working|blocked|done)
            log "prompt reported $code but the agent is now '$state'; treating it as accepted"
            return 0
            ;;
        esac
        # A stalled waiter can be a status-reporting lag: the prompt may have
        # reached the worker and be running, or its delivery tag may already be
        # visible. Watch briefly before declaring delivery failed.
        grace_deadline=$(( $(now_ms) + BOSS_AGENT_PROMPT_GRACE_MS ))
        while [ "$(now_ms)" -lt "$grace_deadline" ]; do
          sleep 0.3 2>/dev/null || sleep 1
          state="$(agent_state_of "$agent")"
          case "$state" in
            working|blocked|done)
              log "prompt reported $code but the agent became '$state'; treating it as accepted"
              return 0
              ;;
          esac
          if pane_visible_contains "$agent" "$nonce"; then
            log "prompt reported $code but its delivery tag is visible; treating it as accepted"
            return 0
          fi
        done
        if [ "$kind" = "codex" ] && [ -n "$codex_runner" ] && [ -n "$codex_project" ]; then
          if drift_json="$(codex_prompt_model_drift "$codex_project" "$codex_role" "$codex_runner" "$codex_started_at" "$codex_session_id" "$agent" "$code")"; then
            extra="$(herdr_error_extra "$out" | jq -c --argjson d "$drift_json" '. + {model_drift: $d}')"
            prompt_error_json "model_mismatch" "Codex model changed while sending prompt to $agent: $code" "$extra"
            return 4
          fi
        fi
        prompt_error_json "prompt_failed" "sending prompt to $agent failed: $code" \
          "$(herdr_error_extra "$out")"
        return 1
        ;;
      *)
        prompt_error_json "prompt_failed" "sending prompt to $agent failed: $code" \
          "$(herdr_error_extra "$out")"
        return 1
        ;;
    esac
  done
  prompt_error_json "prompt_failed" "prompt did not take effect for $agent within $(( BOSS_AGENT_PROMPT_TIMEOUT_MS / 1000 ))s"
  return 1
}

# codex_session_settle_json <session-id> [<since-ms>] -- bounded read-only
# Codex rollout evidence for a worker turn.
codex_session_settle_json() {
  local sid="${1:-}" since="${2:-0}" py out
  case "$since" in ''|*[!0-9]*) since=0 ;; esac
  if py="$(boss_model_py 2>/dev/null)"; then :; else
    jq -nc --arg sid "$sid" '
      {status:"unreadable", source:"codex_session", readable:false,
       session_id:(if $sid == "" then null else $sid end), path:null,
       last_activity_ms:null, last_record_type:null, last_payload_type:null,
       turn_complete:false, turn_complete_ms:null, records:0,
       message:"boss_model.py is missing"}'
    return 0
  fi
  out="$(python3 "$py" session-settle --session-id "$sid" --since-ms "$since" 2>/dev/null || true)"
  if printf '%s' "$out" | jq -e 'type == "object" and (.readable | type) == "boolean"' >/dev/null 2>&1; then
    printf '%s\n' "$out"
  else
    jq -nc --arg sid "$sid" '
      {status:"unreadable", source:"codex_session", readable:false,
       session_id:(if $sid == "" then null else $sid end), path:null,
       last_activity_ms:null, last_record_type:null, last_payload_type:null,
       turn_complete:false, turn_complete_ms:null, records:0,
       message:"the Codex session reader failed"}'
  fi
}

# project_turn_activity_json <project> <change> [<since-ms>] -- bounded file
# activity evidence scoped to the active change's artifacts and worker-dirty
# files at or after the turn start. Never fails the caller: errors yield an
# unreadable object.
project_turn_activity_json() {
  local project="$1" change="${2:-}" since="${3:-0}" out
  case "$since" in ''|*[!0-9]*) since=0 ;; esac
  if [ -z "$project" ] || [ ! -d "$project" ]; then
    printf '{"ok":false,"readable":false,"artifact_count":0,"artifact_latest_ms":null,"artifact_mtimes":[],"changed_count":0,"changed_latest_ms":null,"changed_paths":[],"last_activity_ms":null,"error":"project directory unavailable"}\n'
    return 0
  fi
  out="$(python3 - "$project" "$change" "$since" <<'PY' 2>/dev/null || true
import json, os, subprocess, sys
project, change, since_arg = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    since_ms = int(since_arg)
except ValueError:
    since_ms = 0
artifacts = []
artifact_dir = os.path.join(project, "openspec", "changes", change) if change else ""
if artifact_dir and os.path.isdir(artifact_dir):
    seen = 0
    for dirpath, dirnames, filenames in os.walk(artifact_dir):
        dirnames.sort()
        for name in sorted(filenames):
            if seen >= 500:
                break
            path = os.path.join(dirpath, name)
            try:
                mtime_ms = int(os.stat(path).st_mtime * 1000)
            except OSError:
                continue
            rel = os.path.relpath(path, project).replace(os.sep, "/")
            artifacts.append({"path": rel, "mtime_ms": mtime_ms})
            seen += 1
        if seen >= 500:
            break
artifacts.sort(key=lambda item: (-item["mtime_ms"], item["path"]))
changed = []
try:
    proc = subprocess.run(
        ["git", "-C", project, "status", "--porcelain", "-z", "--untracked-files=all"],
        capture_output=True,
    )
    if proc.returncode == 0:
        parts = proc.stdout.decode("utf-8", "surrogateescape").split("\0")
        paths = []
        i = 0
        while i < len(parts):
            entry = parts[i]
            i += 1
            if not entry:
                continue
            code = entry[:2]
            path = entry[3:]
            if code[:1] in ("R", "C") or code[1:2] in ("R", "C"):
                if i < len(parts):
                    i += 1
            paths.append(path)
        for path in sorted(set(paths)):
            if (path.startswith(".boss/") or path == ".boss" or path.startswith("reviews/")
                    or path.startswith("openspec/")
                    or path in ("boss.toml", ".gitignore")):
                continue
            full = os.path.join(project, path)
            try:
                mtime_ms = int(os.stat(full).st_mtime * 1000)
            except OSError:
                continue
            if since_ms > 0 and mtime_ms < since_ms:
                continue
            changed.append({"path": path, "mtime_ms": mtime_ms})
except Exception:
    changed = []
changed.sort(key=lambda item: (-item["mtime_ms"], item["path"]))
artifact_latest = max((item["mtime_ms"] for item in artifacts), default=None)
changed_latest = max((item["mtime_ms"] for item in changed), default=None)
values = [v for v in (artifact_latest, changed_latest) if v is not None]
last_activity = max(values) if values else None
out = {
    "ok": True,
    "readable": bool(artifacts or changed),
    "artifact_count": len(artifacts),
    "artifact_latest_ms": artifact_latest,
    "artifact_mtimes": artifacts[:50],
    "changed_count": len(changed),
    "changed_latest_ms": changed_latest,
    "changed_paths": changed[:50],
    "last_activity_ms": last_activity,
}
print(json.dumps(out, separators=(",", ":")))
PY
)"
  if ! printf '%s' "$out" | jq -e 'type == "object" and (.ok | type) == "boolean"' >/dev/null 2>&1; then
    printf '{"ok":false,"readable":false,"artifact_count":0,"artifact_latest_ms":null,"artifact_mtimes":[],"changed_count":0,"changed_latest_ms":null,"changed_paths":[],"last_activity_ms":null,"error":"project activity helper failed"}\n'
  else
    printf '%s\n' "$out"
  fi
}

# guard_plan_artifacts <project> <change> -- bounded artifact guard after the
# explore plan worker settles. Polls worker/session/file activity while required
# artifacts are incomplete, advances when artifacts become ready, pauses with
# artifacts_missing only once the worker is quiet, and returns a timeout when
# activity continues until the bounded deadline. Prints a guard evidence JSON
# object. Returns 0 ready, 1 timeout, 2 quiet with artifacts missing.
guard_plan_artifacts() {
  local project="$1" change="$2"
  local timeout="$BOSS_ARTIFACT_GUARD_TIMEOUT_MS"
  local poll_ms="$BOSS_ARTIFACT_GUARD_POLL_MS"
  local quiet_ms="$BOSS_CODEX_SETTLE_QUIET_MS" effective_quiet
  case "$timeout" in ''|*[!0-9]*|0) timeout=180000 ;; esac
  case "$poll_ms" in ''|*[!0-9]*|0) poll_ms=500 ;; esac
  case "$quiet_ms" in ''|*[!0-9]*) quiet_ms=15000 ;; esac
  local state worker kind agent pane_id target session_id prompt_start
  local started_at start_ms deadline now activity_mark
  local artifacts_json project_json session_json extend_candidate
  local herdr_state="" session_readable=false session_last="" turn_complete=false
  local project_readable=false project_last="" artifact_latest="" changed_latest=""
  local last_activity=0 quiet_since="" quiet_for=0 active=false complete=false
  local outcome="" rc=0 elapsed_ms extended_ms guard_json summary
  state="$(state_read_json "$project")"
  worker="$(printf '%s' "$state" | jq -c '.workers.plan // .plan_worker // {}' 2>/dev/null || printf '{}')"
  kind="$(printf '%s' "$worker" | jq -r '.kind // empty' 2>/dev/null || true)"
  agent="$(printf '%s' "$worker" | jq -r '.agent // empty' 2>/dev/null || true)"
  pane_id="$(printf '%s' "$worker" | jq -r '.pane_id // empty' 2>/dev/null || true)"
  session_id="$(printf '%s' "$worker" | jq -r '.session_id // empty' 2>/dev/null || true)"
  target="${agent:-$pane_id}"
  prompt_start="$(printf '%s' "$state" | jq -r '
    [ (.settle_diagnostic.prompt_start_ms // 0),
      (.workers.plan.started_ms // 0),
      (.plan_worker.started_ms // 0) ]
    | map(if type == "number" then . elif type == "string" then (tonumber? // 0) else 0 end)
    | max // 0' 2>/dev/null || printf 0)"
  case "$prompt_start" in ''|*[!0-9]*) prompt_start=0 ;; esac
  effective_quiet="$quiet_ms"
  started_at="$(now_iso)"
  start_ms="$(now_ms)"
  deadline=$(( start_ms + timeout ))
  activity_mark="$start_ms"
  project_json='{"ok":false,"readable":false,"artifact_count":0,"artifact_latest_ms":null,"artifact_mtimes":[],"changed_count":0,"changed_latest_ms":null,"changed_paths":[],"last_activity_ms":null}'
  while :; do
    now="$(now_ms)"
    artifacts_json="$(artifacts_ready_json "$project" "$change")"
    if printf '%s' "$artifacts_json" | jq -e '.ready == true' >/dev/null 2>&1; then
      outcome="artifacts_ready"
      rc=0
      break
    fi
    herdr_state=""
    if [ -n "$target" ]; then herdr_state="$(agent_state_of "$target")"; fi
    session_readable=false
    session_last=""
    turn_complete=false
    if [ "$kind" = "codex" ]; then
      if [ -z "$session_id" ] && [ -n "$target" ]; then
        session_id="$(agent_session_of "$target" 2>/dev/null || true)"
      fi
      session_json="$(codex_session_settle_json "$session_id" "$prompt_start")"
      session_readable="$(printf '%s' "$session_json" | jq -r '.readable // false' 2>/dev/null || printf false)"
      session_last="$(printf '%s' "$session_json" | jq -r '.last_activity_ms // empty' 2>/dev/null || true)"
      turn_complete="$(printf '%s' "$session_json" | jq -r '.turn_complete // false' 2>/dev/null || printf false)"
    fi
    project_json="$(project_turn_activity_json "$project" "$change" "$prompt_start")"
    project_readable="$(printf '%s' "$project_json" | jq -r '.readable // false' 2>/dev/null || printf false)"
    project_last="$(printf '%s' "$project_json" | jq -r '.last_activity_ms // empty' 2>/dev/null || true)"
    artifact_latest="$(printf '%s' "$project_json" | jq -r '.artifact_latest_ms // empty' 2>/dev/null || true)"
    changed_latest="$(printf '%s' "$project_json" | jq -r '.changed_latest_ms // empty' 2>/dev/null || true)"
    last_activity=0
    if [ "$session_readable" = "true" ]; then
      case "$session_last" in ''|*[!0-9]*) ;; *) last_activity="$session_last" ;; esac
      if [ "$last_activity" -gt "$now" ]; then last_activity="$now"; fi
    fi
    if [ "$project_readable" = "true" ]; then
      case "$project_last" in ''|*[!0-9]*) ;; *) if [ "$project_last" -gt "$last_activity" ]; then last_activity="$project_last"; fi ;; esac
      if [ "$last_activity" -gt "$now" ]; then last_activity="$now"; fi
    fi
    complete=false
    if [ "$herdr_state" = "working" ]; then
      active=true
      quiet_since="$now"
      quiet_for=0
      # Herdr "working" alone is no progress: only new session or file
      # activity extends the deadline (there is no cap while it keeps coming).
      if [ "$last_activity" -gt "$activity_mark" ]; then
        activity_mark="$last_activity"
        extend_candidate=$(( now + timeout ))
        if [ "$extend_candidate" -gt "$deadline" ]; then deadline="$extend_candidate"; fi
      fi
    else
      active=false
      quiet_since="$start_ms"
      if [ "$last_activity" -gt "$quiet_since" ]; then quiet_since="$last_activity"; fi
      quiet_for=$(( now - quiet_since ))
      if [ "$quiet_for" -lt 0 ]; then quiet_for=0; fi
      if [ "$last_activity" -gt "$activity_mark" ]; then
        activity_mark="$last_activity"
        extend_candidate=$(( now + timeout ))
        if [ "$extend_candidate" -gt "$deadline" ]; then deadline="$extend_candidate"; fi
      fi
      if [ "$kind" = "codex" ] && [ "$session_readable" = "true" ] && [ "$turn_complete" = "true" ]; then
        complete=true
      fi
    fi
    if [ "$kind" = "codex" ]; then
      # A Codex rollout can be quiet for a long time between tool calls or
      # late artifact writes, so the Codex guard waits through its bounded
      # stabilization window and only distinguishes quiet vs stuck at the
      # deadline.
      if [ "$now" -ge "$deadline" ]; then
        if [ "$active" != "true" ] && { [ "$complete" = "true" ] || [ "$quiet_for" -ge "$effective_quiet" ]; }; then
          outcome="artifacts_missing"
          rc=2
        else
          outcome="standstill"
          rc=1
        fi
        break
      fi
    else
      if [ "$active" != "true" ] && [ "$quiet_for" -ge "$effective_quiet" ]; then
        outcome="artifacts_missing"
        rc=2
        break
      fi
      if [ "$now" -ge "$deadline" ]; then
        outcome="standstill"
        rc=1
        break
      fi
    fi
    sleep_ms "$poll_ms"
  done
  artifacts_json="$(artifacts_ready_json "$project" "$change")"
  project_json="$(project_turn_activity_json "$project" "$change" "$prompt_start")"
  elapsed_ms=$(( $(now_ms) - start_ms ))
  extended_ms=$(( deadline - (start_ms + timeout) ))
  if [ "$extended_ms" -lt 0 ]; then extended_ms=0; fi
  guard_json="$(jq -nc \
    --arg outcome "$outcome" --arg change "$change" \
    --arg started_at "$started_at" --arg at "$(now_iso)" \
    --argjson elapsed "$elapsed_ms" --argjson timeout "$timeout" \
    --argjson extended "$extended_ms" \
    --argjson quiet_window "$effective_quiet" \
    --argjson artifacts "$artifacts_json" --argjson p "$project_json" \
    --arg kind "$kind" --arg agent "$agent" --arg pane "$pane_id" \
    --arg sid "$session_id" --arg hs "$herdr_state" \
    --arg sr "$session_readable" --arg sl "$session_last" \
    --arg tc "$turn_complete" --arg pr "$project_readable" \
    --arg pl "$project_last" --arg al "$artifact_latest" \
    --arg cl "$changed_latest" --arg la "$last_activity" \
    --arg qf "$quiet_for" --arg active "$active" \
    --arg ps "$prompt_start" '
    def val:
      if . == "" or . == "null" then null
      elif . == "true" then true
      elif . == "false" then false
      else (tonumber? // .) end;
    {outcome: $outcome, change: $change, started_at: $started_at, at: $at,
     elapsed_ms: $elapsed, timeout_ms: $timeout,
     extended_ms: $extended, quiet_window_ms: $quiet_window,
     artifacts: $artifacts,
     artifact_mtimes: (($p.artifact_mtimes // []) | .[0:50]),
     artifact_latest_ms: ($p.artifact_latest_ms // null),
     changed_paths: (($p.changed_paths // []) | map(.path) | .[0:50]),
     changed_latest_ms: ($p.changed_latest_ms // null),
     worker: {
       kind: (if $kind == "" then null else $kind end),
       agent: (if $agent == "" then null else $agent end),
       pane_id: (if $pane == "" then null else $pane end),
       session_id: (if $sid == "" then null else $sid end),
       herdr_state: (if $hs == "" then null else $hs end),
       session_readable: ($sr | val),
       session_last_activity_at: ($sl | val),
       turn_complete: ($tc | val),
       project_readable: ($pr | val),
       project_last_activity_at: ($pl | val),
       artifact_latest_ms: ($al | val),
       changed_latest_ms: ($cl | val),
       last_activity_at: ($la | val),
       quiet_for_ms: ($qf | val),
       active: ($active | val),
       prompt_start_ms: ($ps | val)
     }}' 2>/dev/null)" || guard_json="{}"
  if [ -f "$(state_file_for "$project")" ]; then
    state_update "$project" '.artifact_guard = $g | .updated_at = $at' \
      --argjson g "$guard_json" --arg at "$(now_iso)" 2>/dev/null || true
  fi
  if [ -d "$project/.boss" ]; then
    summary="$(printf '%s' "$guard_json" | jq -r '
      "artifact guard for \(.change): outcome=\(.outcome) elapsed_ms=\(.elapsed_ms) quiet_for_ms=\(.worker.quiet_for_ms // 0) active=\(.worker.active // false) session_readable=\(.worker.session_readable // false) turn_complete=\(.worker.turn_complete // false) artifacts_ready=\(.artifacts.ready // false) artifact_mtimes=" + (((.artifact_mtimes // []) | map("\(.path)@\(.mtime_ms // 0)") | join(",")))' 2>/dev/null || true)"
    [ -n "$summary" ] && journal_append "$project" "$summary"
  fi
  printf '%s\n' "$guard_json"
  return "$rc"
}

turn_int() {
  case "$1" in ''|*[!0-9]*) printf '%s' "${2:-0}" ;; *) printf '%s' "$1" ;; esac
}

# turn_tree_fingerprint <project> -- a fingerprint of HEAD and of the dirty
# working tree (code files, not the change artifacts); it differs before and
# after a turn exactly when the turn changed code.
turn_tree_fingerprint() {
  sha1_hex "$(git -C "$1" rev-parse HEAD 2>/dev/null || printf none) $(worker_dirty_snapshot_json "$1")"
}

# worker_turn_rc_map <wait-rc> -- the return code of the worker functions that
# stand for the outcome of the wait: 2 unreadable, 3 standstill, 5 limit, 6
# dialog, 7 crashed (4 is a model mismatch).
worker_turn_rc_map() {
  case "$1" in
    2) printf 2 ;; 5) printf 5 ;; 6) printf 6 ;; 7) printf 7 ;; *) printf 3 ;;
  esac
}

# worker_turn_rc_die <wait-rc> <what> -- a one-shot command whose worker turn
# did not finish names the outcome as an error.
worker_turn_rc_die() {
  local rc="$1" what="$2"
  case "$rc" in
    2) die_json "worker_settle_unavailable" "$what could not be bound to a readable worker record; the turn may still be running" "$BOSS_TURN_DETAIL" ;;
    9) die_json "stopped" "$what was not started: a stop was requested while it waited for a worker slot" ;;
    5) die_json "limit_reached" "$what stopped because its usage limit was reached" \
         "$(jq -nc --argjson l "${BOSS_TURN_LIMIT_JSON:-null}" '{limit: $l}')" ;;
    6) die_json "dialog_open" "$what shows a dialog that needs input" "$BOSS_TURN_DETAIL" ;;
    7) die_json "crashed" "$what ended without finishing" "$BOSS_TURN_DETAIL" ;;
    *) die_json "standstill" "$what made no progress for the configured standstill time. The worker is kept and its work is not touched (see boss status); wait for it, prompt it again in its pane, or stop the change with boss stop" "$BOSS_TURN_DETAIL" ;;
  esac
}

# process_is_live <pid> -- running; a process that only awaits reaping is gone.
process_is_live() {
  kill -0 "$1" 2>/dev/null || return 1
  [ "$(ps -o stat= -p "$1" 2>/dev/null | cut -c1)" != "Z" ]
}

# worker_leftovers_clear <project> <target> <why> -- end the processes of a
# worker that block the next step, but only those that provably belong to it:
# they descend from its pane or were recorded as its children during the turn,
# and their working directory is inside the project. TERM first, KILL after a
# short wait. Anything else that blocks is only reported to the chat session.
# Returns 0 when something was ended.
worker_leftovers_clear() {
  local project="$1" target="$2" why="${3:-blocks the next step}"
  local roots rows recorded also req split own foreign pid cmd secs ended=0 wait_ms n i alive
  roots="$(turn_pane_roots "$target" 2>/dev/null || true)"
  recorded="$(state_read_json "$project" 2>/dev/null | jq -c '.worker_turn.children // []' 2>/dev/null || printf '[]')"
  also="$(printf '%s' "$recorded" | jq -r 'map(tostring) | join(",")' 2>/dev/null || true)"
  [ -n "$roots" ] || [ -n "$also" ] || return 1
  rows="$(turn_ps_table | python3 "$(boss_turn_py)" tree --roots "$roots" --also "$also" --cwd 2>/dev/null || true)"
  [ -n "$rows" ] || return 1
  req="$(jq -nc --argjson r "$(printf '%s' "$rows" | jq -c '.rows')" --arg roots "${roots:-}" --argjson rec "$recorded" --arg p "$project" \
    '{rows: $r, roots: ($roots | split(",") | map(tonumber? // empty)), recorded: $rec, project: $p}')"
  split="$(python3 "$(boss_turn_py)" own-processes <<<"$req" 2>/dev/null || true)"
  [ -n "$split" ] || return 1
  own="$(printf '%s' "$split" | jq -c '.own')"
  foreign="$(printf '%s' "$split" | jq -c '.foreign')"
  n="$(printf '%s' "$own" | jq 'length')"
  wait_ms="$(turn_int "${BOSS_LEFTOVER_TERM_WAIT_MS:-}" 3000)"
  i=0
  while [ "$i" -lt "$n" ]; do
    pid="$(printf '%s' "$own" | jq -r ".[$i].pid")"
    cmd="$(printf '%s' "$own" | jq -r ".[$i].command" | cut -c1-200)"
    secs="$(printf '%s' "$own" | jq -r ".[$i].etime_s // 0 | floor")"
    kill -TERM "$pid" 2>/dev/null || true
    alive=1
    local waited=0
    while [ "$waited" -lt "$wait_ms" ]; do
      process_is_live "$pid" || { alive=0; break; }
      sleep_ms 200; waited=$((waited + 200))
    done
    if [ "$alive" -eq 1 ] && process_is_live "$pid"; then
      kill -KILL "$pid" 2>/dev/null || true
      journal_append "$project" "ended leftover process $pid of the worker with KILL after TERM was ignored (it ran $((secs / 60)) min): $cmd"
    else
      journal_append "$project" "ended leftover process $pid of the worker with TERM (it ran $((secs / 60)) min): $cmd"
    fi
    state_update "$project" '.leftovers_ended = ((.leftovers_ended // []) + [{pid: $pid, command: $cmd, duration_s: $secs, why: $why, at: $at}])' \
      --argjson pid "$pid" --arg cmd "$cmd" --argjson secs "${secs:-0}" --arg why "$why" --arg at "$(now_iso)" 2>/dev/null || true
    ended=1
    i=$((i + 1))
  done
  if [ "$ended" -eq 0 ] && [ "$(printf '%s' "$foreign" | jq 'length')" -gt 0 ]; then
    chat_message_add "$project" standstill "" \
      "A process blocks the next worker step ($why) but it cannot be assigned to the worker, so it was not ended: $(printf '%s' "$foreign" | jq -r '[.[:3][] | "pid \(.pid) \(.command[0:80])"] | join("; ")')" \
      "End it yourself if it is unwanted, then run: boss resume" "" "leftover:$(printf '%s' "$foreign" | jq -r '[.[].pid] | join(",")')" '{}' || true
  fi
  [ "$ended" -eq 1 ]
}

# opencode_leftover_jobs_clear <project> <session-id> <why> -- end the background
# jobs an OpenCode worker left behind. They run below the shared OpenCode
# service, not below the worker's pane, so the process tree says nothing about
# their owner. OpenCode's own job list does: every job carries its session.
# What cannot be ended is reported to the chat session. Returns 0 when
# something was ended.
opencode_leftover_jobs_clear() {
  local project="$1" sid="$2" why="${3:-blocks the next step}" jobs left id cmd secs ended=0 n i now own
  own='map(select(.sessionID == $sid and ((.id // "") | test("^[A-Za-z0-9_-]+$"))))'
  [ -n "$sid" ] || return 1
  jobs="$(opencode_session_running_jobs_json "$sid")" || return 1
  # An answer that ignores the session filter must not end foreign jobs.
  jobs="$(printf '%s' "$jobs" | jq -c --arg sid "$sid" "$own" 2>/dev/null)" || return 1
  n="$(printf '%s' "$jobs" | jq 'length')"
  [ "$n" -gt 0 ] || return 1
  now="$(now_ms)"
  i=0
  while [ "$i" -lt "$n" ]; do
    id="$(printf '%s' "$jobs" | jq -r ".[$i].id")"
    opencode_api_post_json "/api/experimental/job/$id/cancel?quiet=true" >/dev/null || true
    i=$((i + 1))
  done
  left="$jobs"
  i=0
  while [ "$i" -lt 10 ]; do
    left="$(opencode_session_running_jobs_json "$sid" 2>/dev/null | jq -ce --arg sid "$sid" "$own" 2>/dev/null)" || left="$jobs"
    [ "$(printf '%s' "$left" | jq 'length')" -gt 0 ] || break
    sleep_ms 500; i=$((i + 1))
  done
  i=0
  while [ "$i" -lt "$n" ]; do
    id="$(printf '%s' "$jobs" | jq -r ".[$i].id")"
    cmd="$(printf '%s' "$jobs" | jq -r ".[$i] | (.command // .title // \"\") | gsub(\"[\\n\\r]+\"; \" \") | .[0:200]")"
    secs="$(printf '%s' "$jobs" | jq -r --argjson now "$now" ".[$i].time.started // \$now | ((\$now - .) / 1000) | floor | if . < 0 then 0 else . end" 2>/dev/null || printf 0)"
    if ! printf '%s' "$left" | jq -e --arg id "$id" 'any(.[]; .id == $id)' >/dev/null 2>&1; then
      journal_append "$project" "ended leftover job $id of the worker session (it ran $((secs / 60)) min): $cmd"
      state_update "$project" '.leftovers_ended = ((.leftovers_ended // []) + [{job: $id, command: $cmd, duration_s: $secs, why: $why, at: $at}])' \
        --arg id "$id" --arg cmd "$cmd" --argjson secs "${secs:-0}" --arg why "$why" --arg at "$(now_iso)" 2>/dev/null || true
      ended=1
    fi
    i=$((i + 1))
  done
  if [ "$(printf '%s' "$left" | jq 'length')" -gt 0 ]; then
    chat_message_add "$project" standstill "" \
      "Background jobs of the worker session block the next worker step ($why) and could not be ended: $(printf '%s' "$left" | jq -r '[.[:3][] | (.command // .title // .id)[0:80]] | join("; ")')" \
      "End them yourself, then run: boss resume" "" "leftover-jobs:$(printf '%s' "$left" | jq -r '[.[].id] | join(",")')" '{}' || true
  fi
  [ "$ended" -eq 1 ]
}

# --- one wait loop for a worker turn ------------------------------------------
#
# wait_worker_settle waits for the end of one worker turn. There is no fixed
# maximum: the turn runs as long as one signal moves (session activity, files
# in the project, the test log, CPU time of the worker's own child processes).
# After [workers] standstill_min without any movement the chat session is told
# and decides; the worker is kept. Every wait ends with exactly one outcome
# (runtime/lib/boss_turn.py classifies it):
#
#   rc 0  finished (also `question`, which is recorded as a worker question)
#   rc 1  standstill, ended by the decision to stop the turn (or no loop runs)
#   rc 2  a source of evidence could not be read for read_failure_min
#   rc 5  limit_reached   (BOSS_TURN_LIMIT_JSON holds the message and reset)
#   rc 6  dialog_open     (BOSS_TURN_DETAIL holds the dialog text and remedy)
#   rc 7  crashed         (BOSS_TURN_DETAIL holds the reason)
BOSS_TURN_OUTCOME=""
BOSS_TURN_DETAIL='{}'
BOSS_TURN_LIMIT_JSON='null'
TURN_SEND_RUNNER="" TURN_SEND_ROLE="" TURN_SEND_SESSION="" TURN_SEND_STARTED=""
TURN_BACKOFF_MS=1000
TURN_RF_ERROR="" TURN_RF_SOURCE=""

# turn_read_fail <source> <error> -- note a failed read of one source. Sets
# TURN_BACKOFF_MS (growing). Returns 0 while the failure is young and 1 once
# the source has failed for read_failure_min without a success in between.
turn_read_fail() {
  local src="$1" now first n
  now="$(now_ms)"
  first="$(eval "printf '%s' \"\${TURN_RF_${src}_FIRST:-}\"")"
  if [ -z "$first" ]; then first="$now"; eval "TURN_RF_${src}_FIRST=$first"; fi
  n="$(eval "printf '%s' \"\${TURN_RF_${src}_N:-0}\"")"
  n=$((n + 1))
  eval "TURN_RF_${src}_N=$n"
  TURN_RF_ERROR="${2:-unreadable}"
  TURN_RF_SOURCE="$src"
  [ "$n" -le 5 ] || n=5
  TURN_BACKOFF_MS=$(( 500 * (1 << n) ))
  [ $(( now - first )) -lt "${TURN_READ_FAIL_MS:-300000}" ]
}

turn_read_ok() {
  eval "TURN_RF_${1}_FIRST=''; TURN_RF_${1}_N=0"
}

# turn_herdr_probe <target> -- sets T_STATE (Herdr status) and T_GONE (1 when
# Herdr no longer knows the agent or pane).
turn_herdr_probe() {
  local out
  out="$(exec 8>&-; herdr agent get "$1" 2>/dev/null || true)"
  T_STATE="$(printf '%s' "$out" | jq -r '.result.agent.agent_status // empty' 2>/dev/null || true)"
  T_GONE=0
  case "$(printf '%s' "$out" | jq -r '.error.code // empty' 2>/dev/null || true)" in
    *not_found*|*no_such*|*unknown_agent*|*unknown_pane*) T_GONE=1 ;;
  esac
}

# turn_pane_roots <target> -- comma separated pids that start the worker's
# process tree: the foreground processes of its pane (the harness itself).
turn_pane_roots() {
  local pane out
  pane="$(exec 8>&-; herdr agent get "$1" 2>/dev/null | jq -r '.result.agent.pane_id // empty' 2>/dev/null || true)"
  [ -n "$pane" ] || pane="$1"
  out="$(exec 8>&-; herdr pane process-info --pane "$pane" 2>/dev/null || true)"
  printf '%s' "$out" | jq -r '[.result.process_info.foreground_processes[]?.pid] | map(tostring) | join(",")' 2>/dev/null || true
}

turn_ps_table() {
  if [ -n "${BOSS_TURN_PS_FILE:-}" ] && [ -f "$BOSS_TURN_PS_FILE" ]; then
    cat "$BOSS_TURN_PS_FILE"
  else
    # -ww: without it ps cuts the command line at the width of the terminal.
    ps -axww -o pid=,ppid=,cputime=,etime=,command= 2>/dev/null || true
  fi
}

# turn_children_json <roots> [<opencode-session-id>] -- {pids, cpu_s, rows} of the
# processes below the roots. Commands of an OpenCode worker run below the shared
# OpenCode service; they are found by the session id in their environment.
# Empty when neither roots nor a session are known.
turn_children_json() {
  local roots="$1" session="${2:-}"
  [ -n "$roots$session" ] || { printf '{"pids":[],"cpu_s":0,"rows":[]}\n'; return 0; }
  turn_ps_table | python3 "$(boss_turn_py)" tree --roots "$roots" ${session:+--session "$session"} 2>/dev/null ||
    printf '{"pids":[],"cpu_s":0,"rows":[]}\n'
}

# turn_files_signal <project> <change> <since-ms> -- a signature of the file
# activity of the turn and of the size of the gate's test log.
turn_files_signal() {
  local project="$1" change="$2" since="$3" act log size=0
  [ -n "$project" ] && [ -d "$project" ] || return 0
  act="$(project_turn_activity_json "$project" "$change" "$since" 2>/dev/null | jq -r '[.last_activity_ms // 0, .changed_count // 0, .artifact_count // 0] | join(":")' 2>/dev/null || true)"
  log="$(jq -r '.log // empty' "$project/.boss/test-operation.json" 2>/dev/null || true)"
  if [ -n "$log" ] && [ -f "$log" ]; then size="$(wc -c <"$log" 2>/dev/null | tr -d ' ')"; fi
  printf 'f%s:t%s' "$act" "$size"
}

# turn_expect_json <project> -- whether the turn is expected to leave a result
# (explore: the change artifacts, apply: all tasks ticked) and whether it is.
turn_expect_json() {
  local project="$1" what change dir
  [ -n "$project" ] && [ -f "$(state_file_for "$project")" ] || { printf '{"expect_result":false}\n'; return 0; }
  what="$(state_read_json "$project" | jq -r '.worker_turn.what // empty' 2>/dev/null || true)"
  change="$(state_read_json "$project" | jq -r '.worker_turn.change // .active_change // .active.change // empty' 2>/dev/null || true)"
  dir="$project/openspec/changes/$change"
  case "$what" in
    explore)
      # The explore turn ends with questions or with the statement that nothing is open.
      printf '{"expect_result":true,"result_present":false,"accept_nothing_open":true}\n'
      ;;
    propose|recheck)
      jq -nc --argjson r "$(artifacts_ready_json "$project" "$change" | jq -c '.ready')" '{expect_result: true, result_present: $r}'
      ;;
    apply)
      if [ -f "$dir/tasks.md" ]; then
        if grep -q '^[[:space:]]*- \[ \]' "$dir/tasks.md" 2>/dev/null; then
          printf '{"expect_result":true,"result_present":false}\n'
        else
          printf '{"expect_result":true,"result_present":true}\n'
        fi
      else
        printf '{"expect_result":false}\n'
      fi
      ;;
    *) printf '{"expect_result":false}\n' ;;
  esac
}

# skill_name_for <kind> <explore|propose> -- the skill name behind the spelling.
skill_name_for() {
  local spelled
  spelled="$(engine_command "$1" "$2")" || return 1
  printf '%s\n' "${spelled#[/\$]}"
}

# skill_proof_for <kind> <session-id> <since-ms> <skill> -- verified when the
# harness record shows that the skill ran in the turn that began at <since-ms>,
# not_run when the record is readable and does not, and unverifiable when there
# is no readable record. A mention in reasoning or in the prompt is not proof.
skill_proof_for() {
  local kind="$1" sid="$2" since="${3:-0}" skill="$4" res="" msgs=""
  case "$since" in ''|*[!0-9]*) since=0 ;; esac
  since=$(( since > 2000 ? since - 2000 : 0 ))
  case "$kind" in
    claude|codex)
      res="$(python3 "$(boss_turn_py)" skills-read "$kind" "$sid" --since-ms "$since" </dev/null 2>/dev/null || true)"
      ;;
    opencode)
      if [ -n "$sid" ] && msgs="$(opencode_session_messages_json "$sid" "$since" 2>/dev/null)"; then
        res="$(python3 "$(boss_turn_py)" skills opencode --since-ms "$since" <<<"$msgs" 2>/dev/null || true)"
      fi
      ;;
  esac
  [ -n "$res" ] || { printf 'unverifiable\n'; return 0; }
  python3 "$(boss_turn_py)" skill-proof "$skill" <<<"$res" 2>/dev/null || printf 'unverifiable\n'
}

# turn_record_children <project> <pids-json> -- remember the child processes
# seen during the turn; leftovers are only ended when they are among them.
turn_record_children() {
  local project="$1" pids="$2"
  [ -f "$(state_file_for "$project")" ] || return 0
  state_update "$project" '
    .worker_turn = ((.worker_turn // {}) + {children: (((.worker_turn.children // []) + $p) | unique)})' \
    --argjson p "$pids" 2>/dev/null || true
}

# turn_progress_record <project> <json> -- current activity for boss status.
turn_progress_record() {
  [ -n "$1" ] && [ -f "$(state_file_for "$1")" ] || return 0
  state_update "$1" '.turn_progress = $p | .updated_at = $at' --argjson p "$2" --arg at "$(now_iso)" 2>/dev/null || true
}

turn_progress_clear() {
  [ -n "$1" ] && [ -f "$(state_file_for "$1")" ] || return 0
  state_update "$1" 'if .turn_progress == null then . else .turn_progress = null end' 2>/dev/null || true
}

# turn_outcome_record <project> <outcome> <derived> <detail-json> -- one journal
# line and the state record for the outcome of a turn.
turn_outcome_record() {
  local project="$1" outcome="$2" derived="$3" detail="${4:-}"
  # Not as a default in the expansion: bash 3.2 keeps the backslash of {\}.
  [ -n "$detail" ] || detail='{}'
  BOSS_TURN_OUTCOME="$outcome"
  BOSS_TURN_DETAIL="$detail"
  [ -n "$project" ] && [ -f "$(state_file_for "$project")" ] || return 0
  state_update "$project" '.last_turn = {outcome: $o, derived: ($d == "true"), at: $at, detail: $x} | .updated_at = $at' \
    --arg o "$outcome" --arg d "$derived" --arg at "$(now_iso)" --argjson x "$detail" 2>/dev/null || true
  journal_append "$project" "worker turn outcome: $outcome$([ "$derived" = "true" ] && printf ' (derived from Herdr and project evidence)')" 2>/dev/null || true
}

# question_from_turn <project> <text> -- a worker that ended its turn with a
# plain question instead of `boss ask`: record it like boss ask would, so that
# the answer flows back into the same session.
question_from_turn() {
  local project="$1" text="$2" state change record id
  [ -f "$(state_file_for "$project")" ] || return 1
  state="$(state_read_json "$project")"
  change="$(jq -r '.active_change // .active.change // empty' <<<"$state")"
  [ -n "$change" ] || return 1
  text="$(printf '%s' "$text" | tail -c 1500)"
  record="$(jq -nc --arg change "$change" --arg q "$text" --arg at "$(now_iso)" --argjson at_s "$(date +%s)" \
    --argjson worker "$(jq -c '(.worker_turn.role // "") as $r | (.workers[$r] // .worker // {}) | {pane_id, tab_id, session_id, agent}' <<<"$state")" '
    {change: $change, category: "product", question: $q, options: [], recommendation: null,
     asked_at: $at, asked_at_s: $at_s, manual: false, worker: $worker, answer: null, delivered_at: null, from_answer: true}')"
  state_update "$project" '
    ((.question_seq // 0) + 1) as $n
    | .question_seq = $n
    | ($q + {id: ("q-\($lp)\($n)-\($q.asked_at_s)"), token: ("turn-" + $at), phase: .phase,
             what: (.worker_turn.what // "apply"), role: (.worker_turn.role // "apply")}) as $new
    | .questions = ((.questions // []) + [$new])
    | .updated_at = $q.asked_at
  ' --argjson q "$record" --arg at "$(now_ms)" --arg lp "$(lane_id_part "$project")" || return 1
  id="$(state_read_json "$project" | jq -r '.questions | last | .id')"
  journal_append "$project" "worker question $id (product, from the last answer) for $change: $(one_line "$text")"
}

# turn_standstill_open <project> <change> <idle-ms> <last-progress-ms> <tail>
# -- tell the chat session; prints the request id. The worker keeps running.
turn_standstill_open() {
  local project="$1" change="$2" idle_ms="$3" last_ms="$4" tail="$5" at reason ctx req
  at="$(date -r "$((last_ms / 1000))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -d "@$((last_ms / 1000))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '%s' "$last_ms")"
  reason="because the worker made no progress for $((idle_ms / 60000)) min (last progress at $at); it keeps running"
  ctx="$(jq -nc --arg change "$change" --argjson last "$last_ms" --argjson idle "$idle_ms" --arg tail "$tail" \
    --arg phase "$(state_read_json "$project" | jq -r '.phase // empty' 2>/dev/null)" --arg evidence "${TURN_EVIDENCE_TEXT:-}" '
    {status: "standstill", change: $change, phase: $phase, last_progress_ms: $last, idle_ms: $idle, evidence: $evidence,
     cause: {worker_output: $tail, remedy: "wait: keep waiting; prompt: prompt the same session again; inspect: stop the turn and stay paused. Progress before a decision closes this request."}}')"
  req="$(operator_request_create "$project" standstill "$reason" "$ctx")" || return 1
  printf '%s' "$req" | jq -r '.id // empty'
}

# turn_request_close <project> <request-id> <resolution> -- consume a standstill
# request of this wait and mark its message handled.
turn_request_close() {
  local project="$1" id="$2" resolution="$3" ids
  state_update "$project" '
    if (.pending_request.id? // "") == $id
    then .last_request = (.pending_request + {status: $r}) | .pending_request = null | .updated_at = $at
    else . end' --arg id "$id" --arg r "$resolution" --arg at "$(now_iso)" 2>/dev/null || true
  ids="$(inbox_py inbox-list "$project" 2>/dev/null | jq -r --arg id "$id" '.[] | select(.request_id == $id) | .id' 2>/dev/null || true)"
  # shellcheck disable=SC2086  # message ids contain no spaces
  [ -z "$ids" ] || inbox_py inbox-mark "$project" handled runtime $ids >/dev/null 2>&1 || true
}

# turn_worker_tail <target> -- the last visible output of the worker.
turn_worker_tail() { pane_visible_tail "$1" 20; }

wait_worker_settle() {
  local target="$1" override="${2:-}" kind="${3:-}" sid="${4:-}"
  local prompt_start="${5:-}" cwd="${6:-}" nonce="${BOSS_LAST_PROMPT_NONCE:-}"
  local mode="herdr" start_ms now_start loop_driven=0 change="" tail
  local standstill_ms notice_ms
  local progress_last sig last_sig="" notice_sent=0 reported_id="" reported=0 reported_at=0 lasting=0 empty_json='{}'
  local ended=0 ev='{"readable":false}' T_STATE="" T_GONE=0 gone_n=0 blocked_n=0
  local files_sig="" cpu_sig="" sample_at=0 sample_ms=5000 roots="" tree children_pids
  local persist_at=0 poll_ms=500 ev_at=0 terminal_since=0
  # OpenCode probe state
  local oc_confirmed="" job_floor=0 oc_active_flag=false oc_jobs=0 oc_path="" oc_diag="" oc_msg_count="" leftover_since=0
  local oc_idle_ready=0
  # Codex probe state
  local quiet_ms="${BOSS_CODEX_SETTLE_QUIET_MS:-15000}" cx_poll="${BOSS_CODEX_SETTLE_POLL_MS:-500}"
  local cx_reason="" cx_source="herdr" cx_diag="" cx_session=""
  local cls outcome derived exp detail limit_json ans
  case "$quiet_ms" in ''|*[!0-9]*) quiet_ms=15000 ;; esac
  case "$cx_poll" in ''|*[!0-9]*|0) cx_poll=500 ;; esac
  BOSS_TURN_OUTCOME=""
  BOSS_TURN_DETAIL='{}'
  BOSS_TURN_LIMIT_JSON='null'
  BOSS_OPENCODE_SETTLE_PATH=""
  now_start="$(now_ms)"
  case "$prompt_start" in
    ''|*[!0-9]*) start_ms=$(( now_start - 5000 )) ;;
    *) start_ms="$prompt_start" ;;
  esac
  standstill_ms="$(turn_int "$override" "$(worker_minutes_ms "$cwd" standstill)")"
  notice_ms="$(worker_minutes_ms "$cwd" long_turn_notice)"
  TURN_READ_FAIL_MS="$(worker_minutes_ms "$cwd" read_failure)"
  [ -z "${BOSS_TURN_SAMPLE_MS:-}" ] || sample_ms="$(turn_int "$BOSS_TURN_SAMPLE_MS" 5000)"
  [ -z "${BOSS_TURN_POLL_MS:-}" ] || poll_ms="$(turn_int "$BOSS_TURN_POLL_MS" 500)"
  [ "$poll_ms" -gt 0 ] || poll_ms=500
  if [ -n "${BOSS_RUN_PROJECT:-}" ] && [ -n "$cwd" ] && [ -f "$(state_file_for "$cwd")" ]; then loop_driven=1; fi
  if [ -n "$cwd" ] && [ -f "$(state_file_for "$cwd")" ]; then
    change="$(state_read_json "$cwd" | jq -r '.active_change // .active.change // empty' 2>/dev/null || true)"
  fi
  turn_read_ok opencode_session; turn_read_ok opencode_active; turn_read_ok opencode_jobs; turn_read_ok opencode_messages

  # --- bind the harness record -------------------------------------------
  case "$kind" in
    codex) mode="codex" ;;
    claude) mode="claude" ;;
    opencode)
      mode="opencode"
      local seen=0 bind_deadline=$(( now_start + 2000 )) detail_json
      if [ -n "$sid" ]; then
        while [ "$(now_ms)" -lt "$bind_deadline" ]; do
          detail_json="$(opencode_session_detail_json "$sid")"
          if printf '%s' "$detail_json" | jq -e --arg sid "$sid" '.id == $sid' >/dev/null 2>&1; then seen=1; break; fi
          sleep 0.2 2>/dev/null || sleep 1
        done
      fi
      if [ "$seen" -eq 0 ]; then
        if [ -n "$cwd" ] && opencode_session_list_json "$cwd" >/dev/null 2>&1; then
          if [ -z "$sid" ]; then
            sid="$(opencode_resolve_session_id "$cwd" "$start_ms" null "$BOSS_OPENCODE_SESSION_WAIT_MS" 2>/dev/null || true)"
          fi
          if [ -z "$sid" ] || ! printf '%s' "$(opencode_session_detail_json "$sid")" | jq -e --arg sid "$sid" '.id == $sid' >/dev/null 2>&1; then
            BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$(opencode_settle_diagnostic_make "session_unreadable" "$sid" "null" "null" "null" "null" "null" "null" "null" "" "" "" "" "" "" "" "0" "false" "$start_ms" "")"
            opencode_settle_diagnostic_record "$cwd" "$BOSS_OPENCODE_SETTLE_DIAGNOSTIC"
            [ -z "$cwd" ] || [ ! -d "$cwd/.boss" ] || journal_append "$cwd" "$(opencode_settle_diagnostic_journal_line "$BOSS_OPENCODE_SETTLE_DIAGNOSTIC")"
            log "error: cannot settle OpenCode worker $target: no readable session timing record"
            turn_outcome_record "$cwd" crashed false "$(jq -nc '{reason: "session_unreadable"}')" >/dev/null
            BOSS_TURN_OUTCOME="unreadable"
            return 2
          fi
        else
          # OpenCode session listing is unavailable (stub/test runtime): the
          # Herdr state decides.
          mode="herdr"
        fi
      fi
      ;;
  esac
  if [ "$mode" != "herdr" ] || [ "$kind" = "claude" ] || [ "$kind" = "codex" ]; then
    roots="$(turn_pane_roots "$target" 2>/dev/null || true)"
  fi
  progress_last="$now_start"

  # --- the loop ---------------------------------------------------------------
  while :; do
    local now poll_fail=0 herdr_terminal=0 progress_sig_part=""
    lasting=0
    now="$(now_ms)"
    turn_herdr_probe "$target"
    if [ "$T_GONE" -eq 1 ]; then gone_n=$((gone_n + 1)); else gone_n=0; fi
    case "$T_STATE" in idle|done|"") [ "$T_GONE" -eq 1 ] || herdr_terminal=1 ;; esac
    if [ "$T_STATE" = "blocked" ]; then blocked_n=$((blocked_n + 1)); else blocked_n=0; fi

    # crashed: the pane or agent is gone
    if [ "$gone_n" -ge 3 ]; then
      tail="$(turn_worker_tail "$target")"
      turn_outcome_record "$cwd" crashed false "$(jq -nc --arg r "the worker pane or agent is gone" --arg t "$tail" '{reason: $r, worker_output: $t}')"
      return 7
    fi
    # dialog: Herdr reports a worker waiting for input
    if [ "$blocked_n" -ge 2 ]; then
      tail="$(turn_worker_tail "$target")"
      detail="$(python3 "$(boss_turn_py)" dialog <<<"$tail" 2>/dev/null || printf 'null')"
      [ "$detail" != "null" ] || detail="$(jq -nc --arg t "$tail" '{text: $t, remedy: "the worker waits for input; answer it in the worker pane"}')"
      turn_outcome_record "$cwd" dialog_open false "$detail"
      return 6
    fi

    # --- harness probes ---------------------------------------------------------
    ended=0
    case "$mode" in
      opencode)
        local detail_json busy idle oc_outcome active_rc job_count collected evidence delivered delivered_at delivered_id idle_at idle_id idle_outcome
        local message_count pages_read history_capped elapsed_ms delivered_ready fallback_ready sig_ready reason fallback_flag delivered_by evidence_delivered_by diag
        elapsed_ms=$(( now - now_start ))
        detail_json="$(opencode_session_detail_json "$sid")"
        if ! printf '%s' "$detail_json" | jq -e --arg sid "$sid" '.id == $sid' >/dev/null 2>&1; then
          poll_fail=1; TURN_RF_ERROR="session detail unreadable"
          turn_read_fail opencode_session "session detail unreadable" || lasting=1
          oc_diag="$(opencode_settle_diagnostic_make "session_unreadable" "$sid" "null" "null" "null" "null" "null" "null" "null" "" "" "" "" "" "" "" "$elapsed_ms" "false" "$start_ms" "")"
        else
          turn_read_ok opencode_session
          busy="$(printf '%s' "$detail_json" | jq -r '.time.busy // 0' 2>/dev/null || printf 0)"
          idle="$(printf '%s' "$detail_json" | jq -r '.time.idle // 0' 2>/dev/null || printf 0)"
          oc_outcome="$(printf '%s' "$detail_json" | jq -r '.outcome // empty' 2>/dev/null || true)"
          case "$busy" in ''|*[!0-9]*) busy=0 ;; esac
          case "$idle" in ''|*[!0-9]*) idle=0 ;; esac
          opencode_session_is_active "$sid"; active_rc=$?
          oc_active_flag="$([ "$active_rc" -eq 0 ] && printf true || printf false)"
          if [ "$active_rc" -eq 2 ]; then
            poll_fail=1
            turn_read_fail opencode_active "active sessions unreadable" || lasting=1
            oc_diag="$(opencode_settle_diagnostic_make "unreadable_active" "$sid" "null" "null" "null" "null" "null" "$busy" "$idle" "" "" "" "$oc_outcome" "" "" "" "$elapsed_ms" "false" "$start_ms" "")"
          elif ! job_count="$(opencode_session_running_job_count "$sid")"; then
            poll_fail=1
            turn_read_fail opencode_jobs "background jobs unreadable" || lasting=1
            oc_diag="$(opencode_settle_diagnostic_make "unreadable_jobs" "$sid" "$oc_active_flag" "null" "null" "null" "null" "$busy" "$idle" "" "" "" "$oc_outcome" "" "" "" "$elapsed_ms" "false" "$start_ms" "")"
          elif ! collected="$(opencode_session_messages_collect_json "$sid" "$start_ms" "$nonce")"; then
            poll_fail=1
            turn_read_fail opencode_messages "message history unreadable" || lasting=1
            oc_diag="$(opencode_settle_diagnostic_make "unreadable_messages" "$sid" "$oc_active_flag" "$job_count" "null" "null" "null" "$busy" "$idle" "" "" "" "$oc_outcome" "" "" "" "$elapsed_ms" "false" "$start_ms" "")"
          fi
          if [ "$poll_fail" -eq 0 ]; then
            turn_read_ok opencode_active; turn_read_ok opencode_jobs; turn_read_ok opencode_messages
            oc_jobs="$job_count"
            evidence="$(opencode_evidence_from_collected "$collected" "$start_ms" "$nonce")"
            delivered="$(printf '%s' "$evidence" | jq -r 'if .delivered == true then "true" else "false" end' 2>/dev/null || printf false)"
            delivered_at="$(printf '%s' "$evidence" | jq -r '.delivered_at // empty' 2>/dev/null || true)"
            delivered_id="$(printf '%s' "$evidence" | jq -r '.delivered_id // empty' 2>/dev/null || true)"
            evidence_delivered_by="$(printf '%s' "$evidence" | jq -r '.delivered_by // empty' 2>/dev/null || true)"
            idle_at="$(printf '%s' "$evidence" | jq -r '.idle_at // empty' 2>/dev/null || true)"
            idle_id="$(printf '%s' "$evidence" | jq -r '.idle_id // empty' 2>/dev/null || true)"
            idle_outcome="$(printf '%s' "$evidence" | jq -r '.idle_outcome // empty' 2>/dev/null || true)"
            message_count="$(printf '%s' "$evidence" | jq -r '.message_count // empty' 2>/dev/null || true)"
            pages_read="$(printf '%s' "$evidence" | jq -r '.pages_read // empty' 2>/dev/null || true)"
            history_capped="$(printf '%s' "$evidence" | jq -r 'if has("history_capped") then (.history_capped | tostring) else empty end' 2>/dev/null || true)"
            if [ "$job_count" -gt 0 ]; then job_floor="$now"; fi
            delivered_ready=0; fallback_ready=0; oc_idle_ready=0
            if [ "$active_rc" -eq 1 ]; then
              if [ "$delivered" = "true" ] && [ -n "$idle_at" ] && [ "$idle" -ge "$busy" ]; then
                oc_idle_ready=1
                if [ "$job_count" -eq 0 ] && { [ "$job_floor" -eq 0 ] || [ "$idle_at" -ge "$job_floor" ]; }; then delivered_ready=1; fi
              elif [ "$delivered" != "true" ] && [ "$job_count" -eq 0 ] && [ "$oc_outcome" = "succeeded" ] &&
                   [ "$idle" -gt 0 ] && [ "$idle" -ge "$start_ms" ] && [ "$idle" -ge "$busy" ]; then
                fallback_ready=1
              fi
            fi
            if [ "$delivered_ready" -eq 1 ]; then
              sig_ready="${delivered_id:-$delivered_at}:${idle_id:-$idle_at}:${idle_outcome}"
              delivered_by="${evidence_delivered_by:-prompt}"; fallback_flag="false"; reason="delivered"; oc_path="delivered"
            elif [ "$fallback_ready" -eq 1 ]; then
              sig_ready="terminal-session:${oc_outcome}:${busy}:${idle}:${idle_at}:${idle_outcome}"
              delivered_by="terminal-session"; fallback_flag="true"; reason="settled_fallback"; oc_path="terminal-session"
            else
              sig_ready=""
              delivered_by=""; fallback_flag="false"
              if [ "$delivered" = "true" ]; then delivered_by="${evidence_delivered_by:-prompt}"; fi
            fi
            if [ -n "$sig_ready" ] && [ "$sig_ready" = "$oc_confirmed" ]; then
              ended=1
              oc_diag="$(opencode_settle_diagnostic_make "$reason" "$sid" "$oc_active_flag" "$job_count" "$delivered" "$delivered_at" "$idle_at" "$busy" "$idle" "" "$delivered_by" "$idle_outcome" "$oc_outcome" "$message_count" "$pages_read" "$history_capped" "$elapsed_ms" "$fallback_flag" "$start_ms" "true")"
              ev="$(printf '%s' "$collected" | jq -c --argjson s "$detail_json" '{messages: .messages, session: $s}' | python3 "$(boss_turn_py)" adapt opencode --since-ms "$start_ms" 2>/dev/null || printf '{"readable":false}')"
            else
              oc_confirmed="$sig_ready"
              oc_diag="$(opencode_settle_diagnostic_make "unsettled" "$sid" "$oc_active_flag" "$job_count" "$delivered" "$delivered_at" "$idle_at" "$busy" "$idle" "" "$delivered_by" "$idle_outcome" "$oc_outcome" "$message_count" "$pages_read" "$history_capped" "$elapsed_ms" "$fallback_flag" "$start_ms" "false")"
            fi
            oc_msg_count="$message_count"
            progress_sig_part="oc:${message_count}:${oc_active_flag}:${job_count}:${idle_at}"
          fi
        fi
        # A finished turn with a leftover job: after the grace time the
        # processes that provably belong to the worker are ended.
        if [ "$poll_fail" -eq 0 ] && [ "$ended" -eq 0 ] && [ "${oc_idle_ready:-0}" -eq 1 ] && [ "${oc_jobs:-0}" -gt 0 ]; then
          [ "$leftover_since" -gt 0 ] || leftover_since="$now"
          if [ $(( now - leftover_since )) -ge "$(worker_minutes_ms "$cwd" leftover_job_grace)" ]; then
            opencode_leftover_jobs_clear "$cwd" "$sid" "blocks the end of the turn" ||
              worker_leftovers_clear "$cwd" "$target" "blocks the end of the turn" || true
            leftover_since="$now"
          fi
        else
          leftover_since=0
        fi
        ;;
      codex|claude)
        # The record is read while Herdr reports the end of a turn, and
        # periodically while it runs (limits, last answer, activity).
        if [ $(( now - ev_at )) -ge 1000 ] || { [ "$herdr_terminal" -eq 1 ] && [ $(( now - ev_at )) -ge 250 ]; }; then
          [ -n "$cx_session" ] || cx_session="$(agent_session_of "$target" 2>/dev/null || true)"
          ev="$(python3 "$(boss_turn_py)" read "$mode" "$cx_session" --since-ms "$start_ms" </dev/null 2>/dev/null || printf '{"readable":false}')"
          ev_at="$now"
        fi
        progress_sig_part="rec:$(printf '%s' "$ev" | jq -r '[.last_activity_ms // 0, .size // 0] | join(":")' 2>/dev/null || true)"
        if [ "$herdr_terminal" -eq 1 ]; then
          [ "$terminal_since" -gt 0 ] || terminal_since="$now"
        else
          terminal_since=0
        fi
        if [ "$herdr_terminal" -eq 1 ]; then
          if [ "$mode" = "claude" ]; then
            # A readable record that still shows a running turn means idle is
            # not enough; without a record Herdr decides.
            # A record that decides nothing (a thinking-only block, no stop
            # reason) waits for the next record; Herdr being idle for a stable
            # period ends the wait so that a turn can never hang on it.
            if [ "$(printf '%s' "$ev" | jq -r '.ended // false')" = "true" ]; then ended=1
            elif [ "$(printf '%s' "$ev" | jq -r '.readable // false')" != "true" ]; then ended=1
            elif [ "$(printf '%s' "$ev" | jq -r '.running // false')" != "true" ] && [ $(( now - terminal_since )) -ge "$quiet_ms" ]; then ended=1; fi
          else
            local cx_json cx_readable pj pj_readable pj_last cx_last last_activity quiet_since quiet_for
            cx_json="$(codex_session_settle_json "$cx_session" "$start_ms")"
            cx_readable="$(printf '%s' "$cx_json" | jq -r '.readable // false' 2>/dev/null || printf false)"
            pj="$(project_turn_activity_json "$cwd" "$change" "$start_ms")"
            pj_readable="$(printf '%s' "$pj" | jq -r '.readable // false' 2>/dev/null || printf false)"
            cx_last="$(printf '%s' "$cx_json" | jq -r '.last_activity_ms // empty' 2>/dev/null || true)"
            pj_last="$(printf '%s' "$pj" | jq -r '.last_activity_ms // empty' 2>/dev/null || true)"
            last_activity=0
            case "$cx_last" in ''|*[!0-9]*) ;; *) last_activity="$cx_last" ;; esac
            case "$pj_last" in ''|*[!0-9]*) ;; *) [ "$pj_last" -le "$last_activity" ] || last_activity="$pj_last" ;; esac
            [ "$last_activity" -le "$now" ] || last_activity="$now"
            quiet_since="$terminal_since"; [ "$last_activity" -le "$quiet_since" ] || quiet_since="$last_activity"
            quiet_for=$(( now - quiet_since )); [ "$quiet_for" -ge 0 ] || quiet_for=0
            if [ "$cx_readable" != "true" ] && [ "$pj_readable" != "true" ]; then cx_reason="herdr_fallback"; cx_source="herdr"; ended=1
            elif [ "$(printf '%s' "$cx_json" | jq -r '.turn_complete // false')" = "true" ]; then cx_reason="turn_complete"; ended=1
            elif [ "$quiet_for" -ge "$quiet_ms" ]; then cx_reason="quiet"; ended=1; fi
            if [ "$cx_readable" = "true" ] && [ "$pj_readable" = "true" ]; then cx_source="codex_session+project"
            elif [ "$cx_readable" = "true" ]; then cx_source="codex_session"
            elif [ "$pj_readable" = "true" ]; then cx_source="project"; fi
            cx_diag="$(jq -nc --arg reason "$cx_reason" --arg source "$cx_source" --arg sid "$cx_session" --argjson cx "$cx_json" --argjson pj "$pj" \
              --argjson qf "$quiet_for" --argjson qw "$quiet_ms" --arg hs "$T_STATE" --argjson ps "$start_ms" --argjson la "$last_activity" '
              {reason: $reason, kind: "codex", source: $source, session_id: (if $sid == "" then null else $sid end),
               session_readable: ($cx.readable // false), session_last_activity_at: ($cx.last_activity_ms // null),
               session_last_record_type: ($cx.last_record_type // null), turn_complete: ($cx.turn_complete // false),
               project_readable: ($pj.readable // false), project_last_activity_at: ($pj.last_activity_ms // null),
               artifact_latest_ms: ($pj.artifact_latest_ms // null), changed_latest_ms: ($pj.changed_latest_ms // null),
               last_activity_at: $la, quiet_for_ms: $qf, quiet_window_ms: $qw,
               herdr_state: (if $hs == "" then null else $hs end), active: false, prompt_start_ms: $ps}' 2>/dev/null || printf '{}')"
          fi
        fi
        ;;
      *)
        [ "$herdr_terminal" -eq 0 ] || ended=1
        ;;
    esac

    # --- a read that keeps failing is a stop ---------------------------------------
    if [ "$poll_fail" -eq 1 ]; then
      if [ "$lasting" -eq 1 ]; then
        BOSS_OPENCODE_SETTLE_DIAGNOSTIC="${oc_diag:-$(opencode_settle_diagnostic_make "unreadable" "$sid" "null" "null" "null" "null" "null" "null" "null" "" "" "" "" "" "" "" "0" "false" "$start_ms" "")}"
        opencode_settle_diagnostic_record "$cwd" "$BOSS_OPENCODE_SETTLE_DIAGNOSTIC"
        [ -z "$cwd" ] || [ ! -d "$cwd/.boss" ] || journal_append "$cwd" "$(opencode_settle_diagnostic_journal_line "$BOSS_OPENCODE_SETTLE_DIAGNOSTIC")"
        BOSS_TURN_OUTCOME="unreadable"
        BOSS_TURN_DETAIL="$(jq -nc --arg s "$TURN_RF_SOURCE" --arg e "$TURN_RF_ERROR" '{source: $s, error: $e}')"
        log "error: $TURN_RF_SOURCE could not be read for ${TURN_READ_FAIL_MS}ms: $TURN_RF_ERROR"
        return 2
      fi
      sleep_ms "$TURN_BACKOFF_MS"
      continue
    fi

    # --- progress signals (sampled, they cost processes) ----------------------------
    if [ $(( now - sample_at )) -ge "$sample_ms" ]; then
      sample_at="$now"
      files_sig="$(turn_files_signal "$cwd" "$change" "$start_ms")"
      if [ -n "$roots" ] || { [ "$mode" = "opencode" ] && [ -n "$sid" ]; }; then
        tree="$(turn_children_json "$roots" "$([ "$mode" != "opencode" ] || printf '%s' "$sid")")"
        cpu_sig="cpu$(printf '%s' "$tree" | jq -r '((.cpu_s // 0) / 2 | floor)' 2>/dev/null || true)"
        children_pids="$(printf '%s' "$tree" | jq -c '.pids // []' 2>/dev/null || printf '[]')"
        if [ "$children_pids" != "[]" ] && [ "$ended" -eq 0 ]; then turn_record_children "$cwd" "$children_pids"; fi
      fi
    fi
    sig="${progress_sig_part}|${files_sig}|${cpu_sig}"
    if [ -n "$last_sig" ] && [ "$sig" != "$last_sig" ]; then progress_last="$now"; fi
    last_sig="$sig"

    # --- the turn ended: name the outcome ---------------------------------------------
    if [ "$ended" -eq 1 ]; then
      exp="$(turn_expect_json "$cwd")"
      ev="$(jq -nc --argjson ev "$ev" --argjson exp "$exp" --argjson term "$herdr_terminal" '$ev + $exp + {herdr_terminal: ($term == 1)}')"
      cls="$(python3 "$(boss_turn_py)" classify <<<"$ev" 2>/dev/null || printf '{"outcome":"finished","derived":true}')"
      outcome="$(printf '%s' "$cls" | jq -r '.outcome // "finished"')"
      derived="$(printf '%s' "$cls" | jq -r '.derived // false')"
      if [ "$outcome" = "null" ] || [ -z "$outcome" ]; then
        ended=0   # the record shows the turn still running: idle is not enough
      else
        ans="$(printf '%s' "$ev" | jq -r '.last_answer // ""')"
        detail="$(jq -nc --arg a "$ans" --argjson ev "$ev" '{last_answer: $a, error: ($ev.error // null), files: ($ev.files // [])}')"
        case "$mode" in
          opencode)
            BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$oc_diag"; BOSS_OPENCODE_SETTLE_PATH="$oc_path"
            ;;
          codex)
            BOSS_CODEX_SETTLE_DIAGNOSTIC="$cx_diag"
            opencode_settle_diagnostic_record "$cwd" "$cx_diag"
            if [ -n "$cwd" ] && [ -d "$cwd/.boss" ]; then
              journal_append "$cwd" "$(printf '%s' "$cx_diag" | jq -r '"Codex worker settle evidence: reason=\(.reason // "unknown") source=\(.source // "unknown") session_readable=\(.session_readable // false) last_activity_at=\(.last_activity_at // "unknown") quiet_for_ms=\(.quiet_for_ms // 0) turn_complete=\(.turn_complete // false) herdr_state=\(.herdr_state // "unknown") artifact_latest_ms=\(.artifact_latest_ms // "unknown")"' 2>/dev/null)"
            fi
            ;;
        esac
        turn_progress_clear "$cwd"
        case "$outcome" in
          limit_reached)
            BOSS_TURN_LIMIT_JSON="$(printf '%s' "$ev" | jq -c '{message: .limit, reset_epoch: .reset_epoch, reset_text: .reset_text}')"
            turn_outcome_record "$cwd" limit_reached "$derived" "$detail"
            return 5
            ;;
          crashed)
            turn_outcome_record "$cwd" crashed "$derived" "$detail"
            return 7
            ;;
          question)
            if [ -n "$cwd" ] && question_from_turn "$cwd" "$ans"; then
              turn_outcome_record "$cwd" question "$derived" "$detail"
              return 0
            fi
            turn_outcome_record "$cwd" finished "$derived" "$detail"
            return 0
            ;;
        esac
        if [ "$mode" = "opencode" ]; then opencode_settle_finish_success "$cwd"; fi
        turn_outcome_record "$cwd" finished "$derived" "$detail"
        return 0
      fi
    fi

    # --- notice for a long turn, standstill ---------------------------------------------
    if [ "$ended" -eq 0 ]; then
      local idle_ms=$(( now - progress_last ))
      if [ "$reported" -eq 1 ]; then
        if [ "$progress_last" -gt "$reported_at" ]; then
          turn_request_close "$cwd" "$reported_id" "resolved"
          journal_append "$cwd" "worker progressed again; the standstill request $reported_id is closed"
          reported=0; reported_id=""
        else
          local pend_choice
          pend_choice="$(state_read_json "$cwd" | jq -r --arg id "$reported_id" 'select((.pending_request.id? // "") == $id) | .pending_request.answer.choice // empty' 2>/dev/null || true)"
          case "$pend_choice" in
            wait)
              turn_request_close "$cwd" "$reported_id" "answered"
              journal_append "$cwd" "standstill request $reported_id answered: keep waiting"
              reported=0; reported_id=""; progress_last="$now"
              ;;
            prompt)
              turn_request_close "$cwd" "$reported_id" "answered"
              journal_append "$cwd" "standstill request $reported_id answered: prompt the same session again"
              reported=0; reported_id=""; progress_last="$now"
              if send_prompt "$target" "You have been silent for a while. Report briefly what you are doing and continue the work you were given; if you are blocked, say what blocks you." \
                   "$kind" "$cwd" "$sid" "$(now_ms)" "$TURN_SEND_RUNNER" "$cwd" "$TURN_SEND_ROLE" "$TURN_SEND_SESSION" "$TURN_SEND_STARTED" 8>&-; then
                [ -z "${BOSS_LAST_PROMPT_SENT_MS:-}" ] || start_ms="$BOSS_LAST_PROMPT_SENT_MS"
                nonce="${BOSS_LAST_PROMPT_NONCE:-$nonce}"; oc_confirmed=""; ev_at=0
              else
                BOSS_TURN_OUTCOME="standstill"
                return 1
              fi
              ;;
            inspect)
              BOSS_TURN_OUTCOME="standstill"
              BOSS_TURN_DETAIL="$(jq -nc --arg id "$reported_id" '{request_id: $id, decision: "inspect"}')"
              turn_progress_clear "$cwd"
              return 1
              ;;
          esac
        fi
      elif [ "$idle_ms" -ge "$standstill_ms" ]; then
        tail="$(turn_worker_tail "$target")"
        TURN_EVIDENCE_TEXT="mode=$mode herdr_state=${T_STATE:-unknown} signals=$sig"
        if [ "$mode" = "opencode" ]; then
          BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$(printf '%s' "${oc_diag:-$empty_json}" | jq -c '.reason = "standstill"' 2>/dev/null || printf '{}')"
          opencode_settle_diagnostic_record "$cwd" "$BOSS_OPENCODE_SETTLE_DIAGNOSTIC"
        elif [ "$mode" = "codex" ] && [ -n "$cx_diag" ]; then
          BOSS_CODEX_SETTLE_DIAGNOSTIC="$(printf '%s' "$cx_diag" | jq -c '.reason = "standstill"')"
          opencode_settle_diagnostic_record "$cwd" "$BOSS_CODEX_SETTLE_DIAGNOSTIC"
        elif [ "$mode" = "codex" ]; then
          BOSS_CODEX_SETTLE_DIAGNOSTIC="$(jq -nc --arg hs "${T_STATE:-unknown}" --argjson ps "$start_ms" '{reason:"standstill", kind:"codex", source:"herdr", session_readable:false, turn_complete:false, herdr_state:$hs, active:true, prompt_start_ms:$ps}')"
          opencode_settle_diagnostic_record "$cwd" "$BOSS_CODEX_SETTLE_DIAGNOSTIC"
        fi
        log "warning: agent $target made no progress for ${idle_ms}ms (last state: ${T_STATE:-unknown})"
        if [ "$loop_driven" -eq 1 ]; then
          reported_id="$(turn_standstill_open "$cwd" "$change" "$idle_ms" "$progress_last" "$tail")" || reported_id=""
          if [ -n "$reported_id" ]; then
            reported=1; reported_at="$now"
            journal_append "$cwd" "worker standstill: no progress for $((idle_ms / 60000)) min; request $reported_id waits for a decision while the worker keeps running"
          else
            BOSS_TURN_OUTCOME="standstill"
            BOSS_TURN_DETAIL="$(jq -nc --argjson i "$idle_ms" --arg t "$tail" '{idle_ms: $i, worker_output: $t}')"
            return 1
          fi
        else
          BOSS_TURN_OUTCOME="standstill"
          BOSS_TURN_DETAIL="$(jq -nc --argjson i "$idle_ms" --arg t "$tail" '{idle_ms: $i, worker_output: $t}')"
          return 1
        fi
      elif [ "$notice_sent" -eq 0 ] && [ $(( now - now_start )) -ge "$notice_ms" ] && [ "$loop_driven" -eq 1 ]; then
        notice_sent=1
        chat_message_add "$cwd" long_turn "$change" \
          "The worker has been running for $(( (now - now_start) / 60000 )) min and still makes progress (last progress $(( idle_ms / 1000 ))s ago). It is not stopped; this is only a notice." \
          "Nothing to decide. Check the worker pane if you want to see what it does." "" "long_turn:$change:$start_ms" \
          "$(jq -nc --argjson d "$(( (now - now_start) / 60000 ))" '{minutes: $d}')" || true
      fi
      if [ "$persist_at" -eq 0 ] || [ $(( now - persist_at )) -ge "${BOSS_OPENCODE_SETTLE_DIAGNOSTIC_INTERVAL_MS:-5000}" ]; then
        persist_at="$now"
        if [ "$mode" = "opencode" ] && [ -n "$oc_diag" ] && [ -n "$cwd" ] && [ -f "$(state_file_for "$cwd")" ]; then
          BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$oc_diag"
          opencode_settle_diagnostic_record "$cwd" "$oc_diag"
        fi
        turn_progress_record "$cwd" "$(jq -nc --argjson s "$start_ms" --argjson p "$progress_last" --argjson n "$now" --arg m "$mode" --arg hs "${T_STATE:-}" --arg sig "$sig" \
          '{started_ms: $s, last_progress_ms: $p, idle_ms: ($n - $p), mode: $m, herdr_state: $hs, signals: $sig}')"
      fi
    fi
    if [ "$mode" = "codex" ]; then sleep_ms "$cx_poll"; else sleep_ms "$poll_ms"; fi
  done
}

close_worker_tabs() {
  local project="$1" state_file tab
  state_file="$(state_file_for "$project")"
  [ -f "$state_file" ] || return 0
  while IFS= read -r tab; do
    [ -n "$tab" ] && close_tab "$tab"
  done < <(jq -r '
    [ ((.workers // {}) | to_entries[] | .value | objects | .tab_id // empty),
      (.worker.tab_id // empty),
      (.active.worker.tab_id // empty),
      (.review_worker.tab_id // empty),
      (.plan_worker.tab_id // empty)
    ]
    | map(select(type == "string" and length > 0 and . != "null"))
    | unique[]
  ' "$state_file" 2>/dev/null || true)
}

# --- model verification --------------------------------------------------

model_native_confirm() {
  local tmp_state="$1" runner_json="$2" since="${3:-}" session_id="${4:-}" py out
  py="$(boss_model_py)" || { jq -nc '{status:"unverifiable", source:null, message:"boss_model.py is missing"}'; return 0; }
  if [ -n "$session_id" ]; then
    out="$(python3 "$py" native-confirm --runner-json "$runner_json" --state "$tmp_state" --since "$since" --session-id "$session_id" 2>/dev/null || true)"
  else
    out="$(python3 "$py" native-confirm --runner-json "$runner_json" --state "$tmp_state" --since "$since" 2>/dev/null || true)"
  fi
  if ! printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    jq -nc '{status:"unverifiable", source:null, model:null, effort:null, seen:[], cost_usd:null, tokens:null, message:"the session-record adapter failed"}'
    return 0
  fi
  printf '%s' "$out"
}

# --- OpenCode model pin before prompts -----------------------------------

# runner_effort_value <runner-json> -- declared OpenCode variant/effort.
runner_effort_value() {
  printf '%s' "$1" | jq -r '
    if (.variant // "") != "" then .variant
    elif (.effort // "") != "" then .effort
    else "" end' 2>/dev/null || true
}

# opencode_runner_pin_ref_json <runner-json> -- the OpenCode ModelRef for the
# declared runner model/effort ({providerID, id, optional variant}).
opencode_runner_pin_ref_json() {
  local runner="$1" model variant base suffix provider id
  model="$(printf '%s' "$runner" | jq -r '.model // empty' 2>/dev/null || true)"
  [ -n "$model" ] || return 1
  variant="$(runner_effort_value "$runner")"
  base="$model"
  suffix=""
  case "$model" in
    *'#'*) base="${model%%#*}"; suffix="${model#*#}" ;;
  esac
  [ -n "$variant" ] || variant="$suffix"
  case "$base" in
    */*) provider="${base%%/*}"; id="${base#*/}" ;;
    *) provider=""; id="$base" ;;
  esac
  jq -nc --arg provider "$provider" --arg id "$id" --arg variant "$variant" '
    {providerID: $provider, id: $id}
    + (if $variant == "" then {} else {variant: $variant} end)'
}

# opencode_live_confirm <runner-json> <session-id> -- confirm the declared
# runner model/effort against the live OpenCode session record through the
# v2-aware Python adapter. Prints the adapter result JSON.
opencode_live_confirm() {
  local runner="$1" sid="${2:-}" py out
  py="$(boss_model_py 2>/dev/null)" || {
    jq -nc '{status:"unverifiable", source:"opencode_session", model:null, effort:null,
      seen:[], cost_usd:null, tokens:null, unpinned:false, effort_status:"unverifiable",
      model_switched:[], message:"boss_model.py is missing"}'
    return 0
  }
  if [ -n "$sid" ]; then
    out="$(python3 "$py" native-confirm --runner-json "$runner" --state - --session-id "$sid" 2>/dev/null || true)"
  else
    out="$(python3 "$py" native-confirm --runner-json "$runner" --state - 2>/dev/null || true)"
  fi
  if ! printf '%s' "$out" | jq -e 'type == "object"' >/dev/null 2>&1; then
    jq -nc '{status:"unverifiable", source:"opencode_session", model:null, effort:null,
      seen:[], cost_usd:null, tokens:null, unpinned:false, effort_status:"unverifiable",
      model_switched:[], message:"the OpenCode session-record adapter failed"}'
  else
    printf '%s' "$out"
  fi
}

opencode_pin_journal_summary() {
  printf '%s' "$1" | jq -r '
    def v: if . == null or . == "" then "?" else tostring end;
    "declared=" + (.declared | v) +
    " effort_declared=" + (.effort_declared | v) +
    " actual=" + (.actual | v) +
    " effort_actual=" + (.effort_actual | v) +
    " effort_status=" + (.effort_status | v) +
    (if (.model_switched // []) | length > 0 then
       " model_switched=" + ((.model_switched // []) | map((.model // "?") + "#" + (.effort // "?")) | join(","))
     else "" end)' 2>/dev/null || true
}

opencode_pin_state_matches_role() {
  local state_file="$1" role="$2" phase
  [ -f "$state_file" ] || return 1
  phase="$(jq -r '.phase // empty' "$state_file" 2>/dev/null || true)"
  [ -n "$phase" ] || return 0
  case "$role" in
    plan) [ "$phase" = "explore" ] ;;
    review) [ "$phase" = "review" ] ;;
    apply) case "$phase" in apply|test|review) return 0 ;; *) return 1 ;; esac ;;
    *) return 0 ;;
  esac
}

opencode_pin_persist() {
  local project="$1" role="$2" pin="$3" model_json="${4:-}" failed="${5:-0}"
  local state_file
  state_file="$(state_file_for "$project")"
  [ -f "$state_file" ] || return 0
  opencode_pin_state_matches_role "$state_file" "$role" || return 0
  [ -n "$model_json" ] || model_json='null'
  state_update "$project" '
    .model_pin = $p
    | (if (.workers[$role] | type) == "object" then .workers[$role].model_pin = $p else . end)
    | (if $failed == "1" and $m != null then
         .model = $m
         | .workers = ((.workers // {}) + {($role): ((.workers[$role] // {}) + {
             model: $m, model_status: ($m.status // "unverifiable"),
             model_checked_at: ($p.checked_at // $at)})})
         | .prompt_failure = {
             kind: "opencode_model_pin_failure",
             role: $role,
             session_id: ($p.session_id // null),
             declared: ($p.declared // null),
             effort_declared: ($p.effort_declared // null),
             actual: ($p.actual // null),
             effort_actual: ($p.effort_actual // null),
             effort_status: ($p.effort_status // "unverifiable"),
             action: "failed",
             at: ($p.checked_at // $at)
           }
       else . end)
    | .updated_at = $at
  ' --arg role "$role" --argjson p "$pin" --argjson m "$model_json" --arg failed "$failed" \
    --arg at "$(now_iso)" 8>&- || true
}

opencode_result_kind() {
  local result="$1" status effort_status
  status="$(printf '%s' "$result" | jq -r '.status // "unverifiable"' 2>/dev/null || true)"
  effort_status="$(printf '%s' "$result" | jq -r '.effort_status // "unverifiable"' 2>/dev/null || true)"
  if [ "$status" = "mismatch" ] || [ "$effort_status" = "mismatch" ]; then
    printf 'drift'
  else
    printf 'unverifiable'
  fi
}

opencode_effort_confirmed() {
  local result="$1" effort_declared="$2" status effort_status
  status="$(printf '%s' "$result" | jq -r '.status // "unverifiable"' 2>/dev/null || true)"
  effort_status="$(printf '%s' "$result" | jq -r '.effort_status // "unverifiable"' 2>/dev/null || true)"
  [ "$status" = "confirmed" ] || return 1
  [ -z "$effort_declared" ] || [ "$effort_status" = "confirmed" ]
}

# opencode_prepare_prompt <project> <role> <runner-json> <session-id>
# -- verify the live OpenCode session model/effort against the declared runner
# pin before a prompt. When the session has drifted (or cannot be verified),
# restore the declared ModelRef through POST /api/session/<id>/model and
# re-read to confirm. Records checks/drift/unverifiable/restores in state and
# journal. Prints a pin result JSON object. Returns 0 when delivery may proceed
# (verified pin or unpinned/skipped), 4 when a pinned runner cannot be
# verified/restored (fail closed: the caller must not deliver the prompt).
opencode_prepare_prompt() {
  local project="$1" role="$2" runner="$3" sid="${4:-}"
  local declared effort_declared ref payload initial final result action at
  local model_status model_json pin journal_line post_ok=0 confirmed_ok=0
  local initial_kind result_kind initial_noted=0
  at="$(now_iso)"
  declared="$(printf '%s' "$runner" | jq -r '.model // empty' 2>/dev/null || true)"
  effort_declared="$(runner_effort_value "$runner")"
  if [ -z "$declared" ]; then
    pin="$(jq -nc --arg role "$role" --arg sid "$sid" --arg at "$at" '
      {action: "skipped", ok: true, status: "unverifiable", unpinned: true,
       declared: null, effort_declared: null, actual: null, effort_actual: null,
       effort_status: "unverifiable", session_id: (if $sid == "" then null else $sid end),
       role: $role, restored: false, model_switched: [], source: "opencode_session",
       message: "runner declares no model; pinning skipped", checked_at: $at}')"
    opencode_pin_persist "$project" "$role" "$pin" "" 0
    if [ -d "$project/.boss" ]; then
      journal_append "$project" "OpenCode pin skipped for $role session ${sid:-unknown}: action=skipped unpinned=true"
    fi
    printf '%s\n' "$pin"
    return 0
  fi

  if [ -z "$sid" ]; then
    pin="$(jq -nc --arg role "$role" --arg at "$at" --arg declared "$declared" \
      --arg effort_declared "$effort_declared" '
      {action: "failed", ok: false, status: "unverifiable", unpinned: false,
       declared: $declared,
       effort_declared: (if $effort_declared == "" then null else $effort_declared end),
       actual: null, effort_actual: null, effort_status: "unverifiable",
       session_id: null, role: $role, restored: false, model_switched: [],
       source: "opencode_session",
       message: "no OpenCode session id is bound for the prompt; the runner model pin cannot be verified",
       checked_at: $at}')"
    model_json="$(jq -nc --argjson p "$pin" '
      {declared: $p.declared, effort_declared: $p.effort_declared,
       status: "unverifiable", unpinned: false, confirmed: null,
       effort_confirmed: null, effort_status: "unverifiable",
       effort_actual: null, actual: null, source: "opencode_session",
       seen: [], cost_usd: null, tokens: null, model_switched: [],
       session_id: null, message: $p.message, checked_at: $p.checked_at}')"
    opencode_pin_persist "$project" "$role" "$pin" "$model_json" 1
    if [ -d "$project/.boss" ]; then
      journal_append "$project" "OpenCode pin unverifiable for $role session unknown: action=unverifiable $(opencode_pin_journal_summary "$pin")"
      journal_line="OpenCode pin failure for $role session unknown: action=failed $(opencode_pin_journal_summary "$pin")"
      journal_append "$project" "$journal_line"
    fi
    printf '%s\n' "$pin"
    return 4
  fi

  initial="$(opencode_live_confirm "$runner" "$sid")"
  result="$initial"
  action="checked"
  initial_kind="$(opencode_result_kind "$initial")"

  if opencode_effort_confirmed "$initial" "$effort_declared"; then
    action="confirmed"
    confirmed_ok=1
  else
    if [ -d "$project/.boss" ]; then
      pin="$(jq -nc --arg role "$role" --arg sid "$sid" --arg at "$at" \
        --arg declared "$declared" --arg effort_declared "$effort_declared" \
        --arg action "$initial_kind" --argjson r "$initial" '
        {action: $action, ok: false, status: ($r.status // "unverifiable"), unpinned: false,
         declared: $declared,
         effort_declared: (if $effort_declared == "" then null else $effort_declared end),
         actual: ($r.model // null), effort_actual: ($r.effort // null),
         effort_status: ($r.effort_status // "unverifiable"),
         session_id: $sid, role: $role, restored: false,
         model_switched: ($r.model_switched // []),
         source: "opencode_session", message: ($r.message // ""), checked_at: $at}')"
      if [ "$initial_kind" = "drift" ]; then
        journal_append "$project" "OpenCode pin drift for $role session $sid: $(opencode_pin_journal_summary "$pin")"
      else
        journal_append "$project" "OpenCode pin unverifiable for $role session $sid: action=unverifiable $(opencode_pin_journal_summary "$pin")"
      fi
      initial_noted=1
    fi
    ref="$(opencode_runner_pin_ref_json "$runner")"
    payload="$(jq -nc --argjson ref "$ref" '{model: $ref}')"
    if opencode_api_post_json "/api/session/$sid/model" "$payload" 10 >/dev/null 2>&1; then
      post_ok=1
      final="$(opencode_live_confirm "$runner" "$sid")"
      result="$final"
      if opencode_effort_confirmed "$final" "$effort_declared"; then
        action="restored"
        confirmed_ok=1
      else
        action="failed"
      fi
    else
      action="failed"
    fi
  fi

  if [ "$confirmed_ok" -eq 1 ]; then
    pin="$(jq -nc --arg role "$role" --arg sid "$sid" --arg at "$at" --arg action "$action" \
      --arg declared "$declared" --arg effort_declared "$effort_declared" \
      --argjson r "$result" --argjson init "$initial" --argjson post "$post_ok" '
      {action: $action, ok: true, status: ($r.status // "confirmed"), unpinned: false,
       declared: $declared,
       effort_declared: (if $effort_declared == "" then null else $effort_declared end),
       actual: ($r.model // null), effort_actual: ($r.effort // null),
       effort_status: ($r.effort_status // "unverifiable"),
       session_id: $sid, role: $role, restored: ($post == 1),
       model_switched: ((($init.model_switched // []) + ($r.model_switched // [])) | unique),
       source: "opencode_session", message: ($r.message // ""), checked_at: $at}')"
    opencode_pin_persist "$project" "$role" "$pin" "" 0
    if [ -d "$project/.boss" ]; then
      if [ "$action" = "restored" ]; then
        journal_append "$project" "OpenCode pin restore for $role session $sid: action=restored $(opencode_pin_journal_summary "$pin")"
      else
        journal_append "$project" "OpenCode pin check for $role session $sid: action=confirmed $(opencode_pin_journal_summary "$pin")"
      fi
    fi
    printf '%s\n' "$pin"
    return 0
  fi

  # Failure: keep the most informative adapter record. A detected drift is
  # more useful than an unverifiable re-read, and a failed restore keeps the
  # initial drift evidence.
  if [ "$post_ok" -eq 1 ]; then
    result="$final"
  else
    result="$initial"
  fi
  pin="$(jq -nc --arg role "$role" --arg sid "$sid" --arg at "$at" \
    --arg declared "$declared" --arg effort_declared "$effort_declared" \
    --argjson r "$result" --argjson init "$initial" --argjson post "$post_ok" '
    {action: "failed", ok: false, status: ($r.status // "unverifiable"), unpinned: false,
     declared: $declared,
     effort_declared: (if $effort_declared == "" then null else $effort_declared end),
     actual: ($r.model // null), effort_actual: ($r.effort // null),
     effort_status: ($r.effort_status // "unverifiable"),
     session_id: $sid, role: $role, restored: false,
     model_switched: ((($init.model_switched // []) + ($r.model_switched // [])) | unique),
     source: "opencode_session",
     message: (if $post == 1 then "the OpenCode session model pin could not be confirmed after restore: " + ($r.message // "")
               else "restoring the OpenCode session model pin failed: " + ($r.message // "") end),
     checked_at: $at}')"
  model_status="$(printf '%s' "$result" | jq -r '.status // "unverifiable"' 2>/dev/null || printf unverifiable)"
  model_json="$(jq -nc --argjson p "$pin" --arg status "$model_status" --arg at "$at" '
    {declared: $p.declared, effort_declared: $p.effort_declared,
     status: $status, unpinned: false, confirmed: null,
     effort_confirmed: null, effort_status: ($p.effort_status // "unverifiable"),
     effort_actual: ($p.effort_actual // null), actual: ($p.actual // null),
     source: "opencode_session", seen: [], cost_usd: null, tokens: null,
     model_switched: ($p.model_switched // []), session_id: ($p.session_id // null),
     message: ($p.message // ""), checked_at: $at}')"
  opencode_pin_persist "$project" "$role" "$pin" "$model_json" 1
  result_kind="$(opencode_result_kind "$result")"
  if [ "$initial_noted" -ne 1 ] && [ -d "$project/.boss" ]; then
    if [ "$result_kind" = "drift" ]; then
      journal_append "$project" "OpenCode pin drift for $role session $sid: $(opencode_pin_journal_summary "$pin")"
    else
      journal_append "$project" "OpenCode pin unverifiable for $role session $sid: action=unverifiable $(opencode_pin_journal_summary "$pin")"
    fi
  fi
  if [ -d "$project/.boss" ]; then
    journal_append "$project" "OpenCode pin failure for $role session $sid: action=failed $(opencode_pin_journal_summary "$pin")"
  fi
  printf '%s\n' "$pin"
  return 4
}

# verify_worker_model <project> <role> <runner-json> <started-at> [session-id]
# -- read the harness session record/API after the first answer and persist
# confirmed/mismatch/unverifiable without inventing confirmation. Prints the
# adapter result JSON.
verify_worker_model() {
  local project="$1" role="$2" runner="$3" started_at="$4" session_id="${5:-}"
  local state_file tmp result declared effort
  state_file="$(state_file_for "$project")"
  declared="$(printf '%s' "$runner" | jq -r '.model // empty')"
  effort="$(runner_effort_value "$runner")"
  if [ -z "$declared" ]; then
    result="$(jq -nc '{status: "unverifiable", source: null, model: null, effort: null,
      seen: [], cost_usd: null, tokens: null, unpinned: true,
      effort_status: "unverifiable",
      message: "runner declares no model; model verification is unpinned"}')"
  else
    tmp="$(mktemp)"
    jq -n --arg d "$declared" --arg e "$effort" --arg s "$started_at" --arg sid "$session_id" \
      --argjson expect "$(printf '%s' "$runner" | jq -c '.expect // []')" \
      '{model: {declared: $d,
                effort_declared: (if $e == "" then null else $e end),
                expect: $expect, status: "pending"},
        started_at: $s,
        session_id: (if $sid == "" then null else $sid end),
        opencode_session_id: (if $sid == "" then null else $sid end),
        native_session_id: (if $sid == "" then null else $sid end),
        codex_session_id: (if $sid == "" then null else $sid end),
        claude_session_id: (if $sid == "" then null else $sid end)}' >"$tmp"
    result="$(model_native_confirm "$tmp" "$runner" "$started_at" "$session_id")"
    rm -f "$tmp"
  fi
  mkdir -p "$(dirname "$state_file")" 2>/dev/null || true
  state_update "$project" '
    .model = {
      declared: (if $declared == "" then null else $declared end),
      effort_declared: (if $effort == "" then null else $effort end),
      status: ($r.status // "unverifiable"),
      unpinned: (if ($r.unpinned // false) == true or $declared == "" then true else false end),
      confirmed: (if $declared != "" and ($r.status // "") == "confirmed" then ($r.model // $declared) else null end),
      effort_confirmed: (if ($r.effort_status // "") == "confirmed" then ($r.effort // null) else null end),
      effort_status: ($r.effort_status // "unverifiable"),
      effort_actual: ($r.effort // null),
      actual: ($r.model // null),
      source: ($r.source // null),
      seen: ($r.seen // []),
      cost_usd: ($r.cost_usd // null),
      tokens: ($r.tokens // null),
      model_switched: ($r.model_switched // []),
      session_id: (if $session_id == "" then null else $session_id end),
      billing: (if $billing == "" then null else $billing end),
      provider: (if $provider == "" then null else $provider end),
      vendor: (if $vendor == "" then null else $vendor end),
      message: ($r.message // ""),
      checked_at: $at
    }
    | .workers = ((.workers // {}) + {($role): ((.workers[$role] // {}) + {
        model: .model,
        model_status: .model.status,
        model_checked_at: $at
      })})
    | (if (.worker | type) == "object" and (((.worker.role // "") == $role) or ((.worker.agent // "") == (.workers[$role].agent // "__missing__"))) then
         .worker = ((.worker // {}) + {model: .model, model_status: .model.status})
       else . end)
    | (if $role == "review" then .last_review = ((.last_review // {}) + {model: .model.declared, model_status: .model.status, model_source: .model.source, effort_status: .model.effort_status, effort_actual: .model.effort_actual, model_switched: .model.model_switched}) else . end)
    | .updated_at = $at
  ' --arg role "$role" --argjson r "$result" --arg declared "$declared" --arg effort "$effort" \
    --arg session_id "$session_id" \
    --arg billing "$(printf '%s' "$runner" | jq -r '.billing // empty')" \
    --arg provider "$(printf '%s' "$runner" | jq -r '.provider // empty')" \
    --arg vendor "$(printf '%s' "$runner" | jq -r '.vendor // empty')" \
    --arg at "$(now_iso)" 8>&- || true
  printf '%s\n' "$result"
}

# --- project state, queue, goal and journal -----------------------------

# A change built in a worktree is a lane (see parallel-changes-per-machine):
# <worktree>/.boss is a symlink to <checkout>/.boss/changes/<change>/, which
# holds state, locks and stop files of that change plus lane.json naming the
# checkout (the home). Queue, goal, journal, events, chat binding, inbox and
# summaries always belong to the home.
project_is_lane() { [ -f "$1/.boss/lane.json" ]; }
BOSS_HOME_CACHE_KEY=""
BOSS_HOME_CACHE_VAL=""
# project_home <project> -- the checkout of a lane, else the project itself.
project_home() {
  local home
  if [ ! -f "$1/.boss/lane.json" ]; then printf '%s\n' "$1"; return 0; fi
  if [ "$BOSS_HOME_CACHE_KEY" = "$1" ]; then printf '%s\n' "$BOSS_HOME_CACHE_VAL"; return 0; fi
  home="$(jq -r '.home // empty' "$1/.boss/lane.json" 2>/dev/null || true)"
  [ -n "$home" ] && [ -d "$home" ] || home="$1"
  BOSS_HOME_CACHE_KEY="$1"; BOSS_HOME_CACHE_VAL="$home"
  printf '%s\n' "$home"
}
# lane_id_part <project> -- "<change>-" inside a lane, so that ids tell lanes apart.
lane_id_part() {
  local c
  project_is_lane "$1" || return 0
  c="$(lane_field "$1" .change)"
  [ -z "$c" ] || printf '%s-' "$(normalize_name "$c")"
}
# lane_field <lane> <jq-path> -- one field of lane.json.
lane_field() { jq -r "$2 // empty" "$1/.boss/lane.json" 2>/dev/null || true; }

state_dir_for() { printf '%s/.boss\n' "$1"; }
state_file_for() { printf '%s/.boss/state.json\n' "$1"; }
journal_file_for() { printf '%s/.boss/journal.md\n' "$(project_home "$1")"; }
queue_file_for() { printf '%s/openspec/queue.md\n' "$(project_home "$1")"; }
goal_file_for() { printf '%s/openspec/goal.md\n' "$(project_home "$1")"; }
stop_file_for() { printf '%s/.boss/stop\n' "$1"; }
run_lock_path_for() { printf '%s/.boss/run.lock\n' "$1"; }

# --- parallel changes ---------------------------------------------------

# parallel_max_changes <project> -- the number of changes that may be active:
# the machine limit, lowered by [parallel] max_changes.
parallel_max_changes() {
  local m p
  m="$(machine_limit changes_per_project)"
  p="$(config_json "$1" 2>/dev/null | jq -r '.parallel.max_changes // empty' 2>/dev/null || true)"
  if [ -n "$p" ] && [ "$p" -lt "$m" ] 2>/dev/null; then printf '%s\n' "$p"; else printf '%s\n' "$m"; fi
}

state_read_json() {
  local file
  file="$(state_file_for "$1")"
  if [ -f "$file" ] && jq -e 'type == "object"' "$file" >/dev/null 2>&1; then
    jq -c '.' "$file"
  else
    printf '{}\n'
  fi
}

# state_update <project> <jq-filter> [jq args...] -- serialized atomic update.
state_update() {
  local project="$1" filter="$2" file lock tmp rc=0 i=0
  shift 2
  file="$(state_file_for "$project")"
  mkdir -p "$(dirname "$file")" 2>/dev/null || true
  lock="$(dirname "$file")/state.lock.d"
  while ! mkdir "$lock" 2>/dev/null; do
    if [ -f "$lock/pid" ] && ! kill -0 "$(cat "$lock/pid" 2>/dev/null || printf 0)" 2>/dev/null; then
      rm -rf "$lock" 2>/dev/null || true
      continue
    fi
    i=$((i + 1))
    [ "$i" -lt 500 ] || break
    sleep 0.02 2>/dev/null || sleep 1
  done
  printf '%s\n' "$$" >"$lock/pid" 2>/dev/null || true
  tmp="$(mktemp "${file}.XXXXXX" 2>/dev/null)" || tmp="${file}.$$.tmp"
  if [ -f "$file" ]; then
    jq "$@" "${filter}" "$file" >"$tmp" 2>/dev/null || {
      if printf '{}\n' | jq "$@" "${filter}" >"$tmp" 2>/dev/null; then :; else rc=1; fi
    }
  else
    printf '{}\n' | jq "$@" "${filter}" >"$tmp" 2>/dev/null || rc=1
  fi
  if [ "$rc" -eq 0 ]; then
    mv "$tmp" "$file" 2>/dev/null || rc=1
  fi
  [ "$rc" -eq 0 ] && rm -f "$tmp" 2>/dev/null
  rm -rf "$lock" 2>/dev/null || true
  return "$rc"
}

journal_append() {
  local project="$1" text="$2" file
  file="$(journal_file_for "$project")"
  mkdir -p "$(dirname "$file")" 2>/dev/null || true
  printf '%s - %s\n' "$(now_iso)" "$(one_line "$text")" >>"$file" 2>/dev/null || true
}

# --- durable event stream and agent policy state ------------------------

event_file_for() { printf '%s/.boss/events.jsonl\n' "$(project_home "$1")"; }
events_seen_file_for() { printf '%s/.boss/events.seen\n' "$(project_home "$1")"; }

events_jsonl_to_array() {
  local file="$1"
  [ -f "$file" ] || { printf '[]\n'; return 0; }
  jq -R -s '
    split("\n")
    | map(select(length > 0) | (fromjson? // empty))
    | map(select(type == "object" and (.id | type) == "string"))' "$file" 2>/dev/null || printf '[]\n'
}

event_notify_command() {
  local project="$1" event_json="$2"
  local cfg notify secs out_file err_file rc detail id type
  cfg="$(config_chat_json "$project" 2>/dev/null || true)"
  notify="$(printf '%s' "$cfg" | jq -r '.notify_command // empty' 2>/dev/null || true)"
  [ -n "$notify" ] || return 0
  id="$(printf '%s' "$event_json" | jq -r '.id // empty' 2>/dev/null || true)"
  type="$(printf '%s' "$event_json" | jq -r '.type // empty' 2>/dev/null || true)"
  secs="${BOSS_NOTIFY_TIMEOUT_S:-10}"
  case "$secs" in ''|*[!0-9]*|0) secs=10 ;; esac
  out_file="$(mktemp "${TMPDIR:-/tmp}/boss-notify-out.XXXXXX" 2>/dev/null || mktemp)" || out_file="/dev/null"
  err_file="$(mktemp "${TMPDIR:-/tmp}/boss-notify-err.XXXXXX" 2>/dev/null || mktemp)" || err_file="/dev/null"
  (
    local ev_change ev_phase ev_outcome ev_request
    ev_change="$(printf '%s' "$event_json" | jq -r '.change // empty' 2>/dev/null || true)"
    ev_phase="$(printf '%s' "$event_json" | jq -r '.phase // empty' 2>/dev/null || true)"
    ev_outcome="$(printf '%s' "$event_json" | jq -r '.outcome // empty' 2>/dev/null || true)"
    ev_request="$(printf '%s' "$event_json" | jq -r '.request_id // empty' 2>/dev/null || true)"
    export BOSS_EVENT_ID="$id" BOSS_EVENT_TYPE="$type" BOSS_PROJECT="$project"
    export BOSS_EVENT_CHANGE="$ev_change" BOSS_EVENT_PHASE="$ev_phase"
    export BOSS_EVENT_OUTCOME="$ev_outcome" BOSS_EVENT_REQUEST_ID="$ev_request"
    printf '%s\n' "$event_json" | run_with_deadline "$secs" bash -c "$notify"
  ) >"$out_file" 2>"$err_file"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    detail="$(head -n 3 "$err_file" 2>/dev/null | tr '\r\n\t' '   ' | sed -e 's/[[:space:]]\{2,\}/ /g' -e 's/^ //' -e 's/ $//' || true)"
    [ -n "$detail" ] || detail="exit $rc"
    journal_append "$project" "notifier warning for event $id ($type): command failed (exit $rc): ${detail:0:200}"
    log "notifier warning for event $id ($type): command failed (exit $rc)"
  fi
  rm -f "$out_file" "$err_file" 2>/dev/null || true
  return 0
}

# event_emit <project> <type> <change> <phase> <outcome> <request-id> <summary>
#            [<data-json>] [<dedupe-marker>]
# Appends one deduplicated JSONL event to .boss/events.jsonl and invokes the
# optional [chat] notify_command once for a newly appended event. Never
# writes to stdout and never fails the loop.
event_emit() {
  local project="${1:-}" type="${2:-}" change="${3:-}" phase="${4:-}" outcome="${5:-}"
  local request_id="${6:-}" summary="${7:-}" data="${8:-}" marker="${9:-}"
  local state_dir file lock_file dedupe_key source at new_event py_rc=0 appended=0
  BOSS_EVENT_APPENDED=0
  BOSS_EVENT_LAST_ID=""
  [ -n "$project" ] && [ -n "$type" ] || return 0
  state_dir="$(state_dir_for "$(project_home "$project")")"
  mkdir -p "$state_dir" 2>/dev/null || return 0
  file="$(event_file_for "$project")"
  lock_file="$state_dir/events.lock"
  # Remove a legacy lock directory from older runtimes; appends now use an
  # OS-held flock that is released on process exit and cannot go stale.
  rm -rf "$state_dir/events.lock.d" 2>/dev/null || true
  [ -n "$data" ] || data='{}'
  printf '%s' "$data" | jq -e 'type == "object"' >/dev/null 2>&1 || data='{}'
  source="${BOSS_EVENT_SOURCE:-run}"
  dedupe_key="${type}|${change}|${phase}|${outcome}|${request_id}|${marker}"
  at="$(now_iso)"
  new_event="$(python3 - "$file" "$lock_file" "$type" "$source" "$change" "$phase" \
    "$outcome" "$request_id" "$summary" "$data" "$dedupe_key" "$at" <<'PY' 2>/dev/null
import fcntl, json, os, re, sys
def clean(value):
    if isinstance(value, str):
        try:
            raw = value.encode("utf-8", "surrogateescape")
        except UnicodeEncodeError:
            raw = value.encode("utf-8", "replace")
        return raw.decode("utf-8", "replace")
    if isinstance(value, dict):
        return {clean(k): clean(v) for k, v in value.items()}
    if isinstance(value, list):
        return [clean(v) for v in value]
    return value
file_path, lock_path = sys.argv[1], sys.argv[2]
typ, source, change, phase, outcome, request_id, summary, data_raw, dedupe_key, at = [
    clean(value) for value in sys.argv[3:13]
]
try:
    data = json.loads(data_raw)
except Exception:
    data = {}
data = clean(data)
if not isinstance(data, dict):
    data = {}
with open(lock_path, "a+") as lock:
    fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
    key_needle = '"dedupe_key":' + json.dumps(dedupe_key, ensure_ascii=True, separators=(",", ":"))
    duplicate = False
    max_seq = 0
    if os.path.exists(file_path):
        with open(file_path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if not line.strip():
                    continue
                if key_needle in line:
                    try:
                        obj = json.loads(line)
                    except Exception:
                        obj = None
                    if isinstance(obj, dict) and obj.get("dedupe_key") == dedupe_key:
                        duplicate = True
                        break
                match = re.search(r'"id":"ev-([0-9]+)"', line)
                if match:
                    seq = int(match.group(1))
                    if seq > max_seq:
                        max_seq = seq
    if duplicate:
        sys.exit(0)
    event = {
        "id": "ev-%d" % (max_seq + 1),
        "at": at,
        "type": typ,
        "source": source,
        "change": change or None,
        "phase": phase or None,
        "outcome": outcome or None,
        "request_id": request_id or None,
        "summary": summary,
        "data": data,
        "dedupe_key": dedupe_key,
    }
    line = json.dumps(event, ensure_ascii=True, separators=(",", ":"))
    with open(file_path, "a", encoding="utf-8") as out:
        out.write(line + "\n")
        out.flush()
        os.fsync(out.fileno())
    sys.stdout.write(line)
PY
)" || py_rc=$?
  if [ "$py_rc" -eq 0 ] && [ -n "$new_event" ]; then
    appended=1
    BOSS_EVENT_APPENDED=1
    BOSS_EVENT_LAST_ID="$(printf '%s' "$new_event" | jq -r '.id // empty' 2>/dev/null || true)"
  fi
  if [ "$appended" -eq 1 ]; then
    event_notify_command "$project" "$new_event" || true
  fi
  return 0
}

events_summary_json() {
  local project="$1" limit="${2:-20}" file seen_file seen=""
  file="$(event_file_for "$project")"
  seen_file="$(events_seen_file_for "$project")"
  [ -f "$seen_file" ] && seen="$(tr -d ' \r\n\t' <"$seen_file" 2>/dev/null || true)"
  events_jsonl_to_array "$file" | jq -c --arg seen "$seen" --argjson limit "$limit" '
    . as $ev
    | ($ev | length) as $n
    | ($ev | map(.id) | index($seen)) as $idx
    | (if $seen == "" then $n
       elif $idx == null then ($ev | map(select(.id == $seen)) | length | if . > 0 then 0 else $n end)
       else ($n - ($idx + 1)) end) as $unread
    | {
        last_event: (if $n > 0 then $ev[$n - 1] else null end),
        last_event_id: (if $n > 0 then $ev[$n - 1].id else null end),
        recent_events: ($ev | if length > $limit then .[length - $limit:] else . end),
        unread_event_count: $unread,
        total_event_count: $n,
        seen_event_id: (if $seen == "" then null else $seen end)
      }' 2>/dev/null ||
    jq -nc '{last_event: null, last_event_id: null, recent_events: [], unread_event_count: 0, total_event_count: 0, seen_event_id: null}'
}

BOSS_HEARTBEAT_TICKER_PID=""

heartbeat_ticker_start() {
  local project="$1" hbs wait_s
  [ -z "${BOSS_HEARTBEAT_TICKER_PID:-}" ] || return 0
  hbs="$(config_chat_json "$project" 2>/dev/null | jq -r '.heartbeat_s // 600' 2>/dev/null || printf 600)"
  case "$hbs" in ''|*[!0-9]*|0) hbs=600 ;; esac
  if [ "$hbs" -le 2 ]; then
    wait_s=0.5
  elif [ "$hbs" -le 20 ]; then
    wait_s=2
  else
    wait_s=10
  fi
  (
    exec 8>&- 9>&- 2>/dev/null || true
    while :; do
      sleep "$wait_s" &
      sp=$!
      trap 'kill "$sp" 2>/dev/null || true; exit 0' TERM INT HUP
      wait "$sp" 2>/dev/null || true
      trap 'exit 0' TERM INT HUP
      heartbeat_tick "$project" "" "" || true
    done
  ) </dev/null >/dev/null 2>&1 &
  BOSS_HEARTBEAT_TICKER_PID=$!
}

heartbeat_ticker_stop() {
  local pid="${BOSS_HEARTBEAT_TICKER_PID:-}"
  [ -n "$pid" ] || return 0
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  BOSS_HEARTBEAT_TICKER_PID=""
}

heartbeat_file_info_json() {
  local path="$1"
  python3 - "$path" <<'PY' 2>/dev/null || printf 'null\n'
import json, os, sys
path = sys.argv[1]
try:
    st = os.stat(path)
    print(json.dumps({"path": path, "size": st.st_size, "mtime_ms": int(st.st_mtime * 1000)}))
except OSError:
    print("null")
PY
}

# heartbeat_tick <project> [<child-pid>] [<child-started-ms>] -- emit at most
# one turn-heartbeat event per configured slot while an active turn runs.
# Idle, paused, operator-request and quota-wait states stay quiet.
heartbeat_tick() {
  local project="$1" child_pid="${2:-}" child_started_ms="${3:-}"
  local cfg heartbeat_s state active phase status paused pending qwait stop_req
  local phase_started phase_started_ms now_ms_val elapsed_ms interval_ms slot
  local state_file journal_file journal_info state_info test_op test_json test_log test_log_info
  local test_tail suite_lock suite_held=false holder='null' worker_json pane_id tab_id agent_st tab_live=false
  local child_alive=false child_stat snapshot summary
  [ -n "$project" ] || return 0
  cfg="$(config_json "$project" 2>/dev/null)" || return 0
  heartbeat_s="$(config_chat_json "$project" "$cfg" 2>/dev/null | jq -r '.heartbeat_s // 600' 2>/dev/null || printf 600)"
  case "$heartbeat_s" in ''|*[!0-9]*|0) heartbeat_s=600 ;; esac
  state="$(state_read_json "$project")"
  active="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty' 2>/dev/null || true)"
  phase="$(printf '%s' "$state" | jq -r '.phase // .active.phase // empty' 2>/dev/null || true)"
  [ -n "$active" ] && [ -n "$phase" ] || return 0
  status="$(printf '%s' "$state" | jq -r '.status // empty' 2>/dev/null || true)"
  paused="$(printf '%s' "$state" | jq -r '.paused // false' 2>/dev/null || printf false)"
  pending="$(printf '%s' "$state" | jq -c '.pending_request // null' 2>/dev/null || printf null)"
  qwait="$(printf '%s' "$state" | jq -c '.quota_wait // null' 2>/dev/null || printf null)"
  stop_req="$(printf '%s' "$state" | jq -r '.stop_requested // false' 2>/dev/null || printf false)"
  [ "$paused" = "true" ] && return 0
  [ "$pending" = "null" ] || return 0
  [ "$qwait" = "null" ] || return 0
  [ "$stop_req" != "true" ] || return 0
  case "$status" in
    idle|paused|waiting_quota|waiting_request|waiting_chat_session|stopped|failed|queue_drained) return 0 ;;
  esac
  phase_started="$(printf '%s' "$state" | jq -r '.phase_started_at // .active.phase_started_at // .active.started_at // .started_at // empty' 2>/dev/null || true)"
  [ -n "$phase_started" ] || return 0
  phase_started_ms="$(iso_to_ms "$phase_started" 2>/dev/null || printf 0)"
  case "$phase_started_ms" in ''|*[!0-9]*|0) return 0 ;; esac
  now_ms_val="$(now_ms)"
  elapsed_ms=$((now_ms_val - phase_started_ms))
  [ "$elapsed_ms" -gt 0 ] || return 0
  interval_ms=$((heartbeat_s * 1000))
  [ "$elapsed_ms" -ge "$interval_ms" ] || return 0
  slot=$((elapsed_ms / interval_ms))
  [ "$slot" -ge 1 ] || return 0
  state_file="$(state_file_for "$project")"
  journal_file="$(journal_file_for "$project")"
  state_info="$(heartbeat_file_info_json "$state_file")"
  journal_info="$(heartbeat_file_info_json "$journal_file")"
  local journal_last=""
  [ -f "$journal_file" ] && journal_last="$(tail -n 1 "$journal_file" 2>/dev/null | tr '\r\n\t' '   ' | cut -c1-300 || true)"
  test_op="$(state_dir_for "$project")/test-operation.json"
  test_json='{}'
  [ -f "$test_op" ] && test_json="$(jq -c 'if type == "object" then . else {} end' "$test_op" 2>/dev/null || printf '{}')"
  [ -n "$test_json" ] || test_json='{}'
  test_log="$(printf '%s' "$test_json" | jq -r '.log // empty' 2>/dev/null || true)"
  [ -n "$test_log" ] || test_log="$(printf '%s' "$state" | jq -r '.last_test.log // .active.last_test.log // empty' 2>/dev/null || true)"
  test_log_info="$(heartbeat_file_info_json "$test_log")"
  test_tail=""
  if [ -n "$test_log" ] && [ -f "$test_log" ]; then
    test_tail="$(tail -n 5 "$test_log" 2>/dev/null | tr '\r\n\t' '   ' | sed -e 's/[[:space:]]\{2,\}/ /g' | cut -c1-400 || true)"
  fi
  suite_lock="$(suite_lock_path)"
  if [ -f "$suite_lock" ] && command -v flock >/dev/null 2>&1 && ! flock -n "$suite_lock" -c : >/dev/null 2>&1; then
    suite_held=true
    # The file is empty for a moment while the lock is taken or released.
    holder="$(jq -c '.' "$suite_lock" 2>/dev/null || printf null)"
    [ -n "$holder" ] || holder=null
  fi
  worker_json="$(printf '%s' "$state" | jq -c --arg p "$phase" '
    (.worker // .active.worker //
     .workers[if $p == "explore" then "plan" elif $p == "review" then "review" else "apply" end] //
     null)' 2>/dev/null || printf 'null')"
  if [ "$worker_json" != "null" ] && [ -n "$worker_json" ]; then
    pane_id="$(printf '%s' "$worker_json" | jq -r '.pane_id // empty' 2>/dev/null || true)"
    tab_id="$(printf '%s' "$worker_json" | jq -r '.tab_id // empty' 2>/dev/null || true)"
    agent_st=""
    [ -n "$pane_id" ] && agent_st="$(agent_state_of "$pane_id" 2>/dev/null || true)"
    if [ -n "$tab_id" ] && tab_is_live "$tab_id" 2>/dev/null; then tab_live=true; fi
    worker_json="$(printf '%s' "$worker_json" | jq -c --arg st "$agent_st" --argjson live "$tab_live" '
      . + {agent_state: (if $st == "" then (.state // null) else $st end),
           tab_live: $live,
           alive: ($live or (($st != "") and ($st != "exited") and ($st != "dead")))}' 2>/dev/null || printf '%s' "$worker_json")"
  fi
  if [ -n "$child_pid" ] && kill -0 "$child_pid" 2>/dev/null; then
    child_stat="$(ps -o stat= -p "$child_pid" 2>/dev/null | tr -d ' ' || true)"
    case "$child_stat" in ''|Z*) ;; *) child_alive=true ;; esac
  fi
  local journal_mtime="${journal_info:-null}"
  snapshot="$(jq -nc --arg change "$active" --arg phase "$phase" --arg status "$status" \
    --argjson elapsed_s "$((elapsed_ms / 1000))" --argjson heartbeat_s "$heartbeat_s" --argjson slot "$slot" \
    --argjson state_info "$state_info" --arg updated_at "$(printf '%s' "$state" | jq -r '.updated_at // empty' 2>/dev/null || true)" \
    --argjson journal_info "$( [ "$journal_mtime" = "null" ] && printf null || printf '%s' "$journal_mtime")" \
    --arg journal_last "$journal_last" \
    --argjson test_op "$test_json" --argjson test_log_info "$test_log_info" --arg test_tail "$test_tail" \
    --argjson suite_held "$suite_held" --argjson holder "$holder" \
    --argjson worker "$worker_json" \
    --argjson child_pid "$( [ -n "$child_pid" ] && printf '%s' "$child_pid" || printf null)" \
    --argjson child_alive "$child_alive" --argjson child_elapsed "$( [ -n "$child_started_ms" ] && printf '%s' "$(( $(now_ms) - child_started_ms ))" || printf 0)" '
    {
      change: $change, phase: $phase, status: $status,
      elapsed_s: $elapsed_s, elapsed_ms: ($elapsed_s * 1000), heartbeat_s: $heartbeat_s,
      slot: $slot,
      state: {file: $state_info, updated_at: (if $updated_at == "" then null else $updated_at end)},
      journal: {file: $journal_info, last_line: (if $journal_last == "" then null else $journal_last end)},
      test: {
        active: (($test_op.status // "") | IN("running", "waiting_suite_lock", "stopping", "recovery_required")),
        status: ($test_op.status // null), change: ($test_op.change // null),
        log: ($test_log_info // null), tail: (if $test_tail == "" then null else $test_tail end)
      },
      suite_lock: {held: $suite_held, holder: $holder},
      test_log: ($test_log_info // null), test_log_tail: (if $test_tail == "" then null else $test_tail end),
      suite_lock_holder: $holder,
      worker: (if $worker == null then null else $worker end),
      worker_session: (if ($worker | type) == "object" then ($worker.session_id // null) else null end),
      child: {pid: $child_pid, alive: $child_alive, elapsed_ms: $child_elapsed}
    }')"
  summary="$(printf '%s' "$snapshot" | jq -r '
    "turn heartbeat for \(.change) phase \(.phase) elapsed \(.elapsed_s)s (state=\(.status // "?") journal=\(.journal.file.size // 0)B test=\(if .test.active then (.test.status // "active") else "none" end) suite_lock=\(if .suite_lock.held then ((.suite_lock.holder.project // "held") | tostring) else "free" end))"')"
  event_emit "$project" "turn-heartbeat" "$active" "$phase" "active" "" "$summary" "$snapshot" \
    "slot:${slot}:${phase_started}:${heartbeat_s}" || true
}

# --- operator requests and per-occurrence budget overrides ----------------

operator_request_actionable() {
  case "${1:-}" in
    tests_failed|review_findings|prompt_failed|worker_settle_unavailable|\
    worker_settle_timeout|standstill|dialog_open|crashed|model_mismatch|dirty_workspace|snapshot_error|\
    archive_failed|artifacts_missing|review_unverifiable|test_recovery_required|\
    commit_failed|worker_question|plan_failed|setup_failed|base_moved|merge_conflict|area_dependency) return 0 ;;
    *) return 1 ;;
  esac
}

operator_request_is_budget() {
  case "${1:-}" in
    tests_failed|review_findings) return 0 ;;
    *) return 1 ;;
  esac
}

# operator_request_effective_limits_json <base-limits-json> <state-json> --
# configured base limits plus active per-occurrence overrides.
operator_request_effective_limits_json() {
  local limits="$1" state="$2"
  jq -nc --argjson limits "$limits" --argjson s "$state" '
    ($s.budget_overrides // {}) as $o
    | {max_apply_fix_rounds: (($o.tests_failed.effective_limit // $limits.max_apply_fix_rounds)),
       max_review_rounds: (($o.review_findings.effective_limit // $limits.max_review_rounds))}'
}

# operator_effective_limit_for <project> <kind> <base-limit> -- effective int.
operator_effective_limit_for() {
  local project="$1" kind="$2" base="$3" eff
  eff="$(state_read_json "$project" | jq -r --arg k "$kind" '.budget_overrides[$k].effective_limit // empty' 2>/dev/null || true)"
  case "$eff" in
    ''|*[!0-9]*) printf '%s\n' "$base" ;;
    *) printf '%s\n' "$eff" ;;
  esac
}

journal_budget_override_cleared() {
  local project="$1" kind="$2" override="$3" reason="$4" line
  [ -n "$override" ] && [ "$override" != "null" ] && [ "$override" != "{}" ] || return 0
  line="$(printf '%s' "$override" | jq -r --arg k "$kind" --arg reason "$reason" '
    "budget override cleared for \($k): base=\(.base_limit // "?") extra=\(.extra_rounds // 0) effective=\(.effective_limit // "?") source=\(.source // "continue-extra") request=\(.request_id // "-") reason=\($reason)"' 2>/dev/null || true)"
  [ -n "$line" ] && journal_append "$project" "$line"
}

journal_budget_overrides_cleared() {
  local project="$1" overrides="$2" reason="$3" line
  [ -n "$overrides" ] && [ "$overrides" != "{}" ] && [ "$overrides" != "null" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] && journal_append "$project" "$line"
  done < <(printf '%s' "$overrides" | jq -r --arg reason "$reason" '
    to_entries[] |
    "budget override cleared for \(.key): base=\(.value.base_limit // "?") extra=\(.value.extra_rounds // 0) effective=\(.value.effective_limit // "?") source=\(.value.source // "continue-extra") request=\(.value.request_id // "-") reason=\($reason)"' 2>/dev/null || true)
}

budget_override_clear_kind() {
  local project="$1" kind="$2" reason="$3" state old at
  state="$(state_read_json "$project")"
  old="$(printf '%s' "$state" | jq -c --arg k "$kind" '.budget_overrides[$k] // null' 2>/dev/null || printf 'null')"
  [ -n "$old" ] && [ "$old" != "null" ] || return 0
  at="$(now_iso)"
  state_update "$project" '.budget_overrides = ((.budget_overrides // {}) | del(.[$k])) | .updated_at = $at' --arg k "$kind" --arg at "$at"
  journal_budget_override_cleared "$project" "$kind" "$old" "$reason"
}

budget_overrides_clear_all() {
  local project="$1" reason="$2" state old at
  state="$(state_read_json "$project")"
  old="$(printf '%s' "$state" | jq -c '.budget_overrides // {}' 2>/dev/null || printf '{}')"
  [ -n "$old" ] && [ "$old" != "{}" ] && [ "$old" != "null" ] || return 0
  at="$(now_iso)"
  state_update "$project" '.budget_overrides = {} | .updated_at = $at' --arg at "$at"
  journal_budget_overrides_cleared "$project" "$old" "$reason"
}

operator_request_choices_json() {
  local kind="$1" id="$2" context="${3:-}"
  local base counter effective extra budget_name retry_desc paths
  if operator_request_is_budget "$kind"; then
    base="$(printf '%s' "$context" | jq -r '.configured_limit // .base_limit // empty' 2>/dev/null || true)"
    counter="$(printf '%s' "$context" | jq -r '.counter // .fix_rounds // .window_round // 0' 2>/dev/null || true)"
    effective="$(printf '%s' "$context" | jq -r '.effective_limit // empty' 2>/dev/null || true)"
    extra="$(printf '%s' "$context" | jq -r '.extra_rounds // 0' 2>/dev/null || true)"
    if [ "$kind" = "tests_failed" ]; then budget_name="test-fix"; else budget_name="review"; fi
    jq -nc --arg id "$id" --arg budget_name "$budget_name" \
      --arg base "${base:-?}" --arg counter "${counter:-0}" \
      --arg effective "${effective:-?}" --arg extra "${extra:-0}" '
      [
        {id: "continue",
         label: "Continue with a fresh budget window",
         description: ("Reset the " + $budget_name + " window counter and continue with the configured base limit (base " + $base + ", extra 0); dispatch the stored fix without re-running the gate or review; boss.toml stays unchanged."),
         command: ("boss answer " + $id + " continue")},
        {id: "continue-extra",
         label: "Grant extra rounds to this window",
         description: ("Keep the window counter at " + $counter + "/" + $effective + " and add exactly n extra rounds for this occurrence only (base " + $base + ", extra " + $extra + " + n); boss.toml stays unchanged."),
         command: ("boss answer " + $id + " continue-extra --extra-rounds <n>"),
         requires_extra_rounds: true},
        {id: "inspect",
         label: "Inspect and stay paused",
         description: "Clear the request and leave the loop paused with outcome operator_inspect; no work starts.",
         command: ("boss answer " + $id + " inspect")}
      ]'
    return 0
  fi
  [ -n "$context" ] || context='{}'
  if [ "$kind" = "worker_question" ]; then
    jq -c '[.questions[] | {id: .id, label: ("Answer: " + .question),
      description: ("[" + .category + "] options: " + (if (.options | length) > 0 then (.options | join(" | ")) else "free text" end)
        + "; recommendation: " + (.recommendation // "none")),
      command: ("boss answer " + .id + " <option number or text> --source operator")}]' <<<"$context"
    return 0
  fi
  if [ "$kind" = "standstill" ]; then
    jq -nc --arg id "$id" '
      [
        {id: "wait", label: "Keep waiting", description: "The worker keeps running; the standstill clock starts again.",
         command: ("boss answer " + $id + " wait")},
        {id: "prompt", label: "Prompt the same session again", description: "Send a short status prompt into the same worker session and keep waiting.",
         command: ("boss answer " + $id + " prompt")},
        {id: "inspect", label: "Stop the turn and stay paused", description: "End the wait, keep the worker and its work, and leave the loop paused.",
         command: ("boss answer " + $id + " inspect")}
      ]'
    return 0
  fi
  case "$kind" in
    commit_failed) retry_desc="After removing what rejected the commit (see the hook output), record retry and run boss resume to commit again." ;;
    dirty_workspace)
      paths="$(printf '%s' "$context" | jq -r '(.paths // []) | join(", ")' 2>/dev/null || true)"
      retry_desc="After cleaning, stashing or committing the listed unrelated paths${paths:+ ($paths)}, record retry and run boss resume to continue."
      ;;
    model_mismatch) retry_desc="After fixing the model or runner mismatch, record retry and run boss resume to retry the paused phase." ;;
    prompt_failed) retry_desc="After fixing the prompt delivery or harness failure, record retry and run boss resume to retry the paused phase." ;;
    worker_settle_unavailable) retry_desc="After confirming the worker is not still running and its session record is readable, record retry and run boss resume to retry the paused phase." ;;
    worker_settle_timeout) retry_desc="After confirming or stopping the still-running worker turn, record retry and run boss resume to retry the paused phase." ;;
    dialog_open) retry_desc="After answering the dialog in the worker pane, record retry and run boss resume to continue the turn." ;;
    crashed) retry_desc="After checking why the worker ended without finishing (see the last output), record retry and run boss resume to retry the paused phase." ;;
    snapshot_error) retry_desc="After fixing the working-tree snapshot error, record retry and run boss resume to retry the paused phase." ;;
    setup_failed) retry_desc="After fixing the setup command or its environment (see the output above), record retry and run boss resume; the setup runs again." ;;
    base_moved) retry_desc="An old request: the base branch is now merged into the change by the runtime. Record retry and run boss resume." ;;
    merge_conflict) retry_desc="The worker of the change could not resolve the conflict in the files named above. Resolve it yourself in the worktree (no conflict markers left, git add the files) or let the worker try again; record retry and run boss resume to give the worker another turn." ;;
    area_dependency) retry_desc="A change this one depends on is unknown or the dependencies form a cycle. Correct them with boss areas <change> --depends-on <change>, or decide that the changes may run together with boss areas <change> --with <other> --reason <text>; then record retry and run boss resume." ;;
    archive_failed) retry_desc="After fixing the archive error, record retry and run boss resume to retry the archive phase." ;;
    plan_failed) retry_desc="After dealing with the cause named above (decide on the files, correct the plan or answer the open points), record retry and run boss resume to run the planning turn again." ;;
    artifacts_missing) retry_desc="After creating or updating the missing change artifacts, record retry and run boss resume to retry the paused phase." ;;
    review_unverifiable) retry_desc="After fixing the reviewer or review verdict output, record retry and run boss resume to retry the review phase." ;;
    test_recovery_required) retry_desc="After confirming the previous test and its descendants have exited, record retry and resume the test phase." ;;
    *) retry_desc="After fixing the cause, record retry and run boss resume to retry the paused phase." ;;
  esac
  jq -nc --arg id "$id" --arg desc "$retry_desc" '
    [
      {id: "retry", label: "Retry the paused phase", description: $desc,
       command: ("boss answer " + $id + " retry")},
      {id: "inspect", label: "Inspect and stay paused",
       description: "Clear the request and leave the loop paused with outcome operator_inspect; no work starts.",
       command: ("boss answer " + $id + " inspect")}
    ]'
}

# operator_request_create <project> <kind> <reason> [<context-json>] -- persist
# one pending operator request with a monotonic restart-safe id. Prints the
# pending request JSON. Does not create a duplicate and does not create when a
# stop marker or stop_requested is set.
operator_request_create() {
  local project="$1" kind="$2" reason="$3" context="${4:-}"
  operator_request_actionable "$kind" || return 1
  local state seq epoch id at base_limits eff_limits change phase choices req choice_desc line
  local base_apply base_review eff_apply eff_review
  state="$(state_read_json "$project")"
  if printf '%s' "$state" | jq -e '(.pending_request // null) != null' >/dev/null 2>&1; then
    printf '%s' "$state" | jq -c '.pending_request'
    return 0
  fi
  if [ -f "$(stop_file_for "$project")" ] || printf '%s' "$state" | jq -e '.stop_requested == true' >/dev/null 2>&1; then
    return 1
  fi
  [ -n "$context" ] || context='{}'
  printf '%s' "$context" | jq -e 'type == "object"' >/dev/null 2>&1 || context='{}'
  seq="$(printf '%s' "$state" | jq -r '(.request_seq // 0) + 1')"
  epoch="$(date +%s)"
  id="req-$(lane_id_part "$project")$seq-$epoch"
  at="$(now_iso)"
  change="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty')"
  [ -n "$change" ] || change="$(lane_field "$project" .change)"
  phase="$(printf '%s' "$state" | jq -r '.phase // empty')"
  choices="$(operator_request_choices_json "$kind" "$id" "$context")"
  local created_ms
  created_ms="$(now_ms)"
  req="$(jq -nc --arg id "$id" --arg kind "$kind" --arg change "$change" --arg phase "$phase" \
    --arg reason "$reason" --arg at "$at" --argjson created_ms "$created_ms" \
    --argjson choices "$choices" --argjson context "$context" '
    {id: $id, status: "pending", kind: $kind,
     change: (if $change == "" then null else $change end),
     phase: (if $phase == "" then null else $phase end),
     reason: $reason, created_at: $at, created_at_ms: $created_ms,
     choices: $choices, context: $context, answer: null,
     answer_command: (if $kind == "worker_question" then "boss answer <question-id> <option number or text>"
       else "boss answer " + $id + " <choice> [--extra-rounds <n>]" end),
     resume_command: "boss resume",
     consumes_with: "boss resume consumes the recorded answer"}')"
  state_update "$project" '
    . as $s
    | if ($s.pending_request // null) != null then .
      else .pending_request = $req
        | .last_request = ($s.last_request // null)
        | .budget_overrides = ($s.budget_overrides // {})
        | .request_seq = $seq
        | .updated_at = $at end
  ' --argjson req "$req" --argjson seq "$seq" --arg at "$at" || return 1
  state="$(state_read_json "$project")"
  if ! printf '%s' "$state" | jq -e --arg id "$id" '.pending_request.id == $id' >/dev/null 2>&1; then
    printf '%s' "$state" | jq -c '.pending_request'
    return 0
  fi
  choice_desc="$(printf '%s' "$choices" | jq -r 'map(.id + (if .requires_extra_rounds then " --extra-rounds <n>" else "" end)) | join(", ")')"
  choice_cmds="$(printf '%s' "$choices" | jq -r 'map(.command) | join("; ")')"
  base_limits="$(config_limits_json "$project" 2>/dev/null || printf '{"max_apply_fix_rounds":3,"max_review_rounds":10}')"
  eff_limits="$(operator_request_effective_limits_json "$base_limits" "$state")"
  base_apply="$(printf '%s' "$base_limits" | jq -r '.max_apply_fix_rounds')"
  base_review="$(printf '%s' "$base_limits" | jq -r '.max_review_rounds')"
  eff_apply="$(printf '%s' "$eff_limits" | jq -r '.max_apply_fix_rounds')"
  eff_review="$(printf '%s' "$eff_limits" | jq -r '.max_review_rounds')"
  line="operator request $id created: kind=$kind change=${change:-none} phase=${phase:-none} reason=$(one_line "$reason"); choices: $choice_desc; commands: $choice_cmds; answer: boss answer $id <choice> [--extra-rounds <n>]; resume: boss resume consumes the recorded answer; base limits max_apply_fix_rounds=$base_apply max_review_rounds=$base_review; effective limits max_apply_fix_rounds=$eff_apply max_review_rounds=$eff_review"
  journal_append "$project" "$line"
  event_emit "$project" "request-created" "$change" "$phase" "$kind" "$id" "$line" \
    "$(jq -nc --arg kind "$kind" --arg reason "$reason" --arg change "$change" --arg phase "$phase" \
      --argjson choices "$choices" --argjson context "$context" \
      '{kind: $kind, reason: $reason,
        change: (if $change == "" then null else $change end),
        phase: (if $phase == "" then null else $phase end),
        choices: $choices, context: $context}')" || true
  chat_request_message "$project" "$req" || true
  printf '%s' "$state" | jq -c '.pending_request'
}

# operator_request_resolve_on_resume <project> -- consume the pending request
# for an explicit resume. Records the default decision with source "resume" when
# unanswered; atomically clears pending_request while storing resume_dispatch,
# the window state and any override. Sets REQUEST_RESUME_OUTCOME to inspect,
# retry, continue or continue-extra.
operator_request_resolve_on_resume() {
  local project="$1" state pending request_id kind answer choice extra source at
  local base_limits base_apply base_review current_base base_limit reached_effective
  local old_override old_base old_extra old_effective ctx_configured ctx_effective ctx_extra
  local new_extra new_effective new_override resolved_req phase_dest has_extra
  state="$(state_read_json "$project")"
  pending="$(printf '%s' "$state" | jq -c '.pending_request // null')"
  if [ -z "$pending" ] || [ "$pending" = "null" ]; then
    REQUEST_RESUME_OUTCOME=""
    return 0
  fi
  request_id="$(printf '%s' "$pending" | jq -r '.id // empty')"
  kind="$(printf '%s' "$pending" | jq -r '.kind // empty')"
  answer="$(printf '%s' "$pending" | jq -c '.answer // null')"
  at="$(now_iso)"
  extra=""
  if [ "$answer" = "null" ]; then
    if operator_request_is_budget "$kind"; then choice="continue"; else choice="retry"; fi
    source="resume"
    answer="$(jq -nc --arg c "$choice" --arg src "$source" --arg at "$at" '{choice: $c, source: $src, answered_at: $at}')"
  else
    choice="$(printf '%s' "$answer" | jq -r '.choice // empty')"
    source="$(printf '%s' "$answer" | jq -r '.source // "operator"')"
    extra="$(printf '%s' "$answer" | jq -r 'if has("extra_rounds") and .extra_rounds != null then (.extra_rounds | tostring) else "" end')"
  fi
  case "$choice" in
    continue|continue-extra)
      if ! operator_request_is_budget "$kind"; then
        choice="inspect"
      fi
      ;;
    retry) ;;
    inspect) ;;
    *) choice="retry" ;;
  esac
  if [ "$choice" = "continue-extra" ]; then
    case "$extra" in
      ''|*[!0-9]*)
        prompt_error_json "invalid_extra_rounds" "continue-extra requires a positive integer --extra-rounds value"
        REQUEST_RESUME_OUTCOME=""
        return 1
        ;;
    esac
    extra="$(printf '%s' "$extra" | sed 's/^0*//')"
    case "$extra" in
      ''|0)
        prompt_error_json "invalid_extra_rounds" "continue-extra requires a positive integer --extra-rounds value"
        REQUEST_RESUME_OUTCOME=""
        return 1
        ;;
    esac
  fi
  base_limits="$(config_limits_json "$project")" || return 1
  base_apply="$(printf '%s' "$base_limits" | jq -r '.max_apply_fix_rounds')"
  base_review="$(printf '%s' "$base_limits" | jq -r '.max_review_rounds')"
  resolved_req="$(printf '%s' "$pending" | jq -c --argjson ans "$answer" --arg at "$at" \
    '. + {answer: $ans, status: "consumed", resolution: "consumed", resolved_at: $at}')"
  case "$choice" in
    inspect)
      old_override="$(printf '%s' "$state" | jq -c --arg k "$kind" '.budget_overrides[$k] // null')"
      state_update "$project" '
        .pending_request = null
        | .last_request = $req
        | .paused = true
        | .status = "paused"
        | (if $budget_kind then .budget_overrides = ((.budget_overrides // {}) | del(.[$kind])) else . end)
        | .updated_at = $at
      ' --argjson req "$resolved_req" --arg kind "$kind" --argjson budget_kind "$(operator_request_is_budget "$kind" && printf true || printf false)" --arg at "$at" || return 1
          if [ "$old_override" != "null" ]; then
        journal_budget_override_cleared "$project" "$kind" "$old_override" "inspect"
      fi
      journal_append "$project" "operator request $request_id consumed: choice=inspect (source $source); outcome operator_inspect; loop stays paused"
      REQUEST_RESUME_OUTCOME="inspect"
      return 0
      ;;
    retry)
      state_update "$project" '
        .pending_request = null
        | .last_request = $req
        | .updated_at = $at
      ' --argjson req "$resolved_req" --arg at "$at" || return 1
      if [ "$(printf '%s' "$pending" | jq -r '.answer // "null"')" = "null" ]; then
        journal_append "$project" "operator request $request_id recorded default decision on resume: choice=$choice source=resume"
      fi
      journal_append "$project" "operator request $request_id consumed: choice=retry (source $source); retrying paused phase"
      REQUEST_RESUME_OUTCOME="retry"
      return 0
      ;;
    continue)
      if [ "$kind" = "tests_failed" ]; then phase_dest="test"; else phase_dest="review"; fi
      old_override="$(printf '%s' "$state" | jq -c --arg k "$kind" '.budget_overrides[$k] // null')"
      state_update "$project" '
        .resume_dispatch = .pending_fix
        | .phase = $p
        | (if (.active | type) == "object" then .active.phase = $p else . end)
        | (if $kind == "tests_failed" then .apply_fix_rounds = 0 else .review_window_shas = [] end)
        | .budget_overrides = ((.budget_overrides // {}) | del(.[$kind]))
        | .pending_request = null
        | .last_request = $req
        | .updated_at = $at
      ' --arg p "$phase_dest" --arg kind "$kind" --argjson req "$resolved_req" --arg at "$at" || return 1
          if [ "$old_override" != "null" ]; then
        journal_budget_override_cleared "$project" "$kind" "$old_override" "fresh continue"
      fi
      if [ "$(printf '%s' "$pending" | jq -r '.answer // "null"')" = "null" ]; then
        journal_append "$project" "operator request $request_id recorded default decision on resume: choice=continue source=resume"
      fi
      journal_append "$project" "operator request $request_id consumed: choice=continue (source $source); fresh budget window (base max_apply_fix_rounds=$base_apply max_review_rounds=$base_review); dispatching stored $kind fix"
      REQUEST_RESUME_OUTCOME="continue"
      return 0
      ;;
    continue-extra)
      if [ "$kind" = "tests_failed" ]; then
        phase_dest="test"
        current_base="$base_apply"
      else
        phase_dest="review"
        current_base="$base_review"
      fi
      ctx_configured="$(printf '%s' "$pending" | jq -r '.context.configured_limit // .context.base_limit // empty')"
      ctx_effective="$(printf '%s' "$pending" | jq -r '.context.effective_limit // empty')"
      ctx_extra="$(printf '%s' "$pending" | jq -r '.context.extra_rounds // 0')"
      old_override="$(printf '%s' "$state" | jq -c --arg k "$kind" '.budget_overrides[$k] // null')"
      base_limit="${ctx_configured:-$current_base}"
      if [ "$old_override" != "null" ]; then
        old_base="$(printf '%s' "$old_override" | jq -r '.base_limit // empty')"
        old_extra="$(printf '%s' "$old_override" | jq -r '.extra_rounds // 0')"
        old_effective="$(printf '%s' "$old_override" | jq -r '.effective_limit // empty')"
        [ -n "$old_base" ] && base_limit="$old_base"
        reached_effective="${ctx_effective:-${old_effective:-$base_limit}}"
        new_effective=$(( reached_effective + extra ))
      else
        reached_effective="${ctx_effective:-${ctx_configured:-$current_base}}"
        new_effective=$(( reached_effective + extra ))
      fi
      new_extra=$(( new_effective - base_limit ))
      if [ "$new_extra" -lt 0 ] 2>/dev/null; then new_extra=0; fi
      new_override="$(jq -nc --argjson base "$base_limit" --argjson extra "$new_extra" \
        --argjson eff "$new_effective" --arg rid "$request_id" --arg at "$at" \
        '{extra_rounds: $extra, base_limit: $base, effective_limit: $eff, request_id: $rid, source: "continue-extra", updated_at: $at}')"
      state_update "$project" '
        .resume_dispatch = .pending_fix
        | .phase = $p
        | (if (.active | type) == "object" then .active.phase = $p else . end)
        | .budget_overrides = ((.budget_overrides // {}) + {($kind): $ov})
        | .pending_request = null
        | .last_request = $req
        | .updated_at = $at
      ' --arg p "$phase_dest" --arg kind "$kind" --argjson ov "$new_override" --argjson req "$resolved_req" --arg at "$at" || return 1
      journal_append "$project" "budget override set for $kind: base=$base_limit extra=$new_extra effective=$new_effective source=continue-extra request=$request_id (window counter kept)"
      journal_append "$project" "operator request $request_id consumed: choice=continue-extra --extra-rounds $extra (source $source); dispatching stored $kind fix under effective limit $new_effective"
      REQUEST_RESUME_OUTCOME="continue-extra"
      return 0
      ;;
  esac
  return 1
}

# operator_cancel_pending_and_overrides <project> <at> <reason> -- stop wins:
# move a pending request to last_request as cancelled and expire all overrides
# while preserving active change and pending_fix state.
operator_cancel_pending_and_overrides() {
  local project="$1" at="$2" reason="$3" state pending overrides id kind
  state="$(state_read_json "$project")"
  pending="$(printf '%s' "$state" | jq -c '.pending_request // null')"
  overrides="$(printf '%s' "$state" | jq -c '.budget_overrides // {}')"
  if { [ -z "$pending" ] || [ "$pending" = "null" ]; } && { [ -z "$overrides" ] || [ "$overrides" = "{}" ]; }; then
    return 0
  fi
  state_update "$project" '
    . as $s
    | (if ($s.pending_request // null) != null then
         .last_request = (($s.pending_request // {}) + {status: "cancelled", resolution: "stop_cancelled", cancelled_at: $at})
         | .pending_request = null
       else . end)
    | .budget_overrides = {}
    | .updated_at = $at
  ' --arg at "$at" || return 1
  if [ -n "$pending" ] && [ "$pending" != "null" ]; then
    id="$(printf '%s' "$pending" | jq -r '.id // empty')"
    kind="$(printf '%s' "$pending" | jq -r '.kind // empty')"
    journal_append "$project" "operator request $id ($kind) cancelled by $reason; resolution stop_cancelled; active change and pending_fix preserved"
  fi
  journal_budget_overrides_cleared "$project" "$overrides" "cancelled stop"
}

operator_request_notice_stderr() {
  local project="$1" request="$2" base_limits="$3" effective_limits="$4"
  [ -n "$request" ] && [ "$request" != "null" ] || return 0
  local id status kind change phase reason choices answer_command resume_command
  local base_apply base_review eff_apply eff_review cnt i
  id="$(printf '%s' "$request" | jq -r '.id // empty')"
  status="$(printf '%s' "$request" | jq -r '.status // "pending"')"
  kind="$(printf '%s' "$request" | jq -r '.kind // empty')"
  change="$(printf '%s' "$request" | jq -r '.change // "-"')"
  phase="$(printf '%s' "$request" | jq -r '.phase // "-"')"
  reason="$(printf '%s' "$request" | jq -r '.reason // ""')"
  choices="$(printf '%s' "$request" | jq -r '(.choices // []) | map(.id + (if .requires_extra_rounds then " --extra-rounds <n>" else "" end)) | join(", ")')"
  answer_command="$(printf '%s' "$request" | jq -r '.answer_command // ("boss answer " + .id + " <choice> [--extra-rounds <n>]")')"
  resume_command="$(printf '%s' "$request" | jq -r '.resume_command // "boss resume"')"
  base_apply="$(printf '%s' "$base_limits" | jq -r '.max_apply_fix_rounds // 3')"
  base_review="$(printf '%s' "$base_limits" | jq -r '.max_review_rounds // 10')"
  eff_apply="$(printf '%s' "$effective_limits" | jq -r '.max_apply_fix_rounds // 3')"
  eff_review="$(printf '%s' "$effective_limits" | jq -r '.max_review_rounds // 10')"
  {
    printf 'operator request %s [%s] kind=%s change=%s phase=%s\n' "$id" "$status" "$kind" "$change" "$phase"
    printf 'reason: %s\n' "$reason"
    printf 'base limits: max_apply_fix_rounds=%s max_review_rounds=%s; effective limits: max_apply_fix_rounds=%s max_review_rounds=%s\n' "$base_apply" "$base_review" "$eff_apply" "$eff_review"
    printf 'choices: %s\n' "$choices"
    printf '  answer: %s --project %s\n' "$answer_command" "$project"
    printf '  resume: %s --project %s (%s)\n' "$resume_command" "$project" "$(printf '%s' "$request" | jq -r '.consumes_with // "boss resume consumes the recorded answer"')"
    cnt="$(printf '%s' "$request" | jq -r '(.choices // []) | length')"
    i=0
    while [ "$i" -lt "$cnt" ]; do
      printf '  choice %s: %s\n' "$(printf '%s' "$request" | jq -r --argjson i "$i" '.choices[$i].id')" "$(printf '%s' "$request" | jq -r --argjson i "$i" '.choices[$i].command // empty')"
      i=$((i + 1))
    done
  } >&2
}

# state_update_worker_session <project> <key> <session-id> [<source>] -- persist
# a worker session id in its role record and update the legacy .worker pointer
# only when that pointer already names the same role.
state_update_worker_session() {
  local project="$1" key="$2" sid="$3" src="${4:-opencode}"
  [ -n "$sid" ] || return 0
  state_update "$project" '
    .workers = ((.workers // {}) + {($k): ((.workers[$k] // {}) + {session_id: $sid, session_source: $src})})
    | (if (.worker | type) == "object" and (((.worker.role // "") == $k) or ((.worker.agent // "") == (.workers[$k].agent // "__missing__"))) then
         .worker = ((.worker // {}) + {session_id: $sid, session_source: $src})
       else . end)
    | (if $k == "review" and (.review_worker | type) == "object" then
         .review_worker = (.review_worker + {session_id: $sid, session_source: $src})
       else . end)
    | (if $k == "plan" and (.plan_worker | type) == "object" then
         .plan_worker = (.plan_worker + {session_id: $sid, session_source: $src})
       else . end)
    | .updated_at = $at
  ' --arg k "$key" --arg sid "$sid" --arg src "$src" --arg at "$(now_iso)" 8>&- || true
}

ensure_project_ignores() {
  local project="$1"
  local gi="$project/.gitignore"
  # A lane's .boss and boss.toml are symlinks excluded through the repository's
  # info/exclude; its .gitignore is never touched.
  project_is_lane "$project" && return 0
  mkdir -p "$project/.boss" 2>/dev/null || true
  [ -f "$gi" ] || : >"$gi" 2>/dev/null || return 0
  grep -qxF '.boss/' "$gi" 2>/dev/null || printf '.boss/\n' >>"$gi"
  grep -qxF 'boss.toml' "$gi" 2>/dev/null || printf 'boss.toml\n' >>"$gi"
}

queue_list_json() {
  local project="$1" py
  py="$(boss_state_py)" || { printf '[]\n'; return 0; }
  python3 "$py" queue-list "$project" 2>/dev/null || printf '[]\n'
}
queue_candidates_json() {
  local project="$1" py
  py="$(boss_state_py)" || { printf '[]\n'; return 0; }
  python3 "$py" queue-candidates "$project" 2>/dev/null || printf '[]\n'
}

# queue_next_change <project> -- the change that runs next: the operator's
# entries before the derived ones, and not an incomplete draft of the operator
# that nobody asked the boss to plan (see plan_held_back).
queue_next_change() {
  local project="$1" change
  while IFS= read -r change; do
    [ -n "$change" ] || continue
    if plan_held_back "$project" "$change"; then continue; fi
    printf '%s\n' "$change"
    return 0
  done < <(queue_candidates_json "$project" | jq -r '.[]' 2>/dev/null)
  return 0
}

# plan_missing_artifacts <project> <change> -- names of the missing artifacts.
plan_missing_artifacts() {
  artifacts_ready_json "$1" "$2" | jq -r '[to_entries[] | select(.key | IN("proposal", "specs", "design", "tasks")) | select(.value == false) | .key] | join(", ")'
}

# plan_held_back <project> <change> -- true for a change of the operator whose
# files exist but are incomplete, as long as the boss did not plan it itself and
# nobody asked for it ("boss queue plan"). The operator may still be writing it.
# The chat session is told once.
plan_held_back() {
  local project="$1" change="$2" origin state missing
  [ -d "$project/openspec/changes/$change" ] || return 1
  artifacts_ready "$project" "$change" && return 1
  origin="$(queue_list_json "$project" | jq -r --arg c "$change" '[.[] | select(.change == $c)] | first | .origin // "operator"')"
  [ "$origin" = "operator" ] || return 1
  [ -f "$(state_file_for "$project")" ] || return 1
  state="$(state_read_json "$project")"
  jq -e --arg c "$change" '((.planned_changes // []) | index($c)) != null or ((.plan_requested // []) | index($c)) != null' <<<"$state" >/dev/null 2>&1 && return 1
  missing="$(plan_missing_artifacts "$project" "$change")"
  chat_message_add "$project" plan_incomplete "$change" \
    "The change $change of the operator is incomplete (missing: ${missing:-unknown}). The boss does not start it while the operator may still be writing it." \
    "Ask the operator whether the boss should plan it further; then run: boss queue plan $change" "" "plan-incomplete:$change" || true
  return 0
}

# plan_request <project> <change> -- the operator wants the boss to plan a
# change that was held back.
plan_request() {
  state_update "$1" '.plan_requested = (((.plan_requested // []) + [$c]) | unique) | .updated_at = $at' \
    --arg c "$2" --arg at "$(now_iso)"
}

queue_add_change() {
  local project="$1" change="$2" status="${3:-pending}" py
  py="$(boss_state_py)" || die_json "missing_dependency" "boss_state.py is missing"
  if [ "$#" -ge 3 ]; then shift 3; else set --; fi
  python3 "$py" queue-add "$project" "$change" "$status" "$@" >/dev/null
}
queue_set_status() {
  local project="$1" change="$2" status="$3" py
  py="$(boss_state_py)" || die_json "missing_dependency" "boss_state.py is missing"
  if [ "$#" -ge 3 ]; then shift 3; else set --; fi
  python3 "$py" queue-set "$project" "$change" "$status" "$@" >/dev/null
}
queue_remove_change() {
  local project="$1" change="$2" py
  py="$(boss_state_py)" || die_json "missing_dependency" "boss_state.py is missing"
  python3 "$py" queue-remove "$project" "$change" >/dev/null
}
goal_text_of() {
  local project="$1" py
  py="$(boss_state_py)" || return 1
  python3 "$py" goal-get "$project" 2>/dev/null || true
}
goal_fingerprint() {
  local project="$1" py
  py="$(boss_state_py)" || return 1
  python3 "$py" goal-fingerprint "$project" 2>/dev/null || true
}

# goal_reached_reason <project> -- the recorded reason while "goal reached"
# still holds. It holds only while goal, specs and queue are as they were when
# the chat session recorded it; a change clears it.
goal_reached_reason() {
  local project="$1" rec fp
  [ -f "$(state_file_for "$project")" ] || return 1
  rec="$(state_read_json "$project" | jq -c '.goal_reached // empty' 2>/dev/null || true)"
  [ -n "$rec" ] && [ "$rec" != "null" ] || return 1
  fp="$(goal_fingerprint "$project")"
  if [ "$(jq -r '.fingerprint // ""' <<<"$rec")" = "$fp" ] && [ -n "$fp" ]; then
    jq -r '.reason // ""' <<<"$rec"
    return 0
  fi
  state_update "$project" '.goal_reached = null | .updated_at = $at' --arg at "$(now_iso)" 2>/dev/null || true
  journal_append "$project" "goal reached state cleared: goal, specs or queue changed"
  return 1
}

# goal_waiting_count <project> -- queued changes that wait to run (pending).
goal_waiting_count() {
  queue_list_json "$1" | jq -r '[.[] | select(.status == "pending")] | length'
}

# goal_derive_check <project> -- with a goal and fewer than two waiting changes,
# ask the chat session once per state to derive further changes. Nothing is
# asked while "goal reached" holds.
goal_derive_check() {
  local project="$1" goal fp waiting
  project_is_lane "$project" && return 0
  goal="$(goal_text_of "$project")"
  [ -n "$goal" ] || return 0
  waiting="$(goal_waiting_count "$project")"
  [ "${waiting:-0}" -lt 2 ] || return 0
  if goal_reached_reason "$project" >/dev/null; then return 0; fi
  fp="$(goal_fingerprint "$project")"
  chat_message_add "$project" derive_changes "" \
    "The queue holds $waiting waiting change(s) and the project has a goal. Derive further small changes from the goal, the specs, the archive and the parked changes." \
    "Queue each with: boss queue add <change> --origin derived --scope \"<what it does and which part of the goal it serves>\". If nothing useful is left, record it with: boss goal reached --reason \"<which parts were implemented by which changes>\"" \
    "" "derive:$fp" || true
}

next_change_for() {
  queue_next_change "$1"
}

# next_change_for_excluding <project> <active-change> [queue] -- next queued change
# other than the active one; never reports the active change as next.
next_change_for_excluding() {
  local project="$1" active="${2:-}" next
  if [ -n "$active" ]; then
    while IFS= read -r next; do
      [ -n "$next" ] && [ "$next" != "$active" ] || continue
      if plan_held_back "$project" "$next"; then continue; fi
      printf '%s\n' "$next"
      return 0
    done < <(queue_candidates_json "$project" | jq -r '.[]' 2>/dev/null)
    printf '\n'
    return 0
  fi
  if [ "${3:-}" = "queue" ]; then
    queue_next_change "$project"
    return
  fi
  next_change_for "$project"
}

# --- project run lock ----------------------------------------------------

RUN_LOCK_HELD=0
BOSS_LOCK_PROJECT=""
run_lock_acquire() {
  local project="$1" lock
  lock="$(run_lock_path_for "$project")"
  mkdir -p "$(dirname "$lock")" 2>/dev/null || true
  if command -v flock >/dev/null 2>&1; then
    exec 8<>"$lock" || die_json "run_lock_unavailable" "cannot open project run lock $lock"
    if ! flock -n 8 2>/dev/null; then
      exec 8>&- || true
      die_json "run_locked" "another boss process holds the project run lock for $project"
    fi
    printf '%s\n' "$$" >"$lock" 2>/dev/null || true
    RUN_LOCK_HELD=1
    BOSS_LOCK_PROJECT="$project"
    return 0
  fi
  local d="$lock.d" i=0 pid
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
    [ "$i" -lt 20 ] || die_json "run_locked" "another boss process holds the project run lock for $project"
    sleep 0.05 2>/dev/null || sleep 1
  done
  printf '%s\n' "$$" >"$d/pid"
  RUN_LOCK_HELD=1
  BOSS_LOCK_PROJECT="$project"
}

run_lock_release() {
  local project="${1:-$BOSS_LOCK_PROJECT}" d pid
  if command -v flock >/dev/null 2>&1; then
    exec 8>&- || true
  elif [ -n "$project" ]; then
    d="$(run_lock_path_for "$project").d"
    pid="$(cat "$d/pid" 2>/dev/null || true)"
    if [ -z "$pid" ] || [ "$pid" = "$$" ]; then
      rm -rf "$d" 2>/dev/null || true
    fi
  fi
  RUN_LOCK_HELD=0
  BOSS_LOCK_PROJECT=""
}

run_lock_held() {
  local project="$1" lock d pid
  lock="$(run_lock_path_for "$project")"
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

run_lock_owner() {
  local lock pid
  lock="$(run_lock_path_for "$1")"
  if [ -d "$lock.d" ]; then lock="$lock.d/pid"; fi
  IFS= read -r pid 2>/dev/null <"$lock" || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  [ "$pid" -gt 0 ] && kill -0 "$pid" 2>/dev/null && printf '%s\n' "$pid"
}

# --- shared suite lock ---------------------------------------------------

BOSS_SUITE_LOCK_HELD=0

suite_lock_enabled_for() {
  local project="${1:-}" env_val cfg_val
  env_val="$(printf '%s' "${BOSS_SUITE_LOCK:-}" | tr '[:upper:]' '[:lower:]')"
  case "$env_val" in
    on|1|true) return 0 ;;
    off|0|false) return 1 ;;
  esac
  if [ -n "$project" ] && [ -f "$project/boss.toml" ]; then
    cfg_val="$(config_json "$project" 2>/dev/null | jq -r 'if (.tests // {}) | has("suite_lock") then (.tests.suite_lock | tostring | ascii_downcase) else empty end' 2>/dev/null || true)"
    case "$cfg_val" in
      false|off|0|no) return 1 ;;
    esac
  fi
  return 0
}

suite_lock_path() { printf '%s/suite.lock\n' "$BOSS_LOCKS_DIR"; }

# The suite lock is the first slot of the "test" type (boss-machine.sh): the
# same file as before, so a runtime that still locks it directly excludes this
# one, and with a limit above one more test runs may start next to each other.
suite_lock_acquire() {
  local project="$1" change="$2" command="$3" timeout="${4:-$BOSS_SUITE_LOCK_TIMEOUT_S}" sha="${5:-}" rc=0
  BOSS_SUITE_LOCK_HELD=0
  suite_lock_enabled_for "$project" || return 0
  case "$timeout" in ''|*[!0-9]*) die_json "invalid_suite_lock_timeout" "suite lock timeout must be a non-negative integer" ;; esac
  [ -n "$sha" ] || sha="$(git -C "$project" rev-parse HEAD 2>/dev/null || true)"
  mkdir -p "$BOSS_LOCKS_DIR" 2>/dev/null || die_json "suite_lock_unavailable" "cannot create suite lock directory $BOSS_LOCKS_DIR"
  python3 "$(boss_slots_py)" hold --type test --project "$project" --change "$change" --label suite \
    --command "$command" --sha "$sha" --wait "$timeout" --owner-pid "${BASHPID:-$$}" \
    --ready "$BOSS_LOCKS_DIR/.ready.$$" >/dev/null 8>&- 9>&- &
  BOSS_SUITE_HOLDER_PID=$!
  while [ ! -s "$BOSS_LOCKS_DIR/.ready.$$" ]; do
    kill -0 "$BOSS_SUITE_HOLDER_PID" 2>/dev/null || break
    sleep 0.05 2>/dev/null || sleep 1
  done
  case "$(jq -r '.status // empty' "$BOSS_LOCKS_DIR/.ready.$$" 2>/dev/null || true)" in
    acquired) rm -f "$BOSS_LOCKS_DIR/.ready.$$"; BOSS_SUITE_LOCK_HELD=1; return 0 ;;
    busy) rc=1 ;;
    *) rc=2 ;;
  esac
  rm -f "$BOSS_LOCKS_DIR/.ready.$$"
  wait "$BOSS_SUITE_HOLDER_PID" 2>/dev/null || true
  if [ "$rc" -eq 1 ]; then die_json "suite_busy" "suite lock wait timed out after ${timeout}s"; fi
  die_json "suite_lock_unavailable" "cannot take the suite lock in $BOSS_LOCKS_DIR"
}

suite_lock_release() {
  local i=0
  if [ "${BOSS_SUITE_LOCK_HELD:-0}" != "1" ]; then
    return 0
  fi
  kill -TERM "$BOSS_SUITE_HOLDER_PID" 2>/dev/null || true
  wait "$BOSS_SUITE_HOLDER_PID" 2>/dev/null || true
  while kill -0 "$BOSS_SUITE_HOLDER_PID" 2>/dev/null && [ "$i" -lt 50 ]; do
    i=$((i + 1)); sleep 0.1 2>/dev/null || sleep 1
  done
  BOSS_SUITE_LOCK_HELD=0
}

suite_lock_state_json() {
  local held=false holder='null' enabled=false out
  suite_lock_enabled_for "" && enabled=true
  if [ "$enabled" = "true" ]; then
    out="$(python3 "$(boss_slots_py)" status 2>/dev/null | jq -c '.slots.test.held // []' 2>/dev/null || true)"
    if [ -n "$out" ] && [ "$out" != "[]" ]; then
      held=true
      holder="$(jq -c '.[0].holder // null' <<<"$out" 2>/dev/null || printf null)"
    fi
  fi
  jq -nc --argjson enabled "$enabled" --argjson held "$held" --argjson holder "$holder" \
    '{enabled: $enabled, held: $held, holder: $holder}'
}

# --- test command helpers ------------------------------------------------

test_log_file() {
  local change="$1" label="${2:-test}" name
  name="$(normalize_name "$change")"
  [ -n "$name" ] || name="change"
  if mkdir -p "$BOSS_LOGS_DIR" 2>/dev/null; then
    mktemp "$BOSS_LOGS_DIR/$name-$label-XXXXXXXX" 2>/dev/null && return 0
  fi
  mktemp "${TMPDIR:-/tmp}/boss-$name-$label-XXXXXXXX" 2>/dev/null
}

test_output_tail() {
  local log="$1" lines="${2:-40}"
  [ -f "$log" ] || return 0
  tail -n "$lines" "$log" 2>/dev/null || true
}

test_executed_count() {
  local log="$1" count
  [ -f "$log" ] || return 0
  count="$(sed -n 's/^Ran \([0-9][0-9]*\) tests*.*/\1/p' "$log" 2>/dev/null | tail -n 1)"
  if [ -n "$count" ]; then printf '%s' "$count"; return 0; fi
  count="$(sed -n 's/^1\.\.\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$log" 2>/dev/null | tail -n 1)"
  if [ -n "$count" ]; then printf '%s' "$count"; return 0; fi
  count="$(grep -Eo '[0-9]+ (tests? )?passed' "$log" 2>/dev/null | grep -Eo '^[0-9]+' | tail -n 1)"
  if [ -n "$count" ]; then printf '%s' "$count"; return 0; fi
  count="$(sed -n 's/^#*[[:space:]]*tests[[:space:]]\{1,\}\([0-9][0-9]*\).*/\1/p' "$log" 2>/dev/null | tail -n 1)"
  if [ -n "$count" ]; then printf '%s' "$count"; return 0; fi
  count="$(sed -n 's/^Tests:[[:space:]]*\([0-9][0-9]*\) passed.*/\1/p' "$log" 2>/dev/null | tail -n 1)"
  if [ -n "$count" ]; then printf '%s' "$count"; return 0; fi
  count="$(grep -Eo '[0-9]+[[:space:]]+(tests?[[:space:]]+)?(passed|ok)' "$log" 2>/dev/null | grep -Eo '^[0-9]+' | tail -n 1)"
  if [ -n "$count" ]; then printf '%s' "$count"; return 0; fi
  return 0
}

test_failed_count() {
  local log="$1" count=""
  [ -f "$log" ] || return 0
  count="$(grep -Eo '[0-9]+ (tests? )?failed' "$log" 2>/dev/null | grep -Eo '^[0-9]+' | tail -n 1)"
  [ -n "$count" ] || count="$(sed -n 's/^[[:space:]]*failed[[:space:]]*[:=][[:space:]]*\([0-9][0-9]*\).*/\1/p' "$log" 2>/dev/null | tail -n 1)"
  [ -n "$count" ] || count="$(sed -n 's/^[[:space:]]*Failures:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$log" 2>/dev/null | tail -n 1)"
  printf '%s' "${count:-0}"
}

test_passed_count() {
  local log="$1" count=""
  [ -f "$log" ] || return 0
  count="$(grep -Eo '[0-9]+ (tests? )?passed' "$log" 2>/dev/null | grep -Eo '^[0-9]+' | tail -n 1)"
  printf '%s' "$count"
}

test_command_token_available() {
  local root="$1" prog="$2"
  case "$prog" in
    ""|*=*) return 0 ;;
    /*) [ -x "$prog" ] ;;
    */*) [ -x "$root/$prog" ] ;;
    *) command -v "$prog" >/dev/null 2>&1 ;;
  esac
}

test_command_available() {
  local root="$1" cmd="$2" tok n=0
  local -a toks=()
  [ -n "$cmd" ] || return 1
  # shellcheck disable=SC2086
  set -- $cmd
  while [ $# -gt 0 ]; do toks+=("$1"); shift; done
  while [ "$n" -lt "${#toks[@]}" ]; do
    tok="${toks[$n]}"
    n=$((n + 1))
    case "$tok" in
      ""|*=*) continue ;;
      nice)
        command -v nice >/dev/null 2>&1 || return 1
        if [ "$n" -lt "${#toks[@]}" ] && [ "${toks[$n]}" = "-n" ]; then n=$((n + 2)); fi
        continue
        ;;
      taskset)
        command -v taskset >/dev/null 2>&1 || return 1
        if [ "$n" -lt "${#toks[@]}" ]; then
          case "${toks[$n]}" in -c|--cpu-list) n=$((n + 2)) ;; -*) n=$((n + 1)) ;; esac
        fi
        continue
        ;;
      timeout)
        command -v timeout >/dev/null 2>&1 || return 1
        while [ "$n" -lt "${#toks[@]}" ]; do
          case "${toks[$n]}" in
            -k|-s|--kill-after|--signal) n=$((n + 2)) ;;
            -*) n=$((n + 1)) ;;
            *) break ;;
          esac
        done
        [ "$n" -lt "${#toks[@]}" ] && n=$((n + 1))
        continue
        ;;
      env)
        command -v env >/dev/null 2>&1 || return 1
        while [ "$n" -lt "${#toks[@]}" ]; do
          case "${toks[$n]}" in -*|*=*) n=$((n + 1)) ;; *) break ;; esac
        done
        continue
        ;;
      bash|sh|zsh)
        command -v "$tok" >/dev/null 2>&1 || return 1
        while [ "$n" -lt "${#toks[@]}" ]; do
          case "${toks[$n]}" in
            -c|-[a-z]*c) return 0 ;;
            -*) n=$((n + 1)) ;;
            *) break ;;
          esac
        done
        [ "$n" -lt "${#toks[@]}" ] || return 1
        # The shell reads its script: a file in the project needs no execute bit.
        case "${toks[$n]}" in
          /*) [ -f "${toks[$n]}" ] ;;
          *) [ -f "$root/${toks[$n]}" ] || command -v "${toks[$n]}" >/dev/null 2>&1 ;;
        esac
        return $?
        ;;
      *)
        test_command_token_available "$root" "$tok"
        return $?
        ;;
    esac
  done
  return 1
}

# test_gate_execute <project> [<change>] [<label>] [managed] -- run the configured test
# command in the project checkout under the suite lock and print one compact
# JSON result. Returns 0 only for a green gate with a positive test count.
test_gate_execute() {
  local project="$1" change="${2:-}" label="${3:-test}" test_cmd timeout log rc result count failed passed
  local lock_enabled=false root managed="${4:-}" lock_path="" lock_wait controller_result controller_status
  root="$project"
  test_cmd="$(config_test_command "$project")" || return 1
  if [ -z "$test_cmd" ]; then
    die_json "test_command_missing" "no test command configured; add [tests] command = \"...\" to $project/boss.toml" \
      "$(jq -nc --arg project "$project" '{project: $project}')"
  fi
  if ! test_command_available "$root" "$test_cmd"; then
    die_json "test_command_missing" "the configured test command is not available in $root: $test_cmd" \
      "$(jq -nc --arg root "$root" --arg command "$test_cmd" '{root: $root, command: $command}')"
  fi
  timeout="$(config_test_timeout "$project")" || return 1
  if suite_lock_enabled_for "$project"; then lock_enabled=true; fi
  log="$(test_log_file "${change:-project}" "$label")"
  [ -n "$log" ] || log="/dev/null"
  lock_wait="${BOSS_SUITE_LOCK_TIMEOUT_S:-3600}"
  if [ "$managed" = "managed" ]; then
    if [ "$lock_enabled" = "true" ]; then
      case "$lock_wait" in ''|*[!0-9]*) die_json "invalid_suite_lock_timeout" "suite lock timeout must be a non-negative integer" ;; esac
      lock_path="$(suite_lock_path)"
    else
      lock_wait=0
    fi
    controller_result="$(python3 "$(boss_process_py)" test "$project" "$change" "$test_cmd" "$timeout" "$log" "$lock_path" "$lock_wait" "$$")" || return 1
    controller_status="$(jq -er '.status' <<<"$controller_result")" || return 1
    rc="$(jq -er '.exit_code' <<<"$controller_result")" || return 1
    case "$controller_status" in
      interrupted) return 130 ;;
      recovery_required) return 125 ;;
      suite_busy) die_json "suite_busy" "suite lock wait timed out after ${lock_wait}s" ;;
    esac
  else
    suite_lock_acquire "$project" "$change" "$test_cmd" "$lock_wait" "" || return 1
    ( cd "$root" && exec 8>&- 9>&-; run_with_deadline "$timeout" bash -c "$test_cmd" ) >"$log" 2>&1
    rc=$?
    suite_lock_release
  fi
  case "$rc" in
    0) result="pass" ;;
    124) result="timeout" ;;
    *) result="fail" ;;
  esac
  count="$(test_executed_count "$log")"
  failed="$(test_failed_count "$log")"
  passed="$(test_passed_count "$log")"
  if [ "$result" = "pass" ] && [ "${count:-0}" = "0" ] 2>/dev/null; then
    result="zero_tests"
  fi
  if [ "$result" = "pass" ] && [ -z "$count" ]; then
    result="zero_tests"
  fi
  if [ "$result" = "pass" ] && [ "${failed:-0}" -gt 0 ] 2>/dev/null; then
    result="fail"
  fi
  if [ -z "$count" ] && [ "$result" = "pass" ]; then count=""; fi
  jq -nc --arg result "$result" --arg command "$test_cmd" --arg root "$root" \
    --arg project "$project" --arg change "$change" --arg log "$log" \
    --argjson timeout_s "$timeout" --argjson exit_code "$rc" \
    --argjson count "${count:-0}" --argjson failed "${failed:-0}" \
    --arg passed "${passed:-}" --argjson lock_enabled "$lock_enabled" \
    '{result: $result, ok: ($result == "pass"), command: $command, root: $root,
      project: $project, change: (if $change == "" then null else $change end),
      log: $log, timeout_s: $timeout_s, exit_code: $exit_code,
      count: $count, executed: $count, passed: (if $passed == "" then null else ($passed | tonumber) end),
      failed: $failed, lock: {enabled: $lock_enabled}}'
  [ "$result" = "pass" ] && return 0
  [ "$result" = "timeout" ] && return 124
  return 1
}

# --- git helpers ---------------------------------------------------------

git_repo_check() {
  local project="$1"
  git -C "$project" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || die_json "not_a_git_repo" "$project is not a git repository; the autonomous loop works in the project checkout on a boss/<change> branch"
}

git_current_branch() {
  local b
  b="$(git -C "$1" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  [ "$b" = "HEAD" ] && b=""
  printf '%s\n' "$b"
}

git_branch_exists() {
  git -C "$1" show-ref --verify --quiet "refs/heads/$2"
}

git_ensure_change_branch() {
  local project="$1" change="$2" base="${3:-}" branch branch_name current
  branch_name="$(normalize_name "$change")"
  branch="boss/$branch_name"
  if git_branch_exists "$project" "$branch"; then
    current="$(git_current_branch "$project")"
    if [ "$current" != "$branch" ]; then
      git -C "$project" checkout "$branch" >/dev/null 2>&1 \
        || die_json "branch_checkout_failed" "cannot check out change branch $branch in $project"
    fi
    printf '%s\n' "$branch"
    return 0
  fi
  current="$(git_current_branch "$project")"
  if [ -n "$base" ] && [ "$current" != "$base" ] && git_branch_exists "$project" "$base"; then
    git -C "$project" checkout "$base" >/dev/null 2>&1 || true
  fi
  if [ -n "$base" ] && git_branch_exists "$project" "$base"; then
    git -C "$project" checkout -b "$branch" "$base" >/dev/null 2>&1
  else
    git -C "$project" checkout -b "$branch" >/dev/null 2>&1
  fi || die_json "branch_create_failed" "cannot create change branch $branch in $project"
  printf '%s\n' "$branch"
}

# git_commit_error_text <project> -- output of the last rejected commit, for
# example of a commit hook.
git_commit_error_text() {
  tail -n 40 "$(state_dir_for "$1")/commit-error.log" 2>/dev/null | tail -c 3000
}

# git_unstage_foreign_changes <project> <change> -- paths under
# openspec/changes/<name>/ belong to the change <name>, whichever worker is
# active. Everything staged there for another change (an operator's change,
# a change that is planned ahead, another archive entry) leaves the commit.
git_unstage_foreign_changes() {
  local project="$1" change="$2" path rest name sub
  while IFS= read -r -d '' path; do
    case "$path" in
      openspec/changes/*) ;;
      *) continue ;;
    esac
    rest="${path#openspec/changes/}"
    name="${rest%%/*}"
    if [ "$name" = "archive" ]; then
      sub="${rest#archive/}"
      sub="${sub%%/*}"
      case "$sub" in *"-$change") continue ;; esac
    elif [ "$name" = "$change" ]; then
      continue
    fi
    git -C "$project" reset -q HEAD -- "$path" >/dev/null 2>&1 || true
  done < <(git -C "$project" diff --cached --name-only --no-renames -z 2>/dev/null)
}

# git_commit_all <project> <message> [<change>] -- commit the working tree. With
# a change, only its own paths under openspec/changes/ are committed.
git_commit_all() {
  local project="$1" message="$2" change="${3:-}" sha err_file
  err_file="$(state_dir_for "$project")/commit-error.log"
  mkdir -p "$(dirname "$err_file")" 2>/dev/null || true
  git -C "$project" add -A -- . >/dev/null 2>&1 || true
  # Project-local boss state and operator config are never committed.
  git -C "$project" reset -q HEAD -- .boss boss.toml >/dev/null 2>&1 || true
  # An open merge brings the paths of other changes legitimately.
  if [ -n "$change" ] && ! git -C "$project" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
    git_unstage_foreign_changes "$project" "$change"
  fi
  if git -C "$project" diff --cached --quiet >/dev/null 2>&1; then
    git -C "$project" rev-parse HEAD 2>/dev/null || true
    return 0
  fi
  if ! git -C "$project" -c user.name="${BOSS_GIT_AUTHOR_NAME:-boss}" \
      -c user.email="${BOSS_GIT_AUTHOR_EMAIL:-boss@localhost}" \
      commit -qm "$message" >"$err_file" 2>&1; then
    return 1
  fi
  rm -f "$err_file"
  sha="$(git -C "$project" rev-parse HEAD 2>/dev/null || true)"
  printf '%s\n' "$sha"
}

git_short_sha() {
  git -C "$1" rev-parse --short HEAD 2>/dev/null || true
}

# git_unrelated_dirty_paths <project> -- paths with uncommitted changes outside
# boss-owned inputs (openspec/, reviews/, .boss/, boss.toml, .gitignore). Used
# to refuse/pause a new change instead of sweeping unrelated operator work into
# its commit.
git_unrelated_dirty_paths() {
  local project="$1" line path
  git -C "$project" status --porcelain --untracked-files=all 2>/dev/null | while IFS= read -r line; do
    [ -n "$line" ] || continue
    path="${line#???}"
    case "$path" in
      *" -> "*) path="${path#* -> }" ;;
    esac
    case "$path" in
      openspec/*|reviews/*|.boss|.boss/*|boss.toml|.gitignore) continue ;;
    esac
    printf '%s\n' "$path"
  done
}

# worker_dirty_snapshot_json <project> -- wrapper {"ok":true,"paths":{path:
# fingerprint}} of non-exempt dirty paths, or {"ok":false,"error":"..."} on
# any git/subprocess/snapshot error. Paths are decoded with surrogateescape;
# a legitimate file named __snapshot_error__ is just a path key.
worker_dirty_snapshot_json() {
  local project="$1" out
  out="$(python3 - "$project" <<'PY'
import hashlib, json, os, subprocess, sys
project = sys.argv[1]

def emit_error(message):
    print(json.dumps({"ok": False, "error": str(message)}, separators=(",", ":")))

try:
    proc = subprocess.run(
        ["git", "-C", project, "status", "--porcelain", "-z", "--untracked-files=all"],
        capture_output=True,
    )
except OSError as exc:
    emit_error(f"git snapshot failed: {exc}")
    sys.exit(0)
if proc.returncode != 0:
    err = proc.stderr.decode("utf-8", "surrogateescape").strip()
    emit_error(err or f"git status exited {proc.returncode}")
    sys.exit(0)
try:
    out = proc.stdout.decode("utf-8", "surrogateescape")
    parts = out.split("\0")
    paths = []
    i = 0
    while i < len(parts):
        entry = parts[i]
        i += 1
        if not entry:
            continue
        code = entry[:2]
        path = entry[3:]
        if code[:1] in ("R", "C") or code[1:2] in ("R", "C"):
            if i < len(parts):
                i += 1
        paths.append(path)

    def exempt(p):
        return (p.startswith("openspec/") or p.startswith("reviews/")
                or p.startswith(".boss/") or p in (".boss", "boss.toml", ".gitignore"))

    result = {}
    for path in sorted(set(paths)):
        if exempt(path):
            continue
        full = os.path.join(project, path)
        try:
            if os.path.isfile(full):
                with open(full, "rb") as fh:
                    result[path] = hashlib.sha1(fh.read()).hexdigest()
            elif os.path.isdir(full):
                result[path] = "dir"
            else:
                result[path] = "missing"
        except OSError:
            result[path] = "unreadable"
    print(json.dumps({"ok": True, "paths": result}, separators=(",", ":")))
except Exception as exc:
    emit_error(f"snapshot failed: {type(exc).__name__}: {exc}")
PY
)" || { printf '{"ok":false,"error":"snapshot helper failed"}\n'; return 0; }
  if ! printf '%s' "$out" | jq -e 'type == "object" and (.ok | type) == "boolean"' >/dev/null 2>&1; then
    printf '{"ok":false,"error":"snapshot helper returned invalid JSON"}\n'
    return 0
  fi
  printf '%s\n' "$out"
}

# dirty_unowned_paths_json <project> -- unrelated dirty paths not recorded as
# the active change's own work in .active.owned_paths. Prints a JSON array on
# success, or {"snapshot_error":"..."} on a snapshot failure.
dirty_unowned_paths_json() {
  local project="$1" current paths_json owned_json fp_json
  current="$(worker_dirty_snapshot_json "$project")"
  if ! printf '%s' "$current" | jq -e 'type == "object" and (.ok | type) == "boolean"' >/dev/null 2>&1; then
    printf '{"snapshot_error":"working-tree snapshot returned no JSON"}\n'
    return 0
  fi
  if ! printf '%s' "$current" | jq -e '.ok == true' >/dev/null 2>&1; then
    printf '%s' "$current" | jq -c '{snapshot_error: (.error // "working-tree snapshot failed")}'
    return 0
  fi
  paths_json="$(printf '%s' "$current" | jq -c '.paths // {}')"
  if [ "$paths_json" = "{}" ]; then
    printf '[]\n'
    return 0
  fi
  owned_json="$(state_read_json "$project" | jq -c '.active.owned_paths // []' 2>/dev/null || printf '[]')"
  fp_json="$(state_read_json "$project" | jq -c '.active.owned_fingerprints // {}' 2>/dev/null || printf '{}')"
  printf '%s' "$paths_json" | jq -c --argjson owned "$owned_json" --argjson fp "$fp_json" '
    to_entries
    | map(select(. as $e |
        (($owned | index($e.key)) == null)
        or (($fp[$e.key] // null) == null)
        or ($fp[$e.key] != $e.value)))
    | map(.key)'
}

# late_files_adopt <project> -- files a worker wrote after its turn was
# recorded as ended belong to it, as long as no other worker has started:
# they lie in the window of the turn and are the change's own artifacts or
# are named in the session record. They are recorded as owned and do not stop
# the run as foreign changes; any other path stays foreign.
late_files_adopt() {
  local project="$1" state turn change snapshot paths files session req out owned fps
  [ -f "$(state_file_for "$project")" ] || return 0
  state="$(state_read_json "$project")"
  turn="$(jq -c '.active.last_turn // empty' <<<"$state" 2>/dev/null || true)"
  [ -n "$turn" ] && [ "$turn" != "null" ] || return 0
  change="$(jq -r '.change // ""' <<<"$turn")"
  snapshot="$(worker_dirty_snapshot_json "$project")"
  jq -e '.ok == true' <<<"$snapshot" >/dev/null 2>&1 || return 0
  paths="$(dirty_unowned_paths_json "$project" 2>/dev/null)"
  jq -e 'type == "array" and length > 0' <<<"$paths" >/dev/null 2>&1 || return 0
  files="$(python3 - "$project" "$paths" <<'PYLATE'
import json, os, sys
project, paths = sys.argv[1], json.loads(sys.argv[2])
out = []
for path in paths:
    try:
        out.append({"path": path, "mtime_ms": int(os.stat(os.path.join(project, path)).st_mtime * 1000)})
    except OSError:
        out.append({"path": path, "mtime_ms": 0})
print(json.dumps(out))
PYLATE
)"
  session=""
  case "$(jq -r '.kind' <<<"$turn")" in
    claude|codex)
      session="$(python3 "$(boss_turn_py)" read "$(jq -r '.kind' <<<"$turn")" "$(jq -r '.session_id' <<<"$turn")" --since-ms "$(jq -r '(.started_ms - 2000) | if . < 0 then 0 else . end' <<<"$turn")" </dev/null 2>/dev/null | jq -c '.files // []' 2>/dev/null || printf '[]')"
      ;;
  esac
  [ -n "$session" ] || session='[]'
  req="$(jq -nc --argjson f "$files" --argjson t "$turn" --argjson s "$session" --arg p "$project" \
    '{project: $p, files: $f, turn: {change: $t.change, started_ms: ($t.started_ms - 2000), next_start_ms: null, session_files: $s, operator_paths: []}}')"
  out="$(python3 "$(boss_turn_py)" late-files <<<"$req" 2>/dev/null || true)"
  owned="$(jq -c '[.owned[]?.path]' <<<"$out" 2>/dev/null || printf '[]')"
  [ "$owned" != "[]" ] && [ -n "$owned" ] || return 0
  fps="$(jq -c --argjson o "$owned" '.paths | with_entries(select(.key as $k | $o | index($k)))' <<<"$snapshot")"
  state_update "$project" '
    .active.owned_paths = ((.active.owned_paths // []) + $o | unique)
    | .active.owned_fingerprints = ((.active.owned_fingerprints // {}) + $fp)
    | .updated_at = $at' --argjson o "$owned" --argjson fp "$fps" --arg at "$(now_iso)" 2>/dev/null || true
  journal_append "$project" "late files of the $change worker adopted as its own: $(jq -r 'join(", ")' <<<"$owned")"
}

# dirty_guard_result_json <project> -- typed guard result: clean, dirty with
# paths, or error with a snapshot diagnostic.
dirty_guard_result_json() {
  local project="$1" out err
  out="$(dirty_unowned_paths_json "$project" 2>/dev/null)"
  if ! printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
    err="$(printf '%s' "$out" | jq -r '.snapshot_error // empty' 2>/dev/null || true)"
    [ -n "$err" ] || err="working-tree snapshot failed"
    jq -nc --arg e "$err" '{kind: "error", error: $e}'
    return 0
  fi
  if [ "$out" = "[]" ]; then
    printf '{"kind":"clean"}\n'
    return 0
  fi
  jq -nc --argjson p "$out" '{kind: "dirty", paths: $p}'
}

# state_begin_worker_turn <project> -- snapshot the dirty working tree before a
# worker prompt so the worker's edits can be attributed exactly to that turn.
state_begin_worker_turn() {
  local project="$1" snapshot
  [ -f "$(state_file_for "$project")" ] || return 0
  snapshot="$(worker_dirty_snapshot_json "$project")"
  if ! printf '%s' "$snapshot" | jq -e 'type == "object" and .ok == true' >/dev/null 2>&1; then
    local err
    err="$(printf '%s' "$snapshot" | jq -r '.error // "snapshot failed"' 2>/dev/null || printf 'snapshot failed')"
    state_update "$project" '
      .active = ((.active // {}) + {
        turn_baseline: {
          error: $err,
          ownership_unknown: true,
          owned: (.active.owned_paths // []),
          owned_fingerprints: (.active.owned_fingerprints // {})
        }
      })
      | .prompt_failure = null
      | .updated_at = $at
    ' --arg err "$err" --arg at "$(now_iso)" 2>/dev/null || true
    return 0
  fi
  state_update "$project" '
    .active = ((.active // {}) + {
      turn_started_ms: $ms, last_turn: null,
      turn_baseline: {
        dirty: $dirty,
        owned: (.active.owned_paths // []),
        owned_fingerprints: (.active.owned_fingerprints // {})
      }
    })
    | .prompt_failure = null
    | .updated_at = $at
  ' --argjson dirty "$(printf '%s' "$snapshot" | jq -c '.paths // {}')" --argjson ms "$(now_ms)" --arg at "$(now_iso)" 2>/dev/null || true
}

# state_finish_worker_turn <project> -- attribute only paths changed during the
# worker turn (plus still-dirty previously owned paths) and reset owned_paths
# to that worker-dirty set. Safe to call on crash recovery when a baseline was
# persisted before the worker prompt. Snapshot errors are left fail-closed:
# existing ownership is preserved and the baseline is not cleared on a failed
# current snapshot.
state_finish_worker_turn() {
  local project="$1" baseline current current_paths
  worker_slot_leave
  [ -f "$(state_file_for "$project")" ] || return 0
  baseline="$(state_read_json "$project" | jq -c '.active.turn_baseline // empty' 2>/dev/null || true)"
  [ -n "$baseline" ] && [ "$baseline" != "null" ] || return 0
  if printf '%s' "$baseline" | jq -e '(.error // "") != ""' >/dev/null 2>&1; then
    # Ownership is unknown after a failed turn snapshot. Keep the marker until
    # the non-exempt working tree is clean; a guard pauses on the marker.
    current="$(worker_dirty_snapshot_json "$project")"
    if printf '%s' "$current" | jq -e '.ok == true and (((.paths // {}) | length) == 0)' >/dev/null 2>&1; then
      state_update "$project" '.active.turn_baseline = null | .updated_at = $at' --arg at "$(now_iso)" 2>/dev/null || true
    fi
    return 0
  fi
  current="$(worker_dirty_snapshot_json "$project")"
  if ! printf '%s' "$current" | jq -e 'type == "object" and .ok == true' >/dev/null 2>&1; then
    local err
    err="$(printf '%s' "$current" | jq -r '.error // "finish snapshot failed"' 2>/dev/null || printf 'finish snapshot failed')"
    state_update "$project" '
      .active = ((.active // {}) + {
        turn_baseline: {
          error: $err,
          ownership_unknown: true,
          owned: ($b.owned // []),
          owned_fingerprints: ($b.owned_fingerprints // {})
        }
      })
      | .updated_at = $at
    ' --argjson b "$baseline" --arg err "$err" --arg at "$(now_iso)" 2>/dev/null || true
    return 0
  fi
  current_paths="$(printf '%s' "$current" | jq -c '.paths // {}')"
  state_update "$project" '
    ($b.dirty // {}) as $base
    | ($b.owned // []) as $prev
    | ($b.owned_fingerprints // {}) as $prevfp
    | ($c | keys) as $curpaths
    | ($curpaths | map(select(. as $p |
        (($base | has($p) | not) or ($base[$p] != $c[$p]))))) as $changed
    | ([ $prev[] | select(. as $p |
          ($curpaths | index($p)) != null
          and ($prevfp[$p] // null) != null
          and ($base[$p] // null) == $prevfp[$p]
          and $c[$p] == $prevfp[$p]
        ) ] + $changed | unique) as $owned
    | ($owned | map({key: ., value: $c[.]}) | from_entries) as $ownedfp
    | .active = ((.active // {}) + {
        owned_paths: $owned,
        owned_fingerprints: $ownedfp,
        turn_baseline: null,
        last_turn: {
          started_ms: (.active.turn_started_ms // 0), ended_ms: $ms,
          change: (.active.change // .active_change // ""),
          kind: (.workers[(.worker_turn.role // "")].kind // ""),
          session_id: (.workers[(.worker_turn.role // "")].session_id // "")
        }
      })
    | .updated_at = $at
  ' --argjson b "$baseline" --argjson c "$current_paths" --argjson ms "$(now_ms)" --arg at "$(now_iso)" 2>/dev/null || true
}

# Machine limits and slots (worker turns, test runs); used by the modules above.
# shellcheck source=./boss-machine.sh
. "$(dirname "${BASH_SOURCE[0]}")/boss-machine.sh"
