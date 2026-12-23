#!/usr/bin/env bash
# Regression case: orchestrator
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

unset BOSS_TEST_JOBS
RUNNER="$ROOT/tests/run.sh"
FIXDIR="$TMP/fixture-cases"
mkdir -p "$FIXDIR"
export FIXTURE_LIB="$ROOT/tests/lib.sh"

cat >"$FIXDIR/pass-a.sh" <<'EOF'
#!/usr/bin/env bash
printf 'fixture pass-a ran\n'
printf '2 0\n' >"$BOSS_TEST_RESULT_FILE"
EOF
cat >"$FIXDIR/pass-b.sh" <<'EOF'
#!/usr/bin/env bash
printf 'fixture pass-b ran\n'
printf '3 0\n' >"$BOSS_TEST_RESULT_FILE"
EOF
cat >"$FIXDIR/fail-c.sh" <<'EOF'
#!/usr/bin/env bash
printf 'FAIL: fixture failure\n'
printf '1 1\n' >"$BOSS_TEST_RESULT_FILE"
exit 1
EOF
cat >"$FIXDIR/missing.sh" <<'EOF'
#!/usr/bin/env bash
printf 'fixture missing summary\n'
exit 0
EOF
cat >"$FIXDIR/malformed.sh" <<'EOF'
#!/usr/bin/env bash
printf 'not-a-summary\n' >"$BOSS_TEST_RESULT_FILE"
EOF
cat >"$FIXDIR/silent-fail.sh" <<'EOF'
#!/usr/bin/env bash
printf '5 0\n' >"$BOSS_TEST_RESULT_FILE"
exit 3
EOF
cat >"$FIXDIR/order-a.sh" <<'EOF'
#!/usr/bin/env bash
printf 'start %s\n' "$BOSS_TEST_CASE_NAME" >>"$CONC_LOG"
sleep 0.25
printf 'end %s\n' "$BOSS_TEST_CASE_NAME" >>"$CONC_LOG"
printf '1 0\n' >"$BOSS_TEST_RESULT_FILE"
EOF
cp "$FIXDIR/order-a.sh" "$FIXDIR/order-b.sh"
cp "$FIXDIR/order-a.sh" "$FIXDIR/order-c.sh"
cat >"$FIXDIR/isolation-a.sh" <<'EOF'
#!/usr/bin/env bash
# shellcheck source=/dev/null
. "$FIXTURE_LIB"
printf 'ISO %s TMP=%s HOME=%s STATE=%s BIN=%s\n' "$BOSS_TEST_CASE_NAME" "$TMP" "$HOME" "$STATE" "$BIN"
printf 'only-a\n' >"$TMP/isolated-marker"
check_eq "isolation-a: home is isolated" "$HOME" "$HOMEDIR"
check_eq "isolation-a: state is isolated" "$STATE" "$TMP/host-state"
check_eq "isolation-a: bin is isolated" "$BIN" "$TMP/bin"
finish_case
EOF
cat >"$FIXDIR/isolation-b.sh" <<'EOF'
#!/usr/bin/env bash
# shellcheck source=/dev/null
. "$FIXTURE_LIB"
printf 'ISO %s TMP=%s HOME=%s STATE=%s BIN=%s\n' "$BOSS_TEST_CASE_NAME" "$TMP" "$HOME" "$STATE" "$BIN"
check_eq "isolation-b: own marker absent" "absent" "$([ -e "$TMP/isolated-marker" ] && echo present || echo absent)"
check_eq "isolation-b: home is isolated" "$HOME" "$HOMEDIR"
finish_case
EOF
cat >"$FIXDIR/leak-fail.sh" <<'EOF'
#!/usr/bin/env bash
# shellcheck source=/dev/null
. "$FIXTURE_LIB"
printf '%s\n' "$TMP" >"$LEAK_TMP_FILE"
sleep 60 &
printf '%s\n' "$!" >"$LEAK_PID_FILE"
bad "fixture leak failure"
finish_case
EOF

run_nested() {
  (
    cd "$ROOT" || exit 1
    env BOSS_TEST_CASES_DIR="$FIXDIR" bash "$RUNNER" "$@"
  ) 2>&1
}

list_out="$(run_nested --list)"; list_rc=$?
check_eq "orchestrator: list exits 0" "0" "$list_rc"
check_contains "orchestrator: list includes pass-a" "pass-a" "$list_out"
check_contains "orchestrator: list includes isolation-b" "isolation-b" "$list_out"
check_contains "orchestrator: list is sorted" \
  "$(printf 'fail-c\nisolation-a\nisolation-b\nleak-fail\nmalformed\nmissing\norder-a\norder-b\norder-c\npass-a\npass-b\nsilent-fail')" "$list_out"

out="$(run_nested --only pass-a)"; rc=$?
check_eq "orchestrator: --only exits 0" "0" "$rc"
check_contains "orchestrator: --only runs selected" "fixture pass-a ran" "$out"
check_not_contains "orchestrator: --only skips others" "fixture pass-b ran" "$out"
check_contains "orchestrator: --only summary" "2 passed, 0 failed" "$out"

out="$(run_nested --only does-not-exist)"; rc=$?
check_eq "orchestrator: unknown case rejected" "true" "$([ "$rc" -ne 0 ] && echo true || echo false)"
check_contains "orchestrator: unknown case named" "does-not-exist" "$out"
check_not_contains "orchestrator: unknown case runs nothing" "fixture pass-a ran" "$out"

for bad_jobs in 0 -1 nope; do
  out="$(run_nested --only pass-a --jobs "$bad_jobs")"; rc=$?
  check_eq "orchestrator: invalid --jobs $bad_jobs rejected" "true" "$([ "$rc" -ne 0 ] && echo true || echo false)"
  check_contains "orchestrator: invalid --jobs $bad_jobs named" "$bad_jobs" "$out"
  check_not_contains "orchestrator: invalid --jobs $bad_jobs runs nothing" "fixture pass-a ran" "$out"
done
out="$(BOSS_TEST_JOBS=bad run_nested --only pass-a)"; rc=$?
check_eq "orchestrator: invalid env jobs rejected" "true" "$([ "$rc" -ne 0 ] && echo true || echo false)"
check_contains "orchestrator: invalid env jobs named" "bad" "$out"
check_not_contains "orchestrator: invalid env jobs runs nothing" "fixture pass-a ran" "$out"

out="$(run_nested --only missing)"; rc=$?
check_eq "orchestrator: missing summary fails" "true" "$([ "$rc" -ne 0 ] && echo true || echo false)"
check_contains "orchestrator: missing summary diagnostic" "FAIL: missing" "$out"
check_contains "orchestrator: missing summary totals" "0 passed, 1 failed" "$out"

out="$(run_nested --only malformed)"; rc=$?
check_eq "orchestrator: malformed summary fails" "true" "$([ "$rc" -ne 0 ] && echo true || echo false)"
check_contains "orchestrator: malformed summary diagnostic" "FAIL: malformed" "$out"
check_contains "orchestrator: malformed summary totals" "0 passed, 1 failed" "$out"

out="$(run_nested --only silent-fail)"; rc=$?
check_eq "orchestrator: nonzero exit with zero failures fails" "true" "$([ "$rc" -ne 0 ] && echo true || echo false)"
check_contains "orchestrator: silent failure diagnostic" "FAIL: silent-fail" "$out"
check_contains "orchestrator: silent failure totals" "5 passed, 1 failed" "$out"

out_seq="$(run_nested --only pass-a fail-c pass-b --jobs 1)"; rc_seq=$?
out_par="$(run_nested --only pass-a fail-c pass-b --jobs 2)"; rc_par=$?
check_eq "orchestrator: sequential mixed run fails" "true" "$([ "$rc_seq" -ne 0 ] && echo true || echo false)"
check_eq "orchestrator: parallel mixed run fails" "true" "$([ "$rc_par" -ne 0 ] && echo true || echo false)"
check_contains "orchestrator: sequential mixed totals" "6 passed, 1 failed" "$out_seq"
check_contains "orchestrator: parallel mixed totals" "6 passed, 1 failed" "$out_par"
check_contains "orchestrator: mixed FAIL line preserved" "FAIL: fixture failure" "$out_par"
check_contains "orchestrator: mixed pass-a output" "fixture pass-a ran" "$out_par"
check_contains "orchestrator: mixed pass-b output" "fixture pass-b ran" "$out_par"

out="$(run_nested --only isolation-a isolation-b --jobs 2)"; rc=$?
check_eq "orchestrator: isolation run exits 0" "0" "$rc"
iso_a="$(printf '%s\n' "$out" | grep '^ISO isolation-a ' || true)"
iso_b="$(printf '%s\n' "$out" | grep '^ISO isolation-b ' || true)"
check_eq "orchestrator: isolation both reported" "true" "$([ -n "$iso_a" ] && [ -n "$iso_b" ] && echo true || echo false)"
iso_a_tmp="$(printf '%s\n' "$iso_a" | sed -n 's/.* TMP=\([^ ]*\).*/\1/p')"
iso_b_tmp="$(printf '%s\n' "$iso_b" | sed -n 's/.* TMP=\([^ ]*\).*/\1/p')"
iso_a_home="$(printf '%s\n' "$iso_a" | sed -n 's/.* HOME=\([^ ]*\).*/\1/p')"
iso_b_home="$(printf '%s\n' "$iso_b" | sed -n 's/.* HOME=\([^ ]*\).*/\1/p')"
iso_a_state="$(printf '%s\n' "$iso_a" | sed -n 's/.* STATE=\([^ ]*\).*/\1/p')"
iso_b_state="$(printf '%s\n' "$iso_b" | sed -n 's/.* STATE=\([^ ]*\).*/\1/p')"
iso_a_bin="$(printf '%s\n' "$iso_a" | sed -n 's/.* BIN=\([^ ]*\).*/\1/p')"
iso_b_bin="$(printf '%s\n' "$iso_b" | sed -n 's/.* BIN=\([^ ]*\).*/\1/p')"
check_eq "orchestrator: isolation TMP differs" "true" "$([ "$iso_a_tmp" != "$iso_b_tmp" ] && echo true || echo false)"
check_eq "orchestrator: isolation HOME differs" "true" "$([ "$iso_a_home" != "$iso_b_home" ] && echo true || echo false)"
check_eq "orchestrator: isolation STATE differs" "true" "$([ "$iso_a_state" != "$iso_b_state" ] && echo true || echo false)"
check_eq "orchestrator: isolation BIN differs" "true" "$([ "$iso_a_bin" != "$iso_b_bin" ] && echo true || echo false)"

CONC_LOG="$TMP/conc.log"
: >"$CONC_LOG"
conc_out="$(CONC_LOG="$CONC_LOG" run_nested --only order-a order-b order-c --jobs 2)"; conc_rc=$?
check_eq "orchestrator: parallel ordering run exits 0" "0" "$conc_rc"
check_contains "orchestrator: parallel ordering totals" "3 passed, 0 failed" "$conc_out"
conc_max="$(awk '/^start/{cur++; if (cur>max) max=cur} /^end/{cur--} END{print max+0}' "$CONC_LOG")"
check_eq "orchestrator: at most two cases run concurrently" "2" "$conc_max"

: >"$CONC_LOG"
conc1_out="$(CONC_LOG="$CONC_LOG" BOSS_TEST_JOBS=2 run_nested --only order-a order-b --jobs 1)"; conc1_rc=$?
check_eq "orchestrator: --jobs overrides env exits 0" "0" "$conc1_rc"
check_contains "orchestrator: sequential ordering totals" "2 passed, 0 failed" "$conc1_out"
conc1_max="$(awk '/^start/{cur++; if (cur>max) max=cur} /^end/{cur--} END{print max+0}' "$CONC_LOG")"
check_eq "orchestrator: CLI jobs beats env" "1" "$conc1_max"

: >"$CONC_LOG"
if [ -n "$(command -v getconf || true)" ] && [ "$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)" -ge 2 ]; then
  expected_default_jobs=2
else
  expected_default_jobs=1
fi
default_out="$(CONC_LOG="$CONC_LOG" run_nested --only order-a order-b order-c)"; default_rc=$?
check_eq "orchestrator: default worker run exits 0" "0" "$default_rc"
check_contains "orchestrator: default worker totals" "3 passed, 0 failed" "$default_out"
default_max="$(awk '/^start/{cur++; if (cur>max) max=cur} /^end/{cur--} END{print max+0}' "$CONC_LOG")"
check_eq "orchestrator: default worker count bounded" "$expected_default_jobs" "$default_max"

LEAK_TMP_FILE="$TMP/leak-tmp"
LEAK_PID_FILE="$TMP/leak-pid"
out="$(LEAK_TMP_FILE="$LEAK_TMP_FILE" LEAK_PID_FILE="$LEAK_PID_FILE" run_nested --only leak-fail pass-a --jobs 2)"; rc=$?
check_eq "orchestrator: failing leak run fails" "true" "$([ "$rc" -ne 0 ] && echo true || echo false)"
check_contains "orchestrator: failing case FAIL line" "FAIL: fixture leak failure" "$out"
check_contains "orchestrator: other case still finishes" "fixture pass-a ran" "$out"
check_contains "orchestrator: failing run totals" "2 passed, 1 failed" "$out"
leak_tmp="$(cat "$LEAK_TMP_FILE" 2>/dev/null || true)"
check_eq "orchestrator: failed case temp tree removed" "absent" "$([ -n "$leak_tmp" ] && [ ! -e "$leak_tmp" ] && echo absent || echo present)"
leak_pid="$(cat "$LEAK_PID_FILE" 2>/dev/null || true)"
leak_alive=0
i=0
while [ "$i" -lt 20 ]; do
  if [ -n "$leak_pid" ] && kill -0 "$leak_pid" 2>/dev/null; then
    leak_alive=1
    sleep 0.05
  else
    leak_alive=0
    break
  fi
  i=$((i + 1))
done
check_eq "orchestrator: leaked background process reaped" "0" "$leak_alive"

check_eq "orchestrator: isolation case tmp cleaned a" "absent" "$([ ! -e "$iso_a_tmp" ] && echo absent || echo present)"
check_eq "orchestrator: isolation case tmp cleaned b" "absent" "$([ ! -e "$iso_b_tmp" ] && echo absent || echo present)"

finish_case
