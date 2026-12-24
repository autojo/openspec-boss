#!/usr/bin/env bash
# Regression case: opencode-history
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 36b. Paginated OpenCode message history, terminal-session fallback and
# live settle diagnostics.
OC_PAGED_SCRIPT="$TMP/oc-paged-api.py"
OC_HOOK_SCRIPT="$TMP/oc-settle-hook.py"
cat >"$OC_PAGED_SCRIPT" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time
from urllib.parse import urlparse, parse_qs

raw_path = sys.argv[1] if len(sys.argv) > 1 else ""
parsed = urlparse(raw_path)
path = parsed.path
query = parse_qs(parsed.query)
if path.endswith("/message"):
    log_path = os.environ.get("OC_PAGED_QUERY_LOG", "")
    if log_path:
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(raw_path + "\n")
    limit = int((query.get("limit") or ["50"])[0])
    if limit > 200:
        sys.stderr.write("limit must not exceed 200\n")
        sys.exit(1)
    cursor = (query.get("cursor") or [""])[0]
    if cursor and cursor == os.environ.get("OC_PAGED_FAIL_CURSOR", ""):
        sys.exit(1)
    if os.environ.get("OC_PAGED_FAIL_MESSAGE", "0") == "1":
        sys.exit(1)
    with open(os.environ["OC_PAGED_MESSAGES_FILE"], "r", encoding="utf-8") as fh:
        messages = json.load(fh)
    page_size = int(os.environ.get("OC_PAGED_PAGE_SIZE", str(limit)) or str(limit))
    if page_size > limit:
        page_size = limit
    if page_size <= 0:
        page_size = limit
    newest_first = list(reversed(messages))
    try:
        start = int(cursor) if cursor else 0
    except ValueError:
        start = 0
    page = newest_first[start:start + page_size]
    cursor_obj = {}
    if start > 0:
        cursor_obj["previous"] = str(max(0, start - page_size))
    if start + page_size < len(newest_first):
        cursor_obj["next"] = str(start + page_size)
    print(json.dumps({"data": page, "cursor": cursor_obj}))
    sys.exit(0)
detail_file = os.environ.get("OC_PAGED_DETAIL_FILE", "")
if detail_file and os.path.exists(detail_file):
    with open(detail_file, "r", encoding="utf-8") as fh:
        sys.stdout.write(fh.read())
    sys.exit(0)
sid = path.rstrip("/").rsplit("/", 1)[-1] if path else ""
now = int(os.environ.get("OC_PAGED_DETAIL_NOW_MS", str(int(time.time() * 1000))))
busy = now - int(os.environ.get("OC_PAGED_BUSY_OFFSET_MS", "1000"))
idle = now - int(os.environ.get("OC_PAGED_IDLE_OFFSET_MS", "0"))
detail = {"id": sid, "model": {"id": "deepseek-flash", "providerID": "deepseek", "variant": "max"}, "time": {"busy": busy, "idle": idle}}
outcome = os.environ.get("OC_PAGED_OUTCOME", "succeeded")
if outcome:
    detail["outcome"] = outcome
print(json.dumps({"data": detail}))
PY
cat >"$OC_HOOK_SCRIPT" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time

text = sys.argv[1] if len(sys.argv) > 1 else ""
now = int(time.time() * 1000)
marker = "Delivery tag (ignore): "
nonce = ""
if marker in text:
    nonce = text.split(marker, 1)[1].splitlines()[0].strip()
mode = os.environ.get("OC_HOOK_MODE", "tag")
total = int(os.environ.get("OC_HOOK_TOTAL", "2"))
sid = os.environ.get("OC_HOOK_SESSION_ID") or os.environ.get("OPENCODE_STUB_SESSION_ID", "")
msgs = []
if mode in ("tag", "no-tag"):
    if mode == "tag":
        msgs.append({"id": "u1", "type": "user", "time": {"created": now}, "text": "prompt " + nonce})
        start_i = 1
    else:
        start_i = 0
    for i in range(start_i, total - 1):
        msgs.append({"id": "a%d" % i, "type": "assistant", "time": {"created": now + 1 + i}, "text": "work"})
    msgs.append({"id": "i1", "type": "idle", "time": {"created": now + 1000}, "outcome": "succeeded"})
elif mode == "cap":
    for i in range(total):
        msgs.append({"id": "a%d" % i, "type": "assistant", "time": {"created": now + 1 + i}, "text": "work"})
messages_file = os.environ.get("OC_HOOK_MESSAGES_FILE", "")
if messages_file:
    with open(messages_file, "w", encoding="utf-8") as fh:
        json.dump(msgs, fh)
detail_file = os.environ.get("OC_HOOK_DETAIL_FILE", "")
if detail_file:
    idle_offset = int(os.environ.get("OC_HOOK_IDLE_OFFSET_MS", "0"))
    busy_offset = int(os.environ.get("OC_HOOK_BUSY_OFFSET_MS", "1000"))
    outcome = os.environ.get("OC_HOOK_OUTCOME", "succeeded")
    detail = {"id": sid, "model": {"id": "deepseek-flash", "providerID": "deepseek", "variant": "max"}, "time": {"busy": now - busy_offset, "idle": now - idle_offset}}
    if outcome:
        detail["outcome"] = outcome
    with open(detail_file, "w", encoding="utf-8") as fh:
        json.dump({"data": detail}, fh)
active_file = os.environ.get("OC_HOOK_ACTIVE_FILE", "")
if active_file:
    content = os.environ.get("OC_HOOK_ACTIVE_CONTENT")
    if content is None:
        content = json.dumps({"data": {sid: {"type": "running"}}})
    with open(active_file, "w", encoding="utf-8") as fh:
        fh.write(content)
jobs_file = os.environ.get("OC_HOOK_JOBS_FILE", "")
if jobs_file:
    content = os.environ.get("OC_HOOK_JOBS_CONTENT", '{"data":[{"id":"job-1","status":"running"}]}')
    with open(jobs_file, "w", encoding="utf-8") as fh:
        fh.write(content)
PY
chmod +x "$OC_PAGED_SCRIPT" "$OC_HOOK_SCRIPT"


new_stub_state opencode-paged-history
python3 - "$STUB/messages-78.json" 78 1000 <<'PY'
import json, sys
path, total, start = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
msgs = [{"id": "u1", "type": "user", "time": {"created": start}, "text": "prompt tag-78"}]
for i in range(1, total - 1):
    msgs.append({"id": "a%d" % i, "type": "assistant", "time": {"created": start + i}, "text": "work"})
msgs.append({"id": "i1", "type": "idle", "time": {"created": start + total + 100}, "outcome": "succeeded"})
json.dump(msgs, open(path, "w"))
PY
python3 - "$STUB/messages-250.json" 250 1000 <<'PY'
import json, sys
path, total, start = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
msgs = [{"id": "u1", "type": "user", "time": {"created": start}, "text": "prompt tag-250"}]
for i in range(1, total - 1):
    msgs.append({"id": "a%d" % i, "type": "assistant", "time": {"created": start + i}, "text": "work"})
msgs.append({"id": "i1", "type": "idle", "time": {"created": start + total + 100}, "outcome": "succeeded"})
json.dump(msgs, open(path, "w"))
PY
python3 - "$STUB/messages-cap.json" 30 1000 <<'PY'
import json, sys
path, total, start = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
msgs = [{"id": "a%d" % i, "type": "assistant", "time": {"created": start + i}, "text": "work"} for i in range(total)]
json.dump(msgs, open(path, "w"))
PY
python3 - "$STUB/messages-notime.json" <<'PY'
import json, sys
msgs = [
    {"id": "u1", "type": "user", "time": {"created": 5000}, "text": "prompt tag-current"},
    {"id": "i1", "type": "idle", "time": {"created": 7000}, "outcome": "succeeded"},
    {"id": "a1", "type": "assistant", "text": "work"},
    {"id": "a2", "type": "assistant", "time": {"created": 9000}, "text": "work"},
]
json.dump(msgs, open(sys.argv[1], "w"))
PY
ev78="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_API_SCRIPT_PATHS=1 \
  OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages-78.json" OC_PAGED_PAGE_SIZE=50 \
  OC_PAGED_QUERY_LOG="$STUB/query-78.log" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_turn_evidence_json ses-h 1000 tag-78' _ "$ROOT")"
check_eq "opencode history 78: delivered" "true" "$(printf '%s' "$ev78" | jq -r '.delivered')"
check_eq "opencode history 78: delivered by tag" "tag" "$(printf '%s' "$ev78" | jq -r '.delivered_by')"
check_eq "opencode history 78: idle marker after delivery" "succeeded" "$(printf '%s' "$ev78" | jq -r '.idle_outcome')"
check_eq "opencode history 78: message count" "78" "$(printf '%s' "$ev78" | jq -r '.message_count')"
check_eq "opencode history 78: pages read" "2" "$(printf '%s' "$ev78" | jq -r '.pages_read')"
check_eq "opencode history 78: not capped" "false" "$(printf '%s' "$ev78" | jq -r '.history_capped')"
check_contains "opencode history 78: requested limit 200" "limit=200" "$(cat "$STUB/query-78.log")"
check_contains "opencode history 78: requested newest first" "order=desc" "$(cat "$STUB/query-78.log")"
check_eq "opencode history 78: followed cursor" "1" "$(grep -c 'cursor=' "$STUB/query-78.log" || true)"
ev250="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_API_SCRIPT_PATHS=1 \
  OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages-250.json" OC_PAGED_PAGE_SIZE=200 \
  OC_PAGED_QUERY_LOG="$STUB/query-250.log" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_turn_evidence_json ses-h 1000 tag-250' _ "$ROOT")"
check_eq "opencode history 250: delivered" "true" "$(printf '%s' "$ev250" | jq -r '.delivered')"
check_eq "opencode history 250: idle marker" "i1" "$(printf '%s' "$ev250" | jq -r '.idle_id')"
check_eq "opencode history 250: idle outcome" "succeeded" "$(printf '%s' "$ev250" | jq -r '.idle_outcome')"
check_eq "opencode history 250: message count" "250" "$(printf '%s' "$ev250" | jq -r '.message_count')"
check_eq "opencode history 250: pages read" "2" "$(printf '%s' "$ev250" | jq -r '.pages_read')"
check_eq "opencode history 250: not capped" "false" "$(printf '%s' "$ev250" | jq -r '.history_capped')"
check_eq "opencode history 250: followed cursor" "1" "$(grep -c 'cursor=' "$STUB/query-250.log" || true)"
fail_msg_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_API_SCRIPT_PATHS=1 \
  OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages-78.json" OC_PAGED_PAGE_SIZE=50 OC_PAGED_FAIL_CURSOR=50 \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_messages_json ses-h >/dev/null; printf "%s" "$?"' _ "$ROOT")"
check_eq "opencode history: page failure returns unreadable" "1" "$fail_msg_rc"
fail_ev_rc="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_API_SCRIPT_PATHS=1 \
  OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages-78.json" OC_PAGED_PAGE_SIZE=50 OC_PAGED_FAIL_CURSOR=50 \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_turn_evidence_json ses-h 1000 tag-78 >/dev/null; printf "%s" "$?"' _ "$ROOT")"
check_eq "opencode history: evidence page failure fails closed" "1" "$fail_ev_rc"
cap_out="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_API_SCRIPT_PATHS=1 \
  OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages-cap.json" OC_PAGED_PAGE_SIZE=10 \
  OC_PAGED_QUERY_LOG="$STUB/query-cap.log" BOSS_OPENCODE_MESSAGES_MAX_PAGES=2 \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_turn_evidence_json ses-h 1 missing' _ "$ROOT")"
check_eq "opencode history cap: not delivered" "false" "$(printf '%s' "$cap_out" | jq -r '.delivered')"
check_eq "opencode history cap: message count" "20" "$(printf '%s' "$cap_out" | jq -r '.message_count')"
check_eq "opencode history cap: pages read" "2" "$(printf '%s' "$cap_out" | jq -r '.pages_read')"
check_eq "opencode history cap: capped reported" "true" "$(printf '%s' "$cap_out" | jq -r '.history_capped')"
check_eq "opencode history cap: page walk bounded" "2" "$(wc -l <"$STUB/query-cap.log" | tr -d ' ')"
notime_out="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_API_SCRIPT_PATHS=1 \
  OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages-notime.json" OC_PAGED_PAGE_SIZE=2 \
  OC_PAGED_QUERY_LOG="$STUB/query-notime.log" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_turn_evidence_json ses-h 5000 tag-current' _ "$ROOT")"
check_eq "opencode history no-timestamp: delivered" "true" "$(printf '%s' "$notime_out" | jq -r '.delivered')"
check_eq "opencode history no-timestamp: idle marker" "succeeded" "$(printf '%s' "$notime_out" | jq -r '.idle_outcome')"
check_eq "opencode history no-timestamp: message count" "4" "$(printf '%s' "$notime_out" | jq -r '.message_count')"
check_eq "opencode history no-timestamp: pages read" "2" "$(printf '%s' "$notime_out" | jq -r '.pages_read')"
check_eq "opencode history no-timestamp: not capped" "false" "$(printf '%s' "$notime_out" | jq -r '.history_capped')"
check_eq "opencode history no-timestamp: followed cursor" "1" "$(grep -c 'cursor=' "$STUB/query-notime.log" || true)"
short_out="$(env PATH="$BIN:$PATH" HOME="$HOMEDIR" \
  OPENCODE_STUB_MESSAGES_JSON='[{"id":"u1","type":"user","time":{"created":1000},"text":"tag-short"},{"id":"i1","type":"idle","time":{"created":2000},"outcome":"succeeded"}]' \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; opencode_session_turn_evidence_json ses-short 1000 tag-short' _ "$ROOT")"
check_eq "opencode history short: delivered" "true" "$(printf '%s' "$short_out" | jq -r '.delivered')"
check_eq "opencode history short: message count" "2" "$(printf '%s' "$short_out" | jq -r '.message_count')"
check_eq "opencode history short: one page" "1" "$(printf '%s' "$short_out" | jq -r '.pages_read')"
check_eq "opencode history short: not capped" "false" "$(printf '%s' "$short_out" | jq -r '.history_capped')"

# Long sessions (78 and 250 messages, prompt older than the newest page) settle
# through paginated delivery evidence instead of waiting for a timeout.
new_stub_state opencode-paged-78
P_OC_H78="$TMP/proj-opencode-paged-78"
oc_paged_project "$P_OC_H78" "oc-h78"
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=tag OC_HOOK_TOTAL=78 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/detail.json" OC_HOOK_SESSION_ID=ses-h78 \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OC_PAGED_PAGE_SIZE=50 OC_PAGED_QUERY_LOG="$STUB/query.log" \
  OPENCODE_STUB_SESSION_ID=ses-h78 OPENCODE_STUB_SESSION_MARKER="$STUB/h78-started" \
  HERDR_STUB_START_MARKER="$STUB/h78-started" \
  BOSS_WORKERS_STANDSTILL_MS=10000 \
  run_boss run --project "$P_OC_H78" --once --json)"
check_eq "opencode paged 78: settles" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode paged 78: test gate ran" "true" "$(grep -q 'test gate for oc-h78' "$P_OC_H78/.boss/journal.md" && echo true || echo false)"
check_eq "opencode paged 78: diagnostic cleared" "null" "$(jq -r '.settle_diagnostic // "null"' "$P_OC_H78/.boss/state.json")"
check_contains "opencode paged 78: journal records evidence path" "OpenCode worker settle evidence: reason=delivered" "$(cat "$P_OC_H78/.boss/journal.md")"
check_contains "opencode paged 78: journal records delivered_by" "delivered_by=tag" "$(cat "$P_OC_H78/.boss/journal.md")"
check_contains "opencode paged 78: journal records history counts" "messages=78 pages=2 history_capped=false" "$(cat "$P_OC_H78/.boss/journal.md")"
new_stub_state opencode-paged-250
P_OC_H250="$TMP/proj-opencode-paged-250"
oc_paged_project "$P_OC_H250" "oc-h250"
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=tag OC_HOOK_TOTAL=250 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/detail.json" OC_HOOK_SESSION_ID=ses-h250 \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OC_PAGED_PAGE_SIZE=200 OC_PAGED_QUERY_LOG="$STUB/query.log" \
  OPENCODE_STUB_SESSION_ID=ses-h250 OPENCODE_STUB_SESSION_MARKER="$STUB/h250-started" \
  HERDR_STUB_START_MARKER="$STUB/h250-started" \
  BOSS_WORKERS_STANDSTILL_MS=10000 \
  run_boss run --project "$P_OC_H250" --once --json)"
check_eq "opencode paged 250: settles" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode paged 250: test gate ran" "true" "$(grep -q 'test gate for oc-h250' "$P_OC_H250/.boss/journal.md" && echo true || echo false)"
check_eq "opencode paged 250: diagnostic cleared" "null" "$(jq -r '.settle_diagnostic // "null"' "$P_OC_H250/.boss/state.json")"
check_contains "opencode paged 250: journal records history counts" "messages=250 pages=2 history_capped=false" "$(cat "$P_OC_H250/.boss/journal.md")"
check_eq "opencode paged 250: followed cursor" "true" "$(grep -q 'cursor=200' "$STUB/query.log" && echo true || echo false)"

# Terminal-session fallback: readable history without a delivered prompt, but
# session detail says succeeded/idle after prompt start, inactive and jobs=0.
new_stub_state opencode-terminal-fallback
P_OC_FB="$TMP/proj-opencode-terminal-fallback"
oc_paged_project "$P_OC_FB" "oc-fallback"
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=no-tag OC_HOOK_TOTAL=60 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/detail.json" OC_HOOK_SESSION_ID=ses-fb \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OC_PAGED_PAGE_SIZE=200 OC_PAGED_QUERY_LOG="$STUB/query.log" \
  OPENCODE_STUB_SESSION_ID=ses-fb OPENCODE_STUB_SESSION_MARKER="$STUB/fb-started" \
  HERDR_STUB_START_MARKER="$STUB/fb-started" \
  BOSS_WORKERS_STANDSTILL_MS=10000 \
  run_boss run --project "$P_OC_FB" --once --json)"
check_eq "opencode fallback: settles" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode fallback: test gate ran" "true" "$(grep -q 'test gate for oc-fallback' "$P_OC_FB/.boss/journal.md" && echo true || echo false)"
check_eq "opencode fallback: diagnostic marks settled" "settled_fallback" "$(jq -r '.settle_diagnostic.reason // empty' "$P_OC_FB/.boss/state.json")"
check_eq "opencode fallback: diagnostic delivered false" "false" "$(jq -r '.settle_diagnostic.delivered' "$P_OC_FB/.boss/state.json")"
check_eq "opencode fallback: diagnostic evidence path" "terminal-session" "$(jq -r '.settle_diagnostic.delivered_by' "$P_OC_FB/.boss/state.json")"
check_eq "opencode fallback: diagnostic fallback flag" "true" "$(jq -r '.settle_diagnostic.fallback' "$P_OC_FB/.boss/state.json")"
check_eq "opencode fallback: diagnostic settled flag" "true" "$(jq -r '.settle_diagnostic.settled' "$P_OC_FB/.boss/state.json")"
check_eq "opencode fallback: diagnostic outcome" "succeeded" "$(jq -r '.settle_diagnostic.outcome' "$P_OC_FB/.boss/state.json")"
check_eq "opencode fallback: diagnostic message count" "60" "$(jq -r '.settle_diagnostic.message_count' "$P_OC_FB/.boss/state.json")"
check_contains "opencode fallback: journal records evidence path" "reason=settled_fallback" "$(cat "$P_OC_FB/.boss/journal.md")"
check_contains "opencode fallback: journal records fallback" "delivered_by=terminal-session fallback=true" "$(cat "$P_OC_FB/.boss/journal.md")"

# Busy session, running job, failed outcome and pre-prompt idle stay on the
# existing timeout path.
new_stub_state opencode-fallback-active
P_OC_FBA="$TMP/proj-opencode-fallback-active"
oc_paged_project "$P_OC_FBA" "oc-fb-active"
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=no-tag OC_HOOK_TOTAL=5 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/detail.json" OC_HOOK_SESSION_ID=ses-fba \
  OC_HOOK_ACTIVE_FILE="$STUB/active.json" \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OPENCODE_STUB_ACTIVE_FILE="$STUB/active.json" \
  OPENCODE_STUB_SESSION_ID=ses-fba OPENCODE_STUB_SESSION_MARKER="$STUB/fba-started" \
  HERDR_STUB_START_MARKER="$STUB/fba-started" \
  BOSS_WORKERS_STANDSTILL_MS=2000 \
  run_boss_decide "$P_OC_FBA" inspect run --project "$P_OC_FBA" --once --json)"
check_eq "opencode fallback active: times out" "standstill" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode fallback active: diagnostic standstill" "standstill" "$(jq -r '.settle_diagnostic.reason // empty' "$P_OC_FBA/.boss/state.json")"
check_eq "opencode fallback active: active recorded" "true" "$(jq -r '.settle_diagnostic.active' "$P_OC_FBA/.boss/state.json")"
check_eq "opencode fallback active: no test gate" "0" "$(grep -c 'test gate for oc-fb-active' "$P_OC_FBA/.boss/journal.md" || true)"
new_stub_state opencode-fallback-job
P_OC_FBJ="$TMP/proj-opencode-fallback-job"
oc_paged_project "$P_OC_FBJ" "oc-fb-job"
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=no-tag OC_HOOK_TOTAL=5 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/detail.json" OC_HOOK_SESSION_ID=ses-fbj \
  OC_HOOK_JOBS_FILE="$STUB/jobs.json" \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OPENCODE_STUB_JOBS_FILE="$STUB/jobs.json" \
  OPENCODE_STUB_SESSION_ID=ses-fbj OPENCODE_STUB_SESSION_MARKER="$STUB/fbj-started" \
  HERDR_STUB_START_MARKER="$STUB/fbj-started" \
  BOSS_WORKERS_STANDSTILL_MS=2000 \
  run_boss_decide "$P_OC_FBJ" inspect run --project "$P_OC_FBJ" --once --json)"
check_eq "opencode fallback job: times out" "standstill" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode fallback job: diagnostic jobs" "1" "$(jq -r '.settle_diagnostic.running_jobs' "$P_OC_FBJ/.boss/state.json")"
check_eq "opencode fallback job: no test gate" "0" "$(grep -c 'test gate for oc-fb-job' "$P_OC_FBJ/.boss/journal.md" || true)"
new_stub_state opencode-fallback-preprompt
P_OC_FBP="$TMP/proj-opencode-fallback-preprompt"
oc_paged_project "$P_OC_FBP" "oc-fb-pre"
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=no-tag OC_HOOK_TOTAL=5 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/detail.json" OC_HOOK_SESSION_ID=ses-fbp \
  OC_HOOK_IDLE_OFFSET_MS=3600000 OC_HOOK_BUSY_OFFSET_MS=4000000 \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OPENCODE_STUB_SESSION_ID=ses-fbp OPENCODE_STUB_SESSION_MARKER="$STUB/fbp-started" \
  HERDR_STUB_START_MARKER="$STUB/fbp-started" \
  BOSS_WORKERS_STANDSTILL_MS=2000 \
  run_boss_decide "$P_OC_FBP" inspect run --project "$P_OC_FBP" --once --json)"
check_eq "opencode fallback preprompt: times out" "standstill" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode fallback preprompt: idle before prompt start" "true" "$(jq -r '.settle_diagnostic.idle < .settle_diagnostic.prompt_start_ms' "$P_OC_FBP/.boss/state.json")"
check_eq "opencode fallback preprompt: no test gate" "0" "$(grep -c 'test gate for oc-fb-pre' "$P_OC_FBP/.boss/journal.md" || true)"
# A busy preflight waits for the previous turn to become idle; the previous
# idle timestamp is after the pre-send capture but before the actual send and
# must not settle the new turn through the terminal-session fallback.
new_stub_state opencode-fallback-preflight-idle
P_OC_PFI="$TMP/proj-opencode-fallback-preflight-idle"
oc_paged_project "$P_OC_PFI" "oc-fb-pfi"
printf '{"data":{"ses-pfi":{"type":"running"}}}' >"$STUB/active.json"
(
  sleep 0.7
  printf '{"data":{}}' >"$STUB/active.json"
  flip_now="$(date +%s%3N)"
  printf '{"data":{"id":"ses-pfi","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s},"outcome":"succeeded"}}\n' "$((flip_now - 500))" "$flip_now" >"$STUB/detail.json"
) &
pfi_flip=$!
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=no-tag OC_HOOK_TOTAL=5 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_SESSION_ID=ses-pfi \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OC_PAGED_PAGE_SIZE=200 \
  OPENCODE_STUB_SESSION_ID=ses-pfi OPENCODE_STUB_ACTIVE_FILE="$STUB/active.json" \
  OPENCODE_STUB_SESSION_MARKER="$STUB/pfi-started" HERDR_STUB_START_MARKER="$STUB/pfi-started" \
  BOSS_OPENCODE_PREPROMPT_TIMEOUT_MS=5000 BOSS_WORKERS_STANDSTILL_MS=3000 \
  run_boss_decide "$P_OC_PFI" inspect run --project "$P_OC_PFI" --once --json)"
wait "$pfi_flip" 2>/dev/null || true
check_eq "opencode fallback preflight idle: times out" "standstill" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode fallback preflight idle: idle older than actual send" "true" "$(jq -r '.settle_diagnostic.idle < .settle_diagnostic.prompt_start_ms' "$P_OC_PFI/.boss/state.json")"
check_eq "opencode fallback preflight idle: no test gate" "0" "$(grep -c 'test gate for oc-fb-pfi' "$P_OC_PFI/.boss/journal.md" || true)"
new_stub_state opencode-fallback-failed
P_OC_FBF="$TMP/proj-opencode-fallback-failed"
oc_paged_project "$P_OC_FBF" "oc-fb-failed"
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=no-tag OC_HOOK_TOTAL=5 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/detail.json" OC_HOOK_SESSION_ID=ses-fbf \
  OC_HOOK_OUTCOME=failed \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OPENCODE_STUB_SESSION_ID=ses-fbf OPENCODE_STUB_SESSION_MARKER="$STUB/fbf-started" \
  HERDR_STUB_START_MARKER="$STUB/fbf-started" \
  BOSS_WORKERS_STANDSTILL_MS=2000 \
  run_boss_decide "$P_OC_FBF" inspect run --project "$P_OC_FBF" --once --json)"
check_eq "opencode fallback failed: times out" "standstill" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode fallback failed: outcome recorded" "failed" "$(jq -r '.settle_diagnostic.outcome' "$P_OC_FBF/.boss/state.json")"

# Unreadable active/job evidence keeps the unavailable-evidence path.
new_stub_state opencode-unreadable-active
P_OC_UA="$TMP/proj-opencode-unreadable-active"
oc_paged_project "$P_OC_UA" "oc-unread-active"
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=no-tag OC_HOOK_TOTAL=5 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/detail.json" OC_HOOK_SESSION_ID=ses-ua \
  OC_HOOK_ACTIVE_FILE="$STUB/active-bad.json" OC_HOOK_ACTIVE_CONTENT=not-json \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OPENCODE_STUB_ACTIVE_FILE="$STUB/active-bad.json" \
  OPENCODE_STUB_SESSION_ID=ses-ua OPENCODE_STUB_SESSION_MARKER="$STUB/ua-started" \
  HERDR_STUB_START_MARKER="$STUB/ua-started" \
  BOSS_WORKERS_STANDSTILL_MS=2000 \
  run_boss run --project "$P_OC_UA" --once --json)"
check_eq "opencode unreadable active: pauses unavailable" "worker_settle_unavailable" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode unreadable active: diagnostic reason" "unreadable_active" "$(jq -r '.settle_diagnostic.reason // empty' "$P_OC_UA/.boss/state.json")"
check_contains "opencode unreadable active: journal evidence" "reason=unreadable_active" "$(cat "$P_OC_UA/.boss/journal.md")"
new_stub_state opencode-unreadable-jobs
P_OC_UJ="$TMP/proj-opencode-unreadable-jobs"
oc_paged_project "$P_OC_UJ" "oc-unread-jobs"
out="$(HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=no-tag OC_HOOK_TOTAL=5 OC_HOOK_MESSAGES_FILE="$STUB/messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/detail.json" OC_HOOK_SESSION_ID=ses-uj \
  OC_HOOK_JOBS_FILE="$STUB/jobs-bad.json" OC_HOOK_JOBS_CONTENT=not-json \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/messages.json" OC_PAGED_DETAIL_FILE="$STUB/detail.json" \
  OPENCODE_STUB_JOBS_FILE="$STUB/jobs-bad.json" \
  OPENCODE_STUB_SESSION_ID=ses-uj OPENCODE_STUB_SESSION_MARKER="$STUB/uj-started" \
  HERDR_STUB_START_MARKER="$STUB/uj-started" \
  BOSS_WORKERS_STANDSTILL_MS=2000 \
  run_boss run --project "$P_OC_UJ" --once --json)"
check_eq "opencode unreadable jobs: pauses unavailable" "worker_settle_unavailable" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode unreadable jobs: diagnostic reason" "unreadable_jobs" "$(jq -r '.settle_diagnostic.reason // empty' "$P_OC_UJ/.boss/state.json")"
check_contains "opencode unreadable jobs: journal evidence" "reason=unreadable_jobs" "$(cat "$P_OC_UJ/.boss/journal.md")"

# Live settle diagnostic: persisted and visible in status/journal before the
# timeout, with paginated history cap metadata, then the wait still times out
# because the session is active.
new_stub_state opencode-live-diagnostic
P_OC_LIVE="$TMP/proj-opencode-live-diagnostic"
oc_paged_project "$P_OC_LIVE" "oc-live"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  HERDR_PROMPT_HOOK="$OC_HOOK_SCRIPT" \
  OC_HOOK_MODE=cap OC_HOOK_TOTAL=5 OC_HOOK_MESSAGES_FILE="$STUB/live-messages.json" \
  OC_HOOK_DETAIL_FILE="$STUB/live-detail.json" OC_HOOK_SESSION_ID=ses-live \
  OC_HOOK_ACTIVE_FILE="$STUB/live-active.json" \
  OPENCODE_STUB_API_SCRIPT_PATHS=1 OPENCODE_STUB_API_SCRIPT="$OC_PAGED_SCRIPT" \
  OC_PAGED_MESSAGES_FILE="$STUB/live-messages.json" OC_PAGED_DETAIL_FILE="$STUB/live-detail.json" \
  OC_PAGED_PAGE_SIZE=1 OC_PAGED_QUERY_LOG="$STUB/live-query.log" \
  BOSS_OPENCODE_MESSAGES_MAX_PAGES=2 BOSS_OPENCODE_SETTLE_DIAGNOSTIC_INTERVAL_MS=200 \
  BOSS_WORKERS_STANDSTILL_MS=10000 \
  OPENCODE_STUB_SESSION_ID=ses-live OPENCODE_STUB_ACTIVE_FILE="$STUB/live-active.json" \
  OPENCODE_STUB_SESSION_MARKER="$STUB/live-started" HERDR_STUB_START_MARKER="$STUB/live-started" \
  bash "$ROOT/runtime/bin/boss" run --project "$P_OC_LIVE" --once --json >"$STUB/live.out" 2>"$STUB/live.err" &
live_pid=$!
wait_for_bg "opencode live diagnostic: state shows wait evidence" \
  '[ -f "$P_OC_LIVE/.boss/state.json" ] && jq -e ".phase == \"apply\" and .settle_diagnostic != null and .settle_diagnostic.reason == \"unsettled\" and .settle_diagnostic.settled == false and .settle_diagnostic.delivered == false and .settle_diagnostic.message_count == 2 and .settle_diagnostic.pages_read == 2 and .settle_diagnostic.history_capped == true and .settle_diagnostic.outcome == \"succeeded\" and .settle_diagnostic.active == true and .settle_diagnostic.running_jobs == 0 and (.settle_diagnostic.elapsed_ms // -1) >= 100" "$P_OC_LIVE/.boss/state.json" >/dev/null 2>&1' "$live_pid"
check_eq "opencode live diagnostic: visible before timeout" "true" "$(kill -0 "$live_pid" 2>/dev/null && echo true || echo false)"
live_state="$(cat "$P_OC_LIVE/.boss/state.json")"
check_eq "opencode live diagnostic: state delivered false" "false" "$(printf '%s' "$live_state" | jq -r '.settle_diagnostic.delivered')"
check_eq "opencode live diagnostic: state message count" "2" "$(printf '%s' "$live_state" | jq -r '.settle_diagnostic.message_count')"
check_eq "opencode live diagnostic: state pages" "2" "$(printf '%s' "$live_state" | jq -r '.settle_diagnostic.pages_read')"
check_eq "opencode live diagnostic: state capped" "true" "$(printf '%s' "$live_state" | jq -r '.settle_diagnostic.history_capped')"
check_eq "opencode live diagnostic: state active" "true" "$(printf '%s' "$live_state" | jq -r '.settle_diagnostic.active')"
check_eq "opencode live diagnostic: state jobs" "0" "$(printf '%s' "$live_state" | jq -r '.settle_diagnostic.running_jobs')"
check_eq "opencode live diagnostic: state outcome" "succeeded" "$(printf '%s' "$live_state" | jq -r '.settle_diagnostic.outcome')"
live_status_json="$(run_boss status --project "$P_OC_LIVE" --json)"
check_eq "opencode live diagnostic: status json delivered" "false" "$(printf '%s' "$live_status_json" | jq -r '.settle_diagnostic.delivered')"
check_eq "opencode live diagnostic: status json counts" "2/2/true" "$(printf '%s' "$live_status_json" | jq -r '"\(.settle_diagnostic.message_count)/\(.settle_diagnostic.pages_read)/\(.settle_diagnostic.history_capped)"')"
live_status_text="$(run_boss status --project "$P_OC_LIVE")"
check_contains "opencode live diagnostic: status text reason" "worker settle evidence: reason=unsettled" "$live_status_text"
check_contains "opencode live diagnostic: status text delivered" "delivered=false" "$live_status_text"
check_contains "opencode live diagnostic: status text history" "messages=2 pages=2 history_capped=true" "$live_status_text"
check_contains "opencode live diagnostic: status text outcome" "outcome=succeeded" "$live_status_text"
check_contains "opencode live diagnostic: status text elapsed" "elapsed_ms=" "$live_status_text"
check_not_contains "opencode live diagnostic: no journal line per update" "OpenCode worker settle evidence: reason=unsettled" "$(cat "$P_OC_LIVE/.boss/journal.md")"
check_not_contains "opencode live diagnostic: journal has no live counts" "history_capped=true" "$(cat "$P_OC_LIVE/.boss/journal.md")"
answer_standstill "$P_OC_LIVE" inspect "$live_pid" || true
wait_bounded "$live_pid" 20 || true
live_out="$(cat "$STUB/live.out")"
check_eq "opencode live diagnostic: active session eventually reaches a standstill" "standstill" "$(printf '%s' "$live_out" | jq -r '.outcome')"

# 36. Complete prewritten change artifacts skip the exploration planner.
new_stub_state skip-explore
P_SKIP="$TMP/proj-skip-explore"
make_project "$P_SKIP"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_SKIP/boss.toml"
seed_change "$P_SKIP" "prewritten"
printf -- '- [ ] prewritten — pending\n' >"$P_SKIP/openspec/queue.md"
out="$(run_boss run --project "$P_SKIP" --once --json)"
check_eq "skip explore: complete change finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "skip explore: complete change archived" "prewritten" "$(printf '%s' "$out" | jq -r '.archived[0].change')"
check_contains "skip explore: journal skip line" "exploration skipped for prewritten: change artifacts already present" "$(cat "$P_SKIP/.boss/journal.md")"
check_not_contains "skip explore: no exploration started" "exploration started for prewritten" "$(cat "$P_SKIP/.boss/journal.md")"
check_eq "skip explore: no plan worker prompt" "0" "$(grep -c '^agent prompt .*plan-prewritten' "$HERDR_STUB_LOG" || true)"
check_eq "skip explore: apply worker prompted" "1" "$(grep -c '^apply$' "$HERDR_STUB_LOG" || true)"
check_eq "skip explore: no plan tab started" "0" "$(grep -c 'agent start plan-prewritten' "$HERDR_AGENT_START_LOG" || true)"
check_eq "skip explore: final result archived" "archived" "$(jq -r '.last_result.status // empty' "$P_SKIP/.boss/state.json")"
check_eq "skip explore: queue marks done" "done" "$(run_boss queue --project "$P_SKIP" --json | jq -r '.queue[] | select(.change=="prewritten") | .status')"

new_stub_state skip-explore-incomplete
P_SKIP_INC="$TMP/proj-skip-explore-incomplete"
make_project "$P_SKIP_INC"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_SKIP_INC/boss.toml"
mkdir -p "$P_SKIP_INC/openspec/changes/partial/specs/core"
printf '# Proposal partial\n' >"$P_SKIP_INC/openspec/changes/partial/proposal.md"
printf '# Spec\n' >"$P_SKIP_INC/openspec/changes/partial/specs/core/spec.md"
printf -- '- [ ] 1.1 Do it\n' >"$P_SKIP_INC/openspec/changes/partial/tasks.md"
# A change that the boss derived itself (the operator's incomplete drafts are held back).
printf -- '- [ ] partial — pending {derived: the rest of the partial change}\n' >"$P_SKIP_INC/openspec/queue.md"
out="$(HERDR_NO_DESIGN=1 run_boss run --project "$P_SKIP_INC" --once --json)"
check_eq "skip explore: incomplete change still pauses" "artifacts_missing" "$(printf '%s' "$out" | jq -r '.outcome')"
check_contains "skip explore: incomplete runs planner" "exploration started for partial" "$(cat "$P_SKIP_INC/.boss/journal.md")"
check_not_contains "skip explore: incomplete no skip journal" "exploration skipped for partial" "$(cat "$P_SKIP_INC/.boss/journal.md")"
# Planning has two turns: the explore prompt and the propose prompt.
check_eq "skip explore: incomplete plan prompts sent" "2" "$(grep -c '^agent prompt .*plan-partial' "$HERDR_STUB_LOG" || true)"
check_eq "skip explore: incomplete phase stays explore" "explore" "$(printf '%s' "$out" | jq -r '.phase')"

# Resumed artifacts_missing request skips exploration once artifacts are present.
new_stub_state skip-explore-resume
P_SKIP_RESUME="$TMP/proj-skip-explore-resume"
make_project "$P_SKIP_RESUME"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_SKIP_RESUME/boss.toml"
printf -- '- [ ] resumed-pre — pending\n' >"$P_SKIP_RESUME/openspec/queue.md"
out="$(HERDR_NO_DESIGN=1 run_boss run --project "$P_SKIP_RESUME" --once --json)"
resume_req_id="$(jq -r '.pending_request.id // empty' "$P_SKIP_RESUME/.boss/state.json")"
check_eq "skip explore resume: initial artifacts_missing" "artifacts_missing" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "skip explore resume: initial planner ran (explore and propose)" "2" "$(grep -c '^agent prompt .*plan-resumed-pre' "$HERDR_STUB_LOG" || true)"
printf '# Design late\n' >"$P_SKIP_RESUME/openspec/changes/resumed-pre/design.md"
run_boss answer "$resume_req_id" retry --project "$P_SKIP_RESUME" --json >/dev/null
out="$(run_boss resume --project "$P_SKIP_RESUME" --once --json)"
check_eq "skip explore resume: finishes after retry" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_contains "skip explore resume: journal skip line" "exploration skipped for resumed-pre: change artifacts already present" "$(cat "$P_SKIP_RESUME/.boss/journal.md")"
check_eq "skip explore resume: planner not prompted again" "2" "$(grep -c '^agent prompt .*plan-resumed-pre' "$HERDR_STUB_LOG" || true)"
check_contains "skip explore resume: planner start recorded once" "exploration started for resumed-pre" "$(cat "$P_SKIP_RESUME/.boss/journal.md")"
check_eq "skip explore resume: request cleared" "null" "$(jq -r '.pending_request // "null"' "$P_SKIP_RESUME/.boss/state.json")"
check_eq "skip explore resume: apply ran" "1" "$(grep -c '^apply$' "$HERDR_STUB_LOG" || true)"

# Complete artifacts skip a blocked plan-runner quota; incomplete changes still wait.
new_stub_state skip-explore-quota
P_QSKIP="$TMP/proj-skip-explore-quota"
make_project "$P_QSKIP" $'[quota]\npoll_s = 1' $'[roles]\nplan = "codex"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QSKIP/boss.toml"
seed_change "$P_QSKIP" "qskip-pre"
printf -- '- [ ] qskip-pre — pending\n' >"$P_QSKIP/openspec/queue.md"
write_codex_quota_file "$STUB/qskip-codex/2026/12/21/rollout.jsonl" 95 20 "$((QNOW + 5000))" "$((QNOW + 7200))" "$QOBS"
out="$(BOSS_CODEX_SESSIONS_DIR="$STUB/qskip-codex" BOSS_QUOTA_NOW="$QNOW" run_boss run --project "$P_QSKIP" --once --json)"
check_eq "skip explore quota: complete change finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_contains "skip explore quota: journal skip line" "exploration skipped for qskip-pre: change artifacts already present" "$(cat "$P_QSKIP/.boss/journal.md")"
check_not_contains "skip explore quota: no planner run" "exploration started for qskip-pre" "$(cat "$P_QSKIP/.boss/journal.md")"
check_not_contains "skip explore quota: no quota pause" "quota pause waiting_quota" "$(cat "$P_QSKIP/.boss/journal.md")"
check_eq "skip explore quota: no plan worker prompt" "0" "$(grep -c '^agent prompt .*plan-qskip-pre' "$HERDR_STUB_LOG" || true)"
check_eq "skip explore quota: apply worker prompted" "1" "$(grep -c '^apply$' "$HERDR_STUB_LOG" || true)"

new_stub_state skip-explore-quota-incomplete
P_QBLOCK="$TMP/proj-skip-explore-quota-incomplete"
make_project "$P_QBLOCK" $'[quota]\npoll_s = 1' $'[roles]\nplan = "codex"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QBLOCK/boss.toml"
printf -- '- [ ] qblock-pre — pending\n' >"$P_QBLOCK/openspec/queue.md"
write_codex_quota_file "$STUB/qblock-codex/2026/12/21/rollout.jsonl" 95 20 "$((QNOW + 5000))" "$((QNOW + 7200))" "$QOBS"
BOSS_CODEX_SESSIONS_DIR="$STUB/qblock-codex" BOSS_QUOTA_NOW="$QNOW" \
  run_boss run --project "$P_QBLOCK" --once --json >"$STUB/qblock.out" 2>"$STUB/qblock.err" &
qblock_pid=$!
wait_for_bg "skip explore quota: incomplete waits on plan quota" '[ -f "$P_QBLOCK/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_QBLOCK/.boss/state.json")" = "waiting_quota" ]' "$qblock_pid"
qblock_state="$(cat "$P_QBLOCK/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "skip explore quota incomplete: provider codex" "codex" "$(printf '%s' "$qblock_state" | jq -r '.quota_wait.provider // empty')"
check_eq "skip explore quota incomplete: wait phase explore" "explore" "$(printf '%s' "$qblock_state" | jq -r '.quota_wait.phase // empty')"
check_contains "skip explore quota incomplete: quota pause journal" "quota pause waiting_quota (pre_start)" "$(cat "$P_QBLOCK/.boss/journal.md")"
check_not_contains "skip explore quota incomplete: no planner run" "exploration started for qblock-pre" "$(cat "$P_QBLOCK/.boss/journal.md")"
check_eq "skip explore quota incomplete: no plan prompt" "0" "$(grep -c '^agent prompt .*plan-qblock-pre' "$HERDR_STUB_LOG" || true)"
run_boss stop --project "$P_QBLOCK" --json >/dev/null
wait_bounded "$qblock_pid" 10 >/dev/null || true

finish_case
