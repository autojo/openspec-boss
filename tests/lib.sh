#!/usr/bin/env bash
# shellcheck disable=SC2034
# Shared regression harness and fixtures for tests/cases/*.sh.
# Everything runs in temporary projects with stub herdr/openspec/harness
# commands; no real workspace or user configuration is touched.

set -u
# Strip outer boss/supervisor/queue settings so nested boss commands start clean.
unset BOSS_CONFIG BOSS_PROFILE BOSS_SUITE_LOCK BOSS_SUPERVISED BOSS_QUEUE_RUN_ID \
  BOSS_QUEUE_START_ID BOSS_QUEUE_LAUNCH_ID BOSS_SUPERVISOR_STOP_BASELINE BOSS_EXPLICIT_RESUME \
  BOSS_CODEX_SETTLE_QUIET_MS BOSS_CODEX_SETTLE_POLL_MS BOSS_ARTIFACT_GUARD_TIMEOUT_MS \
  BOSS_ARTIFACT_GUARD_MAX_TIMEOUT_MS BOSS_ARTIFACT_GUARD_POLL_MS
# The suite may itself run in an agent pane; no test may bind to that pane.
unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID
# Keep unrelated Codex settlement fixtures fast; specific tests override this.
export BOSS_CODEX_SETTLE_QUIET_MS=300
# A read that keeps failing is a stop after read_failure_min; keep fixtures fast.
export BOSS_WORKERS_READ_FAILURE_MS=1500


ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
if [ -n "${BOSS_TEST_CASE_ROOT:-}" ]; then
  mkdir -p "$BOSS_TEST_CASE_ROOT"
  TMP="$(cd "$BOSS_TEST_CASE_ROOT" && pwd -P)"
else
  TMP="$(cd "$(mktemp -d)" && pwd -P)"
  trap 'rm -rf "$TMP"' EXIT
fi
REAL_OPENSPEC="$(command -v openspec || true)"
REAL_SHELL="$(command -v bash)"
REAL_GIT="$(command -v git || true)"

BIN="$TMP/bin"
HOMEDIR="$TMP/home"
STATE="$TMP/host-state"
mkdir -p "$BIN" "$HOMEDIR" "$STATE"
export HOME="$HOMEDIR"
# Every machine path (limits file, slots, state) lives below the test directory,
# whatever the outer environment says; a case never reaches the real home.
unset BOSS_STATE_DIR
export XDG_CONFIG_HOME="$HOMEDIR/.config" XDG_STATE_HOME="$HOMEDIR/.local/state"
export BOSS_MACHINE_FILE="$XDG_CONFIG_HOME/openspec-boss/machine.toml"
case "$HOME:$XDG_CONFIG_HOME:$XDG_STATE_HOME:$STATE" in
  "$TMP"/*:"$TMP"/*:"$TMP"/*:"$TMP"/*) ;;
  *) printf 'tests/lib.sh: test paths leave the test directory\n' >&2; exit 2 ;;
esac
PASS=0
FAIL=0

finish_case() {
  local rc=0
  [ "$FAIL" -eq 0 ] || rc=1
  if [ -n "${BOSS_TEST_RESULT_FILE:-}" ]; then
    printf '%d %d\n' "$PASS" "$FAIL" >"$BOSS_TEST_RESULT_FILE.tmp.$$"
    mv "$BOSS_TEST_RESULT_FILE.tmp.$$" "$BOSS_TEST_RESULT_FILE"
  else
    printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
  fi
  return "$rc"
}
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1" >&2; }
check_eq() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then ok; else bad "$name: expected '$expected', got '$actual'"; fi
}
check_contains() {
  local name="$1" needle="$2" haystack="$3"
  case "$haystack" in
    *"$needle"*) ok ;;
    *) bad "$name: '$needle' not found in '$haystack'" ;;
  esac
}
check_not_contains() {
  local name="$1" needle="$2" haystack="$3"
  case "$haystack" in
    *"$needle"*) bad "$name: '$needle' unexpectedly present in '$haystack'" ;;
    *) ok ;;
  esac
}
# test_now_ms -- milliseconds since 1970; exported because the stubs use it.
# date is no choice: macOS has no %N and uutils date gets %3N wrong.
test_now_ms() {
  local t="${EPOCHREALTIME:-}"
  if [ -n "$t" ]; then t="${t//[!0-9]/}"; printf '%s\n' "${t%???}"
  else perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; fi
}
export -f test_now_ms
# self_pid -- pid of the calling (sub)shell; bash 3.2 on macOS has no BASHPID.
# Only for use inside $( ).
self_pid() { exec sh -c 'echo "$PPID"'; }
wait_for() {
  local i=0
  while [ "$i" -lt 1200 ]; do
    if eval "$1" >/dev/null 2>&1; then return 0; fi
    i=$((i + 1))
    sleep 0.05 2>/dev/null || sleep 1
  done
  return 1
}
wait_for_bg() {
  local name="$1" condition="$2" pid="${3:-}"
  if wait_for "$condition"; then return 0; fi
  bad "$name"
  if [ -n "$pid" ]; then
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  return 1
}
wait_bounded() {
  local pid="$1" seconds="${2:-20}" ticks=0 max
  max=$((seconds * 20))
  while [ "$ticks" -lt "$max" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid"
      return $?
    fi
    ticks=$((ticks + 1))
    sleep 0.05 2>/dev/null || sleep 1
  done
  kill -9 "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  return 124
}

# make_noflock_path <dir> -- a PATH with the usual tools but no flock, so the
# non-flock project run-lock fallback can be exercised.
make_noflock_path() {
  local dir="$1" cmd p
  mkdir -p "$dir"
  for cmd in bash env jq python3 git sed awk grep cut tr wc head tail cat mkdir mv rm cp ln mktemp date sleep dirname basename readlink realpath find sort uniq stat touch chmod expr seq uname id hostname sh; do
    p="$(command -v "$cmd" 2>/dev/null || true)"
    if [ -n "$p" ] && [ -x "$p" ]; then
      ln -sf "$p" "$dir/$cmd"
    fi
  done
  ln -sf "$BIN/herdr" "$dir/herdr"
  ln -sf "$BIN/openspec" "$dir/openspec"
  ln -sf "$BIN/opencode" "$dir/opencode"
  rm -f "$dir/flock"
}

# archive_delta_check -- verify the change delta specs apply against the current
# main specs without needing the openspec CLI. Also run by tests even when
# openspec is absent in CI.
archive_delta_check() {
  python3 - "$ROOT/openspec" <<'PY'
import glob, os, re, sys
root = sys.argv[1]
change = os.path.join(root, "changes", "boss-autonomous-loop")
specs = os.path.join(root, "specs")
retire = False
for line in open(os.path.join(change, ".openspec.yaml"), encoding="utf-8"):
    if re.match(r"\s*retire_capabilities:\s*true\s*$", line):
        retire = True

def reqs(text):
    parts = re.split(r"^### Requirement: ", text, flags=re.M)
    out = {}
    for part in parts[1:]:
        name = part.splitlines()[0].strip()
        out[name] = re.findall(r"^#### Scenario: (.+)$", part, re.M)
    return out

errors = []
for d in sorted(glob.glob(os.path.join(change, "specs", "*"))):
    if not os.path.isdir(d):
        continue
    cap = os.path.basename(d)
    delta_path = os.path.join(d, "spec.md")
    if not os.path.isfile(delta_path):
        continue
    main_path = os.path.join(specs, cap, "spec.md")
    main_reqs = reqs(open(main_path, encoding="utf-8").read()) if os.path.isfile(main_path) else {}
    text = open(delta_path, encoding="utf-8").read()
    sections = re.split(r"^## ", text, flags=re.M)
    removed = set()
    for sec in sections[1:]:
        title = sec.splitlines()[0].strip()
        body = "\n".join(sec.splitlines()[1:])
        dreq = reqs(body)
        if title.startswith("REMOVED"):
            removed.update(dreq)
            for name in dreq:
                if name not in main_reqs:
                    errors.append(f"{cap}: REMOVED requirement not in main spec: {name}")
        elif title.startswith("ADDED"):
            for name in dreq:
                if name in main_reqs:
                    errors.append(f"{cap}: ADDED requirement already exists: {name}")
        elif title.startswith("MODIFIED"):
            for name, scens in dreq.items():
                if name not in main_reqs:
                    errors.append(f"{cap}: MODIFIED requirement not in main spec: {name}")
                elif set(scens) != set(main_reqs[name]):
                    errors.append(f"{cap}: MODIFIED scenario mismatch: {name}")
    if main_reqs and set(main_reqs) <= removed and not retire:
        errors.append(f"{cap}: removes every requirement without retire_capabilities: true")
if errors:
    sys.stderr.write("\n".join(errors) + "\n")
    sys.exit(1)
print("delta specs apply cleanly")
PY
}

# --------------------------------------------------------------- stubs ---

cat >"$BIN/openspec" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  archive)
    if [ "${OPENSPEC_STUB_ARCHIVE_FAIL:-0}" = "1" ]; then
      printf 'archive validation failed\n' >&2
      exit 1
    fi
    change="${2:-}"
    # OPENSPEC_STUB_STRICT=1: like the real archive, apply the delta specs to the
    # main specs and refuse a MODIFIED requirement that the main spec lacks.
    if [ "${OPENSPEC_STUB_STRICT:-0}" = "1" ] && [ -d "openspec/changes/$change/specs" ]; then
      python3 - "$change" <<'PY' || exit 1
import os, re, sys
change = sys.argv[1]
base = os.path.join("openspec", "changes", change, "specs")
HDR = re.compile(r"^### Requirement: (.+)$", re.M)
def blocks(text):
    marks = list(HDR.finditer(text))
    return [(m.group(1).strip(), text[m.start():(marks[i + 1].start() if i + 1 < len(marks) else len(text))].rstrip() + "\n")
            for i, m in enumerate(marks)]
for cap in sorted(os.listdir(base)):
    delta = open(os.path.join(base, cap, "spec.md"), encoding="utf-8").read()
    main_path = os.path.join("openspec", "specs", cap, "spec.md")
    main = open(main_path, encoding="utf-8").read() if os.path.exists(main_path) else "# %s Specification\n\n## Requirements\n\n" % cap
    for section in re.split(r"^## (?=ADDED|MODIFIED|REMOVED)", delta, flags=re.M)[1:]:
        kind = section.split(None, 1)[0]
        for name, block in blocks(section):
            have = {n: b for n, b in blocks(main)}
            if kind == "MODIFIED":
                if name not in have:
                    print('%s MODIFIED failed for header "### Requirement: %s" - not found' % (cap, name), file=sys.stderr)
                    sys.exit(1)
                main = main.replace(have[name], block)
            elif kind == "ADDED":
                if name in have:
                    print('%s ADDED failed for header "### Requirement: %s" - already exists' % (cap, name), file=sys.stderr)
                    sys.exit(1)
                main = main.rstrip() + "\n\n" + block
    os.makedirs(os.path.dirname(main_path), exist_ok=True)
    open(main_path, "w", encoding="utf-8").write(main)
PY
    fi
    if [ -d "openspec/changes/$change" ]; then
      mkdir -p openspec/changes/archive
      dest="openspec/changes/archive/$(date +%Y-%m-%d)-$change"
      mv "openspec/changes/$change" "$dest"
    fi
    # OPENSPEC_STUB_SPEC_APPEND=1: like the real archive, write into the main specs.
    if [ "${OPENSPEC_STUB_SPEC_APPEND:-0}" = "1" ]; then
      mkdir -p openspec/specs/core
      printf '%s\n' "$change" >>openspec/specs/core/spec.md
    fi
    exit 0
    ;;
  validate)
    # HERDR_VALIDATE_FAILS=<n>: the first n validations of the stub fail.
    if [ -n "${HERDR_VALIDATE_FAILS:-}" ]; then
      vcount_file="${HERDR_VALIDATE_COUNT_FILE:-${TMPDIR:-/tmp}/herdr-validate-count}"
      vn=0
      [ -f "$vcount_file" ] && vn="$(cat "$vcount_file" 2>/dev/null || printf 0)"
      vn=$((vn + 1))
      printf '%s\n' "$vn" >"$vcount_file"
      if [ "$vn" -le "$HERDR_VALIDATE_FAILS" ]; then
        printf 'Change is invalid: proposal.md has no Why section (stub error %s)\n' "$vn"
        exit 1
      fi
    fi
    exit 0
    ;;
  status)
    printf '%s\n' '{"artifacts":[{"id":"proposal","status":"done"},{"id":"specs","status":"done"},{"id":"tasks","status":"done"}],"applyRequires":["tasks"]}'
    ;;
  instructions)
    printf '%s\n' '{"instruction":"Follow the tasks.","contextFiles":[["openspec/changes/x/proposal.md"]]}'
    ;;
  list) printf '%s\n' '[]' ;;
  *) exit 0 ;;
esac
EOF

cat >"$BIN/herdr" <<'EOF'
#!/usr/bin/env bash
log_file="${HERDR_STUB_LOG:-${TMPDIR:-/tmp}/herdr-stub.log}"
printf '%s\n' "$*" >>"$log_file"
cwd_file="${HERDR_STUB_CWD_FILE:-${TMPDIR:-/tmp}/herdr-stub.cwd}"
round_dir="${HERDR_STUB_ROUND_DIR:-${TMPDIR:-/tmp}}"
case "${1:-} ${2:-}" in
  "pane list")
    printf '{"result":{"panes":[]}}\n'
    ;;
  "workspace create")
    printf '{"result":{"workspace":{"workspace_id":"ws-1"}}}\n'
    ;;
  "tab create")
    cwd=""; label="change"; prev=""
    for a in "$@"; do
      case "$prev" in
        --cwd) cwd="$a" ;;
        --label) label="$a" ;;
      esac
      prev="$a"
    done
    [ -n "$cwd" ] && printf '%s\n' "$cwd" >"$cwd_file"
    # Concurrent lanes: a tab remembers its own directory (pane id = pane-<label>).
    [ -n "$cwd" ] && printf '%s\n' "$cwd" >"$cwd_file.pane-$label"
    [ "$label" != "Boss queue" ] || touch "$round_dir/queue-tab"
    printf '{"result":{"root_pane":{"pane_id":"pane-%s","tab_id":"tab-%s","workspace_id":"ws-1"},"tab":{"tab_id":"tab-%s","workspace_id":"ws-1"}}}\n' "$label" "$label" "$label"
    ;;
  "tab get")
    if [ "${3:-}" = "tab-Boss queue" ] && [ ! -f "$round_dir/queue-tab" ]; then
      exit 1
    fi
    printf '{"result":{"tab":{"tab_id":"tab-1","workspace_id":"ws-1"}}}\n'
    ;;
  "pane run")
    if [ "${HERDR_STUB_PANE_RUN_FAIL:-0}" = "1" ]; then
      printf '{"error":{"code":"pane_unavailable","message":"stub cannot run a status pane"}}\n'
      exit 1
    fi
    exit 0
    ;;
  "agent start")
    # An agent runs in the directory of its pane, so two agents do not share one.
    start_pane=""; prev=""
    for a in "$@"; do [ "$prev" = "--pane" ] && start_pane="$a"; prev="$a"; done
    if [ -n "${HERDR_STUB_TAKEN_NAME:-}" ] && [ "${3:-}" = "$HERDR_STUB_TAKEN_NAME" ]; then
      printf '{"error":{"code":"agent_name_taken","message":"agent name %s is already used"}}\n' "$3"
      exit 1
    fi
    [ -n "$start_pane" ] && [ -f "$cwd_file.$start_pane" ] && cp "$cwd_file.$start_pane" "$cwd_file.agent-${3:-}"
    if [ -n "${HERDR_AGENT_START_LOG:-}" ]; then
      printf '%s\n' "$*" >>"$HERDR_AGENT_START_LOG"
    fi
    if [ -n "${HERDR_STUB_START_MARKER:-}" ]; then
      : >"$HERDR_STUB_START_MARKER"
    fi
    # A real herdr starts the agent process in the pane; its command line is the
    # evidence of the start arguments (effort, resumed session).
    if [ -n "${HERDR_STUB_PS_FILE:-}" ]; then
      printf '9100 1 0:00 0:01 %s %s\n' "${HERDR_STUB_PS_AGENT:-claude}" "$*" >"$HERDR_STUB_PS_FILE"
    fi
    if [ -n "${HERDR_STUB_ROUND_DIR:-}" ]; then
      oc_now_ms="$(test_now_ms)"
      # Like the real OpenCode, every start creates a session of its own.
      oc_n=$(( $(cat "$HERDR_STUB_ROUND_DIR/opencode-default-session.count" 2>/dev/null || printf 0) + 1 ))
      printf '%s\n' "$oc_n" >"$HERDR_STUB_ROUND_DIR/opencode-default-session.count"
      if [ "$oc_n" -eq 1 ]; then oc_id=ses-default; else oc_id="ses-default-$oc_n"; fi
      printf '%s\n' "$oc_id" >"$HERDR_STUB_ROUND_DIR/opencode-default-session.id"
      printf '%s\n' "$oc_now_ms" >"$HERDR_STUB_ROUND_DIR/opencode-default-session.created"
      printf '%s\n' "$oc_now_ms" >"$HERDR_STUB_ROUND_DIR/opencode-default-session.updated"
    fi
    printf '{"result":{}}\n'
    ;;
  "pane process-info")
    printf '{"result":{"process_info":{"foreground_processes":[{"pid":9100}]}}}\n'
    ;;
  "agent wait")
    # A fresh worker rests in this status; waiting only for others times out.
    if [ -n "${HERDR_STUB_READY_STATUS:-}" ]; then
      case " $* " in
        *" --until $HERDR_STUB_READY_STATUS "*) ;;
        *) printf '{"error":{"code":"timeout","message":"timed out waiting for agent status"}}\n'; exit 1 ;;
      esac
    fi
    if [ -n "${HERDR_STUB_WAIT_FAIL_COUNT:-}" ]; then
      wait_file="${HERDR_STUB_WAIT_COUNT_FILE:-${TMPDIR:-/tmp}/herdr-stub-wait-count}"
      wn=0
      [ -f "$wait_file" ] && wn="$(cat "$wait_file" 2>/dev/null || printf 0)"
      wn=$((wn + 1))
      printf '%s\n' "$wn" >"$wait_file"
      if [ "$wn" -le "$HERDR_STUB_WAIT_FAIL_COUNT" ]; then
        printf '{"error":{"code":"%s","message":"stub readiness timeout"}}\n' "${HERDR_STUB_WAIT_FAIL_CODE:-timeout}"
        exit 1
      fi
    fi
    printf '{"result":{}}\n'
    ;;
  "agent send-keys")
    printf '{"result":{}}\n'
    ;;
  "agent get")
    agent_status="${HERDR_STUB_AGENT_STATUS:-idle}"
    if [ -n "${HERDR_STUB_AGENT_STATUS_FILE:-}" ] && [ -f "$HERDR_STUB_AGENT_STATUS_FILE" ]; then
      agent_status="$(cat "$HERDR_STUB_AGENT_STATUS_FILE" 2>/dev/null || printf idle)"
    fi
    if [ -n "${HERDR_STUB_TAKEN_NAME:-}" ] && [ "${3:-}" = "$HERDR_STUB_TAKEN_NAME" ]; then
      printf '{"result":{"agent":{"pane_id":"pane-other","agent_status":"idle","cwd":"%s"}}}\n' "${HERDR_STUB_TAKEN_CWD:-}"
      exit 0
    fi
    printf '{"result":{"agent":{"pane_id":"pane-1","agent_status":"%s","agent_session":{"value":"%s"}}}}\n' "$agent_status" "${HERDR_STUB_SESSION_ID:-ses-stub}"
    ;;
  "tab close")
    printf '{"result":{}}\n'
    ;;
  "pane read")
    if [ -n "${HERDR_STUB_PANE_FILE:-}" ] && [ -f "$HERDR_STUB_PANE_FILE" ]; then
      cat "$HERDR_STUB_PANE_FILE"
    elif [ "${HERDR_STUB_PANE_SHOW_LAST_PROMPT:-0}" = "1" ] && [ -n "${HERDR_STUB_LAST_PROMPT_FILE:-}" ] && [ -f "$HERDR_STUB_LAST_PROMPT_FILE" ]; then
      cat "$HERDR_STUB_LAST_PROMPT_FILE"
    else
      printf 'pane ready\n'
    fi
    ;;
  "agent prompt")
    if [ -f "$cwd_file.agent-${3:-}" ]; then cd "$(cat "$cwd_file.agent-${3:-}")"
    elif [ -f "$cwd_file" ]; then cd "$(cat "$cwd_file")"; fi
    text="${4:-}"
    if [ -n "${HERDR_STUB_LAST_PROMPT_FILE:-}" ]; then
      printf '%s\n' "$text" >"$HERDR_STUB_LAST_PROMPT_FILE"
    fi
    if [ -n "${HERDR_STUB_PROMPT_ERROR:-}" ]; then
      if [ -n "${HERDR_STUB_PROMPT_ERROR_FILE:-}" ]; then
        printf 'partial worker edit\n' >>"$HERDR_STUB_PROMPT_ERROR_FILE"
      fi
      printf '{"error":{"code":"%s","message":"stub prompt error"}}\n' "$HERDR_STUB_PROMPT_ERROR"
      exit 1
    fi
    if [ -n "${HERDR_PROMPT_TEXT_LOG:-}" ]; then
      printf '%s\n---PROMPT---\n' "$text" >>"$HERDR_PROMPT_TEXT_LOG"
    fi
    case "$text" in
      *"Explore the change"*)
        # The explore turn writes nothing. Its answer in the session record is
        # HERDR_STUB_ANSWER, by default the statement that nothing is open.
        printf 'explore\n' >>"$log_file"
        if [ -n "${HERDR_EXPLORE_WRITE_FILE:-}" ]; then
          printf 'stray\n' >"$PWD/$HERDR_EXPLORE_WRITE_FILE"
        fi
        ;;
      *"Propose the change"*)
        printf 'propose\n' >>"$log_file"
        change="$(printf '%s\n' "$text" | sed -n 's/.*change "\([^"]*\)".*/\1/p' | head -n 1)"
        [ -n "$change" ] || change="$(printf '%s\n' "$text" | awk 'NR==1{print $2}')"
        if [ "${HERDR_NO_ARTIFACTS:-0}" != "1" ]; then
          mkdir -p "$PWD/openspec/changes/$change/specs/core"
          printf '# Proposal %s\n' "$change" >"$PWD/openspec/changes/$change/proposal.md"
          if [ "${HERDR_NO_DESIGN:-0}" != "1" ]; then
            printf '# Design %s\n' "$change" >"$PWD/openspec/changes/$change/design.md"
          fi
          printf '# Spec\n' >"$PWD/openspec/changes/$change/specs/core/spec.md"
          printf -- '- [ ] 1.1 Implement it\n' >"$PWD/openspec/changes/$change/tasks.md"
        fi
        if [ -n "${HERDR_AREAS_DIR:-}" ] && [ -f "$HERDR_AREAS_DIR/$change.json" ]; then
          mkdir -p "$PWD/.boss"
          cp "$HERDR_AREAS_DIR/$change.json" "$PWD/.boss/areas.json"
        fi
        ;;
      *"merge has conflicts"*)
        # The conflict turn of a merged base: keep both sides of every conflict.
        printf 'merge-conflict\n' >>"$log_file"
        if [ "${HERDR_MERGE_RESOLVE:-1}" = "1" ]; then
          for f in $(git diff --name-only --diff-filter=U); do
            sed -e '/^<<<<<<< /d' -e '/^=======$/d' -e '/^>>>>>>> /d' "$f" >"$f.resolved" && mv "$f.resolved" "$f"
          done
        fi
        ;;
      *"now fails because the main specs changed"*)
        printf 'merge-specs\n' >>"$log_file"
        if [ -n "${HERDR_SPEC_FIX:-}" ]; then eval "$HERDR_SPEC_FIX"; fi
        ;;
      *"openspec validate rejected"*)
        printf 'plan-correct\n' >>"$log_file"
        ;;
      *"was planned before the change below was finished"*)
        printf 'plan-recheck\n' >>"$log_file"
        ;;
      *"OpenSpec apply workflow"*)
        if ls "$PWD"/openspec/changes/*/proposal.md >/dev/null 2>&1; then
          printf 'apply saw artifacts=yes\n' >>"$log_file"
        else
          printf 'apply saw artifacts=no\n' >>"$log_file"
        fi
        printf 'apply\n' >>"$log_file"
        mkdir -p "$PWD/.boss"
        printf 'applied\n' >>"$PWD/.boss/stub-applied.log"
        if [ -n "${HERDR_APPLY_EDIT_FILE:-}" ]; then
          printf 'worker-edit\n' >>"$PWD/$HERDR_APPLY_EDIT_FILE"
        fi
        if [ -n "${HERDR_APPLY_TOUCH_FILE:-}" ]; then
          touch "$HERDR_APPLY_TOUCH_FILE"
        fi
        if [ -n "${HERDR_APPLY_TRACE:-}" ]; then
          printf '%s start %s\n' "$(basename "$PWD")" "$(python3 -c 'import time; print(int(time.time() * 1000))')" >>"$HERDR_APPLY_TRACE"
        fi
        if [ -n "${HERDR_APPLY_SLEEP_S:-}" ] && [ "${HERDR_APPLY_SLEEP_S:-0}" -gt 0 ] 2>/dev/null; then
          sleep "$HERDR_APPLY_SLEEP_S"
        fi
        if [ -n "${HERDR_APPLY_TRACE:-}" ]; then
          printf '%s end %s\n' "$(basename "$PWD")" "$(python3 -c 'import time; print(int(time.time() * 1000))')" >>"$HERDR_APPLY_TRACE"
        fi
        if [ -n "${HERDR_CLAUDE_EXHAUST_FILE:-}" ] && { [ -z "${HERDR_CLAUDE_EXHAUST_MARKER:-}" ] || [ ! -f "$HERDR_CLAUDE_EXHAUST_MARKER" ]; }; then
          python3 -c 'import json,sys,time; now=int(time.time()); reset=now+int(sys.argv[2]); json.dump({"at":time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)), "rate_limits":{"five_hour":{"used_percentage":95,"resets_at":reset},"seven_day":{"used_percentage":20,"resets_at":now+3600}}}, open(sys.argv[1],"w"))' "$HERDR_CLAUDE_EXHAUST_FILE" "${HERDR_CLAUDE_EXHAUST_RESET_S:-3}"
          if [ -n "${HERDR_CLAUDE_EXHAUST_MARKER:-}" ]; then : >"$HERDR_CLAUDE_EXHAUST_MARKER"; fi
        fi
        ;;
      *"test gate for change"*)
        printf 'test-fix\n' >>"$log_file"
        if [ "${HERDR_NEVER_FIX:-0}" != "1" ]; then
          printf 'fixed\n' >>"$PWD/fixed"
        else
          # A fix attempt that edits code without making the gate pass (a turn
          # that changes nothing does not run the gate again).
          [ "${HERDR_FIX_NOTHING:-0}" = "1" ] || printf 'attempt\n' >>"$PWD/fix-attempts.log"
        fi
        ;;
      *"reported findings"*)
        printf 'review-fix\n' >>"$log_file"
        mkdir -p "$PWD/.boss"
        printf 'review fix applied\n' >>"$PWD/.boss/stub-review-fixed.log"
        ;;
      *"Independently review"*)
        printf 'review\n' >>"$log_file"
        if [ -n "${HERDR_REVIEW_OPERATOR_EDIT:-}" ]; then
          printf 'operator late edit\n' >>"$PWD/$HERDR_REVIEW_OPERATOR_EDIT"
        fi
        sha="$(git rev-parse HEAD 2>/dev/null || printf unknown)"
        n=0
        [ -f "$round_dir/review-count" ] && n="$(cat "$round_dir/review-count" 2>/dev/null || printf 0)"
        n=$((n + 1))
        printf '%s\n' "$n" >"$round_dir/review-count"
        if [ "${HERDR_NO_VERDICT:-0}" != "1" ]; then
          mkdir -p "$PWD/reviews"
          verdict="clean"
          findings='[]'
          findings_count="${HERDR_REVIEW_FINDINGS_COUNT:-1}"
          if [ "${HERDR_REVIEW_FINDINGS:-0}" = "1" ] && { [ "${HERDR_REVIEW_FINDINGS_ALWAYS:-0}" = "1" ] || [ "$n" -le "$findings_count" ]; }; then
            verdict="findings"
            findings='["Fix the review bug"]'
          fi
          # A reviewer that reports structured findings, by id and kind, and
          # what became of the earlier ones.
          if [ -n "${HERDR_REVIEW_JSON_FILE:-}" ] && [ -f "$HERDR_REVIEW_JSON_FILE" ]; then
            jq -c --argjson n "$n" '(.[($n - 1)] // .[-1])' "$HERDR_REVIEW_JSON_FILE" >"$round_dir/review-structured.json"
            verdict="$(jq -r '.verdict' "$round_dir/review-structured.json")"
            findings="$(jq -c '.findings // []' "$round_dir/review-structured.json")"
            earlier="$(jq -c '.earlier // []' "$round_dir/review-structured.json")"
          fi
          printf '{"verdict":"%s","findings":%s,"earlier":%s,"reviewed_sha":"%s"}\n' "$verdict" "$findings" "${earlier:-[]}" "$sha" >"$PWD/reviews/$sha-independent.json"
          printf '# Independent review by stub\n' >"$PWD/reviews/$sha-independent.md"
        fi
        ;;
      *)
        printf 'other\n' >>"$log_file"
        ;;
    esac
    if [ -n "${HERDR_PROMPT_HOOK:-}" ] && [ -x "$HERDR_PROMPT_HOOK" ]; then
      "$HERDR_PROMPT_HOOK" "$text" "$PWD" >/dev/null 2>&1 || true
    fi
    if [ -n "${OPENCODE_STUB_SESSION_ID:-}" ] && [ -n "${HERDR_STUB_ROUND_DIR:-}" ]; then
      now_ms="$(test_now_ms)"
      # Parallel workers share the message file, so it is replaced in one step.
      # A planning prompt starts with a skill; the stub worker really invokes it.
      stub_skill="$(printf '%s' "$text" | sed -n '1s#^[/$]\(openspec-[a-z-]*\).*#\1#p')"
      [ "${HERDR_STUB_SKIP_SKILL:-0}" != "1" ] || stub_skill=""
      stub_answer="${HERDR_STUB_ANSWER-}"
      case "$text" in *"Explore the change"*) stub_answer="${HERDR_STUB_ANSWER-Nothing is open.}" ;; esac
      jq -nc --argjson now "$now_ms" --arg text "$text" --arg skill "$stub_skill" --arg answer "$stub_answer" '
        {"data":([
          {"id":"msg-u","type":"user","time":{"created":$now},"text":$text}]
          + (if $skill == "" and $answer == "" then [] else [{"id":"msg-a","type":"assistant","time":{"created":($now+1)},
              "content":((if $skill == "" then [] else [{"type":"tool","name":"skill","state":{"status":"completed","input":{"id":$skill}}}] end)
                        + (if $answer == "" then [] else [{"type":"text","text":$answer}] end))}] end)
          + [{"id":"msg-i","type":"idle","time":{"created":($now+2)},"outcome":"succeeded"}]),"cursor":{}}' >"$HERDR_STUB_ROUND_DIR/opencode-messages.json.$$" 2>/dev/null &&
        mv -f "$HERDR_STUB_ROUND_DIR/opencode-messages.json.$$" "$HERDR_STUB_ROUND_DIR/opencode-messages.json" || true
    fi
    printf '{"result":{}}\n'
    ;;
  "integration install")
    printf '{"result":{}}\n'
    ;;
  "integration status")
    if [ -n "${HERDR_INTEGRATION_STATUS:-}" ]; then
      printf '%s\n' "$HERDR_INTEGRATION_STATUS"
    else
      printf 'opencode: current (v13)\nclaude: current (v11)\ncodex: current (v1)\n'
    fi
    ;;
  *)
    printf '{"result":{}}\n'
    ;;
esac
EOF

cat >"$BIN/opencode" <<'EOF'
#!/usr/bin/env bash
api_log() {
  if [ -n "${OPENCODE_STUB_API_LOG:-}" ]; then
    printf '%s\n' "$*" >>"$OPENCODE_STUB_API_LOG" 2>/dev/null || true
  fi
}
case "${1:-}" in
  --version) printf '%s\n' "${OPENCODE_STUB_VERSION:-opencode v2.1.1}" ;;
  session)
    if [ "${2:-}" = "list" ]; then
      if [ "${OPENCODE_STUB_SESSION_LIST_FAIL:-0}" = "1" ]; then
        exit 1
      fi
      if [ -n "${OPENCODE_STUB_SESSION_ID:-}" ]; then
        if [ -z "${OPENCODE_STUB_SESSION_MARKER:-}" ] || [ -f "$OPENCODE_STUB_SESSION_MARKER" ]; then
          now_ms="$(test_now_ms)"
          created="${OPENCODE_STUB_SESSION_CREATED_MS:-$now_ms}"
          updated="${OPENCODE_STUB_SESSION_UPDATED_MS:-$now_ms}"
          printf '[{"id":"%s","directory":"%s","created":%s,"updated":%s}]\n' "$OPENCODE_STUB_SESSION_ID" "${OPENCODE_STUB_SESSION_DIR:-$PWD}" "$created" "$updated"
          exit 0
        fi
        if [ "${OPENCODE_STUB_SESSION_WAIT_MARKER:-0}" = "1" ]; then
          printf '[]\n'
          exit 0
        fi
        exit 1
      fi
      if [ "${OPENCODE_STUB_SESSION_WAIT_MARKER:-0}" = "1" ]; then
        # The CLI is available but the session has not appeared yet.
        printf '[]\n'
        exit 0
      fi
      if [ "${OPENCODE_STUB_SESSION_UNAVAILABLE:-0}" = "1" ]; then
        exit 1
      fi
      if [ -n "${HERDR_STUB_ROUND_DIR:-}" ] && [ -f "$HERDR_STUB_ROUND_DIR/opencode-default-session.updated" ]; then
        created="$(cat "$HERDR_STUB_ROUND_DIR/opencode-default-session.created" 2>/dev/null || cat "$HERDR_STUB_ROUND_DIR/opencode-default-session.updated" 2>/dev/null)"
        updated="$(cat "$HERDR_STUB_ROUND_DIR/opencode-default-session.updated" 2>/dev/null)"
        printf '[{"id":"%s","directory":"%s","created":%s,"updated":%s}]\n' "$(cat "$HERDR_STUB_ROUND_DIR/opencode-default-session.id" 2>/dev/null || printf ses-default)" "${OPENCODE_STUB_SESSION_DIR:-$PWD}" "$created" "$updated"
        exit 0
      fi
      printf '[]\n'
      exit 0
    fi
    exit 0
    ;;
  api)
    method="${2:-}"
    shift 2 2>/dev/null || true
    if [ "$method" = "get" ] || [ "$method" = "GET" ]; then
      api_path="${1:-}"
      api_log "get $api_path"
      if [ "${OPENCODE_STUB_SESSION_UNAVAILABLE:-0}" = "1" ]; then
        exit 1
      fi
      case "$api_path" in
        /api/session/active)
          if [ -n "${OPENCODE_STUB_ACTIVE_JSON:-}" ]; then
            printf '%s\n' "$OPENCODE_STUB_ACTIVE_JSON"
          elif [ -n "${OPENCODE_STUB_ACTIVE_FILE:-}" ] && [ -f "$OPENCODE_STUB_ACTIVE_FILE" ]; then
            cat "$OPENCODE_STUB_ACTIVE_FILE"
          else
            printf '{"data":{}}\n'
          fi
          exit 0
          ;;
        /api/experimental/job*)
          if [ -n "${OPENCODE_STUB_JOBS_JSON:-}" ]; then
            printf '%s\n' "$OPENCODE_STUB_JOBS_JSON"
          elif [ -n "${OPENCODE_STUB_JOBS_FILE:-}" ] && [ -f "$OPENCODE_STUB_JOBS_FILE" ]; then
            cat "$OPENCODE_STUB_JOBS_FILE"
          else
            printf '{"data":[]}\n'
          fi
          exit 0
          ;;
        */message*)
          if [ -n "${OPENCODE_STUB_MESSAGES_JSON:-}" ]; then
            printf '%s\n' "$OPENCODE_STUB_MESSAGES_JSON"
            exit 0
          fi
          if [ -n "${OPENCODE_STUB_MESSAGES_FILE:-}" ] && [ -f "$OPENCODE_STUB_MESSAGES_FILE" ]; then
            cat "$OPENCODE_STUB_MESSAGES_FILE"
            exit 0
          fi
          if [ "${OPENCODE_STUB_API_SCRIPT_PATHS:-0}" != "1" ] &&
             [ -n "${HERDR_STUB_ROUND_DIR:-}" ] && [ -f "$HERDR_STUB_ROUND_DIR/opencode-messages.json" ]; then
            cat "$HERDR_STUB_ROUND_DIR/opencode-messages.json"
            exit 0
          fi
          if [ "${OPENCODE_STUB_API_SCRIPT_PATHS:-0}" != "1" ]; then
            now_ms="$(test_now_ms)"
            printf '{"data":[{"id":"msg-u","type":"user","time":{"created":%s},"text":"stub prompt"},{"id":"msg-i","type":"idle","time":{"created":%s},"outcome":"succeeded"}],"cursor":{}}\n' "$now_ms" "$((now_ms + 1))"
            exit 0
          fi
          ;;
        /api/session/*)
          rest="${api_path#/api/session/}"
          case "$rest" in
            */*) ;;
            *)
              if [ -n "${OPENCODE_STUB_SESSION_STATE_FILE:-}" ] && [ -f "$OPENCODE_STUB_SESSION_STATE_FILE" ]; then
                cat "$OPENCODE_STUB_SESSION_STATE_FILE"
                exit 0
              fi
              if [ -n "${OPENCODE_STUB_SESSION_JSON:-}" ]; then
                printf '%s\n' "$OPENCODE_STUB_SESSION_JSON"
                exit 0
              fi
              if [ -z "${OPENCODE_STUB_API_SCRIPT:-}" ] && [ -z "${OPENCODE_STUB_API_FILE:-}" ]; then
                printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":0,"idle":0}}}\n' "$rest"
                exit 0
              fi
              ;;
          esac
          ;;
      esac
      if [ -n "${OPENCODE_STUB_API_SCRIPT:-}" ] && [ -x "$OPENCODE_STUB_API_SCRIPT" ]; then
        api_sid="${OPENCODE_STUB_SESSION_ID:-}"
        if [ -z "$api_sid" ]; then
          api_sid="${api_path#/api/session/}"
          api_sid="${api_sid%%/*}"
        fi
        exec env OPENCODE_STUB_SESSION_ID="${api_sid:-ses-default}" "$OPENCODE_STUB_API_SCRIPT" "$api_path"
      fi
      if [ -n "${OPENCODE_STUB_API_FILE:-}" ] && [ -f "$OPENCODE_STUB_API_FILE" ]; then
        # Fixtures name the first session; answer for the requested one.
        api_sid="${api_path#/api/session/}"
        sed "s/\"ses-default\"/\"${api_sid%%/*}\"/" "$OPENCODE_STUB_API_FILE"
        exit 0
      fi
      exit 1
    fi
    if [ "$method" = "post" ] || [ "$method" = "POST" ]; then
      api_path=""
      data=""
      while [ $# -gt 0 ]; do
        case "$1" in
          -d|--data)
            data="${2:-}"
            shift 2 2>/dev/null || shift
            ;;
          -d*)
            data="${1#-d}"
            shift
            ;;
          --data=*)
            data="${1#--data=}"
            shift
            ;;
          -*)
            shift
            ;;
          *)
            if [ -z "$api_path" ]; then api_path="$1"; fi
            shift
            ;;
        esac
      done
      api_log "post $api_path $data"
      case "$api_path" in
        /api/session/*/model)
          if [ "${OPENCODE_STUB_PIN_FAIL:-0}" = "1" ]; then
            printf '{"error":{"code":"pin_failed","message":"stub model pin failed"}}\n'
            exit 1
          fi
          state_file="${OPENCODE_STUB_SESSION_STATE_FILE:-}"
          if [ -n "$state_file" ] && [ -f "$state_file" ] && [ -n "$data" ]; then
            model_json="$(printf '%s' "$data" | jq -c '.model // empty' 2>/dev/null || true)"
            if [ -n "$model_json" ]; then
              tmp="${state_file}.tmp.$$"
              jq --argjson m "$model_json" '
                if type == "object" and has("data") and (.data | type) == "object" then .data.model = $m
                elif type == "object" then .model = $m
                else . end' "$state_file" >"$tmp" 2>/dev/null && mv "$tmp" "$state_file" 2>/dev/null || rm -f "$tmp" 2>/dev/null
            fi
          fi
          exit 0
          ;;
        /api/session/*/prompt)
          if ! printf '%s' "$data" | jq -e 'type == "object" and (.text | type) == "string"' >/dev/null 2>&1; then
            printf '{"error":{"code":"invalid_request","message":"prompt requires top-level string text"}}\n'
            exit 1
          fi
          if ! printf '%s' "$data" | jq -e 'if has("id") then ((.id | type) == "string" and (.id | startswith("msg_"))) else true end' >/dev/null 2>&1; then
            printf '{"error":{"code":"invalid_request","message":"prompt id must start with msg_"}}\n'
            exit 1
          fi
          text="$(printf '%s' "$data" | jq -r '.text' 2>/dev/null || true)"
          agent="${BOSS_OPENCODE_PROMPT_AGENT:-opencode}"
          sid_part="${api_path#/api/session/}"
          sid_part="${sid_part%/prompt}"
          herdr_bin="$(dirname "$0")/herdr"
          [ -x "$herdr_bin" ] || herdr_bin="$(command -v herdr 2>/dev/null || true)"
          if [ -n "$herdr_bin" ] && [ -x "$herdr_bin" ]; then
            out="$("$herdr_bin" agent prompt "$agent" "$text" 2>&1)"
            rc=$?
            if [ "$rc" -ne 0 ]; then
              printf '%s\n' "$out"
              exit "$rc"
            fi
            if [ -n "${HERDR_STUB_ROUND_DIR:-}" ]; then
              now_ms="$(test_now_ms)"
              stub_skill="$(printf '%s' "$text" | sed -n '1s#^[/$]\(openspec-[a-z-]*\).*#\1#p')"
              [ "${HERDR_STUB_SKIP_SKILL:-0}" != "1" ] || stub_skill=""
              stub_answer="${HERDR_STUB_ANSWER-}"
              case "$text" in *"Explore the change"*) stub_answer="${HERDR_STUB_ANSWER-Nothing is open.}" ;; esac
              jq -nc --argjson now "$now_ms" --arg text "$text" --arg skill "$stub_skill" --arg answer "$stub_answer" '
                {"data":([
                  {"id":"msg-u","type":"user","time":{"created":$now},"text":$text}]
                  + (if $skill == "" and $answer == "" then [] else [{"id":"msg-a","type":"assistant","time":{"created":($now+1)},
                      "content":((if $skill == "" then [] else [{"type":"tool","name":"skill","state":{"status":"completed","input":{"id":$skill}}}] end)
                                + (if $answer == "" then [] else [{"type":"text","text":$answer}] end))}] end)
                  + [{"id":"msg-i","type":"idle","time":{"created":($now+2)},"outcome":"succeeded"}]),"cursor":{}}' >"$HERDR_STUB_ROUND_DIR/opencode-messages.json.$$" 2>/dev/null &&
        mv -f "$HERDR_STUB_ROUND_DIR/opencode-messages.json.$$" "$HERDR_STUB_ROUND_DIR/opencode-messages.json" || true
            fi
            prompt_id="$(printf '%s' "$data" | jq -r '.id // "msg_stub"' 2>/dev/null || printf msg_stub)"
            printf '{"data":{"admittedSeq":1,"id":"%s","sessionID":"%s","delivery":"queue","timeCreated":%s}}\n' \
              "$prompt_id" "$sid_part" "$(test_now_ms)"
          else
            printf '{"data":{"admittedSeq":1,"sessionID":"%s"}}\n' "$sid_part"
          fi
          exit 0
          ;;
        *)
          exit 0
          ;;
      esac
    fi
    exit 0
    ;;
  *) exit 0 ;;
esac
EOF
cat >"$BIN/codex" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${CODEX_STUB_VERSION:-codex-cli 0.178.0}"
EOF
cat >"$BIN/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${CLAUDE_STUB_VERSION:-claude 1.0.0}"
EOF
chmod +x "$BIN/openspec" "$BIN/herdr" "$BIN/opencode" "$BIN/codex" "$BIN/claude"

# install_chat_stubs -- extend herdr and codex by the bound chat session
# "pane-chat". $CHAT/kind holds the harness, $CHAT/status the agent status;
# without $CHAT/kind the pane does not exist. Notifications and queued Codex
# prompts are logged to $CHAT/notifications and $CHAT/codex-queue.
install_chat_stubs() {
  CHAT="$TMP/chat"
  export CHAT
  mkdir -p "$CHAT"
  : >"$CHAT/notifications"
  : >"$CHAT/codex-queue"
  mv "$BIN/herdr" "$BIN/herdr.base"
  mv "$BIN/codex" "$BIN/codex.base"
  cat >"$BIN/herdr" <<'EOF'
#!/usr/bin/env bash
case "${1:-} ${2:-} ${3:-}" in
  "agent get pane-chat")
    printf '%s\n' "$*" >>"$HERDR_STUB_LOG"
    if [ -f "$CHAT/herdr-error" ]; then
      printf '{"error":{"code":"server_unavailable","message":"stub"}}\n'; exit 1
    fi
    if [ ! -f "$CHAT/kind" ]; then
      printf '{"error":{"code":"agent_not_found","message":"no agent in pane-chat"}}\n'; exit 1
    fi
    kind="$(cat "$CHAT/kind")"
    printf '{"result":{"agent":{"agent":"%s","name":"%s","pane_id":"pane-chat","workspace_id":"ws-1","tab_id":"tab-chat","agent_status":"%s","agent_session":{"agent":"%s","kind":"id","value":"%s"}}}}\n' \
      "$kind" "$(cat "$CHAT/name" 2>/dev/null || true)" "$(cat "$CHAT/status" 2>/dev/null || printf idle)" "$kind" "$(cat "$CHAT/session" 2>/dev/null || printf ses-chat)"
    exit 0
    ;;
  "notification show "*)
    printf '%s\n' "$*" >>"$CHAT/notifications"
    printf '{"result":{}}\n'
    exit 0
    ;;
esac
exec "$(dirname "$0")/herdr.base" "$@"
EOF
  cat >"$BIN/codex" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "queue" ]; then
  [ ! -f "$CHAT/codex-fail" ] || { echo "queue unavailable" >&2; exit 1; }
  printf '%s\n---QUEUED---\n' "$*" >>"$CHAT/codex-queue"
  exit 0
fi
exec "$(dirname "$0")/codex.base" "$@"
EOF
  chmod +x "$BIN/herdr" "$BIN/codex"
}
# chat_session <kind> [<status>] / chat_close -- the stub chat session.
chat_session() { printf '%s\n' "$1" >"$CHAT/kind"; printf '%s\n' "${2:-idle}" >"$CHAT/status"; }
chat_close() { rm -f "$CHAT/kind"; }

# Reset per-test stub state to fresh files under $TMP/run-...
new_stub_state() {
  local name="$1"
  STUB="$TMP/run-$name"
  mkdir -p "$STUB"
  export HERDR_STUB_LOG="$STUB/herdr.log"
  export HERDR_STUB_CWD_FILE="$STUB/tab.cwd"
  export HERDR_STUB_ROUND_DIR="$STUB"
  export HERDR_AGENT_START_LOG="$STUB/starts.log"
  export BOSS_OPENCODE_SESSION_WAIT_MS="${BOSS_OPENCODE_SESSION_WAIT_MS:-0}"
  export BOSS_OPENCODE_LATE_SESSION_WAIT_MS="${BOSS_OPENCODE_LATE_SESSION_WAIT_MS:-0}"
  : >"$HERDR_STUB_LOG"
  : >"$HERDR_AGENT_START_LOG"
}

run_boss() {
  env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" \
    BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    bash "$ROOT/runtime/bin/boss" "$@"
}
# answer_standstill <project> <choice> <pid> -- wait until a running boss
# (pid) raises a standstill request and answer it. A worker standstill does not
# end the run: the chat session decides (wait, prompt or inspect).
answer_standstill() {
  local project="$1" choice="$2" pid="$3" i=0 id answered=1 last=""
  while [ "$i" -lt 900 ] && kill -0 "$pid" 2>/dev/null; do
    id="$(jq -r 'select(.pending_request.kind? == "standstill" and .pending_request.answer == null) | .pending_request.id' "$project/.boss/state.json" 2>/dev/null || true)"
    if [ -n "$id" ] && [ "$id" != "$last" ]; then
      run_boss answer "$id" "$choice" --project "$project" >/dev/null 2>&1 && answered=0
      last="$id"
    fi
    i=$((i + 1))
    sleep 0.1 2>/dev/null || sleep 1
  done
  return "$answered"
}
# run_boss_decide <project> <choice> <boss args...> -- run boss in the
# background, answer its standstill request with <choice> and print the output.
run_boss_decide() {
  local project="$1" choice="$2" out pid
  shift 2
  out="$(mktemp "$TMP/decide.XXXXXX")"
  run_boss "$@" >"$out" 2>/dev/null &
  pid=$!
  answer_standstill "$project" "$choice" "$pid" || true
  wait_bounded "$pid" 40 >/dev/null || true
  cat "$out"
  rm -f "$out"
}
run_boss_fail() {
  env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" \
    BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    bash "$ROOT/runtime/bin/boss" "$@" 2>&1
}
run_boss_bg() {
  env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" \
    BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    bash "$ROOT/runtime/bin/boss" "$@"
}

write_config() {
  local project="$1" extra="${2:-}" roles="${3:-}"
  if [ -z "$roles" ]; then
    roles='[roles]
plan = "opencode"
apply = "opencode"'
  fi
  cat >"$project/boss.toml" <<EOF
$roles

[runners.opencode]
kind = "opencode"
model = "deepseek/deepseek-flash"
effort = "max"
apply = "/openspec-apply-change {change}"

[runners.codex]
kind = "codex"
model = "gpt-6.2-sol"
effort = "high"
profile = "work"
apply = "\$openspec-apply-change {change}"

[runners.claude]
kind = "claude"
model = "claude-opus-5-5"
effort = "high"
args = ["--permission-mode", "bypassPermissions"]
apply = "/openspec-apply-change {change}"

[models."deepseek/deepseek-flash"]
provider = "deepseek"
vendor = "deepseek"
billing = "metered"

[models."gpt-6.2-sol"]
provider = "openai"
vendor = "openai"
billing = "quota"

[models."claude-opus-5-5"]
provider = "anthropic"
vendor = "anthropic"
billing = "quota"

[tests]
command = "if [ -f fixed ]; then echo '2 passed, 0 failed'; else echo '1 passed, 1 failed'; exit 1; fi"
timeout_s = 10
$extra
EOF
}

make_project() {
  local dir="$1" extra="${2:-}" roles="${3:-}"
  mkdir -p "$dir/openspec/changes/archive"
  printf 'schema: spec-driven\n' >"$dir/openspec/config.yaml"
  write_config "$dir" "$extra" "$roles"
  printf '.boss/\nboss.toml\n' >"$dir/.gitignore"
  git -C "$dir" init -q
  git -C "$dir" config user.name "Explorer"
  git -C "$dir" config user.email "explorer@example.com"
  git -C "$dir" add .gitignore openspec/config.yaml
  git -C "$dir" commit -qm "initial code"
}

seed_change() {
  local project="$1" change="$2"
  mkdir -p "$project/openspec/changes/$change/specs/core"
  printf '# Proposal %s\n' "$change" >"$project/openspec/changes/$change/proposal.md"
  printf '# Design %s\n' "$change" >"$project/openspec/changes/$change/design.md"
  printf '# Spec\n' >"$project/openspec/changes/$change/specs/core/spec.md"
  printf -- '- [ ] 1.1 Do it\n' >"$project/openspec/changes/$change/tasks.md"
}


# Shared fixture and helper definitions extracted from the suite body.
reset_project_branch() {
  git -C "$P_MODEL" checkout -q master 2>/dev/null || true
  git -C "$P_MODEL" branch -D "boss/$1" >/dev/null 2>&1 || true
  rm -rf "$P_MODEL/.boss"
}
run_dispatch_model() {
  local kind="$1" env_extra="$2"
  reset_project_branch m1
  # shellcheck disable=SC2086
  env $env_extra PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" \
    BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    bash "$ROOT/runtime/bin/boss" dispatch m1 --project "$P_MODEL" --runner "$kind"
}

QSTUB="$TMP/run-quota"
mkdir -p "$QSTUB"
QNOW=2000000000
QOBS="$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$QNOW")"
QCFG='{"enabled":true,"five_hour_stop_percent":90,"week_stop_percent":97,"poll_s":60,"claude":{"five_hour_stop_percent":90,"week_stop_percent":97},"codex":{"five_hour_stop_percent":90,"week_stop_percent":97}}'
QCFG_OVERRIDE='{"enabled":true,"five_hour_stop_percent":90,"week_stop_percent":97,"poll_s":60,"claude":{"five_hour_stop_percent":90,"week_stop_percent":95},"codex":{"five_hour_stop_percent":90,"week_stop_percent":97}}'
QCFG_DISABLED='{"enabled":false,"five_hour_stop_percent":90,"week_stop_percent":97,"poll_s":60,"claude":{"five_hour_stop_percent":90,"week_stop_percent":97},"codex":{"five_hour_stop_percent":90,"week_stop_percent":97}}'
QONE="$QSTUB/claude-one-window.json"
jq -nc --arg at "$QOBS" --argjson r "$((QNOW + 3600))" '{at: $at, rate_limits: {five_hour: {used_percentage: 10, resets_at: $r}}}' >"$QONE"
quota_py() {
  local codex_dir="$1" claude_file="$2"; shift 2
  env BOSS_CODEX_SESSIONS_DIR="$codex_dir" BOSS_CLAUDE_RATE_LIMITS_FILE="$claude_file" \
    python3 "$ROOT/runtime/lib/boss_quota.py" "$@"
}
quota_boss() {
  local codex_dir="$1" claude_file="$2" now="$3"; shift 3
  env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    TMPDIR="$STUB" BOSS_CODEX_SESSIONS_DIR="$codex_dir" BOSS_CLAUDE_RATE_LIMITS_FILE="$claude_file" BOSS_QUOTA_NOW="$now" \
    bash "$ROOT/runtime/bin/boss" "$@"
}
quota_boss_bg() {
  local codex_dir="$1" claude_file="$2" now="$3"; shift 3
  exec env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    TMPDIR="$STUB" BOSS_CODEX_SESSIONS_DIR="$codex_dir" BOSS_CLAUDE_RATE_LIMITS_FILE="$claude_file" BOSS_QUOTA_NOW="$now" \
    bash "$ROOT/runtime/bin/boss" "$@"
}
write_claude_quota_file() {
  local file="$1" u5="$2" uw="$3" r5="$4" rw="$5" at="${6:-}"
  [ -n "$at" ] || at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "$(dirname "$file")"
  jq -nc --arg at "$at" --argjson u5 "$u5" --argjson uw "$uw" --argjson r5 "$r5" --argjson rw "$rw" \
    '{at: $at, rate_limits: {five_hour: {used_percentage: $u5, resets_at: $r5}, seven_day: {used_percentage: $uw, resets_at: $rw}}}' >"$file"
}
write_codex_quota_file() {
  local file="$1" u5="$2" uw="$3" r5="$4" rw="$5" at="${6:-}"
  [ -n "$at" ] || at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "$(dirname "$file")"
  jq -nc --arg at "$at" --argjson u5 "$u5" --argjson uw "$uw" --argjson r5 "$r5" --argjson rw "$rw" \
    '{timestamp: $at, type: "event_msg", payload: {info: {rate_limits: {primary: {used_percent: $u5, window_minutes: 300, resets_at: $r5}, secondary: {used_percent: $uw, window_minutes: 10080, resets_at: $rw}}}}}' >"$file"
}
quota_tree_state() {
  local dir="$1" f
  find "$dir" -type f 2>/dev/null | sort | while IFS= read -r f; do
    [ -n "$f" ] && sha256sum "$f"
  done
}
seed_quota_active_state() {
  local project="$1" change="$2" phase="${3:-apply}" branch base started
  branch="boss/$(printf '%s' "$change" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9_-]/-/g')"
  base="$(git -C "$project" branch --show-current)"
  if git -C "$project" show-ref --verify --quiet "refs/heads/$branch"; then
    git -C "$project" checkout -q "$branch"
  else
    git -C "$project" checkout -q -b "$branch" "$base"
  fi
  started="$(date '+%Y-%m-%dT%H:%M:%S%z')"
  mkdir -p "$project/.boss"
  jq -n --arg change "$change" --arg phase "$phase" --arg branch "$branch" \
    --arg base "$base" --arg started "$started" '
    {version: 1, active_change: $change, phase: $phase, branch: $branch,
     base_branch: $base, status: "running", paused: false, stop_requested: false,
     started_at: $started, updated_at: $started, workers: {}, worker: null,
     review_worker: null, plan_worker: null, apply_fix_rounds: 0, last_test: null,
     last_review: null, model: null, next_change: null, derived_from_goal: false,
     active: {change: $change, phase: $phase, branch: $branch, base_branch: $base,
       started_at: $started, worker: null, last_test: null, last_review: null,
       owned_paths: [], owned_fingerprints: {}},
     last_result: {status: "started", change: $change, source: "queue", at: $started}}' \
    >"$project/.boss/state.json"
}

QCFGPROJ="$TMP/proj-quota-config"
mkdir -p "$QCFGPROJ/openspec"
write_quota_cfg() {
  local extra="${1:-}" tests_extra="${2:-}"
  cat >"$QCFGPROJ/boss.toml" <<EOF
[roles]
apply = "codex"
[runners.codex]
kind = "codex"
model = "m"
[tests]
command = "echo 1 passed, 0 failed"
timeout_s = 5
$tests_extra
$extra
EOF
}

QHOOK="$TMP/quota-prompt-hook.sh"
cat >"$QHOOK" <<'EOF'
#!/usr/bin/env bash
text="${1:-}"
[ -n "${QUOTA_HOOK_NEEDLE:-}" ] || exit 0
case "$text" in *"$QUOTA_HOOK_NEEDLE"*) ;; *) exit 0 ;; esac
if [ -n "${QUOTA_HOOK_MARKER:-}" ] && [ -f "$QUOTA_HOOK_MARKER" ]; then exit 0; fi
now="$(date +%s)"
if [ -n "${QUOTA_HOOK_PROJECTS_DIR:-}" ]; then
  mkdir -p "$QUOTA_HOOK_PROJECTS_DIR"
  printf '%s\n' '{"type":"assistant","sessionId":"ses-stub","message":{"model":"other-claude"}}' >"$QUOTA_HOOK_PROJECTS_DIR/ses-stub.jsonl"
fi
if [ -n "${QUOTA_HOOK_FILE:-}" ]; then
  used="${QUOTA_HOOK_USED:-95}"
  reset_offset="${QUOTA_HOOK_RESET_OFFSET_S:-3600}"
  jq -nc --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson u "$used" \
    --argjson r "$((now + reset_offset))" --argjson rw "$((now + 7200))" \
    '{at: $at, rate_limits: {five_hour: {used_percentage: $u, resets_at: $r}, seven_day: {used_percentage: 10, resets_at: $rw}}}' >"$QUOTA_HOOK_FILE"
fi
if [ -n "${QUOTA_HOOK_MARKER:-}" ]; then : >"$QUOTA_HOOK_MARKER"; fi
exit 0
EOF
chmod +x "$QHOOK"
quota_hook_export() {
  local needle="$1" file="$2" marker="$3" projects_dir="${4:-}"
  export HERDR_PROMPT_HOOK="$QHOOK" QUOTA_HOOK_NEEDLE="$needle" QUOTA_HOOK_FILE="$file" QUOTA_HOOK_MARKER="$marker"
  if [ -n "$projects_dir" ]; then
    export QUOTA_HOOK_PROJECTS_DIR="$projects_dir" BOSS_CLAUDE_PROJECTS_DIR="$projects_dir"
  else
    unset QUOTA_HOOK_PROJECTS_DIR BOSS_CLAUDE_PROJECTS_DIR
  fi
}
quota_hook_unset() {
  unset HERDR_PROMPT_HOOK QUOTA_HOOK_NEEDLE QUOTA_HOOK_FILE QUOTA_HOOK_MARKER QUOTA_HOOK_PROJECTS_DIR BOSS_CLAUDE_PROJECTS_DIR
}
quota_kill_bg() {
  local pid="$1"
  kill -9 "$pid" 2>/dev/null || true
  wait_bounded "$pid" 5 >/dev/null 2>&1 || true
}

SUP_GATE="$TMP/sup-gate.sh"
cat >"$SUP_GATE" <<'EOF'
#!/usr/bin/env bash
if [ -f "$PWD/fixed" ]; then echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"; exit 1
EOF
chmod +x "$SUP_GATE"

runner_fp() {
  local proj="$1" name="$2"
  bash -c '. "$1/runtime/bin/boss-lib.sh"; cfg="$(config_json "$2")"; r="$(printf "%s" "$cfg" | jq -c --arg n "$3" ".runners[\$n] + {name: \$n}")"; runner_config_fingerprint "$r"' _ "$ROOT" "$proj" "$name"
}

oc_paged_project() {
  local dir="$1" change="$2"
  make_project "$dir" "" $'[roles]\napply = "opencode"'
  sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$dir/boss.toml"
  seed_change "$dir" "$change"
  git -C "$dir" add "openspec/changes/$change"
  git -C "$dir" commit -qm "seed $change"
  printf -- '- [ ] %s — pending\n' "$change" >"$dir/openspec/queue.md"
}

make_quota_doc_project() {
  P_QDOC="$TMP/proj-quota-doctor"
  make_project "$P_QDOC" "" $'[roles]\nplan = "claude"\napply = "codex"'
  sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QDOC/boss.toml"
}

write_wait_suite_stub() {
  local file="$1"
  cat >"$file" <<'EOF'
#!/usr/bin/env bash
echo "fixture test progress"
while [ ! -f .boss/allow-suite ]; do sleep 0.05; done
echo "2 passed, 0 failed"
EOF
  chmod +x "$file"
}

new_stub_state default
