#!/usr/bin/env bash
# shellcheck disable=SC2034  # this file defines globals the other runtime files read.
# Shared helpers for the boss runtime (bin/boss and its command modules).
# Sourced, never executed directly. Comments and messages are in English.

set -u

BOSS_VERSION="2.14.0"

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
BOSS_AGENT_SETTLE_TIMEOUT_MS="${BOSS_AGENT_SETTLE_TIMEOUT_MS:-7200000}"
BOSS_RUNNER_READY_TIMEOUT_MS="${BOSS_RUNNER_READY_TIMEOUT_MS:-90000}"
BOSS_SUITE_LOCK_TIMEOUT_S="${BOSS_SUITE_LOCK_TIMEOUT_S:-3600}"
BOSS_TEST_TIMEOUT_S="${BOSS_TEST_TIMEOUT_S:-}"
BOSS_MAX_APPLY_FIX_ROUNDS="${BOSS_MAX_APPLY_FIX_ROUNDS:-}"
BOSS_MAX_REVIEW_ROUNDS="${BOSS_MAX_REVIEW_ROUNDS:-}"
BOSS_OPENCODE_SESSION_WAIT_MS="${BOSS_OPENCODE_SESSION_WAIT_MS:-3000}"
BOSS_OPENCODE_PREPROMPT_TIMEOUT_MS="${BOSS_OPENCODE_PREPROMPT_TIMEOUT_MS:-300000}"
BOSS_CODEX_SETTLE_QUIET_MS="${BOSS_CODEX_SETTLE_QUIET_MS:-15000}"
BOSS_CODEX_SETTLE_POLL_MS="${BOSS_CODEX_SETTLE_POLL_MS:-500}"
BOSS_ARTIFACT_GUARD_TIMEOUT_MS="${BOSS_ARTIFACT_GUARD_TIMEOUT_MS:-180000}"
BOSS_ARTIFACT_GUARD_MAX_TIMEOUT_MS="${BOSS_ARTIFACT_GUARD_MAX_TIMEOUT_MS:-}"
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
  out="$(date +%s%3N 2>/dev/null || true)"
  case "$out" in
    *[!0-9]*|"") printf '%s\n' "$(( $(date +%s) * 1000 ))" ;;
    *) printf '%s\n' "$out" ;;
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
        limits.setdefault("max_apply_fix_rounds", 3)
        limits.setdefault("max_review_rounds", 5)
    elif "limits" not in data:
        data["limits"] = {"max_apply_fix_rounds": 3, "max_review_rounds": 5}
    unattended = data.setdefault("unattended", {})
    if isinstance(unattended, dict):
        for key in ("extra_test_fix_windows", "extra_review_windows"):
            unattended.setdefault(key, 0)
            if isinstance(unattended[key], float):
                sys.exit("unattended.%s must be a non-negative integer" % key)
    roles = data.get("roles") if isinstance(data.get("roles"), dict) else {}
    has_boss = isinstance(roles.get("boss"), str) and roles.get("boss") != ""
    agent = data.get("agent")
    if isinstance(agent, dict):
        agent.setdefault("enabled", has_boss)
        agent.setdefault("max_auto_retries", 2)
        agent.setdefault("max_auto_extra_rounds", 2)
        agent.setdefault("heartbeat_s", 600)
    elif "agent" not in data:
        data["agent"] = {
            "enabled": has_boss,
            "max_auto_retries": 2,
            "max_auto_extra_rounds": 2,
            "heartbeat_s": 600,
        }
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
      | select($k | IN("roles", "runners", "models", "tests", "review", "quota", "limits", "unattended", "agent") | not)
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
        | if ($role | IN("plan", "apply", "review", "boss") | not) then
            bad("invalid_role"; "unknown role \($role); use plan, apply, review or boss")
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
            bad("invalid_limits_config"; "limits must be a table with max_apply_fix_rounds and max_review_rounds")
          else
            ($c.limits | to_entries[]
             | .key as $k | .value as $v
             | if ($k | IN("max_apply_fix_rounds", "max_review_rounds") | not) then
                 bad("invalid_limits_config"; "unknown limits setting \($k); use max_apply_fix_rounds or max_review_rounds")
               elif (($v | type) != "number" or $v < 1 or ($v | floor) != $v) then
                 bad("invalid_limits_config"; "limits.\($k) must be a positive integer")
               else empty end)
          end
        else empty end )
    , ( if ($c | has("agent")) and (($c.agent | type) != "object") then
          bad("invalid_agent_config"; "agent must be a table with enabled, max_auto_retries, max_auto_extra_rounds, heartbeat_s and optional notify_command")
        elif ($c | has("agent")) then
          ($c.agent | to_entries[]
           | .key as $k | .value as $v
           | if ($k | IN("enabled", "max_auto_retries", "max_auto_extra_rounds", "heartbeat_s", "notify_command") | not) then
               bad("invalid_agent_config"; "unknown agent setting \($k); use enabled, max_auto_retries, max_auto_extra_rounds, heartbeat_s or notify_command")
             elif $k == "enabled" and ($v | type) != "boolean" then
               bad("invalid_agent_config"; "agent.enabled must be true or false")
             elif ($k == "max_auto_retries" or $k == "max_auto_extra_rounds") and (($v | type) != "number" or $v < 0 or ($v | floor) != $v) then
               bad("invalid_agent_config"; "agent.\($k) must be a non-negative integer")
             elif $k == "heartbeat_s" and (($v | type) != "number" or $v < 1 or ($v | floor) != $v) then
               bad("invalid_agent_config"; "agent.heartbeat_s must be a positive integer")
             elif $k == "notify_command" and (($v | type) != "string" or ($v | str | not)) then
               bad("invalid_agent_config"; "agent.notify_command must be a non-empty command string")
             else empty end)
        else empty end )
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

# config_agent_json [<project>] [<config-json>] -- resolved [agent] policy with
# defaults applied. Agent policy is enabled by default only when roles.boss is
# configured; explicit enabled = false disables autonomous decisions.
config_agent_explicit_disabled() {
  local project="$1" path
  path="$(project_config_path "$project")"
  [ -f "$path" ] || return 1
  python3 - "$path" <<'PY' >/dev/null 2>&1
import sys
try:
    import tomllib
except ModuleNotFoundError:
    sys.exit(1)
try:
    with open(sys.argv[1], "rb") as f:
        data = tomllib.load(f)
except Exception:
    sys.exit(1)
agent = data.get("agent")
sys.exit(0 if isinstance(agent, dict) and agent.get("enabled") is False else 1)
PY
}

config_agent_json() {
  local project="$1" cfg="${2:-}"
  if [ -z "$cfg" ]; then
    cfg="$(config_json "$project")" || return 1
  fi
  printf '%s' "$cfg" | jq -c '
    . as $c
    | ($c.agent // {}) as $a
    | {
        enabled: (if ($a | has("enabled")) then $a.enabled
                  else (($c.roles // {}).boss // "") != "" end),
        max_auto_retries: ($a.max_auto_retries // 2),
        max_auto_extra_rounds: ($a.max_auto_extra_rounds // 2),
        heartbeat_s: ($a.heartbeat_s // 600),
        notify_command: (if (($a.notify_command // "") | length) > 0 then $a.notify_command else null end),
        boss_runner: (if (($c.roles // {}).boss // "") == "" then null else $c.roles.boss end)
      }'
}

# config_limits_json [<project>] [<config-json>] -- resolved loop limits with
# project defaults and per-process environment overrides applied.
config_limits_json() {
  local project="$1" cfg="${2:-}" apply_v review_v
  if [ -z "$cfg" ]; then
    cfg="$(config_json "$project")" || return 1
  fi
  apply_v="$(printf '%s' "$cfg" | jq -r '.limits.max_apply_fix_rounds // 3')"
  review_v="$(printf '%s' "$cfg" | jq -r '.limits.max_review_rounds // 5')"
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
  jq -nc --argjson apply "$apply_v" --argjson review "$review_v" \
    '{max_apply_fix_rounds: $apply, max_review_rounds: $review}'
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
# snapshot > queue entry override > project [roles]. The boss role stays
# project-global. Prints nothing when no runner is configured for the role.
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
  resolve_runner_json "$project" "$name"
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
  local role="$1" runner="$2" kind model effort variant agent profile mode settings
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  model="$(printf '%s' "$runner" | jq -r '.model // empty')"
  effort="$(printf '%s' "$runner" | jq -r '.effort // empty')"
  variant="$(printf '%s' "$runner" | jq -r '.variant // empty')"
  agent="$(printf '%s' "$runner" | jq -r '.agent // empty')"
  profile="$(printf '%s' "$runner" | jq -r '.profile // empty')"
  case "$kind" in
    codex)
      codex_start_args "$runner"
      ;;
    claude)
      local args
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
  printf 'Explore the change and settle the open questions with the operator, each with a recommendation.\n'
  printf 'Then run %s %s and write the proposal, design, specs and tasks.\n' "$propose" "$scope"
}

explore_prompt_for() {
  local kind="$1" change="$2" explore propose
  explore="$(engine_command "$kind" explore)" || return 1
  propose="$(engine_command "$kind" propose)" || return 1
  printf '%s %s\n' "$explore" "$change"
  printf 'Explore the change "%s" in this project and create or update its OpenSpec artifacts.\n' "$change"
  printf 'Write openspec/changes/%s/proposal.md, specs/<capability>/spec.md, design.md and tasks.md using %s %s.\n' "$change" "$propose" "$change"
  printf 'Do not implement code in this turn; only the change artifacts belong to the exploration.\n'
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
  printf 'End your turn when the change is applied or you are blocked, and report what remains.\n'
}

compose_explore_prompt() {
  local kind="$1" change="$2"
  explore_prompt_for "$kind" "$change"
}

compose_test_fix_prompt() {
  local project="$1" change="$2" result="$3" count="$4" log_tail="$5" test_cmd="$6"
  printf 'The test gate for change "%s" did not pass (result: %s, executed tests: %s).\n' "$change" "$result" "${count:-unknown}"
  acceptance_suite_instruction "$project" "$test_cmd"
  printf 'Fix the implementation; the boss runtime reruns the acceptance gate after your turn.\n'
  printf 'Test output tail:\n%s\n' "$log_tail"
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
  local change="$1" root="$2" sha="$3" review_json="$4" review_md="$5" gate_evidence="${6:-}"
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
  printf 'Write %s as JSON {"verdict":"clean"|"findings","findings":[],"reviewed_sha":"%s"} and %s as Markdown starting with "# Independent review by <model> - not a verdict".\n' "$review_json" "$sha" "$review_md"
  printf 'End your turn after writing both files.\n'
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
# -- resolve an OpenCode session for <dir>. A session matches when it is not in
# the pre-start id snapshot (when one is given) or its created/updated time is
# at/after <since-ms>. Polls until <timeout-ms>. Returns 0 and prints the id,
# 1 when the CLI is available but no session matched, or 2 when the CLI/server
# is unavailable.
opencode_resolve_session_id() {
  local dir="$1" since="${2:-0}" before="${3:-[]}" timeout_ms="${4:-0}"
  local deadline seen_available=0 list id dir_real now
  case "$since" in ''|*[!0-9]*) since=0 ;; esac
  case "$timeout_ms" in ''|*[!0-9]*) timeout_ms=0 ;; esac
  if ! printf '%s' "$before" | jq -e 'type == "array" or . == null' >/dev/null 2>&1; then
    before='[]'
  fi
  dir_real="$(canonical_path "$dir" 2>/dev/null || printf '%s' "$dir")"
  deadline=$(( $(now_ms) + timeout_ms ))
  while :; do
    if list="$(opencode_session_list_json "$dir")"; then
      seen_available=1
      id="$(printf '%s' "$list" | jq -r --arg dir "$dir" --arg real "$dir_real" \
        --argjson since "$since" --argjson before "$before" '
        ($before // null) as $b
        | [ .[]? | select(type == "object")
            | select((.id // "") != "")
            | select(((.directory // "") == $dir) or ((.directory // "") == $real))
            | . as $s
            | select(
                if $b == null then
                  (((($s.updated // $s.created // 0) | tonumber? // 0)) >= $since)
                else
                  (($b | index($s.id)) == null)
                  or (((($s.updated // $s.created // 0) | tonumber? // 0)) >= $since)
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
  local sid="$1" timeout="${2:-$BOSS_OPENCODE_PREPROMPT_TIMEOUT_MS}"
  local deadline first_deadline detail busy=null idle=null active_rc=2 job_count=null seen=0 diag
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

# wait_opencode_settle <session-id> [<timeout-ms>] [<prompt-start-ms>] [nonce] [<project>]
# -- wait for a delivered prompt to reach a post-delivery idle boundary with
# no active execution and no running session-owned background job. When the
# prompt cannot be proven from readable history, a terminal succeeded/idle
# session that is inactive with zero jobs may settle via two confirmed polls.
# Returns 0 settled, 1 timeout, 2 unreadable/unbound evidence.
wait_opencode_settle() {
  local sid="$1" timeout="${2:-$BOSS_AGENT_SETTLE_TIMEOUT_MS}" prompt_start="${3:-}" nonce="${4:-${BOSS_LAST_PROMPT_NONCE:-}}" cwd="${5:-}"
  local deadline start_ms first_deadline detail busy idle outcome seen=0 now
  local active_rc job_count job_floor=0 evidence delivered delivered_at delivered_id idle_at idle_id idle_outcome
  local evidence_delivered_by message_count pages_read history_capped elapsed_ms
  local delivered_ready fallback_ready sig confirmed_sig="" diag path reason
  local persist_interval="${BOSS_OPENCODE_SETTLE_DIAGNOSTIC_INTERVAL_MS:-5000}" last_persist_ms=0 last_persist_sig="" ev_sig journal_line
  local delivered_by fallback_flag active_flag now_start
  case "$persist_interval" in ''|*[!0-9]*|0) persist_interval=5000 ;; esac
  BOSS_OPENCODE_SETTLE_PATH=""
  case "$prompt_start" in
    ''|*[!0-9]*) start_ms=$(( $(now_ms) - 5000 )) ;;
    *) start_ms="$prompt_start" ;;
  esac
  now_start="$(now_ms)"
  deadline=$(( now_start + timeout ))
  first_deadline=$(( $(now_ms) + 2000 ))
  while :; do
    now="$(now_ms)"
    [ "$now" -lt "$deadline" ] || break
    elapsed_ms=$(( now - now_start ))
    [ "$elapsed_ms" -ge 0 ] || elapsed_ms=0
    detail="$(opencode_session_detail_json "$sid")"
    if printf '%s' "$detail" | jq -e --arg sid "$sid" '.id == $sid' >/dev/null 2>&1; then
      seen=1
      busy="$(printf '%s' "$detail" | jq -r '.time.busy // 0' 2>/dev/null || printf 0)"
      idle="$(printf '%s' "$detail" | jq -r '.time.idle // 0' 2>/dev/null || printf 0)"
      outcome="$(printf '%s' "$detail" | jq -r '.outcome // empty' 2>/dev/null || true)"
      case "$busy" in ''|*[!0-9]*) busy=0 ;; esac
      case "$idle" in ''|*[!0-9]*) idle=0 ;; esac
      opencode_session_is_active "$sid"; active_rc=$?
      active_flag="$([ "$active_rc" -eq 0 ] && printf true || printf false)"
      if [ "$active_rc" -eq 2 ]; then
        BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$(opencode_settle_diagnostic_make "unreadable_active" "$sid" "null" "null" "null" "null" "null" "$busy" "$idle" "" "" "" "$outcome" "" "" "" "$elapsed_ms" "false" "$start_ms" "")"
        return 2
      fi
      if ! job_count="$(opencode_session_running_job_count "$sid")"; then
        BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$(opencode_settle_diagnostic_make "unreadable_jobs" "$sid" "$active_flag" "null" "null" "null" "null" "$busy" "$idle" "" "" "" "$outcome" "" "" "" "$elapsed_ms" "false" "$start_ms" "")"
        return 2
      fi
      if ! evidence="$(opencode_session_turn_evidence_json "$sid" "$start_ms" "$nonce")"; then
        BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$(opencode_settle_diagnostic_make "unreadable_messages" "$sid" "$active_flag" "$job_count" "null" "null" "null" "$busy" "$idle" "" "" "" "$outcome" "" "" "" "$elapsed_ms" "false" "$start_ms" "")"
        return 2
      fi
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
      if [ "$job_count" -gt 0 ]; then
        job_floor="$now"
      fi
      delivered_ready=0
      fallback_ready=0
      if [ "$active_rc" -eq 1 ] && [ "$job_count" -eq 0 ]; then
        if [ "$delivered" = "true" ] && [ -n "$idle_at" ] && [ "$idle" -ge "$busy" ] &&
           { [ "$job_floor" -eq 0 ] || [ "$idle_at" -ge "$job_floor" ]; }; then
          delivered_ready=1
        elif [ "$delivered" != "true" ] && [ "$outcome" = "succeeded" ] &&
             [ "$idle" -gt 0 ] && [ "$idle" -ge "$start_ms" ] && [ "$idle" -ge "$busy" ]; then
          fallback_ready=1
        fi
      fi
      if [ "$delivered_ready" -eq 1 ]; then
        sig="${delivered_id:-$delivered_at}:${idle_id:-$idle_at}:${idle_outcome}"
        delivered_by="${evidence_delivered_by:-prompt}"
        fallback_flag="false"
        reason="delivered"
      elif [ "$fallback_ready" -eq 1 ]; then
        sig="terminal-session:${outcome}:${busy}:${idle}:${idle_at}:${idle_outcome}"
        delivered_by="terminal-session"
        fallback_flag="true"
        reason="settled_fallback"
      else
        sig=""
      fi
      if [ -n "$sig" ] && [ "$sig" = "$confirmed_sig" ]; then
        if [ "$delivered_ready" -eq 1 ]; then
          path="delivered"
        else
          path="terminal-session"
        fi
        diag="$(opencode_settle_diagnostic_make "$reason" "$sid" "$active_flag" "$job_count" "$delivered" "$delivered_at" "$idle_at" "$busy" "$idle" "" "$delivered_by" "$idle_outcome" "$outcome" "$message_count" "$pages_read" "$history_capped" "$elapsed_ms" "$fallback_flag" "$start_ms" "true")"
        BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$diag"
        BOSS_OPENCODE_SETTLE_PATH="$path"
        return 0
      fi
      confirmed_sig="$sig"
      if [ "$fallback_ready" -eq 1 ]; then
        delivered_by="terminal-session"
        fallback_flag="true"
      elif [ "$delivered" = "true" ]; then
        delivered_by="${evidence_delivered_by:-prompt}"
        fallback_flag="false"
      else
        delivered_by=""
        fallback_flag="false"
      fi
      diag="$(opencode_settle_diagnostic_make "unsettled" "$sid" "$active_flag" "$job_count" "$delivered" "$delivered_at" "$idle_at" "$busy" "$idle" "" "$delivered_by" "$idle_outcome" "$outcome" "$message_count" "$pages_read" "$history_capped" "$elapsed_ms" "$fallback_flag" "$start_ms" "false")"
      BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$diag"
      if [ -n "$cwd" ] && [ -f "$(state_file_for "$cwd")" ]; then
        ev_sig="$(printf '%s' "$diag" | jq -c 'del(.elapsed_ms)' 2>/dev/null || printf '%s' "$diag")"
        if [ "$last_persist_ms" -eq 0 ] || [ "$ev_sig" != "$last_persist_sig" ] ||
           [ "$now" -ge "$(( last_persist_ms + persist_interval ))" ]; then
          opencode_settle_diagnostic_record "$cwd" "$diag"
          if [ "$last_persist_ms" -eq 0 ] || [ "$ev_sig" != "$last_persist_sig" ]; then
            journal_line="$(opencode_settle_diagnostic_journal_line "$diag")"
            [ -n "$journal_line" ] && journal_append "$cwd" "$journal_line"
          fi
          last_persist_ms="$now"
          last_persist_sig="$ev_sig"
        fi
      fi
    elif [ "$seen" -eq 0 ] && [ "$(now_ms)" -ge "$first_deadline" ]; then
      BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$(opencode_settle_diagnostic_make "session_unreadable" "$sid" "null" "null" "null" "null" "null" "null" "null" "" "" "" "" "" "" "" "$elapsed_ms" "false" "$start_ms" "")"
      return 2
    fi
    sleep 0.5 2>/dev/null || sleep 1
  done
  if [ "$seen" -eq 0 ]; then
    BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$(opencode_settle_diagnostic_make "session_unreadable" "$sid" "null" "null" "null" "null" "null" "null" "null" "" "" "" "" "" "" "" "$elapsed_ms" "false" "$start_ms" "")"
    return 2
  fi
  diag="$(opencode_settle_diagnostic_make "timeout" "$sid" \
    "$([ "${active_rc:-2}" -eq 0 ] && printf true || printf false)" "${job_count:-null}" "${delivered:-}" "${delivered_at:-}" "${idle_at:-}" "${busy:-null}" "${idle:-null}" "" \
    "${delivered_by:-}" "${idle_outcome:-}" "${outcome:-}" "${message_count:-}" "${pages_read:-}" "${history_capped:-}" "$elapsed_ms" "${fallback_flag:-false}" "$start_ms" "false")"
  BOSS_OPENCODE_SETTLE_DIAGNOSTIC="$diag"
  log "warning: OpenCode session $sid did not settle within ${timeout}ms"
  return 1
}

# opencode_worker_backfill <project> <key> <worker-json> <cwd> <since-ms>
# [<timeout-ms>] -- resolve and persist an OpenCode session id for a worker
# when it is missing. Prints the (possibly updated) worker JSON and returns 0
# when a session id is known, 1 when the CLI is available but unresolved, or 2
# when the CLI/server is unavailable. The worker JSON is printed in all cases.
opencode_worker_backfill() {
  local project="$1" key="$2" worker="$3" cwd="$4" since="${5:-0}" timeout_ms="${6:-$BOSS_OPENCODE_SESSION_WAIT_MS}"
  local sid rc=0
  sid="$(worker_opencode_session_id "$worker")"
  if [ -z "$sid" ]; then
    sid="$(opencode_resolve_session_id "$cwd" "$since" null "$timeout_ms")" || rc=$?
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

# start_worker_tab_once <project> <role> <runner-json> <label> <agent> <cwd>
# -- one native Herdr tab create/start/readiness attempt.
start_worker_tab_once() {
  local project="$1" role="$2" runner="$3" label="$4" agent="$5" cwd="$6"
  local kind runner_name model effort ws pane tab created env_line out rc code deadline started=0 msg pane_text tail_json dialog_json extra
  local opencode_before="[]" opencode_session="" opencode_started_ms=""
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  runner_name="$(printf '%s' "$runner" | jq -r '.name // empty')"
  model="$(printf '%s' "$runner" | jq -r '.model // empty')"
  effort="$(printf '%s' "$runner" | jq -r '.effort // empty')"
  [ -n "$kind" ] || die_json "invalid_runner_kind" "runner '$runner_name' has no native kind"
  if [ "$kind" = "opencode" ]; then
    opencode_before="$(opencode_session_ids_json_for_dir "$cwd")"
    opencode_started_ms="$(now_ms)"
  fi
  ws="$(ensure_workspace "$project" "$(basename "$project")")"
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
    [ "$code" = "agent_pane_busy" ] || break
    [ "$(now_ms)" -lt "$deadline" ] || break
    log "agent start for $agent hit a busy pane; retrying"
    sleep 0.2 2>/dev/null || sleep 1
  done
  if [ "$started" -ne 1 ]; then
    pane_text="$(exec 8>&-; herdr pane read "$pane" --source visible --lines 15 2>/dev/null || true)"
    tail_json="$(printf '%s' "$pane_text" | grep -v '^[[:space:]]*$' | tail -n 15 | jq -Rs . 2>/dev/null || printf null)"
    dialog_json="$(claude_start_dialog_json "$pane_text" 2>/dev/null || true)"
    herdr tab close "$tab" 8>&- >/dev/null 2>&1 || true
    code="$(printf '%s' "$out" | jq -r '.error.code // ""' 2>/dev/null || true)"
    msg="agent '$agent' failed to start: ${code:-exit_status}"
    extra="$(herdr_error_extra "$out")"
    extra="$(printf '%s' "$extra" | jq -c --arg kind "$kind" --arg runner "$runner_name" --arg pane "$pane" --arg tab "$tab" --argjson tail "$tail_json" \
      '. + {kind: $kind, runner: $runner, pane_id: $pane, tab_id: $tab, pane_tail: $tail}')"
    if [ -n "$dialog_json" ]; then
      extra="$(printf '%s' "$extra" | jq -c --argjson d "$dialog_json" '. + $d')"
      msg="$msg; $(printf '%s' "$dialog_json" | jq -r '.remedy')"
    fi
    die_json "agent_not_ready" "$msg (pane $pane, tab $tab closed)" "$extra"
  fi

  if ! out="$(exec 8>&-; herdr agent wait "$agent" --until idle --timeout "$BOSS_AGENT_TUI_TIMEOUT_MS" 2>&1)"; then
    herdr tab close "$tab" 8>&- >/dev/null 2>&1 || true
    die_json "agent_not_ready" "agent '$agent' not ready before prompting (pane $pane)" \
      "$(herdr_error_extra "$out" | jq -c --arg kind "$kind" --arg runner "$runner_name" '. + {kind: $kind, runner: $runner}')"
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
    if [ -n "$sid" ]; then
      wait_opencode_idle_boundary "$sid" "$BOSS_OPENCODE_PREPROMPT_TIMEOUT_MS" || pre_rc=$?
      if [ "$pre_rc" -ne 0 ]; then
        diag="${BOSS_OPENCODE_SETTLE_DIAGNOSTIC:-}"
        opencode_settle_diagnostic_record "$cwd" "$diag"
        if [ "$pre_rc" -eq 1 ]; then
          log "OpenCode session $sid did not become idle before prompting"
          prompt_error_json "worker_settle_timeout" "OpenCode session $sid did not become idle before sending prompt to $agent" "$diag"
          return 3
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
            if (path.startswith(".boss/") or path.startswith("reviews/")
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

# wait_codex_settle_evidence <target> <deadline-ms> [<prompt-start-ms>]
# [<cwd>] [<terminal-at-ms>] -- after Herdr reports terminal for a Codex
# worker, require bounded quiet/complete evidence from the bound session
# rollout and project file activity. Falls back to Herdr immediately when no
# evidence source is readable. Records evidence in settle_diagnostic/journal.
# Returns 0 settled, 1 timeout.
wait_codex_settle_evidence() {
  local target="$1" deadline="$2" prompt_start="${3:-}" cwd="${4:-}" terminal_at="${5:-}"
  local quiet_ms="${BOSS_CODEX_SETTLE_QUIET_MS:-15000}" poll_ms="${BOSS_CODEX_SETTLE_POLL_MS:-500}"
  case "$quiet_ms" in ''|*[!0-9]*) quiet_ms=15000 ;; esac
  case "$poll_ms" in ''|*[!0-9]*|0) poll_ms=500 ;; esac
  case "$prompt_start" in ''|*[!0-9]*) prompt_start=0 ;; esac
  case "$terminal_at" in ''|*[!0-9]*|0) terminal_at="$(now_ms)" ;; esac
  local session_id="" change="" now state herdr_terminal=1 terminal_since="$terminal_at"
  local session_json session_readable=false session_last="" session_type="" turn_complete=false
  local project_json project_readable=false project_last="" artifact_latest="" changed_latest=""
  local last_activity=0 quiet_since="$terminal_at" quiet_for=0 active=false
  local reason="" rc=0 source="herdr" diag journal_line
  if [ -n "$cwd" ] && [ -f "$(state_file_for "$cwd")" ]; then
    change="$(state_read_json "$cwd" | jq -r '.active_change // .active.change // empty' 2>/dev/null || true)"
  fi
  while :; do
    now="$(now_ms)"
    state="$(agent_state_of "$target")"
    if [ "$state" = "working" ]; then
      herdr_terminal=0
      terminal_since=""
    elif [ "$herdr_terminal" -eq 0 ] || [ -z "$terminal_since" ]; then
      herdr_terminal=1
      terminal_since="$now"
    fi
    if [ -z "$session_id" ]; then
      session_id="$(agent_session_of "$target" 2>/dev/null || true)"
    fi
    session_json="$(codex_session_settle_json "$session_id" "$prompt_start")"
    session_readable="$(printf '%s' "$session_json" | jq -r '.readable // false' 2>/dev/null || printf false)"
    session_last="$(printf '%s' "$session_json" | jq -r '.last_activity_ms // empty' 2>/dev/null || true)"
    session_type="$(printf '%s' "$session_json" | jq -r '.last_record_type // empty' 2>/dev/null || true)"
    turn_complete="$(printf '%s' "$session_json" | jq -r '.turn_complete // false' 2>/dev/null || printf false)"
    project_json="$(project_turn_activity_json "$cwd" "$change" "$prompt_start")"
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
    if [ "$state" = "working" ]; then
      active=true
      quiet_since="$now"
      quiet_for=0
    else
      active=false
      quiet_since="$terminal_since"
      if [ "$last_activity" -gt "$quiet_since" ]; then quiet_since="$last_activity"; fi
      quiet_for=$(( now - quiet_since ))
      if [ "$quiet_for" -lt 0 ]; then quiet_for=0; fi
    fi
    if [ "$session_readable" = "true" ] && [ "$project_readable" = "true" ]; then
      source="codex_session+project"
    elif [ "$session_readable" = "true" ]; then
      source="codex_session"
    elif [ "$project_readable" = "true" ]; then
      source="project"
    else
      source="herdr"
    fi
    if [ "$herdr_terminal" -eq 1 ] && [ "$session_readable" != "true" ] && [ "$project_readable" != "true" ]; then
      reason="herdr_fallback"
      rc=0
      break
    fi
    if [ "$herdr_terminal" -eq 1 ] && [ "$turn_complete" = "true" ]; then
      reason="turn_complete"
      rc=0
      break
    fi
    if [ "$herdr_terminal" -eq 1 ] && [ "$active" != "true" ] && [ "$quiet_for" -ge "$quiet_ms" ]; then
      reason="quiet"
      rc=0
      break
    fi
    if [ "$now" -ge "$deadline" ]; then
      reason="timeout"
      rc=1
      break
    fi
    sleep_ms "$poll_ms"
  done
  diag="$(jq -nc \
    --arg reason "$reason" --arg source "$source" \
    --arg sid "$session_id" --arg sr "$session_readable" \
    --arg sl "$session_last" --arg st "$session_type" --arg tc "$turn_complete" \
    --arg pr "$project_readable" --arg pl "$project_last" \
    --arg al "$artifact_latest" --arg cl "$changed_latest" \
    --arg la "$last_activity" --arg qf "$quiet_for" --arg qw "$quiet_ms" \
    --arg hs "$state" --arg ps "$prompt_start" \
    --arg active "$active" --arg kind "codex" '
    def val:
      if . == "" or . == "null" then null
      elif . == "true" then true
      elif . == "false" then false
      else (tonumber? // .) end;
    {reason: $reason, kind: "codex", source: $source,
     session_id: (if $sid == "" then null else $sid end),
     session_readable: ($sr | val),
     session_last_activity_at: ($sl | val),
     session_last_record_type: (if $st == "" then null else $st end),
     turn_complete: ($tc | val),
     project_readable: ($pr | val),
     project_last_activity_at: ($pl | val),
     artifact_latest_ms: ($al | val),
     changed_latest_ms: ($cl | val),
     last_activity_at: ($la | val),
     quiet_for_ms: ($qf | val),
     quiet_window_ms: ($qw | val),
     herdr_state: (if $hs == "" then null else $hs end),
     active: ($active | val),
     prompt_start_ms: ($ps | val)}' 2>/dev/null)" || diag="{}"
  BOSS_CODEX_SETTLE_DIAGNOSTIC="$diag"
  opencode_settle_diagnostic_record "$cwd" "$diag"
  if [ -n "$cwd" ] && [ -d "$cwd/.boss" ]; then
    journal_line="$(printf '%s' "$diag" | jq -r '
      "Codex worker settle evidence: reason=\(.reason // "unknown") source=\(.source // "unknown") session_readable=\(.session_readable // false) last_activity_at=\(.last_activity_at // "unknown") quiet_for_ms=\(.quiet_for_ms // 0) turn_complete=\(.turn_complete // false) herdr_state=\(.herdr_state // "unknown") artifact_latest_ms=\(.artifact_latest_ms // "unknown")"' 2>/dev/null || true)"
    [ -n "$journal_line" ] && journal_append "$cwd" "$journal_line"
  fi
  if [ "$rc" -ne 0 ]; then
    log "warning: Codex worker $target did not produce quiet/complete settle evidence before the timeout"
  fi
  return "$rc"
}

# guard_plan_artifacts <project> <change> -- bounded artifact guard after the
# explore plan worker settles. Polls worker/session/file activity while required
# artifacts are incomplete, advances when artifacts become ready, pauses with
# artifacts_missing only once the worker is quiet, and returns a timeout when
# activity continues until the bounded deadline. Prints a guard evidence JSON
# object. Returns 0 ready, 1 timeout, 2 quiet with artifacts missing.
guard_plan_artifacts() {
  local project="$1" change="$2"
  local timeout="$BOSS_ARTIFACT_GUARD_TIMEOUT_MS" max_timeout="${BOSS_ARTIFACT_GUARD_MAX_TIMEOUT_MS:-}"
  local poll_ms="$BOSS_ARTIFACT_GUARD_POLL_MS"
  local quiet_ms="$BOSS_CODEX_SETTLE_QUIET_MS" effective_quiet
  case "$timeout" in ''|*[!0-9]*|0) timeout=180000 ;; esac
  case "$max_timeout" in ''|*[!0-9]*|0) max_timeout=$(( timeout * 4 )) ;; esac
  if [ "$max_timeout" -lt "$timeout" ]; then max_timeout="$timeout"; fi
  case "$poll_ms" in ''|*[!0-9]*|0) poll_ms=500 ;; esac
  case "$quiet_ms" in ''|*[!0-9]*) quiet_ms=15000 ;; esac
  local state worker kind agent pane_id target session_id prompt_start
  local started_at start_ms deadline max_deadline now activity_mark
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
  max_deadline=$(( start_ms + max_timeout ))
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
      extend_candidate=$(( now + timeout ))
      if [ "$extend_candidate" -gt "$max_deadline" ]; then extend_candidate="$max_deadline"; fi
      if [ "$extend_candidate" -gt "$deadline" ]; then deadline="$extend_candidate"; fi
    else
      active=false
      quiet_since="$start_ms"
      if [ "$last_activity" -gt "$quiet_since" ]; then quiet_since="$last_activity"; fi
      quiet_for=$(( now - quiet_since ))
      if [ "$quiet_for" -lt 0 ]; then quiet_for=0; fi
      if [ "$last_activity" -gt "$activity_mark" ]; then
        activity_mark="$last_activity"
        extend_candidate=$(( now + timeout ))
        if [ "$extend_candidate" -gt "$max_deadline" ]; then extend_candidate="$max_deadline"; fi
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
          outcome="worker_settle_timeout"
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
        outcome="worker_settle_timeout"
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
    --argjson max_timeout "$max_timeout" --argjson extended "$extended_ms" \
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
     elapsed_ms: $elapsed, timeout_ms: $timeout, max_timeout_ms: $max_timeout,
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

# wait_worker_settle <agent-or-pane> [<timeout-ms>] [<kind>] [<session-id>]
# [<prompt-start-ms>] [<cwd>] -- wait until the native agent settles
# (idle/done/blocked). OpenCode mini keeps Herdr's status idle during a turn,
# so for kind=opencode wait on the OpenCode session timing record instead.
# Codex requires bounded quiet/complete evidence after Herdr reports terminal.
# Returns 0 on settlement, 1 on timeout, and 2 when a real OpenCode runtime
# cannot bind the worker to a readable session; the Herdr fallback is only for
# stub environments where the OpenCode session list is unavailable.
wait_worker_settle() {
  local target="$1" timeout="${2:-$BOSS_AGENT_SETTLE_TIMEOUT_MS}" kind="${3:-}" sid="${4:-}"
  local prompt_start="${5:-}" cwd="${6:-}" nonce="${BOSS_LAST_PROMPT_NONCE:-}"
  local out rc state deadline settle_start terminal_at
  if [ "$kind" = "opencode" ]; then
    local oc_rc=0 available=0 resolved="" diag journal_line
    if [ -n "$sid" ]; then
      wait_opencode_settle "$sid" "$timeout" "$prompt_start" "$nonce" "$cwd" || oc_rc=$?
      if [ "$oc_rc" -eq 0 ]; then
        opencode_settle_finish_success "$cwd"
        return 0
      fi
      if [ "$oc_rc" -eq 1 ]; then
        diag="${BOSS_OPENCODE_SETTLE_DIAGNOSTIC:-}"
        opencode_settle_diagnostic_record "$cwd" "$diag"
        if [ -n "$cwd" ] && [ -d "$cwd/.boss" ] && [ -n "$diag" ]; then
          journal_line="$(opencode_settle_diagnostic_journal_line "$diag")"
          [ -n "$journal_line" ] && journal_append "$cwd" "$journal_line"
        fi
        return 1
      fi
      # rc 2: the API did not know this id; check whether a real runtime is
      # present before deciding between resolution and the stub fallback.
    fi
    if [ -n "$cwd" ] && opencode_session_list_json "$cwd" >/dev/null 2>&1; then
      available=1
    fi
    if [ "$available" -eq 1 ]; then
      case "$prompt_start" in ''|*[!0-9]*) prompt_start="$(now_ms)" ;; esac
      if [ -z "$sid" ]; then
        resolved="$(opencode_resolve_session_id "$cwd" "$prompt_start" null "$BOSS_OPENCODE_SESSION_WAIT_MS" 2>/dev/null || true)"
      fi
      if [ -z "$sid" ] && [ -n "$resolved" ]; then
        sid="$resolved"
      fi
      if [ -n "$sid" ]; then
        oc_rc=0
        wait_opencode_settle "$sid" "$timeout" "$prompt_start" "$nonce" "$cwd" || oc_rc=$?
        if [ "$oc_rc" -eq 0 ]; then
          opencode_settle_finish_success "$cwd"
          return 0
        fi
        if [ "$oc_rc" -eq 1 ]; then
          diag="${BOSS_OPENCODE_SETTLE_DIAGNOSTIC:-}"
          opencode_settle_diagnostic_record "$cwd" "$diag"
          if [ -n "$cwd" ] && [ -d "$cwd/.boss" ] && [ -n "$diag" ]; then
            journal_line="$(opencode_settle_diagnostic_journal_line "$diag")"
            [ -n "$journal_line" ] && journal_append "$cwd" "$journal_line"
          fi
          return 1
        fi
      fi
      diag="${BOSS_OPENCODE_SETTLE_DIAGNOSTIC:-}"
      opencode_settle_diagnostic_record "$cwd" "$diag"
      if [ -n "$cwd" ] && [ -d "$cwd/.boss" ] && [ -n "$diag" ]; then
        journal_line="$(opencode_settle_diagnostic_journal_line "$diag")"
        [ -n "$journal_line" ] && journal_append "$cwd" "$journal_line"
      fi
      log "error: cannot settle OpenCode worker $target: no readable session timing record"
      return 2
    fi
    # OpenCode session listing is unavailable (stub/test runtime): fall back
    # to the native Herdr settle wait below.
  fi
  settle_start="$(now_ms)"
  deadline=$(( settle_start + timeout ))
  terminal_at=0
  if out="$(exec 8>&-; herdr agent wait "$target" --until idle --until "done" --until blocked --timeout "$timeout" 2>&1)"; then
    terminal_at="$(now_ms)"
  else
    state="$(agent_state_of "$target")"
    case "$state" in
      idle|done|blocked|"") terminal_at="$(now_ms)" ;;
    esac
  fi
  if [ "$terminal_at" -eq 0 ]; then
    while [ "$(now_ms)" -lt "$deadline" ]; do
      state="$(agent_state_of "$target")"
      case "$state" in
        idle|done|blocked|"") terminal_at="$(now_ms)"; break ;;
        working|unknown) ;;
      esac
      sleep 0.2 2>/dev/null || sleep 1
    done
  fi
  if [ "$terminal_at" -eq 0 ]; then
    if [ "$kind" = "codex" ]; then
      local to_diag
      to_diag="$(jq -nc --arg hs "${state:-unknown}" --arg ps "${prompt_start:-0}" --arg qw "${BOSS_CODEX_SETTLE_QUIET_MS:-15000}" '
        def val: if . == "" or . == "null" then null elif . == "true" then true elif . == "false" then false else (tonumber? // .) end;
        {reason:"timeout", kind:"codex", source:"herdr", session_id:null,
         session_readable:false, session_last_activity_at:null,
         session_last_record_type:null, turn_complete:false,
         project_readable:false, project_last_activity_at:null,
         artifact_latest_ms:null, changed_latest_ms:null,
         last_activity_at:null, quiet_for_ms:0, quiet_window_ms:($qw | val),
         herdr_state:$hs, active:true, prompt_start_ms:($ps | val)}' 2>/dev/null || printf '{}')"
      BOSS_CODEX_SETTLE_DIAGNOSTIC="$to_diag"
      opencode_settle_diagnostic_record "$cwd" "$to_diag"
      if [ -n "$cwd" ] && [ -d "$cwd/.boss" ]; then
        journal_append "$cwd" "Codex worker settle evidence: reason=timeout source=herdr session_readable=false last_activity_at=unknown quiet_for_ms=0 turn_complete=false herdr_state=${state:-unknown}"
      fi
    fi
    log "warning: agent $target did not settle within ${timeout}ms (last state: ${state:-unknown})"
    return 1
  fi
  if [ "$kind" = "codex" ]; then
    wait_codex_settle_evidence "$target" "$deadline" "$prompt_start" "$cwd" "$terminal_at" || return $?
  fi
  return 0
}

close_worker_tabs() {
  local project="$1" state_file tab
  state_file="$(state_file_for "$project")"
  [ -f "$state_file" ] || return 0
  while IFS= read -r tab; do
    [ -n "$tab" ] && close_tab "$tab"
  done < <(jq -r '
    [ ((.workers // {}) | to_entries[] | select(.key != "boss") | .value | objects | .tab_id // empty),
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

state_dir_for() { printf '%s/.boss\n' "$1"; }
state_file_for() { printf '%s/.boss/state.json\n' "$1"; }
journal_file_for() { printf '%s/.boss/journal.md\n' "$1"; }
queue_file_for() { printf '%s/openspec/queue.md\n' "$1"; }
goal_file_for() { printf '%s/openspec/goal.md\n' "$1"; }
stop_file_for() { printf '%s/.boss/stop\n' "$1"; }
run_lock_path_for() { printf '%s/.boss/run.lock\n' "$1"; }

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
    [ "$i" -lt 100 ] || break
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

event_file_for() { printf '%s/.boss/events.jsonl\n' "$1"; }
events_seen_file_for() { printf '%s/.boss/events.seen\n' "$1"; }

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
  cfg="$(config_agent_json "$project" 2>/dev/null || true)"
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
# optional [agent] notify_command once for a newly appended event. Never
# writes to stdout and never fails the loop.
event_emit() {
  local project="${1:-}" type="${2:-}" change="${3:-}" phase="${4:-}" outcome="${5:-}"
  local request_id="${6:-}" summary="${7:-}" data="${8:-}" marker="${9:-}"
  local state_dir file lock_file dedupe_key source at new_event py_rc=0 appended=0
  BOSS_EVENT_APPENDED=0
  BOSS_EVENT_LAST_ID=""
  [ -n "$project" ] && [ -n "$type" ] || return 0
  state_dir="$(state_dir_for "$project")"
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

event_read_by_id() {
  local project="$1" id="$2" file
  file="$(event_file_for "$project")"
  [ -f "$file" ] || return 1
  events_jsonl_to_array "$file" | jq -c --arg id "$id" 'map(select(.id == $id)) | .[0] // empty' 2>/dev/null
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

# agent_policy_view_json <project> <config-json> <state-json> -- resolved
# autonomous policy configuration with live remaining caps for status/run JSON.
agent_policy_view_json() {
  local project="$1" cfg="$2" state="$3" agent active policy
  agent="$(config_agent_json "$project" "$cfg" 2>/dev/null || printf '{}')"
  active="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty' 2>/dev/null || true)"
  policy="$(printf '%s' "$state" | jq -c --arg active "$active" '
    (.agent_policy // {}) as $p
    | if ($p.change // "") != "" and $active != "" and $p.change != $active then
        {change: $active, retries: {}, extra_rounds_used: {}, occurrence_retries: {},
         wakeups: ($p.wakeups // {}),
         last_decision: ($p.last_decision // null), last_heartbeat: ($p.last_heartbeat // null)}
      else
        {change: (if $active == "" then null else $active end),
         retries: ($p.retries // {}),
         extra_rounds_used: ($p.extra_rounds_used // {}),
         occurrence_retries: ($p.occurrence_retries // {}),
         wakeups: ($p.wakeups // {}),
         last_decision: ($p.last_decision // null),
         last_heartbeat: ($p.last_heartbeat // null)}
      end' 2>/dev/null || printf '{}')"
  jq -nc --argjson a "$agent" --argjson p "$policy" --argjson s "$state" '
    ($a.max_auto_retries // 2) as $mr
    | ($a.max_auto_extra_rounds // 2) as $me
    | ($p.retries // {}) as $retries
    | ($p.extra_rounds_used // {}) as $extra
    | (($retries | keys) + ["artifacts_missing", "prompt_failed", "worker_settle_unavailable",
        "worker_settle_timeout", "review_unverifiable"] | unique) as $rk
    | (($extra | keys) + ["tests_failed", "review_findings"] | unique) as $ek
    | ([$rk[] as $k | {key: $k, value: ([($mr - ($retries[$k] // 0)), 0] | max)}] | from_entries) as $rr
    | ([$ek[] as $k | {key: $k, value: ([($me - ($extra[$k] // 0)), 0] | max)}] | from_entries) as $er
    | (($s.pending_request // {}).kind // "") as $pk
    | (($s.pending_request // {}).id // "") as $prid
    | {
        enabled: $a.enabled,
        boss_runner: $a.boss_runner,
        heartbeat_s: $a.heartbeat_s,
        notify_command: $a.notify_command,
        max_auto_retries: $mr,
        max_auto_extra_rounds: $me,
        change: $p.change,
        retries: $retries,
        retries_remaining: $rr,
        remaining_retries: (if $pk != "" and ($rr | has($pk)) then $rr[$pk]
                            elif $pk != "" then ([$mr - ($retries[$pk] // 0), 0] | max)
                            else $mr end),
        extra_rounds_used: $extra,
        extra_rounds_remaining: $er,
        remaining_extra_rounds: (if $pk != "" then
            (if ($er | has($pk)) then $er[$pk] else ([$me - ($extra[$pk] // 0), 0] | max) end)
          else null end),
        occurrence_retries: ($p.occurrence_retries // {}),
        pending_occurrence_retried: (if $prid != "" then (($p.occurrence_retries // {}) | has($prid)) else false end),
        wakeups: ($p.wakeups // {}),
        last_decision: ($p.last_decision // null),
        last_heartbeat: ($p.last_heartbeat // null)
      }'
}

agent_policy_reset_json() {
  local change="${1:-}"
  jq -nc --arg change "$change" '{change: (if $change == "" then null else $change end),
    retries: {}, extra_rounds_used: {}, occurrence_retries: {}, wakeups: {},
    last_decision: null, last_heartbeat: null}'
}

agent_policy_reset_budget_window() {
  local project="$1" kind="${2:-}"
  state_update "$project" '
    if (.agent_policy | type) == "object" then
      .agent_policy.extra_rounds_used = ((.agent_policy.extra_rounds_used // {}) | del(.[$k]))
    else . end
  ' --arg k "$kind" 2>/dev/null || true
}

BOSS_HEARTBEAT_TICKER_PID=""

heartbeat_ticker_start() {
  local project="$1" hbs wait_s
  [ -z "${BOSS_HEARTBEAT_TICKER_PID:-}" ] || return 0
  hbs="$(config_agent_json "$project" 2>/dev/null | jq -r '.heartbeat_s // 600' 2>/dev/null || printf 600)"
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
  local cfg agent heartbeat_s state active phase status paused pending qwait stop_req
  local phase_started phase_started_ms now_ms_val elapsed_ms interval_ms slot
  local state_file journal_file journal_info state_info test_op test_json test_log test_log_info
  local test_tail suite_lock suite_held=false holder='null' worker_json pane_id tab_id agent_st tab_live=false
  local child_alive=false child_stat snapshot summary
  [ -n "$project" ] || return 0
  cfg="$(config_json "$project" 2>/dev/null)" || return 0
  agent="$(config_agent_json "$project" "$cfg" 2>/dev/null || true)"
  heartbeat_s="$(printf '%s' "$agent" | jq -r '.heartbeat_s // 600' 2>/dev/null || printf 600)"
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
    idle|paused|waiting_quota|waiting_request|stopped|failed|queue_drained) return 0 ;;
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
    holder="$(jq -c '.' "$suite_lock" 2>/dev/null || printf null)"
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
    worker_settle_timeout|model_mismatch|dirty_workspace|snapshot_error|\
    archive_failed|artifacts_missing|review_unverifiable|test_recovery_required) return 0 ;;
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
  agent_policy_reset_budget_window "$project" "$kind"
  [ -n "$old" ] && [ "$old" != "null" ] || return 0
  at="$(now_iso)"
  state_update "$project" '.budget_overrides = ((.budget_overrides // {}) | del(.[$k])) | .updated_at = $at' --arg k "$kind" --arg at "$at"
  journal_budget_override_cleared "$project" "$kind" "$old" "$reason"
}

budget_overrides_clear_all() {
  local project="$1" reason="$2" state old at
  state="$(state_read_json "$project")"
  old="$(printf '%s' "$state" | jq -c '.budget_overrides // {}' 2>/dev/null || printf '{}')"
  state_update "$project" '
    if (.agent_policy | type) == "object" then
      .agent_policy.extra_rounds_used = {}
    else . end
  ' 2>/dev/null || true
  [ -n "$old" ] && [ "$old" != "{}" ] && [ "$old" != "null" ] || return 0
  at="$(now_iso)"
  state_update "$project" '.budget_overrides = {} | .updated_at = $at' --arg at "$at"
  journal_budget_overrides_cleared "$project" "$old" "$reason"
}

operator_request_choices_json() {
  local kind="$1" id="$2" context="${3:-{}}"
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
  case "$kind" in
    dirty_workspace)
      paths="$(printf '%s' "$context" | jq -r '(.paths // []) | join(", ")' 2>/dev/null || true)"
      retry_desc="After cleaning, stashing or committing the listed unrelated paths${paths:+ ($paths)}, record retry and run boss resume to continue."
      ;;
    model_mismatch) retry_desc="After fixing the model or runner mismatch, record retry and run boss resume to retry the paused phase." ;;
    prompt_failed) retry_desc="After fixing the prompt delivery or harness failure, record retry and run boss resume to retry the paused phase." ;;
    worker_settle_unavailable) retry_desc="After confirming the worker is not still running and its session record is readable, record retry and run boss resume to retry the paused phase." ;;
    worker_settle_timeout) retry_desc="After confirming or stopping the still-running worker turn, record retry and run boss resume to retry the paused phase." ;;
    snapshot_error) retry_desc="After fixing the working-tree snapshot error, record retry and run boss resume to retry the paused phase." ;;
    archive_failed) retry_desc="After fixing the archive error, record retry and run boss resume to retry the archive phase." ;;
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
  id="req-$seq-$epoch"
  at="$(now_iso)"
  change="$(printf '%s' "$state" | jq -r '.active_change // .active.change // empty')"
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
     answer_command: ("boss answer " + $id + " <choice> [--extra-rounds <n>]"),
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
  base_limits="$(config_limits_json "$project" 2>/dev/null || printf '{"max_apply_fix_rounds":3,"max_review_rounds":5}')"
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
    source="$(printf '%s' "$answer" | jq -r '.source // "answer"')"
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
      agent_policy_reset_budget_window "$project" "$kind"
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
      agent_policy_reset_budget_window "$project" "$kind"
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
    | (if (.agent_policy | type) == "object" then .agent_policy.extra_rounds_used = {} else . end)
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
  base_review="$(printf '%s' "$base_limits" | jq -r '.max_review_rounds // 5')"
  eff_apply="$(printf '%s' "$effective_limits" | jq -r '.max_apply_fix_rounds // 3')"
  eff_review="$(printf '%s' "$effective_limits" | jq -r '.max_review_rounds // 5')"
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
queue_next_change() {
  local project="$1" py
  py="$(boss_state_py)" || return 1
  python3 "$py" queue-next "$project" 2>/dev/null || true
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
goal_derived_change() {
  local project="$1" py
  py="$(boss_state_py)" || return 1
  python3 "$py" goal-derive "$project" 2>/dev/null || true
}
next_change_for() {
  local project="$1" next derived
  next="$(queue_next_change "$project")"
  if [ -n "$next" ]; then
    printf '%s\n' "$next"
    return 0
  fi
  if [ -n "$(goal_text_of "$project")" ]; then
    derived="$(goal_derived_change "$project")"
    if [ -n "$derived" ]; then
      printf '%s\n' "$derived"
      return 0
    fi
  fi
  return 0
}

# next_change_for_excluding <project> <active-change> [queue] -- next queued change
# other than the active one; never reports the active change as next.
next_change_for_excluding() {
  local project="$1" active="${2:-}" q next
  if [ -n "$active" ]; then
    q="$(queue_list_json "$project")"
    next="$(printf '%s' "$q" | jq -r --arg a "$active" '
      [ .[] | select(.change != $a) | select(.status == "pending" or .status == "active") | .change ] | .[0] // empty')"
    printf '%s\n' "$next"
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

suite_lock_acquire() {
  local project="$1" change="$2" command="$3" timeout="${4:-$BOSS_SUITE_LOCK_TIMEOUT_S}" sha="${5:-}" lock meta
  BOSS_SUITE_LOCK_HELD=0
  suite_lock_enabled_for "$project" || return 0
  command -v flock >/dev/null 2>&1 || die_json "suite_lock_unavailable" "the suite lock is enabled but 'flock' is not on PATH; install flock or set BOSS_SUITE_LOCK=off"
  case "$timeout" in ''|*[!0-9]*) die_json "invalid_suite_lock_timeout" "suite lock timeout must be a non-negative integer" ;; esac
  mkdir -p "$BOSS_LOCKS_DIR" 2>/dev/null || die_json "suite_lock_unavailable" "cannot create suite lock directory $BOSS_LOCKS_DIR"
  lock="$(suite_lock_path)"
  exec 9<>"$lock" || die_json "suite_lock_unavailable" "cannot open suite lock $lock"
  if ! flock -n 9 2>/dev/null; then
    printf 'waiting for suite lock held by %s\n' "$(jq -r '"project=\(.project // "-") change=\(.change // "-") pid=\(.pid // "-") command=\(.command // "-")"' "$lock" 2>/dev/null || printf 'unknown holder')" >&2
    if ! flock -w "$timeout" 9 2>/dev/null; then
      exec 9>&- || true
      die_json "suite_busy" "suite lock wait timed out after ${timeout}s"
    fi
  fi
  [ -n "$sha" ] || sha="$(git -C "$project" rev-parse HEAD 2>/dev/null || true)"
  meta="$(jq -nc --argjson pid "$$" --arg project "$project" --arg change "$change" \
    --arg command "$command" --arg sha "$sha" --arg started "$(now_iso)" \
    '{pid: $pid, project: $project, change: (if $change == "" then null else $change end),
      command: $command, sha: (if $sha == "" then null else $sha end), started_at: $started}')"
  printf '%s\n' "$meta" >"$lock" 2>/dev/null || true
  BOSS_SUITE_LOCK_HELD=1
}

suite_lock_release() {
  local lock
  if [ "${BOSS_SUITE_LOCK_HELD:-0}" != "1" ]; then
    return 0
  fi
  lock="$(suite_lock_path)"
  : >"$lock" 2>/dev/null || true
  exec 9>&- || true
  BOSS_SUITE_LOCK_HELD=0
}

suite_lock_state_json() {
  local lock held=false holder='null'
  lock="$(suite_lock_path)"
  if suite_lock_enabled_for "" && [ -f "$lock" ]; then
    if command -v flock >/dev/null 2>&1 && ! flock -n "$lock" -c : >/dev/null 2>&1; then
      held=true
      holder="$(jq -c '.' "$lock" 2>/dev/null || printf null)"
    fi
  fi
  jq -nc --argjson enabled "$(suite_lock_enabled_for "" && printf true || printf false)" \
    --argjson held "$held" --argjson holder "$holder" \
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
            -c) return 0 ;;
            -*) n=$((n + 1)) ;;
            *) break ;;
          esac
        done
        continue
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
      command -v flock >/dev/null 2>&1 ||
        die_json "suite_lock_unavailable" "the suite lock is enabled but 'flock' is not on PATH; install flock or set BOSS_SUITE_LOCK=off"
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

git_commit_all() {
  local project="$1" message="$2" sha
  git -C "$project" add -A -- . >/dev/null 2>&1 || true
  # Project-local boss state and operator config are never committed.
  git -C "$project" reset -q HEAD -- .boss boss.toml >/dev/null 2>&1 || true
  if git -C "$project" diff --cached --quiet >/dev/null 2>&1; then
    git -C "$project" rev-parse HEAD 2>/dev/null || true
    return 0
  fi
  if ! git -C "$project" -c user.name="${BOSS_GIT_AUTHOR_NAME:-boss}" \
      -c user.email="${BOSS_GIT_AUTHOR_EMAIL:-boss@localhost}" \
      commit -qm "$message" >/dev/null 2>&1; then
    return 1
  fi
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
      openspec/*|reviews/*|.boss/*|boss.toml|.gitignore) continue ;;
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
                or p.startswith(".boss/") or p in ("boss.toml", ".gitignore"))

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
      turn_baseline: {
        dirty: $dirty,
        owned: (.active.owned_paths // []),
        owned_fingerprints: (.active.owned_fingerprints // {})
      }
    })
    | .prompt_failure = null
    | .updated_at = $at
  ' --argjson dirty "$(printf '%s' "$snapshot" | jq -c '.paths // {}')" --arg at "$(now_iso)" 2>/dev/null || true
}

# state_finish_worker_turn <project> -- attribute only paths changed during the
# worker turn (plus still-dirty previously owned paths) and reset owned_paths
# to that worker-dirty set. Safe to call on crash recovery when a baseline was
# persisted before the worker prompt. Snapshot errors are left fail-closed:
# existing ownership is preserved and the baseline is not cleared on a failed
# current snapshot.
state_finish_worker_turn() {
  local project="$1" baseline current current_paths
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
        turn_baseline: null
      })
    | .updated_at = $at
  ' --argjson b "$baseline" --argjson c "$current_paths" --arg at "$(now_iso)" 2>/dev/null || true
}
