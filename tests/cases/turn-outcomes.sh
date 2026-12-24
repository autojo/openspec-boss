#!/usr/bin/env bash
# Regression case: turn-outcomes
# Evidence adapters, classifier, progress, read retries, leftover and late-file
# attribution (runtime/lib/boss_turn.py) and the process-group race of the test
# controller. Samples live in tests/samples/turn: the OpenCode samples without
# "constructed" in the name were recorded from real sessions (message list of
# the local OpenCode API, reasoning text removed); all others are constructed
# from the record formats the runtime reads and are marked in the file name.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

TURN="$ROOT/runtime/lib/boss_turn.py"
SAMPLES="$ROOT/tests/samples/turn"
SINCE=1798066000000

adapt() { python3 "$TURN" adapt "$1" --since-ms "$SINCE" <"$SAMPLES/$2"; }
field() { jq -r "$2" <<<"$1"; }
outcome_of() { python3 "$TURN" classify <<<"$1" | jq -r '.outcome // "running"'; }
ev_with() { jq -c "$2" <<<"$1"; }

# --- adapters against the samples -------------------------------------------
for kind in claude codex; do
  fin="$(adapt "$kind" "$kind-finished-constructed.jsonl")"
  check_eq "$kind finished: ended" "true" "$(field "$fin" .ended)"
  check_eq "$kind finished: not running" "false" "$(field "$fin" .running)"
  check_contains "$kind finished: last answer" "" "$(field "$fin" .last_answer)"
  check_eq "$kind finished: outcome" "finished" "$(outcome_of "$fin")"
  qst="$(adapt "$kind" "$kind-question-constructed.jsonl")"
  check_eq "$kind question: ended" "true" "$(field "$qst" .ended)"
  check_eq "$kind question: outcome with missing result" "question" \
    "$(outcome_of "$(ev_with "$qst" '. + {expect_result: true, result_present: false}')")"
  check_eq "$kind question: finished when the result is there" "finished" \
    "$(outcome_of "$(ev_with "$qst" '. + {expect_result: true, result_present: true}')")"
  lim="$(adapt "$kind" "$kind-limit-constructed.jsonl")"
  check_contains "$kind limit: message" "limit" "$(field "$lim" .limit)"
  check_eq "$kind limit: outcome" "limit_reached" "$(outcome_of "$lim")"
  run="$(adapt "$kind" "$kind-running-constructed.jsonl")"
  check_eq "$kind running: running" "true" "$(field "$run" .running)"
  check_eq "$kind running: idle is not enough" "running" \
    "$(outcome_of "$(ev_with "$run" '. + {herdr_terminal: true}')")"
done
check_eq "claude limit: reset epoch" "1798070000" "$(field "$(adapt claude claude-limit-constructed.jsonl)" .reset_epoch)"
check_eq "codex limit: reset text kept out of epoch" "null" "$(field "$(adapt codex codex-limit-constructed.jsonl)" .reset_epoch)"
check_eq "claude finished: answer text" "All tasks are done and the tests pass." "$(field "$(adapt claude claude-finished-constructed.jsonl)" .last_answer)"
check_eq "claude: records before the prompt are ignored" "false" \
  "$(python3 "$TURN" adapt claude --since-ms 1799000000000 <"$SAMPLES/claude-finished-constructed.jsonl" | jq -r .ended)"

# Claude Code writes one record per content block (the limit sample is a real
# record from Claude Code 2.1.323, reduced to harmless fields).
real="$(python3 "$TURN" adapt claude <"$SAMPLES/claude-limit-real.jsonl")"
check_eq "claude real limit: outcome" "limit_reached" "$(outcome_of "$real")"
check_eq "claude real limit: reset epoch from quotaLimits" "1798050000" "$(field "$real" .reset_epoch)"
reword="$(adapt claude claude-limit-reworded-constructed.jsonl)"
check_eq "claude limit does not depend on the wording" "limit_reached" "$(outcome_of "$reword")"
check_eq "claude per block: text before a tool call runs on" "true" "$(field "$(adapt claude claude-perblock-toolcall-constructed.jsonl)" .running)"
tb="$(adapt claude claude-perblock-thinking-end-constructed.jsonl)"
check_eq "claude per block: thinking-only end_turn is undecided" "true" "$(field "$tb" '.undecided and (.ended | not) and (.running | not)')"
check_eq "claude per block: the text record after it ends the turn" "true" "$(field "$(adapt claude claude-perblock-end-constructed.jsonl)" .ended)"
check_eq "claude per block: last answer is the text record" "Done. Which name do you want?" "$(field "$(adapt claude claude-perblock-end-constructed.jsonl)" .last_answer)"
check_eq "claude per block: null stop reason is undecided" "true" "$(field "$(adapt claude claude-perblock-null-stop-constructed.jsonl)" .undecided)"
# An answer that ends while a background command of the turn is open: Claude Code
# goes on by itself when the command ends.
bg="$SAMPLES/claude-background-constructed.jsonl"
bg_adapt() { python3 "$TURN" adapt claude --since-ms "$SINCE"; }
for n in 4 5; do
  part="$(head -n "$n" "$bg" | bg_adapt)"
  check_eq "claude background job: still running after record $n" "false true job1 running" \
    "$(field "$part" '"\(.ended) \(.running) \(.background_jobs | join(","))"') $(outcome_of "$(ev_with "$part" '. + {herdr_terminal: true}')")"
done
check_eq "claude background job: its end starts the next answer" "false true 0" \
  "$(field "$(head -n 6 "$bg" | bg_adapt)" '"\(.ended) \(.running) \(.background_jobs | length)"')"
check_eq "claude background job: finished after the last answer" "finished" "$(outcome_of "$(bg_adapt <"$bg")")"
stopped="$({ head -n 3 "$bg"; printf '%s\n' '{"type":"user","toolUseResult":{"task_id":"job1","task_type":"local_bash","message":"stopped"},"message":{"content":[]}}'; sed -n 4p "$bg"; } | bg_adapt)"
check_eq "claude background job: a stopped job does not hold the turn" "true" "$(field "$stopped" .ended)"
agent="$({ sed -n 3p "$bg" | jq -c '.toolUseResult = {isAsync: true, status: "async_launched", agentId: "ag1"}'; sed -n 4p "$bg"; } | bg_adapt)"
check_eq "claude background subagent holds the turn" "false ag1" "$(field "$agent" '"\(.ended) \(.background_jobs[0])"')"
check_eq "claude undecided with an idle Herdr: derived finish" "true" "$(python3 "$TURN" classify <<<"$(ev_with "$tb" '. + {herdr_terminal: true}')" | jq -r .derived)"

# Codex: record shapes of real 0.179.0 sessions (event names, tool calls).
cx_done="$(adapt codex codex-finished-real.jsonl)"
check_eq "codex real finished: outcome" "finished" "$(outcome_of "$cx_done")"
check_eq "codex real finished: answer" "PONG" "$(field "$cx_done" .last_answer)"
check_eq "codex real finished: no boss ask" "false" "$(field "$cx_done" .asked)"
check_eq "codex real tool call: running" "true" "$(field "$(head -n 3 "$SAMPLES/codex-finished-real.jsonl" | python3 "$TURN" adapt codex)" .running)"
cx_ask="$(sed 's/echo hello/boss ask --change a/' "$SAMPLES/codex-finished-real.jsonl" | python3 "$TURN" adapt codex)"
check_eq "codex: boss ask in a custom tool call is seen" "true" "$(field "$cx_ask" .asked)"
cx_abort="$(adapt codex codex-aborted-real.jsonl)"
check_eq "codex real aborted turn is not finished" "crashed" "$(outcome_of "$cx_abort")"
cx_again="$(cat "$SAMPLES/codex-aborted-real.jsonl" "$SAMPLES/codex-finished-real.jsonl" | python3 "$TURN" adapt codex)"
check_eq "codex: a new turn clears the aborted one" "finished" "$(outcome_of "$cx_again")"

# A worker whose reasoning quotes "boss ask" has not used it.
oc_reason="$(echo '[{"id":"a","type":"assistant","time":{"created":5},"content":[{"type":"reasoning","text":"use boss ask?"},{"type":"text","text":"Which name?"}]},{"id":"i","type":"idle","outcome":"succeeded","time":{"created":6}}]' | python3 "$TURN" adapt opencode)"
check_eq "opencode: reasoning that mentions boss ask is no boss ask" "false" "$(field "$oc_reason" .asked)"

# OpenCode: real samples
oc_fin="$(python3 "$TURN" adapt opencode <"$SAMPLES/opencode-finished.json")"
check_eq "opencode real finished: ended" "true" "$(field "$oc_fin" .ended)"
check_eq "opencode real finished: answer" "done" "$(field "$oc_fin" .last_answer)"
check_eq "opencode real finished: outcome" "finished" "$(outcome_of "$oc_fin")"
oc_q="$(python3 "$TURN" adapt opencode <"$SAMPLES/opencode-question.json")"
check_eq "opencode real question: outcome with missing result" "question" \
  "$(outcome_of "$(ev_with "$oc_q" '. + {expect_result: true, result_present: false}')")"
oc_f="$(python3 "$TURN" adapt opencode <"$SAMPLES/opencode-failed.json")"
check_eq "opencode real failure: failed" "true" "$(field "$oc_f" .failed)"
check_contains "opencode real failure: error text" "Model unavailable" "$(field "$oc_f" .error)"
check_eq "opencode real failure: outcome" "crashed" "$(outcome_of "$oc_f")"
oc_l="$(python3 "$TURN" adapt opencode <"$SAMPLES/opencode-limit-constructed.json")"
check_eq "opencode limit: outcome" "limit_reached" "$(outcome_of "$oc_l")"
oc_r="$(python3 "$TURN" adapt opencode <"$SAMPLES/opencode-running-constructed.json")"
check_eq "opencode running: not ended" "running" "$(outcome_of "$oc_r")"
check_eq "opencode unreadable list" "false" "$(echo 'null' | python3 "$TURN" adapt opencode | jq -r .readable)"

# --- order of checks -------------------------------------------------------
base='{"readable":true,"ended":true,"running":false,"last_answer":"Fine?","expect_result":true,"result_present":false}'
check_eq "order: crashed first" "crashed" "$(outcome_of "$(ev_with "$base" '. + {crashed: true, dialog: "x", limit: "usage limit"}')")"
check_eq "order: dialog before limit" "dialog_open" "$(outcome_of "$(ev_with "$base" '. + {dialog: "x", limit: "usage limit"}')")"
check_eq "order: limit before finished" "limit_reached" "$(outcome_of "$(ev_with "$base" '. + {limit: "usage limit"}')")"
check_eq "order: running before question" "running" "$(outcome_of "$(ev_with "$base" '. + {ended: false, running: true}')")"
check_eq "order: question before finished" "question" "$(outcome_of "$base")"
check_eq "order: boss ask is not a plain question" "finished" "$(outcome_of "$(ev_with "$base" '. + {asked: true}')")"
check_eq "order: no question recognisable" "finished" "$(outcome_of "$(ev_with "$base" '. + {last_answer: "Done."}')")"
check_eq "missing result is named" "true" "$(python3 "$TURN" classify <<<"$(ev_with "$base" '. + {last_answer: "Done."}')" | jq -r .missing_result)"
check_eq "harness record unavailable: derived from Herdr" "true" \
  "$(python3 "$TURN" classify <<<'{"readable":false,"herdr_terminal":true}' | jq -r .derived)"
check_eq "harness record unavailable: finished" "finished" "$(outcome_of '{"readable":false,"herdr_terminal":true}')"
check_eq "harness record unavailable: still working" "running" "$(outcome_of '{"readable":false,"herdr_terminal":false}')"

# --- dialogs ---------------------------------------------------------------
dialog="$(printf 'Edit file\n Do you want to proceed?\n 1. Yes\n 2. No\n' | python3 "$TURN" dialog)"
check_contains "dialog: permission text" "Do you want to proceed" "$(field "$dialog" .text)"
check_contains "dialog: remedy" "permission" "$(field "$dialog" .remedy)"
check_eq "dialog: plain output is none" "null" "$(printf 'Running tests\n42 passed\n' | python3 "$TURN" dialog)"

# --- progress with a fake clock, retries, ownership -------------------------
py_out="$(python3 - "$ROOT/runtime/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import boss_turn as t
m = 60000
p = t.Progress(0, 20 * m, 120 * m)
p.observe(0, "a")
# a silent test that uses CPU time changes the signature every minute
for minute in range(1, 61):
    s = p.observe(minute * m, "cpu%d" % minute)
print("silent-cpu-standstill", s["standstill"])
print("notice-due-after-2h", p.observe(121 * m, "cpu121")["notice_due"])
p.mark_notice()
print("notice-once", p.observe(122 * m, "cpu122")["notice_due"])
q = t.Progress(0, 20 * m, 120 * m)
q.observe(0, "same")
print("idle-19", q.observe(19 * m, "same")["standstill"])
print("idle-20", q.observe(20 * m, "same")["standstill"])
print("resumes", q.observe(21 * m, "changed")["standstill"])
r = t.ReadRetry(5 * m)
print("retry-one", r.fail("history", 0, "e")["lasting"])
r.ok("history")
print("retry-recovered", r.fail("history", 10 * m, "e")["lasting"])
for i in range(1, 5):
    out = r.fail("history", 10 * m + i * 1000, "e")
print("retry-growing", out["retry_in_ms"] > 1000)
print("retry-lasting", r.fail("history", 10 * m + 5 * m, "e")["lasting"])
rows = [
  {"pid": 10, "ppid": 1, "cwd": "/p", "command": "pane shell"},
  {"pid": 11, "ppid": 10, "cwd": "/p/sub", "command": "npm test"},
  {"pid": 12, "ppid": 1, "cwd": "/p", "command": "recorded child"},
  {"pid": 13, "ppid": 1, "cwd": "/p", "command": "someone else"},
  {"pid": 14, "ppid": 10, "cwd": "/elsewhere", "command": "outside project"},
]
own, foreign = t.own_processes(rows, [10], [12], "/p")
print("own", sorted(r["pid"] for r in own))
print("foreign", sorted(r["pid"] for r in foreign))
turn = {"change": "c1", "started_ms": 1000, "next_start_ms": 9000,
        "session_files": ["src/a.py"], "operator_paths": ["openspec/changes/c1/operator.md"]}
files = [
  {"path": "openspec/changes/c1/design.md", "mtime_ms": 5000},
  {"path": "src/a.py", "mtime_ms": 6000},
  {"path": "src/b.py", "mtime_ms": 6000},
  {"path": "openspec/changes/c1/late.md", "mtime_ms": 9500},
  {"path": "openspec/changes/c1/operator.md", "mtime_ms": 5000},
]
owned, foreign = t.attribute_late_files(files, turn)
print("owned", sorted(f["path"] for f in owned))
print("late-foreign", sorted(f["path"] for f in foreign))
PY
)"
check_contains "progress: silent test using CPU is no standstill" "silent-cpu-standstill False" "$py_out"
check_contains "progress: notice due after two hours" "notice-due-after-2h True" "$py_out"
check_contains "progress: notice only once" "notice-once False" "$py_out"
check_contains "progress: 19 idle minutes" "idle-19 False" "$py_out"
check_contains "progress: 20 idle minutes" "idle-20 True" "$py_out"
check_contains "progress: resumes on its own" "resumes False" "$py_out"
check_contains "retry: one failure is not lasting" "retry-one False" "$py_out"
check_contains "retry: recovery resets" "retry-recovered False" "$py_out"
check_contains "retry: intervals grow" "retry-growing True" "$py_out"
check_contains "retry: lasting failure" "retry-lasting True" "$py_out"
check_contains "ownership: own processes" "own [11, 12]" "$py_out"
check_contains "ownership: foreign processes" "foreign [13, 14]" "$py_out"
check_contains "late files: owned" "owned ['openspec/changes/c1/design.md', 'src/a.py']" "$py_out"
check_contains "late files: foreign" "late-foreign ['openspec/changes/c1/late.md', 'openspec/changes/c1/operator.md', 'src/b.py']" "$py_out"

# --- test controller: a process group that has just ended -------------------
race_out="$(python3 - "$ROOT/runtime/lib" <<'PY'
import os, subprocess, sys, signal
sys.path.insert(0, sys.argv[1])
import boss_process as bp
real = os.killpg
calls = {"n": 0}
def eperm(group, sig):
    # macOS answers EPERM for a group that has just ended
    calls["n"] += 1
    raise PermissionError(1, "Operation not permitted")
os.killpg = eperm
child = subprocess.Popen(["true"], start_new_session=True)
child.wait()
print("group-running", bp.group_running(child.pid))
print("settled", bp.settle_group(child))
os.killpg = real
print("calls", calls["n"] > 0)
PY
)"
check_contains "killpg race: group_running survives EPERM" "group-running False" "$race_out"
check_contains "killpg race: settle_group survives EPERM" "settled True" "$race_out"

finish_case
