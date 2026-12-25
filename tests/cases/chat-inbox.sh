#!/usr/bin/env bash
# Regression case: chat-inbox -- message store, chat binding and delivery.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"
install_chat_stubs
export BOSS_CHAT_POLL_MS=100 BOSS_INBOX_POLL_MS=100 BOSS_CHAT_NOTIFY_AFTER_S=0 BOSS_SUPERVISOR_POLL_MS=100
PY="$ROOT/runtime/lib/boss_state.py"

chat_boss() { env HERDR_PANE_ID=pane-chat PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" \
  BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash "$ROOT/runtime/bin/boss" "$@"; }
add_msg() { python3 "$PY" inbox-add "$1" "$(jq -nc --arg k "$2" --arg t "$3" --arg d "$4" '{kind: $k, change: "c1", text: $t, action: "do it", request_id: "r1", dedupe_key: $d}')" >/dev/null; }
# in_lib <command> -- call one runtime function directly.
in_lib() { env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  bash -c 'root="$1"; shift; BOSS_RUNTIME_BIN="$root/runtime/bin/boss"; for m in lib run request supervisor chat; do . "$root/runtime/bin/boss-$m.sh"; done; "$@"' _ "$ROOT" "$@"; }
notes() { wc -l <"$CHAT/notifications" | tr -d ' '; }

# 1. Store: restart, repeated polling, concurrent writers.
P="$TMP/proj-inbox"; make_project "$P"; mkdir -p "$P/.boss"
add_msg "$P" change_finished "first" "k1"
add_msg "$P" change_finished "first" "k1"
check_eq "store: same event is stored once" "1" "$(python3 "$PY" inbox-list "$P" all | jq length)"
for i in $(seq 1 25); do add_msg "$P" run_failed "parallel $i" "p$i" & done; wait
all="$(python3 "$PY" inbox-list "$P" all)"
check_eq "store: no concurrent write is lost" "26" "$(jq length <<<"$all")"
check_eq "store: ids are unique" "26" "$(jq '[.[].id] | unique | length' <<<"$all")"
check_eq "store: every line is JSON" "26" "$(jq -c . "$P/.boss/inbox.jsonl" | wc -l | tr -d ' ')"
check_eq "store: message fields" "true" "$(jq '.[0] | has("id") and has("at") and .kind == "change_finished" and .change == "c1" and .text == "first" and .action == "do it" and .request_id == "r1"' <<<"$all")"
check_eq "store: unread survives a new process" "26" "$(run_boss inbox --project "$P" --json | jq '.messages | length')"
check_eq "store: polling does not consume" "26" "$(run_boss inbox --project "$P" --json | jq '.messages | length')"

# 2. boss inbox --ack / --all.
id1="$(jq -r '.[0].id' <<<"$all")"; id2="$(jq -r '.[1].id' <<<"$all")"
check_contains "ack: confirms" "handled: $id1" "$(run_boss inbox --ack "$id1" --project "$P")"
check_eq "ack: handled message is not open" "25" "$(run_boss inbox --project "$P" --json | jq '.messages | length')"
check_eq "ack: --all still lists it" "26" "$(run_boss inbox --all --project "$P" --json | jq '.messages | length')"
check_contains "ack: unknown id" "message_not_found" "$(run_boss_fail inbox --ack msg-nope --project "$P")"
check_contains "inbox: text output" "$id2" "$(run_boss inbox --project "$P")"
# shellcheck disable=SC2046
run_boss inbox --project "$P" --ack $(run_boss inbox --project "$P" --json | jq -r '.messages[].id') >/dev/null
check_contains "inbox: empty" "no unhandled messages" "$(run_boss inbox --project "$P")"

# 3. boss inbox --wait ends with the first message.
run_boss_bg inbox --wait --json --project "$P" >"$TMP/wait.out" 2>&1 & w=$!
sleep 1
kill -0 "$w" 2>/dev/null; check_eq "wait: blocks on an empty inbox" "0" "$?"
add_msg "$P" change_finished "wake" "w1"
wait_bounded "$w" 20; check_eq "wait: ends" "0" "$?"
check_eq "wait: returns the message" "wake" "$(jq -r '.messages[0].text' "$TMP/wait.out")"
check_eq "wait: leaves no waiter file" "0" "$(find "$P/.boss/chat-waiters" -type f | wc -l | tr -d ' ')"
run_boss inbox --project "$P" --ack "$(jq -r '.messages[0].id' "$TMP/wait.out")" >/dev/null

# 4. Binding: outside Herdr, shell pane, agent pane, rebinding.
out="$(run_boss attach --project "$P" --json)"
check_eq "attach: outside Herdr has no push target" "false" "$(jq -r '.push_target' <<<"$out")"
check_eq "status: bound without target" "null" "$(run_boss status --project "$P" --json | jq -r '.chat.pane_id')"
check_contains "attach: says so" "No push target" "$(run_boss attach --project "$P")"
check_eq "attach: shell pane has no push target" "false" "$(chat_boss attach --project "$P" --json | jq -r '.push_target')"
chat_session claude
out="$(chat_boss attach --project "$P" --json)"
check_eq "attach: agent pane is bound" "true" "$(jq -r '.push_target' <<<"$out")"
st="$(run_boss status --project "$P" --json)"
check_eq "status: names kind and pane" "claude pane-chat true" "$(jq -r '"\(.chat.kind) \(.chat.pane_id) \(.chat.reachable)"' <<<"$st")"
check_contains "status text: chat session" "chat session: claude in pane pane-chat" "$(run_boss status --project "$P")"
bind1="$(jq -r .id "$P/.boss/chat.json")"
chat_boss attach --project "$P" >/dev/null
check_eq "attach: same session keeps its binding" "$bind1" "$(jq -r .id "$P/.boss/chat.json")"
printf 'ses-new\n' >"$CHAT/session"
chat_boss attach --project "$P" >/dev/null
check_eq "attach: new session gets a new binding" "ses-new" "$(jq -r 'select(.id != "'"$bind1"'") | .session_id' "$P/.boss/chat.json")"

# 4b. A worker never becomes the boss session, neither in the checkout nor in a
# worktree. A pane id that a worker used earlier does not block a chat session.
W="$TMP/proj-worker-chat"; make_project "$W"; mkdir -p "$W/.boss" "$TMP/worker-lane/.boss"
worker_state='{"workers":{"apply":{"pane_id":"pane-chat","agent":"apply-c1"}}}'
printf '%s\n' "$worker_state" >"$W/.boss/state.json"
printf 'apply-c1\n' >"$CHAT/name"
for sub in attach start inbox "inbox --wait" "inbox --ack msg-1"; do
  # shellcheck disable=SC2086  # the words are separate arguments
  out="$(chat_boss $sub --project "$W" 2>&1)" && rc=0 || rc=$?
  check_eq "worker pane: $sub is refused" "1 worker_session" "$rc $(jq -r .error <<<"$out" 2>/dev/null)"
done
check_eq "worker pane: nothing is bound" "no" "$([ -e "$W/.boss/chat.json" ] && echo yes || echo no)"
printf '{}\n' >"$W/.boss/state.json"
mkdir -p "$W/.boss/changes/c1"
jq -nc --arg h "$W" --arg w "$TMP/worker-lane" '{change: "c1", home: $h, worktree: $w}' >"$W/.boss/changes/c1/lane.json"
printf '%s\n' "$worker_state" >"$TMP/worker-lane/.boss/state.json"
check_contains "worker pane in a worktree: attach is refused" "worker_session" "$(chat_boss attach --project "$W" 2>&1 || true)"
rm -f "$CHAT/name"
check_eq "reused pane id: a chat session is bound" "true" "$(chat_boss attach --project "$W" --json | jq -r '.push_target')"

# 5. Delivery: a waiting session is woken by its own wait, not by a prompt.
: >"$CHAT/notifications"; : >"$HERDR_STUB_LOG"
add_msg "$P" change_finished "pull" "d1"
chat_session claude working; in_lib chat_deliver "$P"
check_eq "deliver: working Claude is left alone" "0" "$(notes)"
chat_session claude idle; in_lib chat_deliver "$P"
check_eq "deliver: idle without wait notifies" "1" "$(notes)"
check_contains "deliver: notification names the project" "proj-inbox" "$(cat "$CHAT/notifications")"
in_lib chat_deliver "$P"
check_eq "deliver: notifies once" "1" "$(notes)"
chat_session claude blocked; add_msg "$P" change_finished "blocked" "d2"; in_lib chat_deliver "$P"
check_contains "deliver: blocked names the dialog" "shows a dialog" "$(tail -n 1 "$CHAT/notifications")"
check_eq "deliver: messages stay open" "2" "$(run_boss inbox --project "$P" --json | jq '.messages | length')"
check_not_contains "deliver: never prompts the pane" "agent prompt" "$(cat "$HERDR_STUB_LOG")"
# shellcheck disable=SC2046
run_boss inbox --project "$P" --ack $(run_boss inbox --project "$P" --json | jq -r '.messages[].id') >/dev/null

# 6. Codex: queued into the session, combined, only when idle.
chat_session codex working; chat_boss attach --project "$P" >/dev/null
add_msg "$P" change_finished "codex one" "x1"; add_msg "$P" change_finished "codex two" "x2"
in_lib chat_deliver "$P"
check_eq "codex: nothing queued while working" "" "$(cat "$CHAT/codex-queue")"
chat_session codex idle; in_lib chat_deliver "$P"
check_eq "codex: one combined prompt" "1" "$(grep -c -- '---QUEUED---' "$CHAT/codex-queue")"
check_contains "codex: first message" "codex one" "$(cat "$CHAT/codex-queue")"
check_contains "codex: second message" "codex two" "$(cat "$CHAT/codex-queue")"
check_contains "codex: addressed by session" "--thread ses-new" "$(cat "$CHAT/codex-queue")"
in_lib chat_deliver "$P"
check_eq "codex: not delivered twice" "1" "$(grep -c -- '---QUEUED---' "$CHAT/codex-queue")"
printf 'ses-next\n' >"$CHAT/session"
check_eq "codex: attach hands unhandled messages to the new session" "2" "$(chat_boss attach --project "$P" --json | jq '.messages | length')"
in_lib chat_deliver "$P"
check_eq "codex: attach counts as delivery" "1" "$(grep -c -- '---QUEUED---' "$CHAT/codex-queue")"
touch "$CHAT/codex-fail"; add_msg "$P" change_finished "codex three" "x3"; : >"$CHAT/notifications"; in_lib chat_deliver "$P"
check_contains "codex: failing queue falls back to a notification" "codex queue failed" "$(cat "$CHAT/notifications")"
rm -f "$CHAT/codex-fail"

# 7. Closed session: notified once; a Herdr outage is not a closed session.
: >"$CHAT/notifications"; touch "$CHAT/herdr-error"
in_lib chat_session_gone "$P"; check_eq "gone: Herdr outage does not count" "1" "$?"
rm -f "$CHAT/herdr-error"; chat_close
in_lib chat_session_gone "$P"; check_eq "gone: missing pane counts" "0" "$?"
in_lib chat_session_gone "$P"
check_eq "gone: one notification" "1" "$(notes)"
check_contains "gone: names project and command" "boss attach" "$(cat "$CHAT/notifications")"
check_eq "gone: status shows it" "false" "$(run_boss status --project "$P" --json | jq -r '.chat.reachable')"
chat_session claude; in_lib chat_session_gone "$P"; check_eq "gone: other harness in the pane counts" "0" "$?"

# 8. The loop finishes its step, holds while the session is closed and goes on.
H="$TMP/proj-hold"; make_project "$H"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$H/boss.toml"
seed_change "$H" c1; git -C "$H" add openspec; git -C "$H" commit -qm seed
printf -- '- [ ] c1 — pending\n' >"$H/openspec/queue.md"
new_stub_state hold
chat_session claude; chat_boss attach --project "$H" >/dev/null
cat >"$TMP/close-hook.sh" <<'EOS'
#!/usr/bin/env bash
case "$1" in *"OpenSpec apply workflow"*) rm -f "$CHAT/kind"; echo work >>"$2/work.txt" ;; esac
EOS
chmod +x "$TMP/close-hook.sh"
HERDR_PROMPT_HOOK="$TMP/close-hook.sh" run_boss_bg supervise --project "$H" >"$TMP/hold.out" 2>&1 & sup=$!
wait_for_bg "hold: supervisor waits for the session" "jq -e '.status == \"waiting_chat_session\"' '$H/.boss/supervisor.json'" "$sup"
hold_state="$(cat "$H/.boss/state.json")"
check_eq "hold: change stays active after its step" "c1" "$(jq -r .active_change <<<"$hold_state")"
check_eq "hold: loop status" "waiting_chat_session" "$(jq -r .status <<<"$hold_state")"
sleep 1
check_eq "hold: no further step while closed" "$(jq -r .phase <<<"$hold_state")" "$(jq -r .phase "$H/.boss/state.json")"
check_eq "hold: apply ran once" "1" "$(grep -c '^apply$' "$HERDR_STUB_LOG")"
chat_session claude; chat_boss attach --project "$H" >/dev/null
wait_for_bg "hold: continues after attach" "test -f '$H/.boss/summaries/c1.json'" "$sup"
# The summary comes first; a stop in between would rightly prevent the message.
wait_for_bg "messages: empty queue is told" "grep -q queue_empty '$H/.boss/inbox.jsonl'" "$sup"
run_boss stop --project "$H" >/dev/null 2>&1; wait_bounded "$sup" 30 >/dev/null
check_eq "hold: apply was not repeated" "1" "$(grep -c '^apply$' "$HERDR_STUB_LOG")"
msgs="$(run_boss inbox --all --project "$H" --json)"
check_eq "messages: finished once" "1" "$(jq '[.messages[] | select(.kind == "change_finished")] | length' <<<"$msgs")"
check_eq "messages: empty queue once" "1" "$(jq '[.messages[] | select(.kind == "queue_empty")] | length' <<<"$msgs")"

# 9. boss start: starts one supervisor, a second call only rebinds.
G="$TMP/proj-start"; make_project "$G"; new_stub_state start
chat_session claude
out="$(HERDR_STUB_PANE_RUN_FAIL=1 chat_boss start --project "$G" --json)"
check_eq "start: started" "started" "$(jq -r .status <<<"$out")"
check_eq "start: detached fallback without a tab" "detached" "$(jq -r .supervisor <<<"$out")"
check_eq "start: binds the session" "pane-chat" "$(jq -r .pane_id "$G/.boss/chat.json")"
pid1="$(jq -r .pid "$G/.boss/supervisor.json")"
out="$(chat_boss start --project "$G" --json)"
check_eq "start: second start keeps the supervisor" "already_running $pid1" "$(jq -r .status <<<"$out") $(jq -r .pid "$G/.boss/supervisor.json")"
run_boss stop --project "$G" >/dev/null 2>&1
wait_for "! kill -0 $pid1"; check_eq "start: supervisor stops" "0" "$?"

finish_case
