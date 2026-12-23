#!/usr/bin/env bash
# Regression suite orchestrator for the single-loop boss runtime and boss skill.
# Each topic case runs in its own process and temporary tree; cases are
# independent and may be filtered, listed, or run in parallel.

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
CASES_DIR="${BOSS_TEST_CASES_DIR:-$ROOT/tests/cases}"

die() {
  printf 'tests/run.sh: %s\n' "$*" >&2
  exit 2
}

usage() {
  cat <<'EOF'
Usage: ./tests/run.sh [OPTIONS]

Options:
  --only <case>...   Run only the named case(s)
  --list             Print available case names and exit
  --jobs N           Run at most N cases concurrently
  -h, --help         Show this help

Environment:
  BOSS_TEST_JOBS=N         Default worker count override (--jobs wins)
  BOSS_TEST_CASES_DIR=DIR  Internal case directory override
EOF
}

ONLY=()
HAVE_ONLY=0
JOBS_RAW=""
JOBS_SET=0
LIST=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --list)
      LIST=1
      shift
      ;;
    --only)
      shift
      only_count=0
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -*) break ;;
        esac
        ONLY+=("$1")
        HAVE_ONLY=1
        only_count=$((only_count + 1))
        shift
      done
      [ "$only_count" -gt 0 ] || die "--only requires at least one case name"
      ;;
    --jobs)
      [ "$#" -ge 2 ] || die "--jobs requires a positive integer value"
      JOBS_RAW="$2"
      JOBS_SET=1
      shift 2
      ;;
    --jobs=*)
      JOBS_RAW="${1#--jobs=}"
      JOBS_SET=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      [ "$#" -eq 0 ] || die "unexpected argument: $1"
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      die "unexpected argument: $1"
      ;;
  esac
done

[ -d "$CASES_DIR" ] || die "cases directory not found: $CASES_DIR"

ALL_CASES=()
while IFS= read -r case_name; do
  [ -n "$case_name" ] || continue
  ALL_CASES+=("$case_name")
done < <(
  for case_file in "$CASES_DIR"/*.sh; do
    [ -f "$case_file" ] || continue
    base="${case_file##*/}"
    printf '%s\n' "${base%.sh}"
  done | LC_ALL=C sort
)

[ "${#ALL_CASES[@]}" -gt 0 ] || die "no cases found in: $CASES_DIR"

if [ "$LIST" -eq 1 ]; then
  printf '%s\n' "${ALL_CASES[@]}"
  exit 0
fi

SELECTED=()
if [ "$HAVE_ONLY" -eq 1 ]; then
  for requested in "${ONLY[@]}"; do
    found=0
    for candidate in "${ALL_CASES[@]}"; do
      if [ "$candidate" = "$requested" ]; then
        found=1
        break
      fi
    done
    [ "$found" -eq 1 ] || die "unknown case: $requested"
    duplicate=0
    for existing in "${SELECTED[@]}"; do
      if [ "$existing" = "$requested" ]; then
        duplicate=1
        break
      fi
    done
    [ "$duplicate" -eq 1 ] || SELECTED+=("$requested")
  done
else
  SELECTED=("${ALL_CASES[@]}")
fi

validate_jobs() {
  local raw="$1" source="$2"
  while [ "${#raw}" -gt 1 ] && [ "${raw#0}" != "$raw" ]; do
    raw="${raw#0}"
  done
  case "$raw" in
    ''|0|*[!0-9]*)
      die "invalid job count from $source: '$1'"
      ;;
  esac
}

detect_cpu_count() {
  local cpus=""
  if command -v getconf >/dev/null 2>&1; then
    cpus="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
  fi
  case "$cpus" in
    ''|*[!0-9]*) cpus="" ;;
  esac
  if [ -z "$cpus" ] && command -v nproc >/dev/null 2>&1; then
    cpus="$(nproc 2>/dev/null || true)"
  fi
  case "$cpus" in
    ''|*[!0-9]*) cpus="" ;;
  esac
  if [ -z "$cpus" ] && command -v sysctl >/dev/null 2>&1; then
    cpus="$(sysctl -n hw.ncpu 2>/dev/null || true)"
  fi
  case "$cpus" in
    ''|*[!0-9]*) cpus="" ;;
  esac
  printf '%s\n' "$cpus"
}

if [ "$JOBS_SET" -eq 1 ]; then
  validate_jobs "$JOBS_RAW" "--jobs"
  JOBS="$JOBS_RAW"
  while [ "${#JOBS}" -gt 1 ] && [ "${JOBS#0}" != "$JOBS" ]; do
    JOBS="${JOBS#0}"
  done
elif [ "${BOSS_TEST_JOBS+x}" = x ]; then
  validate_jobs "$BOSS_TEST_JOBS" "BOSS_TEST_JOBS"
  JOBS="$BOSS_TEST_JOBS"
  while [ "${#JOBS}" -gt 1 ] && [ "${JOBS#0}" != "$JOBS" ]; do
    JOBS="${JOBS#0}"
  done
else
  cpus="$(detect_cpu_count)"
  if [ -n "$cpus" ] && [ "$cpus" -lt 2 ]; then
    JOBS=1
  else
    JOBS=2
  fi
fi

RUN_PID=()
RUN_NAME=()
RUN_DIR=()
RUN_LOG=()
RUN_RC=()
RUN_DONE=()

start_case() {
  local name="$1"
  local case_file="$CASES_DIR/$name.sh"
  local base log result rcfile pid

  base="$(mktemp -d "${TMPDIR:-/tmp}/boss-test-case.XXXXXX")" || die "cannot create temporary case directory"
  mkdir -p "$base/work"
  log="$base/case.log"
  result="$base/result"
  rcfile="$base/rc"

  BOSS_TEST_CASE_ROOT="$base/work" \
  BOSS_TEST_RESULT_FILE="$result" \
  BOSS_TEST_CASE_NAME="$name" \
  python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' \
    bash -c 'bash "$1" >"$2" 2>&1; rc=$?; printf "%s\n" "$rc" >"$3.tmp"; mv "$3.tmp" "$3"; exit "$rc"' \
    _ "$case_file" "$log" "$rcfile" &
  pid=$!

  RUN_PID+=("$pid")
  RUN_NAME+=("$name")
  RUN_DIR+=("$base")
  RUN_LOG+=("$log")
  RUN_RC+=("$rcfile")
}

next_index=0
active=0
passed=0
failed=0

while [ "$next_index" -lt "${#SELECTED[@]}" ] || [ "$active" -gt 0 ]; do
  while [ "$active" -lt "$JOBS" ] && [ "$next_index" -lt "${#SELECTED[@]}" ]; do
    start_case "${SELECTED[$next_index]}"
    next_index=$((next_index + 1))
    active=$((active + 1))
  done

  progressed=0
  idx=0
  while [ "$idx" -lt "${#RUN_PID[@]}" ]; do
    if [ "${RUN_DONE[$idx]:-0}" -eq 0 ] && [ -f "${RUN_RC[$idx]}" ]; then
      pid="${RUN_PID[$idx]}"
      name="${RUN_NAME[$idx]}"
      base="${RUN_DIR[$idx]}"
      log="${RUN_LOG[$idx]}"
      result="$base/result"

      wait "$pid" 2>/dev/null
      rc=$?

      if kill -TERM -- "-$pid" 2>/dev/null; then
        sleep 0.05
        kill -KILL -- "-$pid" 2>/dev/null || true
      fi

      cat "$log" 2>/dev/null || true

      p=""
      f=""
      rest=""
      malformed=1
      if [ -f "$result" ]; then
        lines="$(wc -l < "$result" | tr -d ' ')"
        if [ "$lines" -le 1 ]; then
          read -r p f rest < "$result" || true
          case "$p" in
            ''|*[!0-9]*) ;;
            *)
              case "$f" in
                ''|*[!0-9]*) ;;
                *)
                  if [ -z "$rest" ]; then
                    malformed=0
                  fi
                  ;;
              esac
              ;;
          esac
        fi
      fi

      if [ "$malformed" -eq 1 ]; then
        printf 'FAIL: %s\n' "$name: missing or malformed result file (exit $rc)"
        failed=$((failed + 1))
      else
        passed=$((passed + p))
        failed=$((failed + f))
        if [ "$rc" -ne 0 ] && [ "$f" -eq 0 ]; then
          printf 'FAIL: %s\n' "$name: exited with status $rc without reporting a failed check"
          failed=$((failed + 1))
        fi
      fi

      rm -rf "$base"
      RUN_DONE[$idx]=1
      active=$((active - 1))
      progressed=1
    fi
    idx=$((idx + 1))
  done

  if [ "$active" -gt 0 ] && [ "$progressed" -eq 0 ]; then
    sleep 0.05
  fi
done

printf '\n%d passed, %d failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
