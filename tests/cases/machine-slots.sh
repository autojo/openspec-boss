#!/usr/bin/env bash
# Regression case: machine-slots
# Slots shared by all projects: limits, order, release after a crash, the old
# suite lock next to the new test slot, the deadlock rule, planning ahead, and
# waits of worker turns and test runs in status.
# shellcheck disable=SC2154  # PID_<name> variables are set by hold_bg
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

SLOTS_PY="$ROOT/runtime/lib/boss_slots.py"
MFILE="$BOSS_MACHINE_FILE"
mkdir -p "$(dirname "$MFILE")"
slots() { BOSS_STATE_DIR="$STATE" python3 "$SLOTS_PY" "$@"; }
# hold_cmd -- like slots, but runs the tool itself so that $! is its process id.
hold_cmd() { exec env BOSS_STATE_DIR="$STATE" python3 "$SLOTS_PY" "$@"; }
used() { slots status | jq -r --arg t "$1" '.slots[$t].used // 0'; }
# hold_bg <name> <type> <project> <wait> [<reserve>] -- start a holder below this shell.
hold_bg() {
  local name="$1" type="$2" project="$3" wait_s="$4" reserve="${5:-0}"
  rm -f "$TMP/$name.ready"
  hold_cmd hold --type "$type" --project "$project" --change "ch-$name" --label "$name" \
    --wait "$wait_s" --reserve "$reserve" --ready "$TMP/$name.ready" --quiet 1 &
  eval "PID_$name=\$!"
}
ready_status() { jq -r '.status // empty' "$TMP/$1.ready" 2>/dev/null; }
# runtime_sh <script> -- run bash code with the runtime libraries loaded.
runtime_sh() {
  env BOSS_STATE_DIR="$STATE" BIN_DIR="$ROOT/runtime/bin" PATH="$BIN:$PATH" bash -c \
    '. "$BIN_DIR/boss-lib.sh"; . "$BIN_DIR/boss-machine.sh"; '"$1"
}

printf 'workers = 2\ntest_runs = 1\n' >"$MFILE"

# 1. Competing processes share the limit.
hold_bg a worker /proj/one 0
hold_bg b worker /proj/two 0
wait_for_bg "two holders answered" '[ -s "$TMP/a.ready" ] && [ -s "$TMP/b.ready" ]'
check_eq "competing: first acquires" "acquired" "$(ready_status a)"
check_eq "competing: second acquires" "acquired" "$(ready_status b)"
hold_bg c worker /proj/three 0
wait_for_bg "third answered" '[ -s "$TMP/c.ready" ]'
check_eq "competing: third is refused at the limit" "busy" "$(ready_status c)"
check_eq "competing: usage" "2" "$(used worker)"
check_eq "competing: holders named" "/proj/one /proj/two" "$(slots status | jq -r '[.slots.worker.held[].holder.project] | sort | join(" ")')"

# 2. A killed holder frees its slot at once (the operating system drops the lock).
kill -9 "$PID_a"; wait "$PID_a" 2>/dev/null || true
check_eq "killed holder: slot is free" "1" "$(used worker)"
kill "$PID_b"; wait "$PID_b" 2>/dev/null || true
check_eq "ended holder: slot is free" "0" "$(used worker)"

# 3. A killed owner frees the slot, even when it has a child that lives on.
cat >"$TMP/owner.sh" <<'EOF'
slot_acquire turn worker /proj/owner own-change 0 0 || exit 3
sleep 300 &
printf '%s %s\n' "$!" "$(slot_var_pid turn)" >"$OWNER_OUT"
wait
EOF
env OWNER_OUT="$TMP/owner.out" BOSS_STATE_DIR="$STATE" BIN_DIR="$ROOT/runtime/bin" PATH="$BIN:$PATH" bash -c \
  '. "$BIN_DIR/boss-lib.sh"; . "$BIN_DIR/boss-machine.sh"; '"$(cat "$TMP/owner.sh")" &
owner=$!
wait_for_bg "owner holds a slot" '[ -s "$TMP/owner.out" ]' "$owner"
read -r owner_child owner_holder <"$TMP/owner.out"
check_eq "owner: slot is taken" "1" "$(used worker)"
kill -9 "$owner"; wait "$owner" 2>/dev/null || true
wait_for_bg "owner killed: slot freed" '[ "$(used worker)" = 0 ]'
check_eq "owner killed: the child lives on" "yes" "$(kill -0 "$owner_child" 2>/dev/null && echo yes || echo no)"
check_eq "owner killed: the holder is gone" "no" "$(kill -0 "$owner_holder" 2>/dev/null && echo yes || echo no)"
kill "$owner_child" 2>/dev/null || true; wait "$owner_child" 2>/dev/null || true

# 4. A normal end of the owner frees it too, without a release call.
runtime_sh 'slot_acquire turn worker /proj/owner c 0 0; exit 0'
wait_for_bg "owner exited: slot freed" '[ "$(used worker)" = 0 ]'

# 5. Waiting requests are served in their order, across projects.
printf 'workers = 1\n' >"$MFILE"
hold_bg first worker /proj/first 0
wait_for_bg "first holds" '[ -s "$TMP/first.ready" ]'
hold_bg older worker /proj/older 30
sleep 0.4
hold_bg younger worker /proj/younger 30
sleep 0.4
check_eq "order: two requests wait" "older younger" "$(slots status | jq -r '[.waiting[].project | sub("^/proj/"; "")] | join(" ")')"
check_eq "order: nobody has a slot yet" "" "$(ready_status older)$(ready_status younger)"
kill "$PID_first"; wait "$PID_first" 2>/dev/null || true
wait_for_bg "order: the older request gets it" '[ "$(ready_status older)" = acquired ]'
check_eq "order: the younger request still waits" "" "$(ready_status younger)"
kill "$PID_older"; wait "$PID_older" 2>/dev/null || true
wait_for_bg "order: then the younger one" '[ "$(ready_status younger)" = acquired ]'
kill "$PID_younger"; wait "$PID_younger" 2>/dev/null || true
check_eq "order: queue is empty after all" "0" "$(slots status | jq -r '.waiting | length')"
# A waiter that dies leaves the queue.
hold_bg first worker /proj/first 0
wait_for_bg "first holds again" '[ -s "$TMP/first.ready" ]'
hold_bg ghost worker /proj/ghost 30
sleep 0.4
check_eq "ghost waits" "1" "$(slots status | jq -r '.waiting | length')"
kill -9 "$PID_ghost"; wait "$PID_ghost" 2>/dev/null || true
check_eq "dead waiter leaves the queue" "0" "$(slots status | jq -r '.waiting | length')"
hold_bg real worker /proj/real 30
sleep 0.3
kill "$PID_first"; wait "$PID_first" 2>/dev/null || true
wait_for_bg "queue goes on without the dead waiter" '[ "$(ready_status real)" = acquired ]'
kill "$PID_real"; wait "$PID_real" 2>/dev/null || true

# 6. A request without waiting never takes the last free slot of a reserve.
printf 'workers = 2\n' >"$MFILE"
hold_bg one worker /proj/one 0
wait_for_bg "one holds" '[ -s "$TMP/one.ready" ]'
hold_bg ahead worker /proj/one 0 1
wait_for_bg "ahead answered" '[ -s "$TMP/ahead.ready" ]'
check_eq "reserve: planning ahead leaves one slot free" "busy" "$(ready_status ahead)"
hold_bg main worker /proj/one 0
wait_for_bg "main answered" '[ -s "$TMP/main.ready" ]'
check_eq "reserve: the running change still gets it" "acquired" "$(ready_status main)"
kill "$PID_one" "$PID_main"; wait "$PID_one" "$PID_main" 2>/dev/null || true
hold_bg ahead2 worker /proj/one 0 1
wait_for_bg "ahead2 answered" '[ -s "$TMP/ahead2.ready" ]'
check_eq "reserve: with free slots planning ahead goes on" "acquired" "$(ready_status ahead2)"
kill "$PID_ahead2"; wait "$PID_ahead2" 2>/dev/null || true

# 7. Deadlock rule: a worker slot is never held while waiting for a test slot.
check_eq "deadlock: worker slot waiting for test is refused" "4" "$(runtime_sh 'slot_acquire w worker /p c 0 0; slot_acquire t test /p c 2 0; echo $?')"
check_eq "deadlock: merge slot may wait for test" "0" "$(runtime_sh 'slot_acquire m merge /p c 0 0 project1; slot_acquire t test /p c 2 0; echo $?')"
check_eq "deadlock: planning ahead (passive) does not count" "0" "$(runtime_sh 'slot_acquire ahead worker /p c 0 0 "" passive; slot_acquire t test /p c 2 0; echo $?')"
check_eq "deadlock: a test slot may wait for a worker slot" "0" "$(runtime_sh 'slot_acquire t test /p c 0 0; slot_acquire w worker /p c 2 0; echo $?')"
wait_for_bg "deadlock: nothing stays held" '[ "$(used worker) $(used test)" = "0 0" ]'

# 8. Old runtime next to the new one: the first test slot is the old suite lock.
LEGACY="$STATE/locks/suite.lock"
mkdir -p "$STATE/locks"
printf 'workers = 2\ntest_runs = 1\n' >"$MFILE"
cat >"$TMP/legacy.py" <<'EOF'
import fcntl, json, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
os.write(fd, json.dumps({"pid": os.getpid(), "project": "legacy-project"}).encode())
open(sys.argv[2], "w").write("held")
time.sleep(60)
EOF
python3 "$TMP/legacy.py" "$LEGACY" "$TMP/legacy.held" &
legacy=$!
wait_for_bg "legacy holder ready" '[ -f "$TMP/legacy.held" ]' "$legacy"
check_eq "legacy: the new runtime sees the old holder" "legacy-project" "$(slots status | jq -r '.slots.test.held[0].holder.project')"
hold_bg newtest test /proj/new 0
wait_for_bg "newtest answered" '[ -s "$TMP/newtest.ready" ]'
check_eq "legacy: a new test run waits for the old one" "busy" "$(ready_status newtest)"
kill "$legacy"; wait "$legacy" 2>/dev/null || true
hold_bg newtest2 test /proj/new 0
wait_for_bg "newtest2 answered" '[ -s "$TMP/newtest2.ready" ]'
check_eq "legacy: free after the old run ends" "acquired" "$(ready_status newtest2)"
check_eq "legacy: new holder writes the old file's format" "/proj/new" "$(jq -r '.project' "$LEGACY")"
check_eq "legacy: an old runtime cannot take the lock now" "blocked" \
  "$(python3 -c 'import fcntl,os,sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); print("taken")
except BlockingIOError:
    print("blocked")' "$LEGACY")"
kill "$PID_newtest2"; wait "$PID_newtest2" 2>/dev/null || true
check_eq "legacy: released again" "0" "$(used test)"

# 9. A test run (boss test) takes a test slot without a flock command.
NOFLOCK="$TMP/noflock-bin"
make_noflock_path "$NOFLOCK"
new_stub_state slots
P_T="$TMP/proj-slots"
make_project "$P_T"
sed -i.bak "s|^command = .*|command = \"echo '3 passed, 0 failed'\"|" "$P_T/boss.toml"
rm -f "$P_T/boss.toml.bak"
out="$(env PATH="$NOFLOCK" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" test --project "$P_T" --json 2>&1)"
check_eq "no flock command: test run passes" "pass" "$(jq -r '.result' <<<"$out")"
check_eq "no flock command: slot released afterwards" "0" "$(used test)"
# Another project's test run holds the slot: the gate waits, names it and gives up in time.
hold_bg other test /proj/other-project 0
wait_for_bg "other test run holds" '[ -s "$TMP/other.ready" ]'
out="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_SUITE_LOCK_TIMEOUT_S=1 BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" test --project "$P_T" --json 2>&1)"
check_contains "test run waits for the other project" "waiting for suite lock held by project=/proj/other-project" "$out"
check_contains "test run gives up after its wait" "suite_busy" "$out"
kill "$PID_other"; wait "$PID_other" 2>/dev/null || true
# BOSS_SUITE_LOCK=off keeps working and takes no slot.
out="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_SUITE_LOCK=off BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" test --project "$P_T" --json 2>&1)"
check_eq "suite lock off: passes" "pass" "$(jq -r '.result' <<<"$out")"

# 10. A worker turn waits for a slot, shows the wait in status and goes on.
new_stub_state slots-turn
P_W="$TMP/proj-turn"
make_project "$P_W" "" $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
printf -- '- [ ] turn-change — pending\n' >"$P_W/openspec/queue.md"
sed -i.bak "s|^command = .*|command = \"echo '3 passed, 0 failed'\"|" "$P_W/boss.toml"; rm -f "$P_W/boss.toml.bak"
printf 'workers = 1\n' >"$MFILE"
hold_bg busy worker /proj/other 0
wait_for_bg "busy holder holds the only slot" '[ -s "$TMP/busy.ready" ]'
run_boss run --project "$P_W" --once --json >"$STUB/turn.out" 2>"$STUB/turn.err" &
turn_pid=$!
wait_for_bg "the turn waits for a slot" '[ "$(run_boss status --project "$P_W" --json 2>/dev/null | jq -r ".activity")" = waiting_slot ]' "$turn_pid"
st="$(run_boss status --project "$P_W" --json)"
check_eq "wait: status names the slot type" "worker" "$(jq -r '.machine.waiting[0].type' <<<"$st")"
check_eq "wait: status names the change" "turn-change" "$(jq -r '.machine.waiting[0].change' <<<"$st")"
check_eq "wait: limit is shown" "1" "$(jq -r '.machine.limits.workers' <<<"$st")"
check_contains "wait: text status says so" "waiting for a worker slot (limit 1" "$(run_boss status --project "$P_W")"
check_contains "wait: text status says it is no standstill" "not a standstill" "$(run_boss status --project "$P_W")"
check_contains "wait: journal says so" "waiting for a free worker slot" "$(cat "$P_W/.boss/journal.md")"
sleep 1
check_eq "wait: no request was raised for the wait" "null" "$(jq -r '.pending_request // "null"' "$P_W/.boss/state.json")"
check_eq "wait: no prompt was sent yet" "0" "$(grep -c '^explore' "$HERDR_STUB_LOG" || true)"
kill "$PID_busy"; wait "$PID_busy" 2>/dev/null || true
wait_bounded "$turn_pid" 90; turn_rc=$?
check_eq "wait: the run finishes after the slot is free" "0" "$turn_rc"
check_eq "wait: change archived" "1" "$(jq -r '.archived | length' "$STUB/turn.out")"
check_eq "wait: all slots free at the end" "0" "$(used worker)"
check_contains "wait: journal tells it was freed" "worker slot free after" "$(cat "$P_W/.boss/journal.md")"

# 11. A test run waits for another project's test run and status says for whom.
new_stub_state slots-test
P_G="$TMP/proj-gate"
make_project "$P_G" "" $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
printf -- '- [ ] gate-change — pending\n' >"$P_G/openspec/queue.md"
sed -i.bak "s|^command = .*|command = \"echo '3 passed, 0 failed'\"|" "$P_G/boss.toml"; rm -f "$P_G/boss.toml.bak"
printf 'workers = 2\ntest_runs = 1\n' >"$MFILE"
hold_bg gateother test /proj/gate-other 0
wait_for_bg "foreign test run holds" '[ -s "$TMP/gateother.ready" ]'
run_boss run --project "$P_G" --once --json >"$STUB/gate.out" 2>"$STUB/gate.err" &
gate_pid=$!
wait_for_bg "the gate waits" '[ "$(jq -r .status "$P_G/.boss/test-operation.json" 2>/dev/null)" = waiting_suite_lock ]' "$gate_pid"
check_contains "gate wait: status names the project it waits for" "gate-other" "$(run_boss status --project "$P_G")"
check_eq "gate wait: activity is the wait, not a standstill" "waiting_suite_lock" "$(run_boss status --project "$P_G" --json | jq -r '.activity')"
check_eq "gate wait: the ticket is visible" "test" "$(slots status --project "$P_G" | jq -r '.waiting_here[0].type')"
check_eq "gate wait: worker slot is not held while the gate waits" "0" "$(used worker)"
kill "$PID_gateother"; wait "$PID_gateother" 2>/dev/null || true
wait_bounded "$gate_pid" 90; gate_rc=$?
check_eq "gate wait: the run finishes after the slot is free" "0" "$gate_rc"
check_eq "gate wait: change archived" "1" "$(jq -r '.archived | length' "$STUB/gate.out")"
check_eq "gate wait: test slot free at the end" "0" "$(used test)"

# 12. Every kind of worker turn holds a slot while its prompt runs (planning,
# apply, review), and none is left behind afterwards.
new_stub_state slots-kinds
P_K="$TMP/proj-kinds"
make_project "$P_K" "" $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
printf -- '- [ ] kinds-change — pending\n' >"$P_K/openspec/queue.md"
sed -i.bak "s|^command = .*|command = \"echo '3 passed, 0 failed'\"|" "$P_K/boss.toml"; rm -f "$P_K/boss.toml.bak"
printf 'workers = 2\n' >"$MFILE"
cat >"$STUB/kinds-hook.sh" <<HOOK
#!/usr/bin/env bash
case "\${1:-}" in *"Independently review"*) kind=review ;; *xplor*) kind=plan ;; *) kind=other ;; esac
printf '%s %s\n' "\$kind" "\$(BOSS_STATE_DIR="$STATE" python3 "$SLOTS_PY" status | jq -r '.slots.worker.used')" >>"$STUB/kinds.log"
exit 0
HOOK
chmod +x "$STUB/kinds-hook.sh"
HERDR_PROMPT_HOOK="$STUB/kinds-hook.sh" run_boss run --project "$P_K" --once --json >"$STUB/kinds.out" 2>"$STUB/kinds.err"
check_eq "kinds: every prompt ran inside a slot" "" "$(awk '$2 != 1' "$STUB/kinds.log")"
check_eq "kinds: the review turn held a slot" "yes" "$(grep -q '^review 1$' "$STUB/kinds.log" && echo yes || echo no)"
check_eq "kinds: the planning turn held a slot" "yes" "$(grep -q '^plan 1$' "$STUB/kinds.log" && echo yes || echo no)"
check_eq "kinds: change archived" "1" "$(jq -r '.archived | length' "$STUB/kinds.out")"
check_eq "kinds: no slot is left" "0" "$(used worker)"

# 13. A ticket that was removed from outside is made again, and the waiter
# still gets its slot.
printf 'workers = 1\n' >"$MFILE"
hold_bg tkbusy worker /proj/one 0
wait_for_bg "ticket: busy holder" '[ -s "$TMP/tkbusy.ready" ]'
hold_bg tkwait worker /proj/two 60
wait_for_bg "ticket: waiter queued" '[ "$(slots status | jq -r ".waiting | length")" = 1 ]'
old_ticket="$(slots status | jq -r '.waiting[0].ticket')"
rm -f "$STATE/slots/worker/queue/$old_ticket"
wait_for_bg "ticket: a new ticket appears" '[ "$(slots status | jq -r ".waiting[0].ticket // empty")" != "" ] && [ "$(slots status | jq -r ".waiting[0].ticket")" != "$old_ticket" ]'
check_eq "ticket: still one waiter" "1" "$(slots status | jq -r '.waiting | length')"
kill "$PID_tkbusy"; wait "$PID_tkbusy" 2>/dev/null || true
wait_for_bg "ticket: the waiter gets the slot" '[ "$(ready_status tkwait)" = acquired ]'
kill "$PID_tkwait"; wait "$PID_tkwait" 2>/dev/null || true

# 14. A stop ends the wait for a slot: no prompt, paused, and a resume repeats
# the same step.
new_stub_state slots-stop
P_S="$TMP/proj-stop"
make_project "$P_S" "" $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
printf -- '- [ ] stop-change — pending\n' >"$P_S/openspec/queue.md"
sed -i.bak "s|^command = .*|command = \"echo '3 passed, 0 failed'\"|" "$P_S/boss.toml"; rm -f "$P_S/boss.toml.bak"
printf 'workers = 1\n' >"$MFILE"
hold_bg stopbusy worker /proj/other 0
wait_for_bg "stop: busy holder" '[ -s "$TMP/stopbusy.ready" ]'
run_boss run --project "$P_S" --json >"$STUB/stop.out" 2>"$STUB/stop.err" &
stop_pid=$!
wait_for_bg "stop: the turn waits" '[ "$(run_boss status --project "$P_S" --json 2>/dev/null | jq -r ".activity")" = waiting_slot ]' "$stop_pid"
run_boss stop --project "$P_S" >/dev/null 2>&1
wait_bounded "$stop_pid" 20 >/dev/null; stop_rc=$?
check_eq "stop: the run ends promptly" "0" "$stop_rc"
check_eq "stop: paused" "true" "$(jq -r '.paused' "$P_S/.boss/state.json")"
check_eq "stop: reported as stopped" "stopped" "$(jq -r '.last_result.status' "$P_S/.boss/state.json")"
check_eq "stop: no prompt was sent" "0" "$(grep -c '^explore' "$HERDR_STUB_LOG" || true)"
check_contains "stop: journal says why" "stop requested while waiting for a worker slot" "$(cat "$P_S/.boss/journal.md")"
check_eq "stop: the request left the queue" "0" "$(slots status | jq -r '.waiting | length')"
check_eq "stop: the change is still active" "stop-change" "$(jq -r '.active_change // .active.change' "$P_S/.boss/state.json")"
kill "$PID_stopbusy"; wait "$PID_stopbusy" 2>/dev/null || true
out="$(run_boss resume --project "$P_S" --json 2>/dev/null)"
check_eq "stop: resume continues the same change to the end" "1" "$(jq -r '.archived | length' <<<"$out")"
check_eq "stop: the planning step ran after the resume" "1" "$(grep -c '^explore' "$HERDR_STUB_LOG" || true)"

# 15. Unparking and other snapshot work take no slot: the turn-baseline
# functions run at once while every slot is taken.
printf 'workers = 1\n' >"$MFILE"
hold_bg alltaken worker /proj/other 0
wait_for_bg "unpark: busy holder" '[ -s "$TMP/alltaken.ready" ]'
P_U="$TMP/proj-unpark"
make_project "$P_U"
mkdir -p "$P_U/.boss"
printf '{"active":{"change":"x"},"active_change":"x"}\n' >"$P_U/.boss/state.json"
runtime_sh "state_begin_worker_turn '$P_U'; state_finish_worker_turn '$P_U'; echo done >'$TMP/unpark.done'" &
unpark_pid=$!
wait_bounded "$unpark_pid" 10 >/dev/null
check_eq "unpark: no wait for a slot" "done" "$(cat "$TMP/unpark.done" 2>/dev/null)"
check_eq "unpark: nobody queued" "0" "$(slots status | jq -r '.waiting | length')"
kill "$PID_alltaken"; wait "$PID_alltaken" 2>/dev/null || true

finish_case
