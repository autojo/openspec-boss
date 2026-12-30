#!/usr/bin/env bash
# Regression case: [chat] settings, event stream, visibility, notifier and
# heartbeats.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

NOTIFY_SCRIPT="$TMP/notify.sh"
cat >"$NOTIFY_SCRIPT" <<'EOF'
#!/usr/bin/env bash
log="${BOSS_TEST_NOTIFY_LOG:-/dev/null}"
{
  printf 'ENV %s|%s|%s\n' "$BOSS_EVENT_ID" "$BOSS_EVENT_TYPE" "$BOSS_PROJECT"
  cat
} >>"$log"
EOF
chmod +x "$NOTIFY_SCRIPT"

emit_event() {
  local project="$1" type="$2" change="$3" phase="$4" outcome="$5" request_id="$6" summary="$7" data="${8:-{\}}" marker="${9:-}"
  env BOSS_STATE_DIR="$STATE" bash -c '
    . "$1/runtime/bin/boss-lib.sh"
    event_emit "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" || true
  ' _ "$ROOT" "$project" "$type" "$change" "$phase" "$outcome" "$request_id" "$summary" "$data" "$marker"
}

seed_pending_request() {
  local project="$1" kind="$2" reason="$3" context="${4:-{}}"
  env BOSS_STATE_DIR="$STATE" bash -c '
    . "$1/runtime/bin/boss-lib.sh"
    operator_request_create "$2" "$3" "$4" "$5" >/dev/null
  ' _ "$ROOT" "$project" "$kind" "$reason" "$context"
}

# 40. [chat] configuration validation and defaults.
new_stub_state chat-config
P_AG="$TMP/proj-chat-config"
make_project "$P_AG"
ag_cfg="$(run_boss config-json --project "$P_AG")"
check_eq "chat config: default heartbeat" "600" "$(printf '%s' "$ag_cfg" | jq -r '.chat.heartbeat_s')"
check_eq "chat config: default notify null" "null" "$(printf '%s' "$ag_cfg" | jq -r '.chat.notify_command // "null"')"

P_AG_SET="$TMP/proj-chat-settings"
make_project "$P_AG_SET" $'[chat]\nheartbeat_s = 300\nnotify_command = "/bin/true"'
ag_set="$(run_boss config-json --project "$P_AG_SET")"
check_eq "chat config: custom heartbeat" "300" "$(printf '%s' "$ag_set" | jq -r '.chat.heartbeat_s')"
check_eq "chat config: notify command" "/bin/true" "$(printf '%s' "$ag_set" | jq -r '.chat.notify_command')"

P_AG_BAD="$TMP/proj-chat-bad"
make_project "$P_AG_BAD"
for bad_case in \
  $'heartbeat_s = 0' \
  $'heartbeat_s = 1.5' \
  $'notify_command = 7' \
  $'unknown_key = true'; do
  write_config "$P_AG_BAD" "$(printf '[chat]\n%s' "$bad_case")"
  cfg_hash="$(sha256sum "$P_AG_BAD/boss.toml" | cut -d' ' -f1)"
  err="$(run_boss_fail config-json --project "$P_AG_BAD" 2>&1)"; rc=$?
  check_eq "chat config invalid: $(printf '%s' "$bad_case" | tr ' =' '__') rejected" "1" "$rc"
  check_contains "chat config invalid: names error" "invalid_chat_config" "$err"
  check_eq "chat config invalid: config untouched" "$cfg_hash" "$(sha256sum "$P_AG_BAD/boss.toml" | cut -d' ' -f1)"
done
check_eq "chat config: invalid state not created" "absent" "$([ -f "$P_AG_BAD/.boss/state.json" ] && echo present || echo absent)"

# 41. Real loop transition events and the durable deduplicated event feed
# with archived -> started visibility, status text/JSON/status-tab output and
# the read cursor.
new_stub_state events-visibility
P_EVRUN="$TMP/proj-events-run"
make_project "$P_EVRUN" "" $'[roles]\nplan = "claude"\napply = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_EVRUN/boss.toml"
seed_change "$P_EVRUN" "ev-run"
printf -- '- [ ] ev-run — pending\n' >"$P_EVRUN/openspec/queue.md"
ev_run_out="$(run_boss run --project "$P_EVRUN" --once --json)"
check_eq "events real run: archived" "ev-run" "$(printf '%s' "$ev_run_out" | jq -r '.archived[0].change')"
ev_run_arr="$(run_boss events --project "$P_EVRUN" --json --tail 50 | jq -c '.events')"
check_eq "events real run: change-started emitted" "1" \
  "$(printf '%s' "$ev_run_arr" | jq '[.[] | select(.type == "change-started" and .change == "ev-run")] | length')"
check_eq "events real run: change-archived emitted" "1" \
  "$(printf '%s' "$ev_run_arr" | jq '[.[] | select(.type == "change-archived" and .change == "ev-run")] | length')"
check_eq "events real run: exploration skipped and apply/test emitted" "true" \
  "$(printf '%s' "$ev_run_arr" | jq '([.[] | select(.type == "exploration-skipped")] | length > 0) and ([.[] | select(.type == "apply-settled")] | length > 0) and ([.[] | select(.type == "test-gate-passed")] | length > 0)')"

P_EV="$TMP/proj-events"
make_project "$P_EV"
emit_event "$P_EV" "change-archived" "ev-old" "archive" "archived" "" "archived change ev-old" '{"commit":"abc123","merged":true}' "abc123"
emit_event "$P_EV" "change-started" "ev-new" "explore" "started" "" "started change ev-new" '{"branch":"boss/ev-new"}' ""
emit_event "$P_EV" "request-created" "ev-new" "explore" "artifacts_missing" "req-ev-1" "operator request req-ev-1 created" '{"kind":"artifacts_missing"}' "req-ev-1"
ev_file="$P_EV/.boss/events.jsonl"
check_eq "events: jsonl created" "present" "$([ -f "$ev_file" ] && echo present || echo absent)"
emit_event "$P_EV" "change-archived" "ev-old" "archive" "archived" "" "archived change ev-old" '{"commit":"abc123","merged":true}' "abc123"
ev_arr="$(jq -R -s 'split("\n") | map(select(length>0) | fromjson)' "$ev_file")"
check_eq "events: duplicate transition deduped" "3" "$(printf '%s' "$ev_arr" | jq 'length')"
check_eq "events: ids unique" "true" "$(printf '%s' "$ev_arr" | jq '([.[].id] | unique | length) == length')"
check_eq "events: schema fields" "true" \
  "$(printf '%s' "$ev_arr" | jq 'all(.[]; has("id") and has("at") and has("type") and has("source") and has("change") and has("phase") and has("outcome") and has("request_id") and has("summary") and has("data"))')"
check_eq "events: archive and start order preserved" "ev-old,ev-new" \
  "$(printf '%s' "$ev_arr" | jq -r '[.[] | select(.type == "change-archived" or .type == "change-started") | .change] | join(",")')"
check_eq "events: request id recorded" "req-ev-1" \
  "$(printf '%s' "$ev_arr" | jq -r '[.[] | select(.type == "request-created")][0].request_id')"
check_eq "events: source recorded" "run" "$(printf '%s' "$ev_arr" | jq -r '.[0].source')"
ev_hash="$(sha256sum "$ev_file" | cut -d' ' -f1)"
st_ev="$(run_boss status --project "$P_EV" --json)"
check_eq "events status: last event id matches" "$(printf '%s' "$ev_arr" | jq -r '.[-1].id')" "$(printf '%s' "$st_ev" | jq -r '.last_event_id')"
check_eq "events status: recent includes archived and started" "true" \
  "$(printf '%s' "$st_ev" | jq '([.recent_events[].type] | index("change-archived")) != null and ([.recent_events[].type] | index("change-started")) != null')"
check_eq "events status: unread starts at total" "3" "$(printf '%s' "$st_ev" | jq -r '.unread_event_count')"
check_eq "events status: read-only events unchanged" "$ev_hash" "$(sha256sum "$ev_file" | cut -d' ' -f1)"
ev_text="$(run_boss status --project "$P_EV")"
check_contains "events status text: unread count" "unread events: 3" "$ev_text"
check_contains "events status text: archived name" "change=ev-old" "$ev_text"
check_contains "events status text: started name" "change=ev-new" "$ev_text"
tab_ev="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-status.sh"; . "$1/runtime/bin/boss-supervisor.sh"; . "$1/runtime/bin/boss-request.sh"; queue_watch_render "$(status_build_json "$2")"' _ "$ROOT" "$P_EV")"
check_contains "events status tab: unread count" "Unread events: 3" "$tab_ev"
check_eq "events status tab: archived and started in feed" "true" \
  "$(printf '%s' "$tab_ev" | grep -q 'change-archived' && printf '%s' "$tab_ev" | grep -q 'change-started' && echo true || echo false)"
check_eq "events status tab: archived before started" "true" \
  "$(python3 - "$tab_ev" <<'PY'
import sys
line = next((l for l in sys.argv[1].splitlines() if l.startswith('Recent events:')), '')
i = line.find('change-archived'); j = line.find('change-started')
print('true' if i >= 0 and j > i else 'false')
PY
)"
ev_view="$(run_boss events --project "$P_EV" --tail 2 --json)"
check_eq "events view: bounded tail" "2" "$(printf '%s' "$ev_view" | jq -r '.events | length')"
check_eq "events view: last event present" "$(printf '%s' "$ev_arr" | jq -r '.[-1].id')" "$(printf '%s' "$ev_view" | jq -r '.last_event.id')"
check_eq "events view: unread reported" "3" "$(printf '%s' "$ev_view" | jq -r '.unread_event_count')"
check_contains "events text: shows transitions" "change-archived" "$(run_boss events --project "$P_EV" --tail 3)"
ev_ack="$(run_boss events --project "$P_EV" --ack --json)"
check_eq "events ack: acknowledged latest" "$(printf '%s' "$ev_arr" | jq -r '.[-1].id')" "$(printf '%s' "$ev_ack" | jq -r '.acked_event_id')"
check_eq "events ack: unread zero" "0" "$(printf '%s' "$ev_ack" | jq -r '.unread_event_count')"
check_eq "events ack: status unread zero" "0" "$(run_boss status --project "$P_EV" --json | jq -r '.unread_event_count')"
check_eq "events ack: cursor file written" "$(printf '%s' "$ev_arr" | jq -r '.[-1].id')" "$(tr -d '\n' <"$P_EV/.boss/events.seen")"
ev_hash_after_ack="$(sha256sum "$ev_file" | cut -d' ' -f1)"
run_boss status --project "$P_EV" --json >/dev/null
check_eq "events ack: read-only status hash" "$ev_hash_after_ack" "$(sha256sum "$ev_file" | cut -d' ' -f1)"
emit_event "$P_EV" "quota-resume" "ev-new" "apply" "resumed" "" "quota resumed" '{}' "q1"
check_eq "events: new transition unread again" "1" "$(run_boss status --project "$P_EV" --json | jq -r '.unread_event_count')"
check_eq "events restart: existing events survive reload" "4" "$(run_boss events --project "$P_EV" --json | jq -r '.total_event_count')"

# 41b. Stale/contended event locks are reclaimed or fall back to appending.
new_stub_state event-lock
P_EL="$TMP/proj-event-lock"
make_project "$P_EL"
mkdir -p "$P_EL/.boss/events.lock.d"
el_start="$(test_now_ms)"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  event_emit "$2" "change-started" "lock-change" "explore" "started" "" "empty lock recovery" "{}" "" || true
' _ "$ROOT" "$P_EL"
el_ms=$(( $(test_now_ms) - el_start ))
check_eq "event lock: empty stale lock reclaimed and event appended" "1" "$(wc -l <"$P_EL/.boss/events.jsonl" | tr -d ' ')"
check_eq "event lock: empty lock recovery is bounded" "true" "$([ "$el_ms" -lt 6000 ] && echo true || echo false)"
sleep 10 &
el_holder=$!
mkdir -p "$P_EL/.boss/events.lock.d"
printf '%s\n' "$el_holder" >"$P_EL/.boss/events.lock.d/pid"
el_start="$(test_now_ms)"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  event_emit "$2" "change-archived" "lock-change" "archive" "archived" "" "contended lock fallback" "{}" "sha-lock" || true
' _ "$ROOT" "$P_EL"
el_ms=$(( $(test_now_ms) - el_start ))
kill "$el_holder" 2>/dev/null || true
wait "$el_holder" 2>/dev/null || true
rm -rf "$P_EL/.boss/events.lock.d"
check_eq "event lock: live contended lock falls back to append" "2" "$(wc -l <"$P_EL/.boss/events.jsonl" | tr -d ' ')"
check_eq "event lock: contended wait is bounded" "true" "$([ "$el_ms" -lt 6000 ] && echo true || echo false)"

# Concurrent event writers serialize ids and dedupe identical transitions.
P_EC="$TMP/proj-event-concurrent"
make_project "$P_EC"
ec_writer() {
  local type="$1" marker="$2" summary="$3"
  env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
    . "$1/runtime/bin/boss-lib.sh"
    event_emit "$2" "$3" "conc-change" "apply" "active" "" "$4" "{}" "$5" || true
  ' _ "$ROOT" "$P_EC" "$type" "$marker" "$summary" "$marker"
}
pids=()
for i in 1 2 3 4; do
  ec_writer "event-concurrent" "dup-key" "duplicate transition" &
  pids+=("$!")
done
for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
check_eq "event concurrent: duplicate transition appended once" "1" \
  "$(wc -l <"$P_EC/.boss/events.jsonl" | tr -d ' ')"
pids=()
for i in 1 2 3 4 5 6 7 8; do
  ec_writer "event-concurrent" "key-$i" "distinct transition $i" &
  pids+=("$!")
done
for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
ec_arr="$(jq -R -s 'split("\n") | map(select(length>0) | fromjson)' "$P_EC/.boss/events.jsonl")"
check_eq "event concurrent: all distinct transitions appended" "9" "$(printf '%s' "$ec_arr" | jq 'length')"
check_eq "event concurrent: ids unique" "true" "$(printf '%s' "$ec_arr" | jq '([.[].id] | unique | length) == length')"
check_eq "event concurrent: ids sequential" "true" \
  "$(printf '%s' "$ec_arr" | jq '[.[].id | ltrimstr("ev-") | tonumber] | sort == [range(1; length + 1)]')"

# Non-UTF-8 summary bytes are sanitized instead of losing the event.
P_EU="$TMP/proj-event-utf8"
make_project "$P_EU"
bad_summary="$(printf 'bad\377byte')"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  event_emit "$2" "event-utf8" "utf-change" "apply" "active" "" "$3" "{}" "" || true
' _ "$ROOT" "$P_EU" "$bad_summary"
check_eq "event utf8: non-UTF-8 summary event appended" "1" \
  "$(wc -l <"$P_EU/.boss/events.jsonl" | tr -d ' ')"
check_eq "event utf8: event remains valid JSON" "true" \
  "$(jq -R -s 'split("\n") | map(select(length>0) | fromjson) | (length == 1) and (.[0].summary | startswith("bad"))' "$P_EU/.boss/events.jsonl" 2>/dev/null || echo false)"

# 42. Optional notifier command: once per event, env + stdin, failing and
# hanging notifier warnings never block event appends or loop progress.
new_stub_state notifier
export BOSS_TEST_NOTIFY_LOG="$STUB/notify.log"
P_NOT="$TMP/proj-notifier"
make_project "$P_NOT" $'[chat]\nnotify_command = "'"$NOTIFY_SCRIPT"'"'
emit_event "$P_NOT" "change-archived" "not-one" "archive" "archived" "" "archived not-one" '{}' "sha1"
emit_event "$P_NOT" "change-started" "not-two" "explore" "started" "" "started not-two" '{}' ""
emit_event "$P_NOT" "change-archived" "not-one" "archive" "archived" "" "archived not-one" '{}' "sha1"
check_eq "notifier: called once per new event" "2" "$(grep -c '^ENV ' "$BOSS_TEST_NOTIFY_LOG" || true)"
check_eq "notifier: env event id matches payload" "true" \
  "$(python3 - "$BOSS_TEST_NOTIFY_LOG" <<'PY'
import sys
lines=open(sys.argv[1]).read().splitlines()
ok=True; calls=0
for i,line in enumerate(lines):
    if line.startswith('ENV '):
        calls+=1
        parts=line[4:].split('|')
        if len(parts)!=3 or not all(parts) or i+1>=len(lines): ok=False
        elif '"id":"%s"' % parts[0] not in lines[i+1]: ok=False
print('true' if ok and calls==2 else 'false')
PY
)"
not_before="$(wc -l <"$BOSS_TEST_NOTIFY_LOG" | tr -d ' ')"
run_boss status --project "$P_NOT" --json >/dev/null
check_eq "notifier: polling does not duplicate" "$not_before" "$(wc -l <"$BOSS_TEST_NOTIFY_LOG" | tr -d ' ')"

P_NOTF="$TMP/proj-notifier-fail"
make_project "$P_NOTF" $'[chat]\nnotify_command = "/nonexistent/boss-notifier-missing"'
emit_event "$P_NOTF" "change-started" "nf" "explore" "started" "" "started nf" '{}' ""
emit_event "$P_NOTF" "change-archived" "nf" "archive" "archived" "" "archived nf" '{}' "sha2"
check_eq "notifier fail: event appends still progress" "2" "$(wc -l <"$P_NOTF/.boss/events.jsonl" | tr -d ' ')"
check_contains "notifier fail: journal warning" "notifier warning for event" "$(cat "$P_NOTF/.boss/journal.md")"
nf_warn_count="$(grep -c 'notifier warning for event' "$P_NOTF/.boss/journal.md" || true)"
run_boss status --project "$P_NOTF" --json >/dev/null
check_eq "notifier fail: warning once per event" "$nf_warn_count" "$(grep -c 'notifier warning for event' "$P_NOTF/.boss/journal.md" || true)"

P_NOTT="$TMP/proj-notifier-timeout"
make_project "$P_NOTT" $'[chat]\nnotify_command = "sleep 5"'
not_to_ms="$(env BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  export BOSS_NOTIFY_TIMEOUT_S=1
  start=$(date +%s)
  event_emit "$2" "timeout-test" "" "" "test" "" "timeout fixture" || true
  end=$(date +%s)
  echo $(( (end - start) * 1000 ))
' _ "$ROOT" "$P_NOTT")"
check_eq "notifier timeout: bounded below sleep" "true" "$([ "$not_to_ms" -lt 4000 ] && echo true || echo false)"
check_contains "notifier timeout: warning logged" "notifier warning for event" "$(cat "$P_NOTT/.boss/journal.md")"

# 43. Active-turn heartbeat snapshot and restart-safe slot dedupe; idle and
# waiting states stay quiet.
new_stub_state heartbeat
P_HBD="$TMP/proj-heartbeat-dedupe"
make_project "$P_HBD" $'[chat]\nheartbeat_s = 60'
seed_quota_active_state "$P_HBD" hb-dedupe apply
old_at="$(date -d '125 seconds ago' '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || date '+%Y-%m-%dT%H:%M:%S%z')"
mkdir -p "$STATE/locks" "$P_HBD/.boss"
hb_log="$P_HBD/test.log"
printf 'line one\nlast heartbeat test line\n' >"$hb_log"
jq -n --arg log "$hb_log" '{status:"running", change:"hb-dedupe", log:$log, timeout_s:120}' >"$P_HBD/.boss/test-operation.json"
jq --arg at "$old_at" '
  .phase = "apply" | .active.phase = "apply" | .phase_started_at = $at |
  .active.phase_started_at = $at | .paused = false | .pending_request = null |
  .status = "running" | .started_at = $at | .active.started_at = $at |
  .worker = {role:"apply", runner:"opencode", kind:"opencode", agent:"apply-hb",
    pane_id:"pane-hb", tab_id:"tab-hb", session_id:"ses-hb", session_source:"opencode"} |
  .workers = {apply: .worker}
' "$P_HBD/.boss/state.json" >"$P_HBD/.boss/state.json.tmp" && mv "$P_HBD/.boss/state.json.tmp" "$P_HBD/.boss/state.json"
(
  flock -x 9
  printf '{"project":"fixture-holder","pid":%s}\n' "$(self_pid)" >"$STATE/locks/suite.lock"
  touch "$STUB/hb-lock-ready"
  while [ ! -f "$STUB/hb-lock-release" ]; do sleep 0.05; done
) 9<>"$STATE/locks/suite.lock" &
hb_holder=$!
wait_for_bg "heartbeat snapshot: suite holder ready" '[ -f "$STUB/hb-lock-ready" ]' "$hb_holder"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" HERDR_ENV=1 bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  heartbeat_tick "$2" || true
  heartbeat_tick "$2" || true
' _ "$ROOT" "$P_HBD"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; heartbeat_tick "$2" || true' _ "$ROOT" "$P_HBD"
# A held lock whose file is still empty (between taking the lock and naming
# the holder) is no error and does not lose the heartbeat.
P_HBE="$TMP/proj-heartbeat-empty-lock"
make_project "$P_HBE" $'[chat]\nheartbeat_s = 60'
mkdir -p "$P_HBE/.boss"
cp "$P_HBD/.boss/state.json" "$P_HBE/.boss/state.json"
: >"$P_HBE/.boss/test-operation.json"
: >"$STATE/locks/suite.lock"
hbe_err="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; heartbeat_tick "$2" || true' _ "$ROOT" "$P_HBE" 2>&1)"
check_eq "heartbeat empty lock file: no error output" "" "$hbe_err"
check_eq "heartbeat empty lock file: held without a named holder" "true|null" \
  "$(run_boss events --project "$P_HBE" --json --tail 10 | jq -r '[.events[] | select(.type == "turn-heartbeat")][0].data.suite_lock | "\(.held)|\(.holder)"')"
touch "$STUB/hb-lock-release"
wait "$hb_holder" 2>/dev/null || true
hb_arr="$(run_boss events --project "$P_HBD" --json --tail 100 | jq -c '.events')"
check_eq "heartbeat dedupe: one event in same slot across calls/restart" "1" \
  "$(printf '%s' "$hb_arr" | jq '[.[] | select(.type == "turn-heartbeat")] | length')"
check_eq "heartbeat snapshot: fields and evidence" "true" \
  "$(printf '%s' "$hb_arr" | jq 'all(.[] | select(.type == "turn-heartbeat");
      .data.phase == "apply" and .data.elapsed_s >= 120 and .data.heartbeat_s == 60 and
      (.data.state | has("file")) and (.data.journal | has("file")) and
      .data.test.active == true and .data.test.log.size > 0 and
      ((.data.test.tail // "") | contains("last heartbeat test line")) and
      .data.suite_lock.held == true and .data.suite_lock.holder.project == "fixture-holder" and
      .data.worker.agent == "apply-hb" and .data.worker.session_id == "ses-hb" and
      (.data.worker | has("agent_state")))')"
check_contains "heartbeat summary: describes turn" "turn heartbeat for hb-dedupe" \
  "$(printf '%s' "$hb_arr" | jq -r '[.[] | select(.type == "turn-heartbeat")][0].summary')"

P_HBIDLE="$TMP/proj-heartbeat-idle"
make_project "$P_HBIDLE" $'[limits]\nmax_apply_fix_rounds = 1\n[chat]\nheartbeat_s = 1'
seed_quota_active_state "$P_HBIDLE" hb-wait test
jq '.status = "paused" | .paused = true' "$P_HBIDLE/.boss/state.json" >"$P_HBIDLE/.boss/state.json.tmp" &&
  mv "$P_HBIDLE/.boss/state.json.tmp" "$P_HBIDLE/.boss/state.json"
seed_pending_request "$P_HBIDLE" "tests_failed" "after the test gate stayed red for hb-wait (1/1 test-fix attempts in this window)" '{"budget_kind":"test_fix","counter":1,"configured_limit":1,"base_limit":1,"extra_rounds":0,"effective_limit":1,"pending_fix_kind":"tests_failed","change":"hb-wait"}'
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_HBIDLE" >"$STUB/hb-idle.out" 2>"$STUB/hb-idle.err" &
hb_idle_pid=$!
wait_for_bg "heartbeat waiting request: waiting state" '[ -f "$P_HBIDLE/.boss/supervisor.json" ] && [ "$(jq -r ".status // empty" "$P_HBIDLE/.boss/supervisor.json")" = "waiting_request" ]' "$hb_idle_pid"
sleep 1.2
check_eq "heartbeat waiting request: quiet" "0" \
  "$(run_boss events --project "$P_HBIDLE" --json --tail 100 | jq '[.events[] | select(.type == "turn-heartbeat")] | length')"
run_boss stop --project "$P_HBIDLE" --json >/dev/null
wait_bounded "$hb_idle_pid" 10 >/dev/null || true
P_HBIDLE2="$TMP/proj-heartbeat-idle2"
make_project "$P_HBIDLE2" $'[chat]\nheartbeat_s = 1'
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_HBIDLE2" >"$STUB/hb-idle2.out" 2>"$STUB/hb-idle2.err" &
hb_idle2_pid=$!
wait_for_bg "heartbeat idle: idle state" '[ -f "$P_HBIDLE2/.boss/supervisor.json" ] && [ "$(jq -r ".status // empty" "$P_HBIDLE2/.boss/supervisor.json")" = "idle" ]' "$hb_idle2_pid"
sleep 1.2
check_eq "heartbeat idle: no heartbeat events" "0" \
  "$([ -f "$P_HBIDLE2/.boss/events.jsonl" ] && jq -s '[.[] | select(.type == "turn-heartbeat")] | length' "$P_HBIDLE2/.boss/events.jsonl" || echo 0)"
run_boss stop --project "$P_HBIDLE2" --json >/dev/null
wait_bounded "$hb_idle2_pid" 10 >/dev/null || true

# 44. The supervisor emits heartbeats during a turn and passes them to the
# notifier; no agent is started or prompted for them.
new_stub_state heartbeat-notify
export BOSS_TEST_NOTIFY_LOG="$STUB/notify.log"
P_HBW="$TMP/proj-heartbeat-notify"
make_project "$P_HBW" $'[chat]\nheartbeat_s = 600\nnotify_command = "'"$NOTIFY_SCRIPT"'"' $'[roles]\nplan = "claude"\napply = "claude"'
cat >"$STUB/hb-gate.sh" <<'EOF'
#!/usr/bin/env bash
while [ ! -f .boss/hb-finish ]; do sleep 0.05; done
echo "2 passed, 0 failed"
EOF
chmod +x "$STUB/hb-gate.sh"
sed -i "s|^command = .*|command = \"$STUB/hb-gate.sh\"|" "$P_HBW/boss.toml"
seed_change "$P_HBW" "hb-turn"
printf -- '- [ ] hb-turn — active\n' >"$P_HBW/openspec/queue.md"
seed_quota_active_state "$P_HBW" hb-turn test
old_at="$(date -d '650 seconds ago' '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || date '+%Y-%m-%dT%H:%M:%S%z')"
jq --arg at "$old_at" '.phase_started_at = $at | .active.phase_started_at = $at | .started_at = $at | .active.started_at = $at' \
  "$P_HBW/.boss/state.json" >"$P_HBW/.boss/state.json.tmp" && mv "$P_HBW/.boss/state.json.tmp" "$P_HBW/.boss/state.json"
rm -f "$BOSS_TEST_NOTIFY_LOG" "$P_HBW/.boss/hb-finish"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_HBW" >"$STUB/hb-turn.out" 2>"$STUB/hb-turn.err" &
hbw_pid=$!
wait_for_bg "heartbeat notify: heartbeat emitted" 'grep -q "\"type\":\"turn-heartbeat\"" "$P_HBW/.boss/events.jsonl"' "$hbw_pid"
hbw_prompts="$(grep -c '^agent \(start\|prompt\) ' "$HERDR_STUB_LOG" || true)"
touch "$P_HBW/.boss/hb-finish"
wait_for_bg "heartbeat notify: archived and child done" 'ls -d "$P_HBW"/openspec/changes/archive/*-hb-turn >/dev/null 2>&1 && [ "$(jq -r ".status // empty" "$P_HBW/.boss/supervisor.json" 2>/dev/null)" = "idle" ]' "$hbw_pid"
hbw_hb_count="$(run_boss events --project "$P_HBW" --json --tail 100 | jq -r '[.events[] | select(.type == "turn-heartbeat")] | length')"
run_boss stop --project "$P_HBW" --json >/dev/null
wait_bounded "$hbw_pid" 10 >/dev/null || true
check_eq "heartbeat notify: no agent is woken" "0" "$hbw_prompts"
hbw_notify_hb="$(grep '^ENV ' "$BOSS_TEST_NOTIFY_LOG" | grep -c '|turn-heartbeat|' || true)"
check_eq "heartbeat notify: notifier once per slot" "$hbw_hb_count" "$hbw_notify_hb"

# 45. Documentation of events, heartbeats and the notifier.
readme_agent="$(cat "$ROOT/README.md")"
check_contains "event docs: skill events" "boss events" "$(cat "$ROOT/boss/SKILL.md")"
check_contains "event docs: README chat table" "[chat]" "$readme_agent"
check_contains "event docs: README heartbeat" "turn-heartbeat" "$readme_agent"
check_contains "event docs: README notifier" "notify_command" "$readme_agent"
check_contains "event docs: README events command" "boss events [--tail <n>]" "$readme_agent"
check_contains "event docs: wrapper events" "boss events" "$(cat "$ROOT/commands/opencode/boss-events.md")"
check_contains "event docs: claude wrapper events" "boss events" "$(cat "$ROOT/commands/claude/boss/events.md")"

# A long journal is larger than one command argument may be (Linux: 32 pages).
P_LJ="$TMP/proj-long-journal"
make_project "$P_LJ"
mkdir -p "$P_LJ/.boss"
awk 'BEGIN { for (i = 1; i <= 30000; i++) printf "2026-01-01T00:00:00+0000 - long journal entry number %d with some text\n", i; printf "\n" }' >"$P_LJ/.boss/journal.md"
run_boss status --project "$P_LJ" --json >"$TMP/long-journal.json" 2>"$TMP/long-journal.err" || true
check_eq "status long journal: no error output" "" "$(cat "$TMP/long-journal.err")"
check_eq "status long journal: whole text and last entries" "true|true|20|true" \
  "$(jq -r '[(.journal | startswith("2026-01-01T00:00:00+0000 - long journal entry number 1 ")), (.journal | endswith("number 30000 with some text")), (.journal_tail | length), (.journal_tail[-1] | endswith("number 30000 with some text"))] | map(tostring) | join("|")' "$TMP/long-journal.json")"
check_contains "status long journal: text output works" "status:" "$(run_boss status --project "$P_LJ" 2>&1 || true)"

finish_case
