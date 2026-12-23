#!/usr/bin/env bash
# Regression case: agent policy, event stream, visibility, notifier and
# bounded autonomous boss-agent decisions.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

AGENT_HOOK="$TMP/agent-hook.sh"
NOTIFY_SCRIPT="$TMP/notify.sh"
cat >"$AGENT_HOOK" <<'EOF'
#!/usr/bin/env bash
text="${1:-}"
case "$text" in *"Boss agent event handler"*) ;; *) exit 0 ;; esac
event_json="$(printf '%s\n' "$text" | awk '/^Event JSON:/{getline; print; exit}')"
event_id="$(printf '%s' "$event_json" | jq -r '.id // empty' 2>/dev/null || true)"
request_id="$(jq -r '.pending_request.id // empty' "$PWD/.boss/state.json" 2>/dev/null || true)"
action="${AGENT_DECISION_ACTION:-none}"
extra="${AGENT_DECISION_EXTRA:-0}"
reason="${AGENT_DECISION_REASON:-agent decision}"
evidence="${AGENT_DECISION_EVIDENCE:-[\"agent evidence\"]}"
if [ -n "${AGENT_HOOK_PROMPT_LOG:-}" ]; then
  printf '%s %s %s\n' "$(date +%s%3N)" "$event_id" "$action" >>"$AGENT_HOOK_PROMPT_LOG"
fi
if [ -n "${AGENT_HOOK_SLEEP_S:-}" ]; then
  printf 'start %s %s\n' "$event_id" "$(date +%s%3N)" >>"${AGENT_HOOK_TIMING_LOG:-/dev/null}"
  sleep "$AGENT_HOOK_SLEEP_S"
  printf 'end %s %s\n' "$event_id" "$(date +%s%3N)" >>"${AGENT_HOOK_TIMING_LOG:-/dev/null}"
fi
if [ -n "${AGENT_DECISION_SKIP:-}" ]; then exit 0; fi
if [ -n "$event_id" ]; then
  jq -nc --arg rid "$request_id" --arg action "$action" --argjson extra "$extra" \
    --arg reason "$reason" --argjson evidence "$evidence" \
    '{request_id: (if $rid == "" then null else $rid end), action: $action,
      extra_rounds: (if $action == "continue-extra" then $extra else null end),
      reason: $reason, evidence: $evidence}' >"$PWD/.boss/agent-decision-$event_id.json"
else
  jq -nc --arg action "$action" --arg reason "$reason" --argjson evidence "$evidence" \
    '{request_id: null, action: $action, reason: $reason, evidence: $evidence}' >"$PWD/.boss/agent-decision.json"
fi
exit 0
EOF
chmod +x "$AGENT_HOOK"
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

latest_request_event_id() {
  run_boss events --project "$1" --json --tail 100 | jq -r '[.events[] | select(.type == "request-created")][-1].id // empty'
}

# 40. Agent policy configuration validation and defaults.
new_stub_state agent-config
P_AG="$TMP/proj-agent-config"
make_project "$P_AG"
ag_cfg="$(run_boss config-json --project "$P_AG")"
check_eq "agent config: default enabled with roles.boss" "true" "$(printf '%s' "$ag_cfg" | jq -r '.agent.enabled')"
check_eq "agent config: default retries" "2" "$(printf '%s' "$ag_cfg" | jq -r '.agent.max_auto_retries')"
check_eq "agent config: default extra rounds" "2" "$(printf '%s' "$ag_cfg" | jq -r '.agent.max_auto_extra_rounds')"
check_eq "agent config: default heartbeat" "600" "$(printf '%s' "$ag_cfg" | jq -r '.agent.heartbeat_s')"
check_eq "agent config: default notify null" "null" "$(printf '%s' "$ag_cfg" | jq -r '.agent.notify_command // "null"')"

P_AG_NB="$TMP/proj-agent-no-boss"
make_project "$P_AG_NB" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
check_eq "agent config: default off without roles.boss" "false" \
  "$(run_boss config-json --project "$P_AG_NB" | jq -r '.agent.enabled')"

P_AG_SET="$TMP/proj-agent-settings"
make_project "$P_AG_SET" $'[agent]\nenabled = false\nmax_auto_retries = 4\nmax_auto_extra_rounds = 5\nheartbeat_s = 300\nnotify_command = "/bin/true"'
ag_set="$(run_boss config-json --project "$P_AG_SET")"
check_eq "agent config: explicit disable" "false" "$(printf '%s' "$ag_set" | jq -r '.agent.enabled')"
check_eq "agent config: custom heartbeat" "300" "$(printf '%s' "$ag_set" | jq -r '.agent.heartbeat_s')"
check_eq "agent config: custom retries" "4" "$(printf '%s' "$ag_set" | jq -r '.agent.max_auto_retries')"
check_eq "agent config: custom extra" "5" "$(printf '%s' "$ag_set" | jq -r '.agent.max_auto_extra_rounds')"
check_eq "agent config: notify command" "/bin/true" "$(printf '%s' "$ag_set" | jq -r '.agent.notify_command')"

P_AG_BAD="$TMP/proj-agent-bad"
make_project "$P_AG_BAD"
for bad_case in \
  $'enabled = "yes"' \
  $'max_auto_retries = -1' \
  $'max_auto_extra_rounds = 1.5' \
  $'heartbeat_s = 0' \
  $'notify_command = 7' \
  $'unknown_key = true'; do
  write_config "$P_AG_BAD" "$(printf '[agent]\n%s' "$bad_case")"
  cfg_hash="$(sha256sum "$P_AG_BAD/boss.toml" | cut -d' ' -f1)"
  err="$(run_boss_fail config-json --project "$P_AG_BAD" 2>&1)"; rc=$?
  check_eq "agent config invalid: $(printf '%s' "$bad_case" | tr ' =' '__') rejected" "1" "$rc"
  check_contains "agent config invalid: names error" "invalid_agent_config" "$err"
  check_eq "agent config invalid: config untouched" "$cfg_hash" "$(sha256sum "$P_AG_BAD/boss.toml" | cut -d' ' -f1)"
done
check_eq "agent config: invalid state not created" "absent" "$([ -f "$P_AG_BAD/.boss/state.json" ] && echo present || echo absent)"

# 41. Real loop transition events and the durable deduplicated event feed
# with archived -> started visibility, status text/JSON/status-tab output and
# the read cursor.
new_stub_state events-visibility
P_EVRUN="$TMP/proj-events-run"
make_project "$P_EVRUN" "" $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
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
el_start="$(date +%s%3N)"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  event_emit "$2" "change-started" "lock-change" "explore" "started" "" "empty lock recovery" "{}" "" || true
' _ "$ROOT" "$P_EL"
el_ms=$(( $(date +%s%3N) - el_start ))
check_eq "event lock: empty stale lock reclaimed and event appended" "1" "$(wc -l <"$P_EL/.boss/events.jsonl" | tr -d ' ')"
check_eq "event lock: empty lock recovery is bounded" "true" "$([ "$el_ms" -lt 6000 ] && echo true || echo false)"
sleep 10 &
el_holder=$!
mkdir -p "$P_EL/.boss/events.lock.d"
printf '%s\n' "$el_holder" >"$P_EL/.boss/events.lock.d/pid"
el_start="$(date +%s%3N)"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  event_emit "$2" "change-archived" "lock-change" "archive" "archived" "" "contended lock fallback" "{}" "sha-lock" || true
' _ "$ROOT" "$P_EL"
el_ms=$(( $(date +%s%3N) - el_start ))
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
make_project "$P_NOT" $'[agent]\nnotify_command = "'"$NOTIFY_SCRIPT"'"'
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
make_project "$P_NOTF" $'[agent]\nnotify_command = "/nonexistent/boss-notifier-missing"'
emit_event "$P_NOTF" "change-started" "nf" "explore" "started" "" "started nf" '{}' ""
emit_event "$P_NOTF" "change-archived" "nf" "archive" "archived" "" "archived nf" '{}' "sha2"
check_eq "notifier fail: event appends still progress" "2" "$(wc -l <"$P_NOTF/.boss/events.jsonl" | tr -d ' ')"
check_contains "notifier fail: journal warning" "notifier warning for event" "$(cat "$P_NOTF/.boss/journal.md")"
nf_warn_count="$(grep -c 'notifier warning for event' "$P_NOTF/.boss/journal.md" || true)"
run_boss status --project "$P_NOTF" --json >/dev/null
check_eq "notifier fail: warning once per event" "$nf_warn_count" "$(grep -c 'notifier warning for event' "$P_NOTF/.boss/journal.md" || true)"

P_NOTT="$TMP/proj-notifier-timeout"
make_project "$P_NOTT" $'[agent]\nnotify_command = "sleep 5"'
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
make_project "$P_HBD" $'[agent]\nheartbeat_s = 60'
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
  printf '{"project":"fixture-holder","pid":%s}\n' "$BASHPID" >"$STATE/locks/suite.lock"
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
make_project "$P_HBIDLE" $'[limits]\nmax_apply_fix_rounds = 1\n[agent]\nenabled = false\nheartbeat_s = 1'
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
make_project "$P_HBIDLE2" $'[agent]\nheartbeat_s = 1'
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

# 44. Heartbeat wakeup through the serialized boss-agent path and notifier.
new_stub_state heartbeat-wakeup
export BOSS_TEST_NOTIFY_LOG="$STUB/notify.log"
P_HBW="$TMP/proj-heartbeat-wakeup"
make_project "$P_HBW" $'[agent]\nheartbeat_s = 600\nnotify_command = "'"$NOTIFY_SCRIPT"'"' $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
cat >"$STUB/hb-gate.sh" <<'EOF'
#!/usr/bin/env bash
while [ ! -f .boss/hb-finish ]; do sleep 0.05; done
echo "2 passed, 0 failed"
EOF
chmod +x "$STUB/hb-gate.sh"
sed -i "s|^command = .*|command = \"$STUB/hb-gate.sh\"|" "$P_HBW/boss.toml"
seed_change "$P_HBW" "hb-wake"
printf -- '- [ ] hb-wake — active\n' >"$P_HBW/openspec/queue.md"
seed_quota_active_state "$P_HBW" hb-wake test
old_at="$(date -d '650 seconds ago' '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || date '+%Y-%m-%dT%H:%M:%S%z')"
jq --arg at "$old_at" '.phase_started_at = $at | .active.phase_started_at = $at | .started_at = $at | .active.started_at = $at' \
  "$P_HBW/.boss/state.json" >"$P_HBW/.boss/state.json.tmp" && mv "$P_HBW/.boss/state.json.tmp" "$P_HBW/.boss/state.json"
rm -f "$BOSS_TEST_NOTIFY_LOG" "$STUB/hb-prompts.log" "$P_HBW/.boss/hb-finish"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 HERDR_PROMPT_HOOK="$AGENT_HOOK" \
  AGENT_DECISION_ACTION=none AGENT_DECISION_REASON="keep waiting" AGENT_DECISION_EVIDENCE='["turn still active"]' \
  AGENT_HOOK_PROMPT_LOG="$STUB/hb-prompts.log" \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_HBW" >"$STUB/hb-wake.out" 2>"$STUB/hb-wake.err" &
hbw_pid=$!
hbw_events_observed() {
  local eid ws ids
  ids="$(jq -r 'select(.type == "turn-heartbeat") | .id' "$P_HBW/.boss/events.jsonl" 2>/dev/null || true)"
  [ -n "$ids" ] || return 1
  while IFS= read -r eid; do
    [ -n "$eid" ] || continue
    ws="$(jq -r --arg id "$eid" '.agent_policy.wakeups[$id].status // empty' "$P_HBW/.boss/state.json" 2>/dev/null || true)"
    [ "$ws" = "observed" ] || return 1
  done <<<"$ids"
  return 0
}
wait_for_bg "heartbeat wakeup: active slots observed" 'hbw_events_observed' "$hbw_pid"
touch "$P_HBW/.boss/hb-finish"
wait_for_bg "heartbeat wakeup: archived and child done" 'ls -d "$P_HBW"/openspec/changes/archive/*-hb-wake >/dev/null 2>&1 && [ "$(jq -r ".status // empty" "$P_HBW/.boss/supervisor.json" 2>/dev/null)" = "idle" ]' "$hbw_pid"
hbw_hb_ids="$(run_boss events --project "$P_HBW" --json --tail 100 | jq -r '[.events[] | select(.type == "turn-heartbeat") | .id] | .[]')"
hbw_wakeup_ok=true
hbw_all_observed=true
while IFS= read -r eid; do
  [ -n "$eid" ] || continue
  ws="$(jq -r --arg id "$eid" '.agent_policy.wakeups[$id].status // empty' "$P_HBW/.boss/state.json")"
  [ "$ws" = "observed" ] || hbw_all_observed=false
  case "$ws" in observed|skipped) ;; *) hbw_wakeup_ok=false ;; esac
done <<<"$hbw_hb_ids"
run_boss stop --project "$P_HBW" --json >/dev/null
wait_bounded "$hbw_pid" 10 >/dev/null || true
check_eq "heartbeat wakeup: emitted heartbeat(s)" "true" "$([ -n "$hbw_hb_ids" ] && echo true || echo false)"
check_eq "heartbeat wakeup: every active slot observed" "true" "$hbw_all_observed"
check_eq "heartbeat wakeup: every slot has recorded wakeup" "true" "$hbw_wakeup_ok"
hbw_prompts="$(grep -c '^[0-9]' "$STUB/hb-prompts.log" 2>/dev/null || printf 0)"
check_eq "heartbeat wakeup: agent invoked once per heartbeat slot" "$(printf '%s\n' "$hbw_hb_ids" | grep -c . || true)" "$hbw_prompts"
check_eq "heartbeat wakeup: last heartbeat recorded" "true" \
  "$(jq -r '(.agent_policy.last_heartbeat.event_id // "") != ""' "$P_HBW/.boss/state.json")"
hbw_notify_hb="$(grep '^ENV ' "$BOSS_TEST_NOTIFY_LOG" | grep -c '|turn-heartbeat|' || true)"
check_eq "heartbeat wakeup: notifier once per slot" "$(printf '%s\n' "$hbw_hb_ids" | grep -c . || true)" "$hbw_notify_hb"

# Stale heartbeat events are skipped and cannot answer a newer request.
new_stub_state agent-stale-heartbeat
P_STALE="$TMP/proj-agent-stale"
make_project "$P_STALE" "" $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_STALE/boss.toml"
seed_quota_active_state "$P_STALE" "stale-new" apply
jq '.phase = "apply" | .active.phase = "apply"' "$P_STALE/.boss/state.json" >"$P_STALE/.boss/state.json.tmp" &&
  mv "$P_STALE/.boss/state.json.tmp" "$P_STALE/.boss/state.json"
seed_pending_request "$P_STALE" "tests_failed" "after the test gate stayed red for stale-new" '{"budget_kind":"test_fix","counter":1,"configured_limit":1,"base_limit":1,"extra_rounds":0,"effective_limit":1,"pending_fix_kind":"tests_failed","change":"stale-new"}'
emit_event "$P_STALE" "turn-heartbeat" "old-change" "apply" "active" "" "old heartbeat" '{}' "slot:1"
stale_ev1="$(run_boss events --project "$P_STALE" --json --tail 20 | jq -r '[.events[] | select(.type == "turn-heartbeat")][-1].id')"
: >"$STUB/stale-prompts.log"
stale_res1="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=continue-extra AGENT_DECISION_EXTRA=1 \
  AGENT_DECISION_REASON="must not answer" AGENT_DECISION_EVIDENCE='["stale heartbeat"]' \
  AGENT_HOOK_PROMPT_LOG="$STUB/stale-prompts.log" \
  bash "$ROOT/runtime/bin/boss" agent handle "$stale_ev1" --project "$P_STALE" --json)"
check_eq "stale heartbeat: skipped for another change" "skipped" "$(printf '%s' "$stale_res1" | jq -r '.status')"
check_eq "stale heartbeat: reason names stale" "stale_heartbeat" "$(printf '%s' "$stale_res1" | jq -r '.reason')"
check_eq "stale heartbeat: newer request untouched" "pending" "$(jq -r '.pending_request.status' "$P_STALE/.boss/state.json")"
check_eq "stale heartbeat: no agent prompt" "0" "$(wc -l <"$STUB/stale-prompts.log" | tr -d ' ')"
jq 'del(.active_change, .phase) | .active = null | .pending_request = null' "$P_STALE/.boss/state.json" >"$P_STALE/.boss/state.json.tmp" &&
  mv "$P_STALE/.boss/state.json.tmp" "$P_STALE/.boss/state.json"
emit_event "$P_STALE" "turn-heartbeat" "stale-new" "apply" "active" "" "post archive heartbeat" '{}' "slot:2"
stale_ev2="$(run_boss events --project "$P_STALE" --json --tail 20 | jq -r '[.events[] | select(.type == "turn-heartbeat")][-1].id')"
stale_res2="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=none AGENT_DECISION_REASON="no active change" \
  AGENT_DECISION_EVIDENCE='["stale heartbeat"]' AGENT_HOOK_PROMPT_LOG="$STUB/stale-prompts.log" \
  bash "$ROOT/runtime/bin/boss" agent handle "$stale_ev2" --project "$P_STALE" --json)"
check_eq "stale heartbeat: skipped after archive" "skipped" "$(printf '%s' "$stale_res2" | jq -r '.status')"
check_eq "stale heartbeat: post-archive no prompt" "0" "$(wc -l <"$STUB/stale-prompts.log" | tr -d ' ')"

# Concurrent handler invocations serialize through the boss-agent lock.
new_stub_state agent-serialize
P_SER="$TMP/proj-agent-serialize"
make_project "$P_SER" "" $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
seed_quota_active_state "$P_SER" ser-change apply
jq '.phase = "apply" | .active.phase = "apply"' "$P_SER/.boss/state.json" >"$P_SER/.boss/state.json.tmp" &&
  mv "$P_SER/.boss/state.json.tmp" "$P_SER/.boss/state.json"
emit_event "$P_SER" "turn-heartbeat" "ser-change" "apply" "active" "" "first" '{}' "slot:1"
emit_event "$P_SER" "turn-heartbeat" "ser-change" "apply" "active" "" "second" '{}' "slot:2"
ser_ids="$(run_boss events --project "$P_SER" --json --tail 20 | jq -r '[.events[] | select(.type == "turn-heartbeat") | .id] | .[]')"
ser_id1="$(printf '%s\n' "$ser_ids" | sed -n '1p')"
ser_id2="$(printf '%s\n' "$ser_ids" | sed -n '2p')"
: >"$STUB/ser-timing.log"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=none AGENT_DECISION_REASON="serialized" \
  AGENT_DECISION_EVIDENCE='["concurrency fixture"]' AGENT_HOOK_SLEEP_S=0.25 \
  AGENT_HOOK_TIMING_LOG="$STUB/ser-timing.log" \
  bash "$ROOT/runtime/bin/boss" agent handle "$ser_id1" --project "$P_SER" --json >"$STUB/ser1.out" 2>&1 &
ser_p1=$!
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=none AGENT_DECISION_REASON="serialized" \
  AGENT_DECISION_EVIDENCE='["concurrency fixture"]' AGENT_HOOK_SLEEP_S=0.25 \
  AGENT_HOOK_TIMING_LOG="$STUB/ser-timing.log" \
  bash "$ROOT/runtime/bin/boss" agent handle "$ser_id2" --project "$P_SER" --json >"$STUB/ser2.out" 2>&1 &
ser_p2=$!
wait_bounded "$ser_p1" 20 >/dev/null; ser_rc1=$?
wait_bounded "$ser_p2" 20 >/dev/null; ser_rc2=$?
check_eq "agent serialize: both handlers finish" "0/0" "$ser_rc1/$ser_rc2"
check_eq "agent serialize: no overlapping agent turns" "true" \
  "$(python3 - "$STUB/ser-timing.log" <<'PY'
import sys
starts={}; ends={}
for line in open(sys.argv[1]):
    parts=line.split()
    if len(parts)!=3: continue
    kind,eid,ms=parts
    if kind=='start': starts[eid]=int(ms)
    elif kind=='end': ends[eid]=int(ms)
ok = len(starts)==2 and all(eid in ends for eid in starts)
items = sorted(starts.items(), key=lambda kv: kv[1])
if ok and len(items)==2:
    first, second = items
    ok = ends[first[0]] <= second[1]
print('true' if ok else 'false')
PY
)"

# Agent-turn lock with a missing pid is reclaimed instead of staying busy.
new_stub_state agent-lock
P_ALOCK="$TMP/proj-agent-lock"
make_project "$P_ALOCK" "" $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
seed_quota_active_state "$P_ALOCK" "lock-change" apply
jq '.phase = "apply" | .active.phase = "apply"' "$P_ALOCK/.boss/state.json" >"$P_ALOCK/.boss/state.json.tmp" &&
  mv "$P_ALOCK/.boss/state.json.tmp" "$P_ALOCK/.boss/state.json"
emit_event "$P_ALOCK" "turn-heartbeat" "lock-change" "apply" "active" "" "lock fixture" '{}' "slot:lock"
alock_ev="$(run_boss events --project "$P_ALOCK" --json --tail 20 | jq -r '[.events[] | select(.type == "turn-heartbeat")][-1].id')"
mkdir -p "$P_ALOCK/.boss/agent-turn.lock.d"
alock_start="$(date +%s)"
alock_res="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=none AGENT_DECISION_REASON="reclaimed lock" \
  AGENT_DECISION_EVIDENCE='["empty lock fixture"]' \
  bash "$ROOT/runtime/bin/boss" agent handle "$alock_ev" --project "$P_ALOCK" --json)"
alock_s=$(( $(date +%s) - alock_start ))
check_eq "agent lock: empty stale lock reclaimed" "observed" "$(printf '%s' "$alock_res" | jq -r '.status')"
check_eq "agent lock: lock removed after turn" "absent" "$([ -d "$P_ALOCK/.boss/agent-turn.lock.d" ] && echo present || echo absent)"
check_eq "agent lock: bounded recovery" "true" "$([ "$alock_s" -lt 20 ] && echo true || echo false)"

# Stopping or killing the supervisor releases its lock and terminates the
# background agent job's process group/children.
new_stub_state agent-job-stop
P_JOB="$TMP/proj-agent-job-stop"
make_project "$P_JOB" "" $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_JOB/boss.toml"
seed_quota_active_state "$P_JOB" "job-change" apply
jq '.phase = "apply" | .active.phase = "apply"' "$P_JOB/.boss/state.json" >"$P_JOB/.boss/state.json.tmp" &&
  mv "$P_JOB/.boss/state.json.tmp" "$P_JOB/.boss/state.json"
seed_pending_request "$P_JOB" "tests_failed" "after the test gate stayed red for job-change" '{"budget_kind":"test_fix","counter":1,"configured_limit":1,"base_limit":1,"extra_rounds":0,"effective_limit":1,"pending_fix_kind":"tests_failed","change":"job-change"}'
cat >"$STUB/job-slow-hook.sh" <<EOF
#!/usr/bin/env bash
text="\${1:-}"
case "\$text" in *"Boss agent event handler"*) ;; *) exit 0 ;; esac
printf 'started\n' >"$STUB/job-hook-started"
sleep 30 &
printf '%s\n' "\$!" >"$STUB/job-child.pid"
wait
EOF
chmod +x "$STUB/job-slow-hook.sh"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 HERDR_PROMPT_HOOK="$STUB/job-slow-hook.sh" \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_JOB" >"$STUB/job-sup.out" 2>"$STUB/job-sup.err" &
job_sup=$!
wait_for_bg "agent job: hook child started" '[ -s "$STUB/job-child.pid" ]' "$job_sup"
job_child="$(cat "$STUB/job-child.pid")"
if flock -n "$P_JOB/.boss/supervisor.lock" -c : >/dev/null 2>&1; then job_lock_held=false; else job_lock_held=true; fi
check_eq "agent job: supervisor lock held while running" "true" "$job_lock_held"
run_boss stop --project "$P_JOB" --json >/dev/null
wait_bounded "$job_sup" 6; job_sup_rc=$?
check_eq "agent job: supervisor stops cleanly" "0" "$job_sup_rc"
if flock -n "$P_JOB/.boss/supervisor.lock" -c : >/dev/null 2>&1; then job_lock_free=true; else job_lock_free=false; fi
check_eq "agent job: supervisor lock released after stop" "true" "$job_lock_free"
sleep 0.2
job_child_state="$(ps -o stat= -p "$job_child" 2>/dev/null | tr -d ' ' || true)"
case "$job_child_state" in ''|Z*) job_child_gone=true ;; *) job_child_gone=false ;; esac
check_eq "agent job: hook child gone after stop" "true" "$job_child_gone"

# Killing the supervisor frees the lock even while the handler job survives.
new_stub_state agent-job-kill
P_JOBK="$TMP/proj-agent-job-kill"
make_project "$P_JOBK" "" $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_JOBK/boss.toml"
seed_quota_active_state "$P_JOBK" "kill-change" apply
jq '.phase = "apply" | .active.phase = "apply"' "$P_JOBK/.boss/state.json" >"$P_JOBK/.boss/state.json.tmp" &&
  mv "$P_JOBK/.boss/state.json.tmp" "$P_JOBK/.boss/state.json"
seed_pending_request "$P_JOBK" "tests_failed" "after the test gate stayed red for kill-change" '{"budget_kind":"test_fix","counter":1,"configured_limit":1,"base_limit":1,"extra_rounds":0,"effective_limit":1,"pending_fix_kind":"tests_failed","change":"kill-change"}'
cat >"$STUB/job-slow-hook2.sh" <<EOF
#!/usr/bin/env bash
text="\${1:-}"
case "\$text" in *"Boss agent event handler"*) ;; *) exit 0 ;; esac
printf 'started\n' >"$STUB/job-hook-started2"
sleep 30 &
printf '%s\n' "\$!" >"$STUB/job-child2.pid"
wait
EOF
chmod +x "$STUB/job-slow-hook2.sh"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 HERDR_PROMPT_HOOK="$STUB/job-slow-hook2.sh" \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_JOBK" >"$STUB/jobk-sup.out" 2>"$STUB/jobk-sup.err" &
jobk_sup=$!
wait_for_bg "agent kill: hook child started" '[ -s "$STUB/job-child2.pid" ]' "$jobk_sup"
jobk_child="$(cat "$STUB/job-child2.pid")"
kill -KILL "$jobk_sup" 2>/dev/null || true
wait "$jobk_sup" 2>/dev/null || true
sleep 0.2
if flock -n "$P_JOBK/.boss/supervisor.lock" -c : >/dev/null 2>&1; then jobk_lock_free=true; else jobk_lock_free=false; fi
check_eq "agent kill: handler does not retain supervisor lock fd" "true" "$jobk_lock_free"
jobk_pgid="$(ps -o pgid= -p "$jobk_child" 2>/dev/null | tr -d ' ' || true)"
[ -n "$jobk_pgid" ] && kill -KILL -- "-$jobk_pgid" 2>/dev/null || true
kill -KILL "$jobk_child" 2>/dev/null || true

# 45. End-to-end late-artifacts retry, unclear-evidence escalation, repeated
# failure cap, budget continue-extra cap, no-agent fallback and docs contracts.
new_stub_state agent-late-artifacts
P_LATE="$TMP/proj-agent-late"
make_project "$P_LATE" "" $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_LATE/boss.toml"
seed_change "$P_LATE" "late-change"
rm -f "$P_LATE/openspec/changes/late-change/design.md"
printf -- '- [ ] late-change — active\n' >"$P_LATE/openspec/queue.md"
seed_quota_active_state "$P_LATE" "late-change" explore
late_cfg_hash="$(sha256sum "$P_LATE/boss.toml" | cut -d' ' -f1)"
seed_pending_request "$P_LATE" "artifacts_missing" "because exploration did not write the change artifacts" '{"status":"artifacts_missing","change":"late-change","phase":"explore","artifacts":{"proposal":true,"specs":true,"design":false,"tasks":true,"ready":false}}'
late_req_id="$(jq -r '.pending_request.id' "$P_LATE/.boss/state.json")"
sleep 0.05
printf '# Design late-change\n' >"$P_LATE/openspec/changes/late-change/design.md"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 HERDR_PROMPT_HOOK="$AGENT_HOOK" \
  AGENT_DECISION_ACTION=retry AGENT_DECISION_REASON="late design written" \
  AGENT_DECISION_EVIDENCE='["design.md written after pause"]' \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_LATE" >"$STUB/late-sup.out" 2>"$STUB/late-sup.err" &
late_sup_pid=$!
wait_for_bg "late artifacts: supervisor resumes and archives" 'ls -d "$P_LATE"/openspec/changes/archive/*-late-change >/dev/null 2>&1 && [ "$(jq -r ".status // empty" "$P_LATE/.boss/supervisor.json" 2>/dev/null)" = "idle" ]' "$late_sup_pid"
run_boss stop --project "$P_LATE" --json >/dev/null
wait_bounded "$late_sup_pid" 10 >/dev/null || true
late_state="$(run_boss status --project "$P_LATE" --json)"
check_eq "late artifacts: request consumed" "null" "$(printf '%s' "$late_state" | jq -r '.pending_request // "null"')"
check_eq "late artifacts: last answer source boss-agent" "boss-agent" \
  "$(printf '%s' "$late_state" | jq -r '.last_request.answer.source // empty')"
check_eq "late artifacts: recorded reason" "late design written" \
  "$(printf '%s' "$late_state" | jq -r '.last_request.answer.reason // empty')"
check_eq "late artifacts: evidence stored" "design.md written after pause" \
  "$(printf '%s' "$late_state" | jq -r '.last_request.answer.evidence[0] // empty')"
check_eq "late artifacts: remaining cap stored" "1" \
  "$(printf '%s' "$late_state" | jq -r '.last_request.answer.remaining_cap.remaining_retries')"
check_eq "late artifacts: last decision audit kept" "boss-agent" \
  "$(printf '%s' "$late_state" | jq -r '.agent_policy.last_decision.source // empty')"
check_eq "late artifacts: decision cap kept in last decision" "1" \
  "$(printf '%s' "$late_state" | jq -r '.agent_policy.last_decision.remaining_cap.remaining_retries // empty')"
late_journal="$(cat "$P_LATE/.boss/journal.md")"
check_contains "late artifacts: journal source" "source=boss-agent" "$late_journal"
check_contains "late artifacts: journal evidence and cap" "remaining cap:" "$late_journal"
check_eq "late artifacts: agent-decision event" "1" \
  "$(run_boss events --project "$P_LATE" --json --tail 100 | jq '[.events[] | select(.type == "agent-decision" and .request_id == "'"$late_req_id"'")] | length')"
check_eq "late artifacts: request-answered event" "true" \
  "$(run_boss events --project "$P_LATE" --json --tail 100 | jq --arg rid "$late_req_id" '[.events[] | select(.type == "request-answered" and .request_id == $rid)] | length > 0')"
check_eq "late artifacts: archived lifecycle event emitted" "true" \
  "$(run_boss events --project "$P_LATE" --json --tail 100 | jq '[.events[] | select(.type == "change-archived" and .change == "late-change")] | length > 0')"
check_eq "late artifacts: supervisor resumed once" "1" \
  "$(grep -c 'child mode=resume' "$P_LATE/.boss/supervisor.log" || true)"
check_eq "late artifacts: archived change" "present" \
  "$(ls -d "$P_LATE"/openspec/changes/archive/*-late-change >/dev/null 2>&1 && echo present || echo absent)"
check_eq "late artifacts: boss worker state preserved across archive" "true" \
  "$(jq -r '(.boss_worker.role // "") == "boss" and (.workers.boss.agent // "") == (.boss_worker.agent // "x")' "$P_LATE/.boss/state.json")"
check_eq "late artifacts: boss worker tab kept open" "0" \
  "$(grep -c '^tab close tab-boss-agent$' "$HERDR_STUB_LOG" || true)"
check_eq "late artifacts: boss.toml unchanged" "$late_cfg_hash" "$(sha256sum "$P_LATE/boss.toml" | cut -d' ' -f1)"

# Unclear evidence: retry without actual late artifacts/active worker escalates.
new_stub_state agent-unclear
P_UNCLEAR="$TMP/proj-agent-unclear"
make_project "$P_UNCLEAR" "" $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_UNCLEAR/boss.toml"
seed_change "$P_UNCLEAR" "unclear-change"
rm -f "$P_UNCLEAR/openspec/changes/unclear-change/design.md"
printf -- '- [ ] unclear-change — active\n' >"$P_UNCLEAR/openspec/queue.md"
seed_quota_active_state "$P_UNCLEAR" "unclear-change" explore
seed_pending_request "$P_UNCLEAR" "artifacts_missing" "because exploration did not write the change artifacts" '{"status":"artifacts_missing","change":"unclear-change","phase":"explore","artifacts":{"design":false,"ready":false}}'
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 HERDR_PROMPT_HOOK="$AGENT_HOOK" \
  AGENT_DECISION_ACTION=retry AGENT_DECISION_REASON="claimed late artifacts" \
  AGENT_DECISION_EVIDENCE='["claimed write after pause"]' \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_UNCLEAR" >"$STUB/unc-sup.out" 2>"$STUB/unc-sup.err" &
unc_sup_pid=$!
wait_for_bg "unclear evidence: rejection journaled" 'grep -q "insufficient_evidence" "$P_UNCLEAR/.boss/journal.md" 2>/dev/null' "$unc_sup_pid"
sleep 0.2
unc_state="$(run_boss status --project "$P_UNCLEAR" --json)"
check_eq "unclear evidence: request stays pending" "pending" "$(printf '%s' "$unc_state" | jq -r '.pending_request.status // empty')"
check_eq "unclear evidence: no autonomous answer" "null" "$(printf '%s' "$unc_state" | jq -r '.pending_request.answer // "null"')"
check_eq "unclear evidence: no retry counter increment" "0" "$(printf '%s' "$unc_state" | jq -r '.agent_policy.retries.artifacts_missing // 0')"
check_contains "unclear evidence: journal reason" "insufficient_evidence" "$(cat "$P_UNCLEAR/.boss/journal.md")"
check_eq "unclear evidence: no request-answered event" "0" \
  "$(run_boss events --project "$P_UNCLEAR" --json --tail 100 | jq '[.events[] | select(.type == "request-answered")] | length')"
run_boss stop --project "$P_UNCLEAR" --json >/dev/null
wait_bounded "$unc_sup_pid" 10 >/dev/null || true

# Repeated transient failure cap (max_auto_retries = 1).
new_stub_state agent-retry-cap
P_REP="$TMP/proj-agent-retry-cap"
make_project "$P_REP" $'[agent]\nmax_auto_retries = 1' $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_REP/boss.toml"
seed_change "$P_REP" rep-change
printf -- '- [ ] rep-change — active\n' >"$P_REP/openspec/queue.md"
seed_quota_active_state "$P_REP" "rep-change" apply
seed_pending_request "$P_REP" "prompt_failed" "because sending the prompt to the apply worker failed" '{"status":"prompt_failed","change":"rep-change","phase":"apply","operation":"apply"}'
jq '.settle_diagnostic = {kind:"opencode", active:false, running_jobs:0, delivered:true}' \
  "$P_REP/.boss/state.json" >"$P_REP/.boss/state.json.tmp" &&
  mv "$P_REP/.boss/state.json.tmp" "$P_REP/.boss/state.json"
rep_req1="$(jq -r '.pending_request.id' "$P_REP/.boss/state.json")"
rep_ev1="$(latest_request_event_id "$P_REP")"
rep_res1="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=retry AGENT_DECISION_REASON="worker quiet" \
  AGENT_DECISION_EVIDENCE='["herdr agent idle"]' \
  bash "$ROOT/runtime/bin/boss" agent handle "$rep_ev1" --project "$P_REP" --json)"
check_eq "retry cap: first retry decided" "decided" "$(printf '%s' "$rep_res1" | jq -r '.status')"
check_eq "retry cap: source boss-agent" "boss-agent" "$(jq -r '.pending_request.answer.source' "$P_REP/.boss/state.json")"
check_eq "retry cap: occurrence retry recorded" "1" "$(jq -r --arg rid "$rep_req1" '.agent_policy.occurrence_retries[$rid] // 0' "$P_REP/.boss/state.json")"
check_eq "retry cap: per-kind retry recorded" "1" "$(jq -r '.agent_policy.retries.prompt_failed // 0' "$P_REP/.boss/state.json")"
jq '.last_request = .pending_request | .pending_request = null' "$P_REP/.boss/state.json" >"$P_REP/.boss/state.json.tmp" &&
  mv "$P_REP/.boss/state.json.tmp" "$P_REP/.boss/state.json"
seed_pending_request "$P_REP" "prompt_failed" "because sending the prompt to the apply worker failed again" '{"status":"prompt_failed","change":"rep-change","phase":"apply","operation":"apply"}'
rep_req2="$(jq -r '.pending_request.id' "$P_REP/.boss/state.json")"
rep_ev2="$(latest_request_event_id "$P_REP")"
rep_res2="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=retry AGENT_DECISION_REASON="worker quiet again" \
  AGENT_DECISION_EVIDENCE='["herdr agent idle"]' \
  bash "$ROOT/runtime/bin/boss" agent handle "$rep_ev2" --project "$P_REP" --json)"
check_eq "retry cap: second retry rejected" "rejected" "$(printf '%s' "$rep_res2" | jq -r '.status')"
check_eq "retry cap: second request remains pending" "pending" "$(jq -r '.pending_request.status' "$P_REP/.boss/state.json")"
check_eq "retry cap: second request id different" "true" "$([ -n "$rep_req2" ] && [ "$rep_req2" != "$rep_req1" ] && echo true || echo false)"
check_contains "retry cap: cap named in journal" "autonomous_retry_cap_reached" "$(cat "$P_REP/.boss/journal.md")"
check_eq "retry cap: retry counter stays at cap" "1" "$(jq -r '.agent_policy.retries.prompt_failed // 0' "$P_REP/.boss/state.json")"

# Active/unreadable worker evidence rejects a transient retry.
new_stub_state agent-evidence
P_EVID="$TMP/proj-agent-evidence"
make_project "$P_EVID" "" $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_EVID/boss.toml"
seed_quota_active_state "$P_EVID" "evidence-change" apply
jq '.phase = "apply" | .active.phase = "apply"' "$P_EVID/.boss/state.json" >"$P_EVID/.boss/state.json.tmp" &&
  mv "$P_EVID/.boss/state.json.tmp" "$P_EVID/.boss/state.json"
seed_pending_request "$P_EVID" "worker_settle_timeout" "because the worker did not settle while apply" '{"status":"worker_settle_timeout","change":"evidence-change","phase":"apply","operation":"apply"}'
jq '.settle_diagnostic = {kind:"codex", active:true, herdr_state:"unknown", session_readable:false, quiet_for_ms:0}' \
  "$P_EVID/.boss/state.json" >"$P_EVID/.boss/state.json.tmp" &&
  mv "$P_EVID/.boss/state.json.tmp" "$P_EVID/.boss/state.json"
evid_ev="$(latest_request_event_id "$P_EVID")"
evid_res="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=retry AGENT_DECISION_REASON="claimed quiet" \
  AGENT_DECISION_EVIDENCE='["claimed quiet worker"]' \
  bash "$ROOT/runtime/bin/boss" agent handle "$evid_ev" --project "$P_EVID" --json)"
check_eq "evidence: active/unreadable codex retry rejected" "rejected" "$(printf '%s' "$evid_res" | jq -r '.status')"
check_eq "evidence: request remains pending" "pending" "$(jq -r '.pending_request.status' "$P_EVID/.boss/state.json")"
check_contains "evidence: journal names insufficient evidence" "insufficient_evidence" "$(cat "$P_EVID/.boss/journal.md")"
check_eq "evidence: no retry counter increment" "0" "$(jq -r '.agent_policy.retries.worker_settle_timeout // 0' "$P_EVID/.boss/state.json")"
jq '.settle_diagnostic = {kind:"codex", active:false, herdr_state:"unknown", session_readable:false, quiet_for_ms:0}' \
  "$P_EVID/.boss/state.json" >"$P_EVID/.boss/state.json.tmp" &&
  mv "$P_EVID/.boss/state.json.tmp" "$P_EVID/.boss/state.json"
evid_probe="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  . "$1/runtime/bin/boss-agent.sh"
  agent_quiet_evidence_json "$2" "$(jq -c .pending_request "$2/.boss/state.json")"
' _ "$ROOT" "$P_EVID")"
check_eq "evidence: unresolved codex defaults to unproven" "false/false/false" \
  "$(printf '%s' "$evid_probe" | jq -r '"\(.quiet)/\(.readable)/\(.active)"')"
jq '.settle_diagnostic = {kind:"opencode", reason:"session_unreadable", active:null, running_jobs:null, busy:100, idle:90}' \
  "$P_EVID/.boss/state.json" >"$P_EVID/.boss/state.json.tmp" &&
  mv "$P_EVID/.boss/state.json.tmp" "$P_EVID/.boss/state.json"
oc_probe="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  . "$1/runtime/bin/boss-agent.sh"
  agent_quiet_evidence_json "$2" "$(jq -c .pending_request "$2/.boss/state.json")"
' _ "$ROOT" "$P_EVID")"
check_eq "evidence: unreadable opencode is unproven" "true" \
  "$(printf '%s' "$oc_probe" | jq -r '.quiet == false and .readable == false')"
jq '.settle_diagnostic = {kind:"opencode", reason:"preprompt_busy", active:false, running_jobs:0, busy:100, idle:50}' \
  "$P_EVID/.boss/state.json" >"$P_EVID/.boss/state.json.tmp" &&
  mv "$P_EVID/.boss/state.json.tmp" "$P_EVID/.boss/state.json"
oc_busy_probe="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" bash -c '
  . "$1/runtime/bin/boss-lib.sh"
  . "$1/runtime/bin/boss-agent.sh"
  agent_quiet_evidence_json "$2" "$(jq -c .pending_request "$2/.boss/state.json")"
' _ "$ROOT" "$P_EVID")"
check_eq "evidence: busy opencode preprompt is unproven" "true" \
  "$(printf '%s' "$oc_busy_probe" | jq -r '.quiet == false and .readable == false')"
jq '.last_request = .pending_request | .pending_request = null' "$P_EVID/.boss/state.json" >"$P_EVID/.boss/state.json.tmp" &&
  mv "$P_EVID/.boss/state.json.tmp" "$P_EVID/.boss/state.json"
seed_pending_request "$P_EVID" "worker_settle_unavailable" "because the OpenCode worker could not be bound to a readable session" '{"status":"worker_settle_unavailable","change":"evidence-change","phase":"apply","operation":"apply"}'
jq '.settle_diagnostic = {kind:"opencode", reason:"session_unreadable", active:null, running_jobs:null}' \
  "$P_EVID/.boss/state.json" >"$P_EVID/.boss/state.json.tmp" &&
  mv "$P_EVID/.boss/state.json.tmp" "$P_EVID/.boss/state.json"
oc_ev="$(latest_request_event_id "$P_EVID")"
oc_res="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=retry AGENT_DECISION_REASON="claimed readable" \
  AGENT_DECISION_EVIDENCE='["claimed readable session"]' \
  bash "$ROOT/runtime/bin/boss" agent handle "$oc_ev" --project "$P_EVID" --json)"
check_eq "evidence: unreadable opencode retry rejected" "rejected" "$(printf '%s' "$oc_res" | jq -r '.status')"
check_eq "evidence: unreadable opencode request stays pending" "pending" "$(jq -r '.pending_request.status' "$P_EVID/.boss/state.json")"
check_contains "evidence: unreadable opencode names insufficient evidence" "insufficient_evidence" "$(cat "$P_EVID/.boss/journal.md")"

# Budget continue grants no extra rounds and works with a zero extra-round cap.
new_stub_state agent-continue
P_CONT="$TMP/proj-agent-continue"
make_project "$P_CONT" $'[limits]\nmax_apply_fix_rounds = 1\n[agent]\nmax_auto_extra_rounds = 0' $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
sed -i 's|^command = .*|command = "echo 1 passed, 1 failed; exit 1"|' "$P_CONT/boss.toml"
seed_quota_active_state "$P_CONT" "cont-change" test
seed_pending_request "$P_CONT" "tests_failed" "after the test gate stayed red for cont-change" '{"budget_kind":"test_fix","counter":1,"configured_limit":1,"base_limit":1,"extra_rounds":0,"effective_limit":1,"pending_fix_kind":"tests_failed","change":"cont-change"}'
cont_ev="$(latest_request_event_id "$P_CONT")"
cont_res="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=continue AGENT_DECISION_REASON="fresh base window" \
  AGENT_DECISION_EVIDENCE='["budget exhausted at base limit"]' \
  bash "$ROOT/runtime/bin/boss" agent handle "$cont_ev" --project "$P_CONT" --json)"
check_eq "budget continue: allowed with zero extra cap" "decided" "$(printf '%s' "$cont_res" | jq -r '.status')"
check_eq "budget continue: choice recorded" "continue" "$(jq -r '.pending_request.answer.choice' "$P_CONT/.boss/state.json")"
check_eq "budget continue: no extra rounds field" "true" "$(jq -r '.pending_request.answer | has("extra_rounds") | not' "$P_CONT/.boss/state.json")"
check_eq "budget continue: no allowance consumed" "0" "$(jq -r '.agent_policy.extra_rounds_used.tests_failed // 0' "$P_CONT/.boss/state.json")"
check_eq "budget continue: remaining cap stays zero" "0" "$(jq -r '.pending_request.answer.remaining_cap.remaining_extra_rounds' "$P_CONT/.boss/state.json")"

# Budget continue-extra allowance cap within one budget window and reset on a
# new change.
new_stub_state agent-budget-cap
P_BUD="$TMP/proj-agent-budget-cap"
make_project "$P_BUD" $'[limits]\nmax_apply_fix_rounds = 1\n[agent]\nmax_auto_extra_rounds = 1' $'[roles]\nplan = "claude"\napply = "claude"\nboss = "claude"'
sed -i 's|^command = .*|command = "echo 1 passed, 1 failed; exit 1"|' "$P_BUD/boss.toml"
printf -- '- [ ] bud-change — active\n' >"$P_BUD/openspec/queue.md"
seed_quota_active_state "$P_BUD" "bud-change" test
bud_cfg_hash="$(sha256sum "$P_BUD/boss.toml" | cut -d' ' -f1)"
seed_pending_request "$P_BUD" "tests_failed" "after the test gate stayed red for bud-change" '{"budget_kind":"test_fix","counter":1,"fix_rounds":1,"configured_limit":1,"base_limit":1,"extra_rounds":0,"effective_limit":1,"pending_fix_kind":"tests_failed","change":"bud-change"}'
bud_req1="$(jq -r '.pending_request.id' "$P_BUD/.boss/state.json")"
bud_ev1="$(latest_request_event_id "$P_BUD")"
bud_res1="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=continue-extra AGENT_DECISION_EXTRA=1 \
  AGENT_DECISION_REASON="one extra test-fix round" AGENT_DECISION_EVIDENCE='["tests failed with fixable output"]' \
  bash "$ROOT/runtime/bin/boss" agent handle "$bud_ev1" --project "$P_BUD" --json)"
check_eq "budget cap: continue-extra decided" "decided" "$(printf '%s' "$bud_res1" | jq -r '.status')"
check_eq "budget cap: answer choice" "continue-extra" "$(jq -r '.pending_request.answer.choice' "$P_BUD/.boss/state.json")"
check_eq "budget cap: extra rounds stored" "1" "$(jq -r '.pending_request.answer.extra_rounds' "$P_BUD/.boss/state.json")"
check_eq "budget cap: allowance consumed" "1" "$(jq -r '.agent_policy.extra_rounds_used.tests_failed // 0' "$P_BUD/.boss/state.json")"
check_eq "budget cap: remaining cap zero" "0" "$(jq -r '.pending_request.answer.remaining_cap.remaining_extra_rounds' "$P_BUD/.boss/state.json")"
jq '.last_request = .pending_request | .pending_request = null' "$P_BUD/.boss/state.json" >"$P_BUD/.boss/state.json.tmp" &&
  mv "$P_BUD/.boss/state.json.tmp" "$P_BUD/.boss/state.json"
seed_pending_request "$P_BUD" "tests_failed" "after the test gate stayed red again for bud-change" '{"budget_kind":"test_fix","counter":2,"fix_rounds":2,"configured_limit":1,"base_limit":1,"extra_rounds":1,"effective_limit":2,"pending_fix_kind":"tests_failed","change":"bud-change"}'
bud_req2="$(jq -r '.pending_request.id' "$P_BUD/.boss/state.json")"
bud_ev2="$(latest_request_event_id "$P_BUD")"
bud_res2="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$AGENT_HOOK" AGENT_DECISION_ACTION=continue-extra AGENT_DECISION_EXTRA=1 \
  AGENT_DECISION_REASON="another extra round" AGENT_DECISION_EVIDENCE='["same failure"]' \
  bash "$ROOT/runtime/bin/boss" agent handle "$bud_ev2" --project "$P_BUD" --json)"
check_eq "budget cap: second continue-extra rejected" "rejected" "$(printf '%s' "$bud_res2" | jq -r '.status')"
check_eq "budget cap: request remains pending" "pending" "$(jq -r '.pending_request.status' "$P_BUD/.boss/state.json")"
check_eq "budget cap: second request id different" "true" "$([ -n "$bud_req2" ] && [ "$bud_req2" != "$bud_req1" ] && echo true || echo false)"
check_contains "budget cap: cap named in journal" "autonomous_extra_rounds_cap_reached" "$(cat "$P_BUD/.boss/journal.md")"
check_eq "budget cap: allowance unchanged" "1" "$(jq -r '.agent_policy.extra_rounds_used.tests_failed // 0' "$P_BUD/.boss/state.json")"
check_eq "budget cap: boss.toml unchanged" "$bud_cfg_hash" "$(sha256sum "$P_BUD/boss.toml" | cut -d' ' -f1)"
jq '.active_change = "bud-other" | .active.change = "bud-other"' "$P_BUD/.boss/state.json" >"$P_BUD/.boss/state.json.tmp" &&
  mv "$P_BUD/.boss/state.json.tmp" "$P_BUD/.boss/state.json"
check_eq "budget cap: new change starts fresh allowance" "1" \
  "$(run_boss status --project "$P_BUD" --json | jq -r '.agent_policy.extra_rounds_remaining.tests_failed // empty')"

# No-agent fallback keeps one unanswered request without retry loops.
new_stub_state agent-no-agent
P_NOAG="$TMP/proj-agent-no-agent"
make_project "$P_NOAG" $'[limits]\nmax_apply_fix_rounds = 1' $'[roles]\nplan = "claude"\napply = "claude"'
sed -i 's|^command = .*|command = "echo 1 passed, 1 failed; exit 1"|' "$P_NOAG/boss.toml"
printf -- '- [ ] noag-change — active\n' >"$P_NOAG/openspec/queue.md"
seed_quota_active_state "$P_NOAG" "noag-change" test
seed_pending_request "$P_NOAG" "tests_failed" "after the test gate stayed red for noag-change" '{"budget_kind":"test_fix","counter":1,"configured_limit":1,"base_limit":1,"extra_rounds":0,"effective_limit":1,"pending_fix_kind":"tests_failed","change":"noag-change"}'
noag_req="$(jq -r '.pending_request.id // empty' "$P_NOAG/.boss/state.json")"
noag_prompts_before="$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_SUPERVISOR_POLL_MS=50 \
  bash "$ROOT/runtime/bin/boss" supervise --project "$P_NOAG" >"$STUB/noag-sup.out" 2>"$STUB/noag-sup.err" &
noag_sup_pid=$!
wait_for_bg "no-agent fallback: fallback journaled" 'grep -q "boss-agent fallback for event" "$P_NOAG/.boss/journal.md" 2>/dev/null' "$noag_sup_pid"
sleep 0.3
noag_state="$(run_boss status --project "$P_NOAG" --json)"
check_eq "no-agent fallback: request still pending" "pending" "$(printf '%s' "$noag_state" | jq -r '.pending_request.status // empty')"
check_eq "no-agent fallback: request id unchanged" "$noag_req" "$(printf '%s' "$noag_state" | jq -r '.pending_request.id // empty')"
check_eq "no-agent fallback: journaled once" "1" "$(grep -c 'boss-agent fallback for event' "$P_NOAG/.boss/journal.md" || true)"
check_eq "no-agent fallback: no agent prompt" "$noag_prompts_before" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"
check_eq "no-agent fallback: request event visible" "true" \
  "$(run_boss events --project "$P_NOAG" --json --tail 50 | jq '[.events[] | select(.type == "request-created")] | length > 0')"
check_eq "no-agent fallback: wakeup recorded unavailable" "true" \
  "$(jq -r '[.agent_policy.wakeups[]? | select(.status == "disabled" or .status == "unavailable")] | length > 0' "$P_NOAG/.boss/state.json")"
run_boss stop --project "$P_NOAG" --json >/dev/null
wait_bounded "$noag_sup_pid" 10 >/dev/null || true

# Docs distinguish the chat skill from the configured runtime boss-agent policy.
skill_agent="$(cat "$ROOT/boss/SKILL.md")"
readme_agent="$(cat "$ROOT/README.md")"
check_contains "agent docs: skill waits for operator" "waits for the operator" "$skill_agent"
check_contains "agent docs: skill source boss-agent" "source \`boss-agent\`" "$skill_agent"
check_contains "agent docs: skill events" "boss events" "$skill_agent"
check_contains "agent docs: skill agent table" "[agent]" "$skill_agent"
check_contains "agent docs: README agent table" "[agent]" "$readme_agent"
check_contains "agent docs: README heartbeat" "turn-heartbeat" "$readme_agent"
check_contains "agent docs: README notifier" "notify_command" "$readme_agent"
check_contains "agent docs: README events command" "boss events [--tail <n>]" "$readme_agent"
check_contains "agent docs: README boss-agent policy" "boss-agent policy" "$readme_agent"
check_contains "agent docs: wrapper events" "boss events" "$(cat "$ROOT/commands/opencode/boss-events.md")"
check_contains "agent docs: claude wrapper events" "boss events" "$(cat "$ROOT/commands/claude/boss/events.md")"
check_contains "agent docs: installer includes agent module" "boss-agent.sh" "$(cat "$ROOT/install.sh")"

finish_case
