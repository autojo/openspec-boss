#!/usr/bin/env bash
# Regression case: parallel-supervisor
# The supervisor of a checkout runs several changes at the same time, each in
# its own worktree (a lane), and keeps them apart: overlap in time, a wait for
# an answer that does not hold up the other change, stopping one change, a
# crash of the supervisor or of a lane, operator edits in the checkout.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

mkdir -p "$(dirname "$BOSS_MACHINE_FILE")"
printf 'workers = 4\nchanges_per_project = 2\ntest_runs = 1\n' >"$BOSS_MACHINE_FILE"
export BOSS_SUPERVISOR_POLL_MS=100 BOSS_PARK_GRACE_S=3600

sup_start() {  # sup_start <project> <log-prefix>
  env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    bash "$ROOT/runtime/bin/boss" supervise --project "$1" >"$STUB/$2.out" 2>"$STUB/$2.err" &
  SUP_PID=$!
}
areas() {  # areas <project> <change> <paths-json>
  mkdir -p "$1/.boss/areas"
  jq -nc --argjson p "$3" '{paths: $p, specs: []}' >"$1/.boss/areas/$2.json"
}
queue_status() { grep -F -- "- [" "$1/openspec/queue.md" | grep -F " $2 " | head -n 1; }
all_done() {  # all_done <project> <change>...
  local p="$1" c; shift
  for c in "$@"; do queue_status "$p" "$c" | grep -q "done" || return 1; done
}

# 1. Two unrelated changes run at the same time in their own worktrees.
new_stub_state par
P="$TMP/proj-par"
make_project "$P" $'[parallel]\nmax_changes = 2'
BASE="$(git -C "$P" branch --show-current)"
seed_change "$P" alpha; seed_change "$P" beta
printf -- '- [ ] alpha — pending\n- [ ] beta — pending\n' >"$P/openspec/queue.md"
areas "$P" alpha '["src/a"]'; areas "$P" beta '["src/b"]'
export HERDR_APPLY_SLEEP_S=3 HERDR_APPLY_TRACE="$STUB/apply-trace"
: >"$HERDR_APPLY_TRACE"
sup_start "$P" par
wait_for_bg "two lanes started" '[ "$(ls -d "$P"/.boss/changes/*/ 2>/dev/null | wc -l | tr -d " ")" = "2" ]' "$SUP_PID"
st="$(run_boss status --project "$P" --json)"
check_eq "status: two active changes" "2" "$(jq '.active_changes | length' <<<"$st")"
check_eq "status: where" "worktree worktree" "$(jq -r '[.active_changes[].where] | join(" ")' <<<"$st")"
check_eq "status: parallel limit" "2" "$(jq -r .parallel.max_changes <<<"$st")"
check_contains "status text lists the changes" "changes (limit 2)" "$(run_boss status --project "$P")"
# The second lane to merge finds the base moved: the runtime merges the base into
# its branch and runs the full gate on the merged state before it archives.
wait_for_bg "both archived" 'all_done "$P" alpha beta' "$SUP_PID"
wait_for_bg "lanes removed" '[ ! -d "$P/.boss/changes/alpha" ] && [ ! -d "$P/.boss/changes/beta" ]' "$SUP_PID"
a_start="$(awk '$1 == "alpha" && $2 == "start" {print $3}' "$HERDR_APPLY_TRACE")"
a_end="$(awk '$1 == "alpha" && $2 == "end" {print $3}' "$HERDR_APPLY_TRACE")"
b_start="$(awk '$1 == "beta" && $2 == "start" {print $3}' "$HERDR_APPLY_TRACE")"
b_end="$(awk '$1 == "beta" && $2 == "end" {print $3}' "$HERDR_APPLY_TRACE")"
check_eq "overlap: both applies ran" "4" "$(wc -l <"$HERDR_APPLY_TRACE" | tr -d ' ')"
check_eq "overlap: alpha started before beta ended and beta before alpha ended" "true" \
  "$([ -n "$a_start" ] && [ -n "$b_start" ] && [ "$a_start" -lt "$b_end" ] && [ "$b_start" -lt "$a_end" ] && echo true || echo false)"
check_eq "merged: the second lane merged the base into its branch" "1" "$(git -C "$P" log --merges --format=%s "$BASE" | grep -c "^merge $BASE into boss/")"
check_eq "merged: no request about a moved base" "0" "$(grep -l base_moved "$P"/.boss/changes/*/state.json 2>/dev/null | wc -l | tr -d ' ')"
check_eq "merged: archives on the base" "2" "$(git -C "$P" ls-tree -r --name-only "$BASE" | grep -c 'openspec/changes/archive/.*proposal.md')"
check_eq "merged: branches gone" "" "$(git -C "$P" branch --list 'boss/*' | tr -d ' *+')"
check_eq "merged: no worktree left" "1" "$(git -C "$P" worktree list | wc -l | tr -d ' ')"
check_eq "merged: queue done" "true" "$(all_done "$P" alpha beta && echo true || echo false)"
check_eq "merged: checkout never held a change branch" "$BASE" "$(git -C "$P" branch --show-current)"
check_eq "merged: nothing unrelated is dirty in the checkout" "" "$(git -C "$P" status --porcelain | grep -v 'queue.md' || true)"
check_eq "merged: archived events" "2" "$(grep -c '"type":"change-archived"' "$P/.boss/events.jsonl")"
check_eq "merged: no lane state left" "none" "$([ -z "$(ls "$P"/.boss/changes 2>/dev/null)" ] && echo none || echo left)"
run_boss stop --project "$P" --json >/dev/null
wait_bounded "$SUP_PID" 20 >/dev/null || true
unset HERDR_APPLY_SLEEP_S HERDR_APPLY_TRACE

# 2. A lane plans, applies, gates and reviews in its worktree; the checkout stays
# as it was until the archive reaches the base. A lane never picks other work.
new_stub_state lane-run
Q="$TMP/proj-lane-run"
make_project "$Q" "" $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
QBASE="$(git -C "$Q" branch --show-current)"
printf -- '- [ ] lane-one — pending\n- [ ] other-one — pending\n' >"$Q/openspec/queue.md"
git -C "$Q" rev-parse HEAD >"$STUB/q-head-before"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  for m in apply status review run doctor model test request supervisor chat escalation lanes areas; do . "$1/runtime/bin/boss-$m.sh"; done
  lane_create "$2" lane-one' _ "$ROOT" "$Q"
QWT="$(jq -r .worktree "$Q/.boss/changes/lane-one/lane.json")"
out="$(run_boss run --project "$QWT" --json)"
check_eq "lane run: ends when archived" "lane_finished" "$(jq -r .outcome <<<"$out")"
check_eq "lane run: one archived" "1" "$(jq -r '.archived | length' <<<"$out")"
check_contains "lane run: explored" "explore" "$(cat "$HERDR_STUB_LOG")"
check_eq "lane run: proposed in the worktree" "1" "$(grep -c '^propose$' "$HERDR_STUB_LOG" || true)"
check_eq "lane run: reviewed" "1" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
check_eq "lane run: no tab for another change" "0" "$(grep -c 'other-one' "$HERDR_STUB_LOG" || true)"
check_contains "lane run: queue done for its change" "lane-one — done" "$(cat "$Q/openspec/queue.md")"
check_contains "lane run: other change untouched" "other-one — pending" "$(cat "$Q/openspec/queue.md")"
check_eq "lane run: base has the archive" "1" "$(git -C "$Q" ls-tree -r --name-only "$QBASE" | grep -c 'archive/.*-lane-one/proposal.md')"
check_eq "lane run: checkout stayed on the base" "$QBASE" "$(git -C "$Q" branch --show-current)"
check_eq "lane run: nothing in the checkout dirtied beyond the queue" "" "$(git -C "$Q" status --porcelain | grep -v 'openspec/queue.md' || true)"
check_eq "lane run: no state of the lane in the checkout state" "null" "$(jq -c '.active_change' "$Q/.boss/state.json" 2>/dev/null || echo null)"
check_eq "lane run: no chat message about an empty queue" "0" "$(jq -r 'select(.kind == "queue_empty")' "$Q/.boss/inbox.jsonl" 2>/dev/null | wc -l | tr -d ' ')"
check_eq "lane run: no derive request" "0" "$(grep -c derive_changes "$Q/.boss/inbox.jsonl" 2>/dev/null || true)"
check_eq "lane run: workers started in the worktree" "true" "$(grep -c "$QWT" "$HERDR_STUB_LOG" | awk '{print ($1 > 0) ? "true" : "false"}')"
# Helpers for the scenarios that follow.
SETTLE_BASE=""
lane_gone() {  # lane_gone <project> <change>...
  local c
  for c in "${@:2}"; do
    # Before its start a lane has no directory either.
    grep -q "started lane for $c " "$1/.boss/journal.md" 2>/dev/null || return 1
    [ ! -d "$1/.boss/changes/$c" ] || return 1
  done
}
settle_lanes() {  # settle_lanes <project> <change>... -- wait until the lanes are gone
  local p="$1" i=0
  shift
  while [ "$i" -lt 1800 ]; do
    lane_gone "$p" "$@" && return 0
    i=$((i + 1)); sleep 0.1 2>/dev/null || sleep 1
  done
  return 1
}
lane_procs() {  # lane_procs <lane worktree> -- supervisors of that lane (forks of one supervisor count once)
  ps -ax -o pid=,ppid=,command= | awk -v key="supervise --project $1" '
    index($0, key) && !/awk/ { pid[$1] = 1; par[$1] = $2 }
    END { n = 0; for (p in pid) if (!(par[p] in pid)) n++; print n }'
}
cat >"$TMP/ask-hook.sh" <<EOS
#!/usr/bin/env bash
export HERDR_ENV=1 HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log"
c="\$(basename "\$2")"
[ -f "$TMP/ask-\$c" ] || exit 0
case "\$1" in *"OpenSpec apply workflow"*) ;; *) exit 0 ;; esac
rm -f "$TMP/ask-\$c"
bash "$ROOT/runtime/bin/boss" ask "Which way for \$c?" --category product --option left --option right --project "\$2" >>"$TMP/ask.out" 2>&1
EOS
chmod +x "$TMP/ask-hook.sh"

# 3. Questions, stopping one change, two open requests, status.
new_stub_state flow
P3="$TMP/proj-flow"
make_project "$P3" $'[parallel]\nmax_changes = 2'
SETTLE_BASE="$(git -C "$P3" branch --show-current)"
for c in alpha beta gamma; do seed_change "$P3" "$c"; done
printf -- '- [ ] alpha — pending\n- [ ] beta — pending\n' >"$P3/openspec/queue.md"
areas "$P3" alpha '["src/a"]'; areas "$P3" beta '["src/b"]'; areas "$P3" gamma '["src/c"]'
export HERDR_APPLY_SLEEP_S=2 HERDR_APPLY_TRACE="$STUB/apply-trace" HERDR_PROMPT_HOOK="$TMP/ask-hook.sh"
: >"$HERDR_APPLY_TRACE"; : >"$TMP/ask-alpha"; : >"$TMP/ask-beta"
sup_start "$P3" flow
S3PID=$SUP_PID
wait_for_bg "both lanes ask" 'jq -e ".pending_request.kind? == \"worker_question\"" "$P3/.boss/changes/alpha/state.json" "$P3/.boss/changes/beta/state.json" >/dev/null 2>&1 && [ "$(jq -s "[.[].pending_request.kind?] | map(select(. == \"worker_question\")) | length" "$P3/.boss/changes/alpha/state.json" "$P3/.boss/changes/beta/state.json")" = 2 ]' "$S3PID"
RA="$(jq -r .pending_request.id "$P3/.boss/changes/alpha/state.json")"; RB="$(jq -r .pending_request.id "$P3/.boss/changes/beta/state.json")"
check_eq "requests: two open, each with its change in the id" "true" "$([ -n "$RA" ] && [ -n "$RB" ] && [ "$RA" != "$RB" ] && [ "${RA#req-alpha-}" != "$RA" ] && [ "${RB#req-beta-}" != "$RB" ] && echo true || echo false)"
QA="$(jq -r '[.questions[] | select(.answer == null)][0].id' "$P3/.boss/changes/alpha/state.json")"
QB="$(jq -r '[.questions[] | select(.answer == null)][0].id' "$P3/.boss/changes/beta/state.json")"
check_eq "requests: question ids carry the change" "true" "$([ "${QA#q-alpha-}" != "$QA" ] && [ "${QB#q-beta-}" != "$QB" ] && echo true || echo false)"
check_eq "requests: both listed" "2" "$(run_boss request --project "$P3" --json | jq '.lane_requests | length')"
st="$(run_boss status --project "$P3" --json)"
check_eq "status json: two active changes" "alpha beta" "$(jq -r '[.active_changes[].change] | sort | join(" ")' <<<"$st")"
check_eq "status json: each waits for its request" "true" "$(jq -r '[.active_changes[] | .waiting_for != null] | all' <<<"$st")"
txt="$(run_boss status --project "$P3")"
check_contains "status text: alpha line" "- alpha [worktree]" "$txt"
check_contains "status text: beta line" "- beta [worktree]" "$txt"
check_contains "status text: waiting" "waiting for" "$txt"
check_contains "tabs: alpha has its own tab" "alpha" "$(grep -a 'tab create' "$HERDR_STUB_LOG" | grep -a -- '--label' | grep -a alpha | head -n 1)"
check_contains "tabs: beta has its own tab" "beta" "$(grep -a 'tab create' "$HERDR_STUB_LOG" | grep -a -- '--label' | grep -a beta | head -n 1)"
# Answering one leaves the other open; the answered change finishes while the other waits.
run_boss answer "$QA" 1 --project "$P3" >/dev/null
check_eq "answer: the other request stays open" "$RB" "$(jq -r .pending_request.id "$P3/.boss/changes/beta/state.json")"
wait_for_bg "alpha archived while beta waits" 'queue_status "$P3" alpha | grep -q done' "$S3PID"
check_eq "answer: beta still waits for its request" "$RB" "$(jq -r .pending_request.id "$P3/.boss/changes/beta/state.json")"
# A third change starts beside the waiting one, and is stopped alone.
printf -- '- [ ] gamma — pending\n' >>"$P3/openspec/queue.md"
wait_for_bg "gamma applies" 'grep -q "^gamma start" "$HERDR_APPLY_TRACE"' "$S3PID"
run_boss stop --project "$P3" --change gamma --json >/dev/null
GW="$(jq -r .worktree "$P3/.boss/changes/gamma/lane.json")"; export GW
wait_for_bg "gamma held with no supervisor" '[ -f "$GW/.boss/lane-held" ] && [ "$(lane_procs "$GW")" = 0 ]' "$S3PID"
check_eq "stop --change: status shows held" "true" "$(run_boss status --project "$P3" --json | jq -r '.lanes[] | select(.change == "gamma") | .held')"
check_eq "stop --change: the other change still waits" "$RB" "$(jq -r .pending_request.id "$P3/.boss/changes/beta/state.json")"
check_eq "stop --change: the home supervisor goes on" "true" "$(kill -0 "$S3PID" 2>/dev/null && echo true || echo false)"
run_boss answer "$QB" 2 --project "$P3" >/dev/null
wait_for_bg "beta archived while gamma is held" 'queue_status "$P3" beta | grep -q done' "$S3PID"
check_eq "stop --change: gamma is still held and unfinished" "held" "$(run_boss status --project "$P3" --json | jq -r '.lanes[] | select(.change == "gamma") | .status')"
# Resume brings the held change back (a new supervisor for the lane).
run_boss resume --project "$P3" --change gamma --json >"$STUB/resume-gamma.out" 2>&1 &
RES_PID=$!
settle_lanes "$P3" alpha beta gamma
check_eq "resume --change: gamma finished and merged" "1" "$(queue_status "$P3" gamma | grep -c 'done')"
wait_bounded "$RES_PID" 30 >/dev/null || true
check_eq "merged: the three archives are on the base" "alpha beta gamma " "$(git -C "$P3" ls-tree -r --name-only "$SETTLE_BASE" | sed -n 's#.*archive/[0-9-]*-\([a-z]*\)/proposal.md#\1#p' | sort | tr '\n' ' ')"
run_boss stop --project "$P3" --json >/dev/null
wait_bounded "$S3PID" 20 >/dev/null || true
unset HERDR_APPLY_SLEEP_S HERDR_APPLY_TRACE HERDR_PROMPT_HOOK
# 4. boss stop stops all lanes; a new supervisor takes them back. A kill -9 of a
# lane supervisor and of the supervisor of the checkout never leaves two
# processes for one lane.
new_stub_state crash
P4="$TMP/proj-crash"
make_project "$P4" $'[parallel]\nmax_changes = 2'
SETTLE_BASE="$(git -C "$P4" branch --show-current)"
for c in alpha beta; do seed_change "$P4" "$c"; done
printf -- '- [ ] alpha — pending\n- [ ] beta — pending\n' >"$P4/openspec/queue.md"
areas "$P4" alpha '["src/a"]'; areas "$P4" beta '["src/b"]'
export HERDR_APPLY_SLEEP_S=3 HERDR_APPLY_TRACE="$STUB/apply-trace"
: >"$HERDR_APPLY_TRACE"
sup_start "$P4" crash
S4PID=$SUP_PID
wait_for_bg "both applying" '[ "$(wc -l <"$HERDR_APPLY_TRACE" | tr -d " ")" -ge 2 ]' "$S4PID"
run_boss stop --project "$P4" --json >/dev/null
wait_bounded "$S4PID" 30 >/dev/null || true
AW="$(jq -r .worktree "$P4/.boss/changes/alpha/lane.json")"; BW="$(jq -r .worktree "$P4/.boss/changes/beta/lane.json")"
check_eq "stop: the supervisor ended" "false" "$(kill -0 "$S4PID" 2>/dev/null && echo true || echo false)"
wait_for 'check=0; for w in "$AW" "$BW"; do [ "$(lane_procs "$w")" = 0 ] || check=1; done; [ "$check" = 0 ]'
check_eq "stop: no lane supervisor left" "0 0" "$(lane_procs "$AW") $(lane_procs "$BW")"
check_eq "stop: both lanes held" "true true" "$(run_boss status --project "$P4" --json | jq -r '[.lanes[].held] | join(" ")')"
check_eq "stop: both changes kept" "2" "$(ls -d "$P4"/.boss/changes/*/ | wc -l | tr -d ' ')"
# Restart: holds are released; kill -9 a lane supervisor while the lane works.
: >"$HERDR_APPLY_TRACE"
sup_start "$P4" crash2
S4PID=$SUP_PID
wait_for_bg "alpha lane supervisor runs again" '[ "$(lane_procs "$AW")" -ge 1 ]' "$S4PID"
LPID="$(awk '{print $1}' "$AW/.boss/lane-launch")"
kill -9 "$LPID" 2>/dev/null || true
wait_for '[ "$(lane_procs "$AW")" = 1 ] && ! kill -0 "$LPID" 2>/dev/null'
sleep 2
check_eq "kill -9 lane: restarted, one supervisor for the lane" "1" "$(lane_procs "$AW")"
# kill -9 the supervisor of the checkout; the lanes stay; a new one does not double them.
kill -9 "$S4PID" 2>/dev/null || true
wait "$S4PID" 2>/dev/null || true
sleep 1
sup_start "$P4" crash3
S4PID=$SUP_PID
wait_for '[ "$(lane_procs "$AW")" = 1 ] && [ "$(lane_procs "$BW")" = 1 ]'
sleep 2
check_eq "kill -9 home: one supervisor per lane after restart" "1 1" "$(lane_procs "$AW") $(lane_procs "$BW")"
settle_lanes "$P4" alpha beta
check_eq "crash: both merged in the end" "alpha beta " "$(git -C "$P4" ls-tree -r --name-only "$SETTLE_BASE" | sed -n 's#.*archive/[0-9-]*-\([a-z]*\)/proposal.md#\1#p' | sort | tr '\n' ' ')"
run_boss stop --project "$P4" --json >/dev/null
wait_bounded "$S4PID" 30 >/dev/null || true
unset HERDR_APPLY_SLEEP_S HERDR_APPLY_TRACE

# 5. Edits in the checkout while a lane works are neither committed nor lost; an
# edit to a file that the change also touches stops the base update with a clear
# message until it is committed or stashed.
new_stub_state edits
P5="$TMP/proj-edits"
make_project "$P5" $'[parallel]\nmax_changes = 2'
SETTLE_BASE="$(git -C "$P5" branch --show-current)"
printf 'one\n' >"$P5/shared.txt"; printf 'two\n' >"$P5/other.txt"
git -C "$P5" add shared.txt other.txt; git -C "$P5" commit -qm files
seed_change "$P5" alpha
printf -- '- [ ] alpha — pending\n' >"$P5/openspec/queue.md"
areas "$P5" alpha '["src/a"]'
export HERDR_APPLY_SLEEP_S=3 HERDR_APPLY_EDIT_FILE=shared.txt HERDR_APPLY_TRACE="$STUB/apply-trace"
: >"$HERDR_APPLY_TRACE"
sup_start "$P5" edits
S5PID=$SUP_PID
wait_for_bg "apply running" 'grep -q "^alpha start" "$HERDR_APPLY_TRACE"' "$S5PID"
printf 'operator edit\n' >"$P5/shared.txt"; printf 'unrelated edit\n' >"$P5/other.txt"; printf 'note\n' >"$P5/notes.txt"
wait_for_bg "archive refused" 'jq -e ".pending_request.kind? == \"archive_failed\"" "$P5/.boss/changes/alpha/state.json" >/dev/null 2>&1' "$S5PID"
check_contains "edits: the request says what to do" "Commit or stash" "$(jq -r .pending_request.reason "$P5/.boss/changes/alpha/state.json")$(jq -r '.pending_request.context.error // empty' "$P5/.boss/changes/alpha/state.json")"
check_eq "edits: operator edit kept" "operator edit" "$(cat "$P5/shared.txt")"
check_eq "edits: unrelated edit and new file kept" "unrelated edit note" "$(cat "$P5/other.txt") $(cat "$P5/notes.txt")"
check_eq "edits: base unchanged, nothing committed" "files" "$(git -C "$P5" log -1 --format=%s "$SETTLE_BASE")"
git -C "$P5" stash push -q shared.txt
ID5="$(jq -r .pending_request.id "$P5/.boss/changes/alpha/state.json")"
run_boss answer "$ID5" retry --project "$P5" >/dev/null
wait_for_bg "alpha merged" 'lane_gone "$P5" alpha' "$S5PID"
check_eq "edits: after the stash the lane's work arrived" "one worker-edit" "$(tr '\n' ' ' <"$P5/shared.txt" | sed 's/ $//')"
check_eq "edits: unrelated edit still there, never committed" "unrelated edit" "$(cat "$P5/other.txt")"
check_eq "edits: operator files never in a commit" "" "$(git -C "$P5" log --format= --name-only "$SETTLE_BASE" | grep -E '^(notes|other)\.txt$' | grep -c . | grep -v '^[01]$' || true)"
check_eq "edits: notes.txt untracked" "?? notes.txt" "$(git -C "$P5" status --porcelain | grep notes.txt)"
run_boss stop --project "$P5" --json >/dev/null
wait_bounded "$S5PID" 30 >/dev/null || true
unset HERDR_APPLY_SLEEP_S HERDR_APPLY_EDIT_FILE HERDR_APPLY_TRACE

# 6. boss start uses lanes even when started from a queue run, and a closed
# chat session holds every lane at the next step until boss attach.
new_stub_state start
install_chat_stubs
P6="$TMP/proj-start"
make_project "$P6" $'[parallel]\nmax_changes = 2' $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
SETTLE_BASE="$(git -C "$P6" branch --show-current)"
for c in alpha beta; do seed_change "$P6" "$c"; done
printf -- '- [ ] alpha — pending\n- [ ] beta — pending\n' >"$P6/openspec/queue.md"
areas "$P6" alpha '["src/a"]'; areas "$P6" beta '["src/b"]'
chat_session claude
export HERDR_APPLY_SLEEP_S=3 HERDR_APPLY_TRACE="$STUB/apply-trace"
: >"$HERDR_APPLY_TRACE"
out="$(env HERDR_ENV=0 HERDR_PANE_ID=pane-chat BOSS_QUEUE_RUN_ID=queue-x BOSS_QUEUE_LAUNCH_ID=queue-y PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" \
  BOSS_LOG_FILE="$TMP/boss.log" bash "$ROOT/runtime/bin/boss" start --project "$P6" --json)"
check_eq "start: detached supervisor" "detached" "$(jq -r .supervisor <<<"$out")"
S6PID="$(jq -r .pid "$P6/.boss/supervisor.json")"
wait_for 'ls -d "$P6"/.boss/changes/*/ >/dev/null 2>&1 && [ "$(ls -d "$P6"/.boss/changes/*/ | wc -l | tr -d " ")" = 2 ]'
check_eq "start: two lanes although started inside a queue run" "2" "$(ls -d "$P6"/.boss/changes/*/ 2>/dev/null | wc -l | tr -d ' ')"
check_eq "start: the supervisor has no queue run id" "" "$(tr '\0' '\n' <"/proc/$S6PID/environ" 2>/dev/null | grep -c '^BOSS_QUEUE_' | grep -v '^0$' || true)"
chat_close
wait_for 'jq -e ".status == \"waiting_chat_session\"" "$P6/.boss/supervisor.json" >/dev/null 2>&1'
wait_for 'jq -e ".status == \"waiting_chat_session\"" "$P6/.boss/changes/alpha/state.json" >/dev/null 2>&1 && jq -e ".status == \"waiting_chat_session\"" "$P6/.boss/changes/beta/state.json" >/dev/null 2>&1'
sleep 1
check_eq "chat gone: both lanes hold after the step" "waiting_chat_session waiting_chat_session" "$(jq -r .status "$P6/.boss/changes/alpha/state.json") $(jq -r .status "$P6/.boss/changes/beta/state.json")"
check_eq "chat gone: no review started" "0" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
check_eq "chat gone: nothing archived" "0" "$(git -C "$P6" ls-tree -r --name-only "$SETTLE_BASE" | grep -c archive || true)"
chat_session claude
run_boss attach --project "$P6" >/dev/null 2>&1 || env HERDR_PANE_ID=pane-chat PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" attach --project "$P6" >/dev/null 2>&1
settle_lanes "$P6" alpha beta
check_eq "chat back: both finished" "alpha beta " "$(git -C "$P6" ls-tree -r --name-only "$SETTLE_BASE" | sed -n 's#.*archive/[0-9-]*-\([a-z]*\)/proposal.md#\1#p' | sort | tr '\n' ' ')"
run_boss stop --project "$P6" --json >/dev/null
wait_for "! kill -0 $S6PID 2>/dev/null"
unset HERDR_APPLY_SLEEP_S HERDR_APPLY_TRACE
# 7. Overlapping areas: beta names its areas only while planning in its lane. It
# plans beside alpha but waits before apply, holds no worker slot and goes on by itself when the first is archived.
new_stub_state area
P7="$TMP/proj-area"
make_project "$P7" $'[parallel]\nmax_changes = 2'
SETTLE_BASE="$(git -C "$P7" branch --show-current)"
seed_change "$P7" alpha
printf -- '- [ ] alpha — pending\n- [ ] beta — pending\n' >"$P7/openspec/queue.md"
areas "$P7" alpha '["src/a"]'
mkdir -p "$STUB/areas"
printf '{"paths":["src/a/deep"],"specs":[],"depends_on":[]}\n' >"$STUB/areas/beta.json"
export HERDR_AREAS_DIR="$STUB/areas" HERDR_APPLY_SLEEP_S=15 HERDR_APPLY_TRACE="$STUB/apply-trace"
: >"$HERDR_APPLY_TRACE"
sup_start "$P7" area
S7PID=$SUP_PID
wait_for_bg "beta waits for its areas" 'jq -e ".status == \"waiting_area\"" "$P7/.boss/changes/beta/state.json" >/dev/null 2>&1' "$S7PID"
st="$(run_boss status --project "$P7" --json)"
check_eq "areas wait: status names the wait" "waiting_area" "$(jq -r '.lanes[] | select(.change == "beta") | .status' <<<"$st")"
check_contains "areas wait: status names the reason" "alpha" "$(jq -r '.lanes[] | select(.change == "beta") | .area_wait.reason' <<<"$st")"
check_contains "areas wait: the text status says so" "waits for its areas" "$(run_boss status --project "$P7")"
check_eq "areas wait: not a standstill and no request" "null" "$(jq -c '.pending_request' "$P7/.boss/changes/beta/state.json")"
check_eq "areas wait: apply of beta has not started" "0" "$(grep -c '^beta start' "$HERDR_APPLY_TRACE" || true)"
settle_lanes "$P7" alpha beta
a_end="$(awk '$1 == "alpha" && $2 == "end" {print $3}' "$HERDR_APPLY_TRACE")"
b_start="$(awk '$1 == "beta" && $2 == "start" {print $3}' "$HERDR_APPLY_TRACE")"
check_eq "areas wait: beta started its apply after alpha ended" "true" "$([ -n "$a_end" ] && [ -n "$b_start" ] && [ "$b_start" -ge "$a_end" ] && echo true || echo false)"
check_eq "areas wait: both archived" "alpha beta " "$(git -C "$P7" ls-tree -r --name-only "$SETTLE_BASE" | sed -n 's#.*archive/[0-9-]*-\([a-z]*\)/proposal.md#\1#p' | sort | tr '\n' ' ')"
check_contains "areas wait: the journal tells" "beta waits for its areas" "$(cat "$P7/.boss/journal.md")"
run_boss stop --project "$P7" --json >/dev/null
wait_bounded "$S7PID" 30 >/dev/null || true
unset HERDR_AREAS_DIR HERDR_APPLY_SLEEP_S HERDR_APPLY_TRACE

# 8. A conflict between two lanes goes to the apply worker of the second one,
# then gate and review run again before it is archived.
new_stub_state conflict
P8="$TMP/proj-conflict"
make_project "$P8" $'[parallel]\nmax_changes = 2' $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
SETTLE_BASE="$(git -C "$P8" branch --show-current)"
for c in alpha beta; do seed_change "$P8" "$c"; done
printf -- '- [ ] alpha — pending\n- [ ] beta — pending\n' >"$P8/openspec/queue.md"
areas "$P8" alpha '["src/a"]'; areas "$P8" beta '["src/b"]'
cat >"$TMP/edit-hook.sh" <<'EOS'
#!/usr/bin/env bash
case "$1" in *"OpenSpec apply workflow"*) printf 'line from %s\n' "$(basename "$2")" >"$2/shared.txt" ;; esac
EOS
chmod +x "$TMP/edit-hook.sh"
export HERDR_PROMPT_HOOK="$TMP/edit-hook.sh"
sup_start "$P8" conflict
S8PID=$SUP_PID
settle_lanes "$P8" alpha beta
check_eq "conflict: the worker got one conflict turn" "1" "$(grep -c '^merge-conflict$' "$HERDR_STUB_LOG" || true)"
check_eq "conflict: no request about a moved base" "0" "$(grep -c base_moved "$P8/.boss/events.jsonl" 2>/dev/null || true)"
check_eq "conflict: both archived" "alpha beta " "$(git -C "$P8" ls-tree -r --name-only "$SETTLE_BASE" | sed -n 's#.*archive/[0-9-]*-\([a-z]*\)/proposal.md#\1#p' | sort | tr '\n' ' ')"
check_eq "conflict: both sides kept in the base" "2" "$(git -C "$P8" show "$SETTLE_BASE:shared.txt" | grep -c '^line from')"
check_eq "conflict: no marker in the base" "0" "$(git -C "$P8" show "$SETTLE_BASE:shared.txt" | grep -c '^[<=>]\{7\}' || true)"
check_eq "conflict: the review ran again after the resolution" "true" "$([ "$(grep -c '^review$' "$HERDR_STUB_LOG")" -ge 3 ] && echo true || echo false)"
run_boss stop --project "$P8" --json >/dev/null
wait_bounded "$S8PID" 30 >/dev/null || true
unset HERDR_PROMPT_HOOK

finish_case
