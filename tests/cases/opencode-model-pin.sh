#!/usr/bin/env bash
# Regression case: opencode-model-pin
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 39. OpenCode v2 model verification, model pin before prompts and drift
# evidence.
model_v2_confirm() {
  local api_file="$1" messages_file="${2:-}"
  if [ -n "$messages_file" ]; then
    env PATH="$BIN:$PATH" HOME="$HOMEDIR" \
      OPENCODE_STUB_API_FILE="$api_file" OPENCODE_STUB_MESSAGES_FILE="$messages_file" \
      python3 "$ROOT/runtime/lib/boss_model.py" native-confirm \
      --runner-json '{"kind":"opencode","model":"deepseek/deepseek-flash","effort":"max"}' \
      --state - --session-id ses-v2
  else
    env PATH="$BIN:$PATH" HOME="$HOMEDIR" OPENCODE_STUB_API_FILE="$api_file" \
      python3 "$ROOT/runtime/lib/boss_model.py" native-confirm \
      --runner-json '{"kind":"opencode","model":"deepseek/deepseek-flash","effort":"max"}' \
      --state - --session-id ses-v2
  fi
}

new_stub_state model-v2-adapter
printf '%s' '{"data":{"id":"ses-v2","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"cost":0.01,"time":{"created":1,"updated":2}}}' >"$STUB/v2-ok.json"
out="$(model_v2_confirm "$STUB/v2-ok.json")"
check_eq "model v2: confirmed status" "confirmed" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "model v2: canonical model" "deepseek/deepseek-flash" "$(printf '%s' "$out" | jq -r '.model')"
check_eq "model v2: confirmed effort" "max" "$(printf '%s' "$out" | jq -r '.effort')"
check_eq "model v2: effort status confirmed" "confirmed" "$(printf '%s' "$out" | jq -r '.effort_status')"
printf '%s' '{"data":{"id":"ses-v2","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"default"},"time":{"created":1,"updated":2}}}' >"$STUB/v2-default.json"
printf '%s' '{"data":[{"id":"ms1","type":"model-switched","time":{"created":10},"model":{"id":"deepseek-flash","providerID":"deepseek","variant":"default"}},{"id":"a1","type":"assistant","time":{"created":11},"model":{"id":"deepseek-flash","providerID":"deepseek","variant":"default"}}],"cursor":{}}' >"$STUB/v2-default-messages.json"
out="$(model_v2_confirm "$STUB/v2-default.json" "$STUB/v2-default-messages.json")"
check_eq "model v2 default: mismatch status" "mismatch" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "model v2 default: actual effort" "default" "$(printf '%s' "$out" | jq -r '.effort')"
check_eq "model v2 default: effort status mismatch" "mismatch" "$(printf '%s' "$out" | jq -r '.effort_status')"
check_eq "model v2 default: model still canonical" "deepseek/deepseek-flash" "$(printf '%s' "$out" | jq -r '.model')"
check_eq "model v2 default: model-switched evidence present" "1|deepseek/deepseek-flash|default" \
  "$(printf '%s' "$out" | jq -r '"\((.model_switched // []) | length)|\(.model_switched[0].model // "")|\(.model_switched[0].effort // "")"')"
check_eq "model v2 default: never confirmed" "false" "$(printf '%s' "$out" | jq -r 'if .status == "confirmed" then "true" else "false" end')"
printf '%s' '{"data":{"id":"ses-v2","model":{"id":"other-model","providerID":"deepseek","variant":"max"},"time":{"created":1,"updated":2}}}' >"$STUB/v2-model-mismatch.json"
out="$(model_v2_confirm "$STUB/v2-model-mismatch.json")"
check_eq "model v2 model mismatch: status" "mismatch" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "model v2 model mismatch: canonical actual" "deepseek/other-model" "$(printf '%s' "$out" | jq -r '.model')"
check_eq "model v2 model mismatch: effort independent confirmed" "confirmed" "$(printf '%s' "$out" | jq -r '.effort_status')"
check_eq "model v2 model mismatch: actual effort max" "max" "$(printf '%s' "$out" | jq -r '.effort')"
printf '%s' '{"model":{"id":"deepseek/deepseek-flash"},"variant":"max"}' >"$STUB/flat-ok.json"
out="$(model_v2_confirm "$STUB/flat-ok.json")"
check_eq "model flat: confirmed status" "confirmed" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "model flat: canonical model" "deepseek/deepseek-flash" "$(printf '%s' "$out" | jq -r '.model')"
check_eq "model flat: effort max" "max" "$(printf '%s' "$out" | jq -r '.effort')"
printf '%s' '{"data":{"id":"ses-v2","model":{"id":"deepseek-flash","providerID":"deepseek"},"time":{"created":1,"updated":2}}}' >"$STUB/v2-novariant.json"
printf '%s' '{"data":[{"id":"a1","type":"assistant","time":{"created":11},"model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"}}],"cursor":{}}' >"$STUB/v2-assistant-max.json"
out="$(model_v2_confirm "$STUB/v2-novariant.json" "$STUB/v2-assistant-max.json")"
check_eq "model v2 assistant fallback: confirmed status" "confirmed" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "model v2 assistant fallback: effort max" "max" "$(printf '%s' "$out" | jq -r '.effort')"
check_eq "model v2 assistant fallback: effort confirmed" "confirmed" "$(printf '%s' "$out" | jq -r '.effort_status')"
printf '%s' '{"data":{"id":"ses-v2"}}' >"$STUB/v2-missing.json"
printf '%s' '{"data":[],"cursor":{}}' >"$STUB/v2-empty-messages.json"
out="$(model_v2_confirm "$STUB/v2-missing.json" "$STUB/v2-empty-messages.json")"
check_eq "model v2 missing: unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "model v2 missing: confirmed model null" "true" "$(printf '%s' "$out" | jq -r '.model == null')"
check_eq "model v2 missing: effort unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.effort_status')"
out="$(model_v2_confirm "$STUB/no-opencode-v2.json")"
check_eq "model v2 missing record: unverifiable" "unverifiable" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "model v2 missing record: not confirmed" "false" "$(printf '%s' "$out" | jq -r 'if .status == "confirmed" then "true" else "false" end')"

PIN_HOOK="$TMP/opencode-pin-hook.py"
cat >"$PIN_HOOK" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time

text = sys.argv[1] if len(sys.argv) > 1 else ""
if "Independently review" in text:
    kind = "review"
elif "test gate for change" in text:
    kind = "test-fix"
elif "reported findings" in text:
    kind = "review-fix"
elif "OpenSpec apply workflow" in text:
    kind = "apply"
elif "Explore the change" in text:
    kind = "explore"
else:
    kind = "other"
state_path = os.environ.get("PIN_HOOK_SESSION_STATE", "")
messages_path = os.environ.get("PIN_HOOK_MESSAGES", "")
log_path = os.environ.get("PIN_HOOK_LOG", "")
active_marker_path = os.environ.get("PIN_HOOK_ACTIVE_MARKER", "")
variant = ""
provider = "deepseek"
model_id = "deepseek-flash"
if state_path and os.path.exists(state_path):
    with open(state_path, "r", encoding="utf-8") as fh:
        root = json.load(fh)
    data = root.get("data") if isinstance(root.get("data"), dict) else root
    model = data.get("model") if isinstance(data, dict) and isinstance(data.get("model"), dict) else {}
    provider = model.get("providerID") or provider
    model_id = model.get("id") or model_id
    variant = model.get("variant") or variant
if log_path:
    marker_suffix = ""
    if active_marker_path:
        marker_suffix = " active_marker=" + ("present" if os.path.exists(active_marker_path) else "absent")
    with open(log_path, "a", encoding="utf-8") as fh:
        fh.write("prompt kind=%s variant=%s model=%s/%s%s\n" % (kind, variant, provider, model_id, marker_suffix))
if not messages_path or not state_path:
    sys.exit(0)
now = int(time.time() * 1000)
marker = "Delivery tag (ignore): "
nonce = ""
if marker in text:
    nonce = text.split(marker, 1)[1].splitlines()[0].strip()
msgs = []
if os.environ.get("PIN_HOOK_MODEL_SWITCHED", "0") == "1":
    reset_variant = os.environ.get("PIN_HOOK_RESET_VARIANT", "default")
    new_model = {"id": model_id, "providerID": provider, "variant": reset_variant}
    with open(state_path, "r", encoding="utf-8") as fh:
        root = json.load(fh)
    if isinstance(root, dict) and isinstance(root.get("data"), dict):
        root["data"]["model"] = new_model
    elif isinstance(root, dict):
        root["model"] = new_model
    with open(state_path, "w", encoding="utf-8") as fh:
        json.dump(root, fh)
    msgs = [
        {"id": "u1", "type": "user", "time": {"created": now}, "text": "prompt " + nonce},
        {"id": "ms1", "type": "model-switched", "time": {"created": now + 1}, "model": new_model},
        {"id": "a1", "type": "assistant", "time": {"created": now + 2}, "model": new_model},
        {"id": "i1", "type": "idle", "time": {"created": now + 3}, "outcome": "succeeded"},
    ]
else:
    turn_model = {"id": model_id, "providerID": provider, "variant": variant}
    msgs = [
        {"id": "u1", "type": "user", "time": {"created": now}, "text": "prompt " + nonce},
        {"id": "a1", "type": "assistant", "time": {"created": now + 1}, "model": turn_model},
        {"id": "i1", "type": "idle", "time": {"created": now + 2}, "outcome": "succeeded"},
    ]
with open(messages_path, "w", encoding="utf-8") as fh:
    json.dump({"data": msgs, "cursor": {}}, fh)
PY
chmod +x "$PIN_HOOK"

pin_session_file() {
  local file="$1" variant="${2:-max}" sid="${3:-ses-pin}"
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"%s"},"time":{"busy":0,"idle":0}}}\n' "$sid" "$variant" >"$file"
}

new_stub_state pin-basic
P_PIN_BASIC="$TMP/proj-pin-basic"
make_project "$P_PIN_BASIC" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_BASIC/boss.toml"
seed_change "$P_PIN_BASIC" "pin-basic"
git -C "$P_PIN_BASIC" add openspec/changes/pin-basic
git -C "$P_PIN_BASIC" commit -qm "seed pin-basic"
printf -- '- [ ] pin-basic — pending\n' >"$P_PIN_BASIC/openspec/queue.md"
PIN_BASIC_STATE="$STUB/session.json"
PIN_BASIC_MSGS="$STUB/messages.json"
PIN_BASIC_API="$STUB/api.log"
PIN_BASIC_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_BASIC_STATE" max ses-pin-basic
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_BASIC_MSGS"
: >"$PIN_BASIC_API"
: >"$PIN_BASIC_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-basic OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_BASIC_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_BASIC_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_BASIC_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_BASIC_STATE" PIN_HOOK_MESSAGES="$PIN_BASIC_MSGS" PIN_HOOK_LOG="$PIN_BASIC_PROMPTS" \
  run_boss run --project "$P_PIN_BASIC" --once --json)"
check_eq "pin basic: change finished" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin basic: pin check confirmed" "confirmed" "$(jq -r '.model_pin.action // empty' "$P_PIN_BASIC/.boss/state.json")"
check_eq "pin basic: model status confirmed" "confirmed" "$(jq -r '.model.status // empty' "$P_PIN_BASIC/.boss/state.json")"
check_eq "pin basic: effort confirmed" "confirmed" "$(jq -r '.model.effort_status // empty' "$P_PIN_BASIC/.boss/state.json")"
check_contains "pin basic: journal check line" "OpenCode pin check for apply session ses-pin-basic: action=confirmed" "$(cat "$P_PIN_BASIC/.boss/journal.md")"
check_contains "pin basic: journal declared/actual" "declared=deepseek/deepseek-flash effort_declared=max actual=deepseek/deepseek-flash effort_actual=max" "$(cat "$P_PIN_BASIC/.boss/journal.md")"
check_contains "pin basic: API prompt delivered" "post /api/session/ses-pin-basic/prompt " "$(cat "$PIN_BASIC_API")"
check_eq "pin basic: no needless pin write" "0" "$(grep -c '^post /api/session/ses-pin-basic/model ' "$PIN_BASIC_API" || true)"
check_eq "pin basic: prompt ran at max" "1" "$(grep -c '^prompt kind=apply variant=max model=deepseek/deepseek-flash$' "$PIN_BASIC_PROMPTS" || true)"
PIN_BASIC_PROMPT_JSON="$(grep '^post /api/session/ses-pin-basic/prompt ' "$PIN_BASIC_API" | head -n 1 | sed 's|^post /api/session/ses-pin-basic/prompt ||')"
PIN_BASIC_PROMPT_ID="$(printf '%s' "$PIN_BASIC_PROMPT_JSON" | jq -r '.id // empty')"
check_eq "pin basic: prompt body carries msg_ request id" "true" "$([ -n "$PIN_BASIC_PROMPT_ID" ] && printf '%s' "$PIN_BASIC_PROMPT_ID" | grep -q '^msg_' && echo true || echo false)"
check_eq "pin basic: prompt body uses top-level text" "string" "$(printf '%s' "$PIN_BASIC_PROMPT_JSON" | jq -r '.text | type')"
check_eq "pin basic: prompt body has no nested prompt" "true" "$(printf '%s' "$PIN_BASIC_PROMPT_JSON" | jq -r 'has("prompt") | not')"
PIN_BASIC_PROMPT_TEXT="$(printf '%s' "$PIN_BASIC_PROMPT_JSON" | jq -r '.text // ""')"
PIN_BASIC_TAG="${PIN_BASIC_PROMPT_TEXT##*Delivery tag (ignore): }"
PIN_BASIC_TAG="${PIN_BASIC_TAG%%$'\n'*}"
check_eq "pin basic: delivery tag preserved in API prompt" "true" "$([ -n "$PIN_BASIC_TAG" ] && printf '%s' "$PIN_BASIC_PROMPT_TEXT" | grep -q "Delivery tag (ignore): $PIN_BASIC_TAG" && echo true || echo false)"
check_eq "pin basic: request id wraps delivery nonce" "msg_$PIN_BASIC_TAG" "$PIN_BASIC_PROMPT_ID"
NEW_BAD_PROMPT_NESTED_RC="$(env PATH="$BIN:$PATH" opencode api post /api/session/ses-schema/prompt -d '{"id":"msg_1","prompt":{"text":"x"}}' >/dev/null 2>&1; echo $?)"
check_eq "pin basic: stub rejects nested prompt schema" "1" "$NEW_BAD_PROMPT_NESTED_RC"
NEW_BAD_PROMPT_ID_RC="$(env PATH="$BIN:$PATH" opencode api post /api/session/ses-schema/prompt -d '{"id":"boss-1","text":"x"}' >/dev/null 2>&1; echo $?)"
check_eq "pin basic: stub rejects non-msg_ prompt id" "1" "$NEW_BAD_PROMPT_ID_RC"

new_stub_state pin-postturn
P_PIN_POST="$TMP/proj-pin-postturn"
make_project "$P_PIN_POST" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_POST/boss.toml"
seed_change "$P_PIN_POST" "pin-postturn"
git -C "$P_PIN_POST" add openspec/changes/pin-postturn
git -C "$P_PIN_POST" commit -qm "seed pin-postturn"
printf -- '- [ ] pin-postturn — pending\n' >"$P_PIN_POST/openspec/queue.md"
PIN_POST_STATE="$STUB/session.json"
PIN_POST_MSGS="$STUB/messages.json"
PIN_POST_API="$STUB/api.log"
PIN_POST_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_POST_STATE" max ses-pin-post
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_POST_MSGS"
: >"$PIN_POST_API"
: >"$PIN_POST_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-post OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_POST_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_POST_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_POST_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_POST_STATE" PIN_HOOK_MESSAGES="$PIN_POST_MSGS" PIN_HOOK_LOG="$PIN_POST_PROMPTS" \
  PIN_HOOK_MODEL_SWITCHED=1 PIN_HOOK_RESET_VARIANT=default \
  run_boss run --project "$P_PIN_POST" --once --json)"
check_eq "pin post-turn: pauses model_mismatch" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin post-turn: no test gate" "0" "$(grep -c 'test gate for pin-postturn' "$P_PIN_POST/.boss/journal.md" || true)"
check_eq "pin post-turn: state model mismatch" "mismatch" "$(jq -r '.model.status // empty' "$P_PIN_POST/.boss/state.json")"
check_eq "pin post-turn: effort status mismatch" "mismatch" "$(jq -r '.model.effort_status // empty' "$P_PIN_POST/.boss/state.json")"
check_eq "pin post-turn: actual effort default" "default" "$(jq -r '.model.effort_actual // empty' "$P_PIN_POST/.boss/state.json")"
check_eq "pin post-turn: model-switched evidence stored" "1|default" \
  "$(jq -r '"\((.model.model_switched // []) | length)|\(.model.model_switched[0].effort // "")"' "$P_PIN_POST/.boss/state.json")"
check_contains "pin post-turn: journal names mismatch" "on model mismatch during apply" "$(cat "$P_PIN_POST/.boss/journal.md")"
check_contains "pin post-turn: journal names actual model/effort" "actual model deepseek/deepseek-flash effort default" "$(cat "$P_PIN_POST/.boss/journal.md")"
check_contains "pin post-turn: journal carries model-switched evidence" "model-switched=deepseek/deepseek-flash#default" "$(cat "$P_PIN_POST/.boss/journal.md")"
PIN_POST_REQ="$(jq -c '.pending_request // null' "$P_PIN_POST/.boss/state.json")"
check_eq "pin post-turn: request kind" "model_mismatch" "$(printf '%s' "$PIN_POST_REQ" | jq -r '.kind // empty')"
check_eq "pin post-turn: request declared/actual effort" "deepseek/deepseek-flash|max|deepseek/deepseek-flash|default|mismatch" \
  "$(printf '%s' "$PIN_POST_REQ" | jq -r '"\(.context.model.declared // "")|\(.context.model.effort_declared // "")|\(.context.model.actual // "")|\(.context.model.effort_actual // "")|\(.context.model.effort_status // "")"')"
check_eq "pin post-turn: request carries model-switched evidence" "1" \
  "$(printf '%s' "$PIN_POST_REQ" | jq -r '(.context.model.model_switched // []) | length')"
PIN_POST_STATUS="$(run_boss status --project "$P_PIN_POST" --json)"
check_eq "pin post-turn: status json effort mismatch" "mismatch" "$(printf '%s' "$PIN_POST_STATUS" | jq -r '.model.effort_status // empty')"
PIN_POST_TEXT="$(run_boss status --project "$P_PIN_POST")"
check_contains "pin post-turn: status text model mismatch" "model: mismatch" "$PIN_POST_TEXT"
check_contains "pin post-turn: status text effort actual" "effort_actual=default" "$PIN_POST_TEXT"
check_contains "pin post-turn: status text reason names mismatch" "on model mismatch during apply" "$PIN_POST_TEXT"

new_stub_state pin-failure
P_PIN_FAIL="$TMP/proj-pin-fail"
make_project "$P_PIN_FAIL" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_FAIL/boss.toml"
seed_change "$P_PIN_FAIL" "pin-fail"
git -C "$P_PIN_FAIL" add openspec/changes/pin-fail
git -C "$P_PIN_FAIL" commit -qm "seed pin-fail"
printf -- '- [ ] pin-fail — pending\n' >"$P_PIN_FAIL/openspec/queue.md"
PIN_FAIL_STATE="$STUB/session.json"
PIN_FAIL_MSGS="$STUB/messages.json"
PIN_FAIL_API="$STUB/api.log"
PIN_FAIL_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_FAIL_STATE" default ses-pin-fail
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_FAIL_MSGS"
: >"$PIN_FAIL_API"
: >"$PIN_FAIL_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-fail OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_FAIL_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_FAIL_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_FAIL_API" OPENCODE_STUB_PIN_FAIL=1 HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_FAIL_STATE" PIN_HOOK_MESSAGES="$PIN_FAIL_MSGS" PIN_HOOK_LOG="$PIN_FAIL_PROMPTS" \
  run_boss run --project "$P_PIN_FAIL" --once --json)"
check_eq "pin failure: pauses model_mismatch" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin failure: attempted restore write" "1" "$(grep -c '^post /api/session/ses-pin-fail/model ' "$PIN_FAIL_API" || true)"
check_eq "pin failure: no prompt delivered" "0" "$(grep -c '^post /api/session/ses-pin-fail/prompt ' "$PIN_FAIL_API" || true)"
check_eq "pin failure: no prompt hook ran" "0" "$([ -s "$PIN_FAIL_PROMPTS" ] && echo 1 || echo 0)"
check_eq "pin failure: no test gate" "0" "$(grep -c 'test gate for pin-fail' "$P_PIN_FAIL/.boss/journal.md" || true)"
check_eq "pin failure: state pin action failed" "failed" "$(jq -r '.model_pin.action // empty' "$P_PIN_FAIL/.boss/state.json")"
check_eq "pin failure: state actual effort default" "default" "$(jq -r '.model.effort_actual // empty' "$P_PIN_FAIL/.boss/state.json")"
check_contains "pin failure: journal drift evidence" "OpenCode pin drift for apply session ses-pin-fail" "$(cat "$P_PIN_FAIL/.boss/journal.md")"
check_contains "pin failure: journal failure evidence" "OpenCode pin failure for apply session ses-pin-fail: action=failed" "$(cat "$P_PIN_FAIL/.boss/journal.md")"
PIN_FAIL_REQ="$(jq -c '.pending_request // null' "$P_PIN_FAIL/.boss/state.json")"
check_eq "pin failure: request kind" "model_mismatch" "$(printf '%s' "$PIN_FAIL_REQ" | jq -r '.kind // empty')"
check_eq "pin failure: request declared/actual effort" "deepseek/deepseek-flash|max|deepseek/deepseek-flash|default|mismatch" \
  "$(printf '%s' "$PIN_FAIL_REQ" | jq -r '"\(.context.model.declared // "")|\(.context.model.effort_declared // "")|\(.context.model.actual // "")|\(.context.model.effort_actual // "")|\(.context.model.effort_status // "")"')"
check_eq "pin failure: request pin action" "failed" "$(printf '%s' "$PIN_FAIL_REQ" | jq -r '.context.model_pin.action // empty')"
check_contains "pin failure: status shows mismatch" "model: mismatch" "$(run_boss status --project "$P_PIN_FAIL")"

new_stub_state pin-failure-stale
P_PIN_STALE="$TMP/proj-pin-stale"
make_project "$P_PIN_STALE" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_STALE/boss.toml"
seed_change "$P_PIN_STALE" "pin-stale"
git -C "$P_PIN_STALE" add openspec/changes/pin-stale
git -C "$P_PIN_STALE" commit -qm "seed pin-stale"
seed_quota_active_state "$P_PIN_STALE" "pin-stale" apply
jq '.prompt_failure = {kind: "codex_model_drift", role: "apply", delivery_error: "agent_prompt_stalled", pane_tail: "stale-codex-pane"} | .model = null | .model_pin = null' \
  "$P_PIN_STALE/.boss/state.json" >"$P_PIN_STALE/.boss/state.json.tmp" && mv "$P_PIN_STALE/.boss/state.json.tmp" "$P_PIN_STALE/.boss/state.json"
PIN_STALE_STATE="$STUB/session.json"
PIN_STALE_MSGS="$STUB/messages.json"
PIN_STALE_API="$STUB/api.log"
PIN_STALE_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_STALE_STATE" default ses-pin-stale
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_STALE_MSGS"
: >"$PIN_STALE_API"
: >"$PIN_STALE_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-stale OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_STALE_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_STALE_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_STALE_API" OPENCODE_STUB_PIN_FAIL=1 HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_STALE_STATE" PIN_HOOK_MESSAGES="$PIN_STALE_MSGS" PIN_HOOK_LOG="$PIN_STALE_PROMPTS" \
  run_boss run --project "$P_PIN_STALE" --once --json)"
check_eq "pin stale failure: pauses model_mismatch" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
PIN_STALE_REQ="$(jq -c '.pending_request // null' "$P_PIN_STALE/.boss/state.json")"
check_eq "pin stale failure: fresh prompt_failure kind" "opencode_model_pin_failure" \
  "$(printf '%s' "$PIN_STALE_REQ" | jq -r '.context.prompt_failure.kind // empty')"
check_eq "pin stale failure: no stale delivery error" "true" \
  "$(printf '%s' "$PIN_STALE_REQ" | jq -r '(.context.prompt_failure.delivery_error // null) == null')"
check_eq "pin stale failure: no stale pane tail" "true" \
  "$(printf '%s' "$PIN_STALE_REQ" | jq -r '(.context.prompt_failure.pane_tail // null) == null')"
check_not_contains "pin stale failure: reason is not Codex drift" "Codex" "$(printf '%s' "$PIN_STALE_REQ" | jq -r '.reason // ""')"
check_not_contains "pin stale failure: journal is not Codex drift" "Codex" "$(cat "$P_PIN_STALE/.boss/journal.md")"

new_stub_state pin-missing-sid
P_PIN_NOSID="$TMP/proj-pin-nosid"
make_project "$P_PIN_NOSID" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_NOSID/boss.toml"
seed_change "$P_PIN_NOSID" "pin-nosid"
git -C "$P_PIN_NOSID" add openspec/changes/pin-nosid
git -C "$P_PIN_NOSID" commit -qm "seed pin-nosid"
printf -- '- [ ] pin-nosid — pending\n' >"$P_PIN_NOSID/openspec/queue.md"
PIN_NOSID_API="$STUB/api.log"
: >"$PIN_NOSID_API"
out="$(BOSS_OPENCODE_SESSION_WAIT_MS=0 OPENCODE_STUB_SESSION_WAIT_MARKER=1 OPENCODE_STUB_API_LOG="$PIN_NOSID_API" \
  HERDR_STUB_START_MARKER="$STUB/started" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_LOG="$STUB/prompts.log" run_boss run --project "$P_PIN_NOSID" --once --json)"
check_eq "pin missing sid: fails closed model_mismatch" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin missing sid: no prompt delivered" "0" "$(grep -c '^post /api/session/.*/prompt ' "$PIN_NOSID_API" || true)"
check_eq "pin missing sid: no test gate" "0" "$(grep -c 'test gate for pin-nosid' "$P_PIN_NOSID/.boss/journal.md" || true)"
check_eq "pin missing sid: pin action failed" "failed" "$(jq -r '.model_pin.action // empty' "$P_PIN_NOSID/.boss/state.json")"
check_eq "pin missing sid: model unverifiable" "unverifiable" "$(jq -r '.model.status // empty' "$P_PIN_NOSID/.boss/state.json")"
check_contains "pin missing sid: journal unverifiable" "OpenCode pin unverifiable for apply session unknown: action=unverifiable" "$(cat "$P_PIN_NOSID/.boss/journal.md")"
check_not_contains "pin missing sid: journal not drift" "OpenCode pin drift" "$(cat "$P_PIN_NOSID/.boss/journal.md")"
PIN_NOSID_REQ="$(jq -c '.pending_request // null' "$P_PIN_NOSID/.boss/state.json")"
check_eq "pin missing sid: request kind" "model_mismatch" "$(printf '%s' "$PIN_NOSID_REQ" | jq -r '.kind // empty')"
check_eq "pin missing sid: request declared model" "deepseek/deepseek-flash" "$(printf '%s' "$PIN_NOSID_REQ" | jq -r '.context.model.declared // empty')"

new_stub_state pin-api-unavailable
P_PIN_NOAPI="$TMP/proj-pin-noapi"
make_project "$P_PIN_NOAPI" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_NOAPI/boss.toml"
seed_change "$P_PIN_NOAPI" "pin-noapi"
git -C "$P_PIN_NOAPI" add openspec/changes/pin-noapi
git -C "$P_PIN_NOAPI" commit -qm "seed pin-noapi"
printf -- '- [ ] pin-noapi — pending\n' >"$P_PIN_NOAPI/openspec/queue.md"
PIN_NOAPI_API="$STUB/api.log"
: >"$PIN_NOAPI_API"
out="$(BOSS_OPENCODE_SESSION_WAIT_MS=0 OPENCODE_STUB_SESSION_UNAVAILABLE=1 OPENCODE_STUB_API_LOG="$PIN_NOAPI_API" \
  HERDR_STUB_START_MARKER="$STUB/started" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_LOG="$STUB/prompts.log" run_boss run --project "$P_PIN_NOAPI" --once --json)"
check_eq "pin api unavailable: fails closed model_mismatch" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin api unavailable: no prompt delivered" "0" "$(grep -c '^agent prompt .*apply-pin-noapi' "$HERDR_STUB_LOG" || true)"
check_eq "pin api unavailable: no test gate" "0" "$(grep -c 'test gate for pin-noapi' "$P_PIN_NOAPI/.boss/journal.md" || true)"
check_eq "pin api unavailable: pin action failed" "failed" "$(jq -r '.model_pin.action // empty' "$P_PIN_NOAPI/.boss/state.json")"
check_eq "pin api unavailable: model unverifiable" "unverifiable" "$(jq -r '.model.status // empty' "$P_PIN_NOAPI/.boss/state.json")"
check_contains "pin api unavailable: journal unverifiable" "OpenCode pin unverifiable for apply session unknown: action=unverifiable" "$(cat "$P_PIN_NOAPI/.boss/journal.md")"
check_not_contains "pin api unavailable: journal not drift" "OpenCode pin drift" "$(cat "$P_PIN_NOAPI/.boss/journal.md")"

new_stub_state pin-session-list-fail
P_PIN_LF="$TMP/proj-pin-list-fail"
make_project "$P_PIN_LF" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_LF/boss.toml"
seed_change "$P_PIN_LF" "pin-lf"
git -C "$P_PIN_LF" add openspec/changes/pin-lf
git -C "$P_PIN_LF" commit -qm "seed pin-lf"
seed_quota_active_state "$P_PIN_LF" "pin-lf" apply
PIN_LF_FP="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; cfg="$(config_json "$2")"; r="$(printf "%s" "$cfg" | jq -c ".runners[\"opencode\"] + {name: \"opencode\"}")"; runner_config_fingerprint "$r"' _ "$ROOT" "$P_PIN_LF")"
PIN_LF_AT="$(date '+%Y-%m-%dT%H:%M:%S%z')"
PIN_LF_MS=$(( $(date +%s%3N) - 60000 ))
jq --arg at "$PIN_LF_AT" --argjson ms "$PIN_LF_MS" --arg fp "$PIN_LF_FP" '
  .workers.apply = {role:"apply", agent:"apply-pin-lf", kind:"opencode", runner:"opencode",
    tab_id:"tab-pin-lf", pane_id:"pane-pin-lf", started_at:$at, started_ms:$ms,
    config_fingerprint:$fp, session_id:"ses-pin-lf", session_source:"opencode"} | .worker = null' \
  "$P_PIN_LF/.boss/state.json" >"$P_PIN_LF/.boss/state.json.tmp" && mv "$P_PIN_LF/.boss/state.json.tmp" "$P_PIN_LF/.boss/state.json"
PIN_LF_STATE="$STUB/session.json"
PIN_LF_MSGS="$STUB/messages.json"
PIN_LF_API="$STUB/api.log"
PIN_LF_PROMPTS="$STUB/prompts.log"
PIN_LF_ACTIVE="$STUB/active.json"
PIN_LF_CLEARED="$STUB/active-cleared"
pin_session_file "$PIN_LF_STATE" max ses-pin-lf
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_LF_MSGS"
printf '{"data":{"ses-pin-lf":{"type":"running"}}}\n' >"$PIN_LF_ACTIVE"
: >"$PIN_LF_API"
: >"$PIN_LF_PROMPTS"
( sleep 0.4; printf '{"data":{}}\n' >"$PIN_LF_ACTIVE"; : >"$PIN_LF_CLEARED" ) &
PIN_LF_FLIP=$!
out="$(BOSS_OPENCODE_PREPROMPT_TIMEOUT_MS=3000 OPENCODE_STUB_SESSION_LIST_FAIL=1 \
  OPENCODE_STUB_SESSION_ID=ses-pin-lf OPENCODE_STUB_ACTIVE_FILE="$PIN_LF_ACTIVE" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_LF_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_LF_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_LF_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_LF_STATE" PIN_HOOK_MESSAGES="$PIN_LF_MSGS" PIN_HOOK_LOG="$PIN_LF_PROMPTS" \
  PIN_HOOK_ACTIVE_MARKER="$PIN_LF_CLEARED" \
  run_boss run --project "$P_PIN_LF" --once --json)"
wait "$PIN_LF_FLIP" 2>/dev/null || true
check_eq "pin session-list fail: change finished via API prompt" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_contains "pin session-list fail: API prompt delivered" "post /api/session/ses-pin-lf/prompt " "$(cat "$PIN_LF_API")"
check_eq "pin session-list fail: idle boundary waited before prompt" "1" "$(grep -c '^prompt kind=apply variant=max .*active_marker=present$' "$PIN_LF_PROMPTS" || true)"
check_eq "pin session-list fail: pin confirmed" "confirmed" "$(jq -r '.model_pin.action // empty' "$P_PIN_LF/.boss/state.json")"
check_contains "pin session-list fail: journal check confirmed" "OpenCode pin check for apply session ses-pin-lf: action=confirmed" "$(cat "$P_PIN_LF/.boss/journal.md")"

new_stub_state pin-unpinned-noapi
P_PIN_UNPIN_NOAPI="$TMP/proj-pin-unpinned-noapi"
make_project "$P_PIN_UNPIN_NOAPI" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
python3 - "$P_PIN_UNPIN_NOAPI/boss.toml" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
text = text.replace('[runners.opencode]\nkind = "opencode"\nmodel = "deepseek/deepseek-flash"\neffort = "max"\n',
                    '[runners.opencode]\nkind = "opencode"\n')
open(path, "w", encoding="utf-8").write(text)
PY
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_UNPIN_NOAPI/boss.toml"
seed_change "$P_PIN_UNPIN_NOAPI" "pin-unpinned-noapi"
git -C "$P_PIN_UNPIN_NOAPI" add openspec/changes/pin-unpinned-noapi
git -C "$P_PIN_UNPIN_NOAPI" commit -qm "seed pin-unpinned-noapi"
printf -- '- [ ] pin-unpinned-noapi — pending\n' >"$P_PIN_UNPIN_NOAPI/openspec/queue.md"
PIN_UNPIN_NOAPI_PROMPTS="$STUB/prompts.log"
PIN_UNPIN_NOAPI_API="$STUB/api.log"
: >"$PIN_UNPIN_NOAPI_PROMPTS"
: >"$PIN_UNPIN_NOAPI_API"
out="$(BOSS_OPENCODE_SESSION_WAIT_MS=0 OPENCODE_STUB_SESSION_UNAVAILABLE=1 \
  OPENCODE_STUB_API_LOG="$PIN_UNPIN_NOAPI_API" HERDR_STUB_START_MARKER="$STUB/started" \
  HERDR_PROMPT_HOOK="$PIN_HOOK" PIN_HOOK_SESSION_STATE="$STUB/missing-session.json" \
  PIN_HOOK_MESSAGES="$STUB/missing-messages.json" PIN_HOOK_LOG="$PIN_UNPIN_NOAPI_PROMPTS" \
  run_boss run --project "$P_PIN_UNPIN_NOAPI" --once --json)"
check_eq "pin unpinned noapi: TUI fallback finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin unpinned noapi: TUI prompt delivered" "1" "$(grep -c '^prompt kind=apply' "$PIN_UNPIN_NOAPI_PROMPTS" || true)"
check_eq "pin unpinned noapi: no API prompt write" "0" "$(grep -c '^post /api/session/' "$PIN_UNPIN_NOAPI_API" || true)"
check_eq "pin unpinned noapi: pin skipped" "skipped" "$(jq -r '.model_pin.action // empty' "$P_PIN_UNPIN_NOAPI/.boss/state.json")"
check_eq "pin unpinned noapi: model unverifiable" "unverifiable" "$(jq -r '.model.status // empty' "$P_PIN_UNPIN_NOAPI/.boss/state.json")"
check_eq "pin unpinned noapi: test gate ran" "true" "$(grep -q 'test gate for pin-unpinned-noapi' "$P_PIN_UNPIN_NOAPI/.boss/journal.md" && echo true || echo false)"

new_stub_state pin-unverifiable-fail
P_PIN_UNVER_FAIL="$TMP/proj-pin-unver-fail"
make_project "$P_PIN_UNVER_FAIL" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_UNVER_FAIL/boss.toml"
seed_change "$P_PIN_UNVER_FAIL" "pin-unver-fail"
git -C "$P_PIN_UNVER_FAIL" add openspec/changes/pin-unver-fail
git -C "$P_PIN_UNVER_FAIL" commit -qm "seed pin-unver-fail"
printf -- '- [ ] pin-unver-fail — pending\n' >"$P_PIN_UNVER_FAIL/openspec/queue.md"
PIN_UF_STATE="$STUB/session.json"
PIN_UF_API="$STUB/api.log"
printf '%s' '{"data":{"id":"ses-pin-unver-fail","time":{"busy":0,"idle":0}}}' >"$PIN_UF_STATE"
: >"$PIN_UF_API"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-unver-fail OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_UF_STATE" OPENCODE_STUB_MESSAGES_FILE="$STUB/messages.json" \
  OPENCODE_STUB_API_LOG="$PIN_UF_API" OPENCODE_STUB_PIN_FAIL=1 \
  run_boss run --project "$P_PIN_UNVER_FAIL" --once --json)"
check_eq "pin unverifiable fail: pauses model_mismatch" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin unverifiable fail: state model unverifiable" "unverifiable" "$(jq -r '.model.status // empty' "$P_PIN_UNVER_FAIL/.boss/state.json")"
check_eq "pin unverifiable fail: pin status unverifiable" "unverifiable" "$(jq -r '.model_pin.status // empty' "$P_PIN_UNVER_FAIL/.boss/state.json")"
check_eq "pin unverifiable fail: restore attempted" "1" "$(grep -c '^post /api/session/ses-pin-unver-fail/model ' "$PIN_UF_API" || true)"
check_contains "pin unverifiable fail: journal unverifiable wording" "OpenCode pin unverifiable for apply session ses-pin-unver-fail: action=unverifiable" "$(cat "$P_PIN_UNVER_FAIL/.boss/journal.md")"
check_not_contains "pin unverifiable fail: journal never says drift" "OpenCode pin drift" "$(cat "$P_PIN_UNVER_FAIL/.boss/journal.md")"

new_stub_state pin-unverifiable-restore
P_PIN_UNVER_OK="$TMP/proj-pin-unver-ok"
make_project "$P_PIN_UNVER_OK" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_UNVER_OK/boss.toml"
seed_change "$P_PIN_UNVER_OK" "pin-unver-ok"
git -C "$P_PIN_UNVER_OK" add openspec/changes/pin-unver-ok
git -C "$P_PIN_UNVER_OK" commit -qm "seed pin-unver-ok"
printf -- '- [ ] pin-unver-ok — pending\n' >"$P_PIN_UNVER_OK/openspec/queue.md"
PIN_UO_STATE="$STUB/session.json"
PIN_UO_MSGS="$STUB/messages.json"
PIN_UO_API="$STUB/api.log"
PIN_UO_PROMPTS="$STUB/prompts.log"
printf '%s' '{"data":{"id":"ses-pin-unver-ok","time":{"busy":0,"idle":0}}}' >"$PIN_UO_STATE"
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_UO_MSGS"
: >"$PIN_UO_API"
: >"$PIN_UO_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-unver-ok OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_UO_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_UO_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_UO_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_UO_STATE" PIN_HOOK_MESSAGES="$PIN_UO_MSGS" PIN_HOOK_LOG="$PIN_UO_PROMPTS" \
  run_boss run --project "$P_PIN_UNVER_OK" --once --json)"
check_eq "pin unverifiable restore: change finished" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin unverifiable restore: action restored" "restored" "$(jq -r '.model_pin.action // empty' "$P_PIN_UNVER_OK/.boss/state.json")"
check_eq "pin unverifiable restore: prompt ran at max" "1" "$(grep -c '^prompt kind=apply variant=max' "$PIN_UO_PROMPTS" || true)"
check_contains "pin unverifiable restore: journal unverifiable wording" "OpenCode pin unverifiable for apply session ses-pin-unver-ok: action=unverifiable" "$(cat "$P_PIN_UNVER_OK/.boss/journal.md")"
check_contains "pin unverifiable restore: journal restore wording" "OpenCode pin restore for apply session ses-pin-unver-ok: action=restored" "$(cat "$P_PIN_UNVER_OK/.boss/journal.md")"
check_not_contains "pin unverifiable restore: journal never says drift" "OpenCode pin drift" "$(cat "$P_PIN_UNVER_OK/.boss/journal.md")"

new_stub_state pin-unpinned
P_PIN_UNPIN="$TMP/proj-pin-unpinned"
make_project "$P_PIN_UNPIN" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
python3 - "$P_PIN_UNPIN/boss.toml" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
text = text.replace('[runners.opencode]\nkind = "opencode"\nmodel = "deepseek/deepseek-flash"\neffort = "max"\n',
                    '[runners.opencode]\nkind = "opencode"\n')
open(path, "w", encoding="utf-8").write(text)
PY
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_UNPIN/boss.toml"
seed_change "$P_PIN_UNPIN" "pin-unpinned"
git -C "$P_PIN_UNPIN" add openspec/changes/pin-unpinned
git -C "$P_PIN_UNPIN" commit -qm "seed pin-unpinned"
printf -- '- [ ] pin-unpinned — pending\n' >"$P_PIN_UNPIN/openspec/queue.md"
PIN_UNPIN_STATE="$STUB/session.json"
PIN_UNPIN_MSGS="$STUB/messages.json"
PIN_UNPIN_API="$STUB/api.log"
PIN_UNPIN_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_UNPIN_STATE" max ses-pin-unpin
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_UNPIN_MSGS"
: >"$PIN_UNPIN_API"
: >"$PIN_UNPIN_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-unpin OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_UNPIN_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_UNPIN_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_UNPIN_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_UNPIN_STATE" PIN_HOOK_MESSAGES="$PIN_UNPIN_MSGS" PIN_HOOK_LOG="$PIN_UNPIN_PROMPTS" \
  run_boss run --project "$P_PIN_UNPIN" --once --json)"
check_eq "pin unpinned: change finished" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin unpinned: no pin write" "0" "$(grep -c '^post /api/session/ses-pin-unpin/model ' "$PIN_UNPIN_API" || true)"
check_eq "pin unpinned: pin skipped" "skipped" "$(jq -r '.model_pin.action // empty' "$P_PIN_UNPIN/.boss/state.json")"
check_eq "pin unpinned: flagged unpinned" "true" "$(jq -r '.model_pin.unpinned // false' "$P_PIN_UNPIN/.boss/state.json")"
check_eq "pin unpinned: state unverifiable" "unverifiable" "$(jq -r '.model.status // empty' "$P_PIN_UNPIN/.boss/state.json")"
check_eq "pin unpinned: confirmed null" "true" "$(jq -r '.model.confirmed == null' "$P_PIN_UNPIN/.boss/state.json")"
check_contains "pin unpinned: journal skipped" "OpenCode pin skipped for apply session ses-pin-unpin: action=skipped unpinned=true" "$(cat "$P_PIN_UNPIN/.boss/journal.md")"

new_stub_state pin-testfix
P_PIN_TF="$TMP/proj-pin-testfix"
make_project "$P_PIN_TF" "" $'[roles]\napply = "opencode"\nboss = "opencode"'
seed_change "$P_PIN_TF" "pin-testfix"
git -C "$P_PIN_TF" add openspec/changes/pin-testfix
git -C "$P_PIN_TF" commit -qm "seed pin-testfix"
printf -- '- [ ] pin-testfix — pending\n' >"$P_PIN_TF/openspec/queue.md"
PIN_TF_STATE="$STUB/session.json"
PIN_TF_MSGS="$STUB/messages.json"
PIN_TF_API="$STUB/api.log"
PIN_TF_PROMPTS="$STUB/prompts.log"
PIN_TF_GATE_LOG="$STUB/gate.log"
PIN_TF_GATE="$STUB/testfix-gate.sh"
PIN_TF_COUNT="$STUB/testfix-count"
pin_session_file "$PIN_TF_STATE" max ses-pin-tf
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_TF_MSGS"
: >"$PIN_TF_API"
: >"$PIN_TF_PROMPTS"
: >"$PIN_TF_GATE_LOG"
cat >"$PIN_TF_GATE" <<'EOF'
#!/usr/bin/env bash
n=0
[ -f "$PIN_TF_COUNT" ] && n="$(cat "$PIN_TF_COUNT" 2>/dev/null || printf 0)"
n=$((n + 1))
printf '%s\n' "$n" >"$PIN_TF_COUNT"
if [ "$n" -eq 1 ]; then
  if [ -n "${PIN_TF_GATE_LOG:-}" ]; then printf 'test-gate reset=default\n' >>"$PIN_TF_GATE_LOG"; fi
  tmp="${PIN_TF_SESSION_STATE}.tmp.$$"
  jq '.data.model.variant = "default"' "$PIN_TF_SESSION_STATE" >"$tmp" && mv "$tmp" "$PIN_TF_SESSION_STATE"
  echo "1 passed, 1 failed"
  exit 1
fi
echo "2 passed, 0 failed"
EOF
chmod +x "$PIN_TF_GATE"
sed -i "s|^command = .*|command = \"$PIN_TF_GATE\"|" "$P_PIN_TF/boss.toml"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-tf OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_TF_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_TF_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_TF_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_TF_STATE" PIN_HOOK_MESSAGES="$PIN_TF_MSGS" PIN_HOOK_LOG="$PIN_TF_PROMPTS" \
  PIN_TF_SESSION_STATE="$PIN_TF_STATE" PIN_TF_COUNT="$PIN_TF_COUNT" PIN_TF_GATE_LOG="$PIN_TF_PROMPTS" \
  run_boss run --project "$P_PIN_TF" --once --json)"
check_eq "pin test-fix: change finished" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
PIN_TF_SEQUENCE="$(awk '/prompt kind=apply variant=max/{print "apply"} /test-gate reset=default/{print "reset"} /prompt kind=test-fix variant=max/{print "testfix"}' "$PIN_TF_PROMPTS" | paste -sd' ' -)"
check_eq "pin test-fix: apply then reset then max test-fix prompt" "apply reset testfix" "$PIN_TF_SEQUENCE"
PIN_TF_MODEL_LINE="$(grep -n '^post /api/session/ses-pin-tf/model ' "$PIN_TF_API" | head -n 1 | cut -d: -f1)"
PIN_TF_PROMPT2_LINE="$(grep -n '^post /api/session/ses-pin-tf/prompt ' "$PIN_TF_API" | sed -n '2p' | cut -d: -f1)"
check_eq "pin test-fix: restore precedes the second prompt" "true" \
  "$([ -n "$PIN_TF_MODEL_LINE" ] && [ -n "$PIN_TF_PROMPT2_LINE" ] && [ "$PIN_TF_MODEL_LINE" -lt "$PIN_TF_PROMPT2_LINE" ] && echo true || echo false)"
check_eq "pin test-fix: pin action restored" "restored" "$(jq -r '.model_pin.action // empty' "$P_PIN_TF/.boss/state.json")"
check_eq "pin test-fix: model confirmed max at end" "confirmed|confirmed" \
  "$(jq -r '"\(.model.status // "")|\(.model.effort_status // "")"' "$P_PIN_TF/.boss/state.json")"
check_eq "pin test-fix: assistant message ran at max" "max" \
  "$(jq -r '[.data[] | select(.type == "assistant") | .model.variant] | last' "$PIN_TF_MSGS")"
check_contains "pin test-fix: journal drift recorded" "OpenCode pin drift for apply session ses-pin-tf" "$(cat "$P_PIN_TF/.boss/journal.md")"
check_contains "pin test-fix: journal restore recorded" "OpenCode pin restore for apply session ses-pin-tf: action=restored" "$(cat "$P_PIN_TF/.boss/journal.md")"

new_stub_state pin-reviewfix
P_PIN_RF="$TMP/proj-pin-reviewfix"
make_project "$P_PIN_RF" "" $'[roles]\napply = "opencode"\nreview = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_RF/boss.toml"
seed_change "$P_PIN_RF" "pin-reviewfix"
git -C "$P_PIN_RF" add openspec/changes/pin-reviewfix
git -C "$P_PIN_RF" commit -qm "seed pin-reviewfix"
seed_quota_active_state "$P_PIN_RF" "pin-reviewfix" review
jq '.resume_dispatch = {kind: "review_findings", findings: ["Fix the review bug"], review_round: 1, window_round: 1, change: "pin-reviewfix", source: "resume"} | .review_checkpoint = null | .review_window_shas = []' \
  "$P_PIN_RF/.boss/state.json" >"$P_PIN_RF/.boss/state.json.tmp" && mv "$P_PIN_RF/.boss/state.json.tmp" "$P_PIN_RF/.boss/state.json"
PIN_RF_STATE="$STUB/session.json"
PIN_RF_MSGS="$STUB/messages.json"
PIN_RF_API="$STUB/api.log"
PIN_RF_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_RF_STATE" default ses-pin-rf
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_RF_MSGS"
: >"$PIN_RF_API"
: >"$PIN_RF_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" HERDR_REVIEW_FINDINGS=0 HERDR_REVIEW_FINDINGS_ALWAYS=0 \
  OPENCODE_STUB_SESSION_ID=ses-pin-rf OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_RF_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_RF_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_RF_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_RF_STATE" PIN_HOOK_MESSAGES="$PIN_RF_MSGS" PIN_HOOK_LOG="$PIN_RF_PROMPTS" \
  run_boss run --project "$P_PIN_RF" --once --json)"
check_eq "pin review-fix: change finished" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin review-fix: prompt ran at max" "1" "$(grep -c '^prompt kind=review-fix variant=max' "$PIN_RF_PROMPTS" || true)"
PIN_RF_MODEL_LINE="$(grep -n '^post /api/session/ses-pin-rf/model ' "$PIN_RF_API" | head -n 1 | cut -d: -f1)"
PIN_RF_PROMPT_LINE="$(grep -n '^post /api/session/ses-pin-rf/prompt ' "$PIN_RF_API" | head -n 1 | cut -d: -f1)"
check_eq "pin review-fix: restore precedes prompt" "true" \
  "$([ -n "$PIN_RF_MODEL_LINE" ] && [ -n "$PIN_RF_PROMPT_LINE" ] && [ "$PIN_RF_MODEL_LINE" -lt "$PIN_RF_PROMPT_LINE" ] && echo true || echo false)"
check_eq "pin review-fix: pin action restored" "restored" "$(jq -r '.model_pin.action // empty' "$P_PIN_RF/.boss/state.json")"
check_contains "pin review-fix: journal restore recorded" "OpenCode pin restore for apply session ses-pin-rf: action=restored" "$(cat "$P_PIN_RF/.boss/journal.md")"

new_stub_state pin-review
P_PIN_RV="$TMP/proj-pin-review"
make_project "$P_PIN_RV" "" $'[roles]\nplan = "codex"\napply = "codex"\nreview = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_RV/boss.toml"
seed_change "$P_PIN_RV" "pin-review"
git -C "$P_PIN_RV" add openspec/changes/pin-review
git -C "$P_PIN_RV" commit -qm "seed pin-review"
seed_quota_active_state "$P_PIN_RV" "pin-review" review
PIN_RV_STATE="$STUB/session.json"
PIN_RV_MSGS="$STUB/messages.json"
PIN_RV_API="$STUB/api.log"
PIN_RV_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_RV_STATE" default ses-pin-rv
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_RV_MSGS"
: >"$PIN_RV_API"
: >"$PIN_RV_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" HERDR_REVIEW_FINDINGS=0 \
  OPENCODE_STUB_SESSION_ID=ses-pin-rv OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_RV_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_RV_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_RV_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_RV_STATE" PIN_HOOK_MESSAGES="$PIN_RV_MSGS" PIN_HOOK_LOG="$PIN_RV_PROMPTS" \
  run_boss run --project "$P_PIN_RV" --once --json)"
check_eq "pin review: change finished" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin review: prompt ran at max" "1" "$(grep -c '^prompt kind=review variant=max' "$PIN_RV_PROMPTS" || true)"
PIN_RV_MODEL_LINE="$(grep -n '^post /api/session/ses-pin-rv/model ' "$PIN_RV_API" | head -n 1 | cut -d: -f1)"
PIN_RV_PROMPT_LINE="$(grep -n '^post /api/session/ses-pin-rv/prompt ' "$PIN_RV_API" | head -n 1 | cut -d: -f1)"
check_eq "pin review: restore precedes prompt" "true" \
  "$([ -n "$PIN_RV_MODEL_LINE" ] && [ -n "$PIN_RV_PROMPT_LINE" ] && [ "$PIN_RV_MODEL_LINE" -lt "$PIN_RV_PROMPT_LINE" ] && echo true || echo false)"
check_eq "pin review: pin action restored" "restored" "$(jq -r '.model_pin.action // empty' "$P_PIN_RV/.boss/state.json")"
check_eq "pin review: review model confirmed" "confirmed|confirmed" \
  "$(jq -r '"\(.last_review.model_status // "")|\(.last_review.effort_status // "")"' "$P_PIN_RV/.boss/state.json")"
check_contains "pin review: journal restore recorded" "OpenCode pin restore for review session ses-pin-rv: action=restored" "$(cat "$P_PIN_RV/.boss/journal.md")"

new_stub_state pin-review-mismatch
P_PIN_RVMM="$TMP/proj-pin-review-mismatch"
make_project "$P_PIN_RVMM" "" $'[roles]\nplan = "codex"\napply = "codex"\nreview = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_RVMM/boss.toml"
seed_change "$P_PIN_RVMM" "pin-review-mismatch"
git -C "$P_PIN_RVMM" add openspec/changes/pin-review-mismatch
git -C "$P_PIN_RVMM" commit -qm "seed pin-review-mismatch"
seed_quota_active_state "$P_PIN_RVMM" "pin-review-mismatch" review
PIN_RVMM_STATE="$STUB/session.json"
PIN_RVMM_MSGS="$STUB/messages.json"
PIN_RVMM_API="$STUB/api.log"
PIN_RVMM_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_RVMM_STATE" max ses-pin-rvmm
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_RVMM_MSGS"
: >"$PIN_RVMM_API"
: >"$PIN_RVMM_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" HERDR_REVIEW_FINDINGS=0 \
  OPENCODE_STUB_SESSION_ID=ses-pin-rvmm OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_RVMM_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_RVMM_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_RVMM_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_RVMM_STATE" PIN_HOOK_MESSAGES="$PIN_RVMM_MSGS" PIN_HOOK_LOG="$PIN_RVMM_PROMPTS" \
  PIN_HOOK_MODEL_SWITCHED=1 PIN_HOOK_RESET_VARIANT=default \
  run_boss run --project "$P_PIN_RVMM" --once --json)"
check_eq "pin review mismatch: pauses model_mismatch" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "pin review mismatch: not archived" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "pin review mismatch: state model mismatch" "mismatch" "$(jq -r '.model.status // empty' "$P_PIN_RVMM/.boss/state.json")"
check_eq "pin review mismatch: actual effort default" "default" "$(jq -r '.model.effort_actual // empty' "$P_PIN_RVMM/.boss/state.json")"
check_contains "pin review mismatch: journal names reviewer mismatch" "on reviewer model mismatch" "$(cat "$P_PIN_RVMM/.boss/journal.md")"
check_contains "pin review mismatch: journal names actual effort" "actual model deepseek/deepseek-flash effort default" "$(cat "$P_PIN_RVMM/.boss/journal.md")"
PIN_RVMM_REQ="$(jq -c '.pending_request // null' "$P_PIN_RVMM/.boss/state.json")"
check_eq "pin review mismatch: request kind" "model_mismatch" "$(printf '%s' "$PIN_RVMM_REQ" | jq -r '.kind // empty')"
check_eq "pin review mismatch: request effort status" "mismatch|default" \
  "$(printf '%s' "$PIN_RVMM_REQ" | jq -r '"\(.context.model.effort_status // "")|\(.context.model.effort_actual // "")"')"

new_stub_state pin-plan
P_PIN_PLAN="$TMP/proj-pin-plan"
make_project "$P_PIN_PLAN" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nboss = "opencode"'
mkdir -p "$P_PIN_PLAN/.boss"
printf '{}\n' >"$P_PIN_PLAN/.boss/state.json"
PIN_PLAN_STATE="$STUB/session.json"
PIN_PLAN_API="$STUB/api.log"
PIN_PLAN_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_PLAN_STATE" default ses-pin-plan
: >"$PIN_PLAN_API"
: >"$PIN_PLAN_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-plan OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_PLAN_STATE" OPENCODE_STUB_API_LOG="$PIN_PLAN_API" \
  HERDR_PROMPT_HOOK="$PIN_HOOK" PIN_HOOK_SESSION_STATE="$PIN_PLAN_STATE" \
  PIN_HOOK_MESSAGES="$STUB/plan-messages.json" PIN_HOOK_LOG="$PIN_PLAN_PROMPTS" \
  run_boss plan start pin-scope --project "$P_PIN_PLAN" --runner opencode)"
check_eq "pin plan: plan started" "started" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "pin plan: prompt ran at max" "max" "$(sed -n 's/^prompt kind=.* variant=\([^ ]*\).*/\1/p' "$PIN_PLAN_PROMPTS" | head -n 1)"
PIN_PLAN_MODEL_LINE="$(grep -n '^post /api/session/ses-pin-plan/model ' "$PIN_PLAN_API" | head -n 1 | cut -d: -f1)"
PIN_PLAN_PROMPT_LINE="$(grep -n '^post /api/session/ses-pin-plan/prompt ' "$PIN_PLAN_API" | head -n 1 | cut -d: -f1)"
check_eq "pin plan: restore precedes prompt" "true" \
  "$([ -n "$PIN_PLAN_MODEL_LINE" ] && [ -n "$PIN_PLAN_PROMPT_LINE" ] && [ "$PIN_PLAN_MODEL_LINE" -lt "$PIN_PLAN_PROMPT_LINE" ] && echo true || echo false)"
check_contains "pin plan: journal restore recorded" "OpenCode pin restore for plan session ses-pin-plan: action=restored" "$(cat "$P_PIN_PLAN/.boss/journal.md")"
check_eq "pin plan: state pin recorded" "restored|plan" \
  "$(jq -r '"\(.model_pin.action // "")|\(.model_pin.role // "")"' "$P_PIN_PLAN/.boss/state.json")"

new_stub_state pin-review-manual
P_PIN_RVM="$TMP/proj-pin-review-manual"
make_project "$P_PIN_RVM" "" $'[roles]\nplan = "codex"\napply = "codex"\nreview = "opencode"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PIN_RVM/boss.toml"
seed_change "$P_PIN_RVM" "pin-rvm"
git -C "$P_PIN_RVM" add openspec/changes/pin-rvm
git -C "$P_PIN_RVM" commit -qm "seed pin-rvm"
PIN_RVM_STATE="$STUB/session.json"
PIN_RVM_MSGS="$STUB/messages.json"
PIN_RVM_API="$STUB/api.log"
PIN_RVM_PROMPTS="$STUB/prompts.log"
pin_session_file "$PIN_RVM_STATE" default ses-pin-rvm
printf '%s' '{"data":[],"cursor":{}}' >"$PIN_RVM_MSGS"
: >"$PIN_RVM_API"
: >"$PIN_RVM_PROMPTS"
out="$(HERDR_STUB_START_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_ID=ses-pin-rvm OPENCODE_STUB_SESSION_MARKER="$STUB/started" \
  OPENCODE_STUB_SESSION_STATE_FILE="$PIN_RVM_STATE" OPENCODE_STUB_MESSAGES_FILE="$PIN_RVM_MSGS" \
  OPENCODE_STUB_API_LOG="$PIN_RVM_API" HERDR_PROMPT_HOOK="$PIN_HOOK" \
  PIN_HOOK_SESSION_STATE="$PIN_RVM_STATE" PIN_HOOK_MESSAGES="$PIN_RVM_MSGS" PIN_HOOK_LOG="$PIN_RVM_PROMPTS" \
  run_boss review start pin-rvm --project "$P_PIN_RVM" --runner opencode --json)"
check_eq "pin manual review: started" "started" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "pin manual review: prompt ran at max" "1" "$(grep -c '^prompt kind=review variant=max' "$PIN_RVM_PROMPTS" || true)"
check_eq "pin manual review: state pin recorded" "restored|review" \
  "$(jq -r '"\(.model_pin.action // "")|\(.model_pin.role // "")"' "$P_PIN_RVM/.boss/state.json")"
check_eq "pin manual review: worker pin recorded" "restored" \
  "$(jq -r '.workers.review.model_pin.action // empty' "$P_PIN_RVM/.boss/state.json")"
check_contains "pin manual review: journal restore recorded" "OpenCode pin restore for review session ses-pin-rvm: action=restored" "$(cat "$P_PIN_RVM/.boss/journal.md")"


finish_case
