#!/usr/bin/env bash
# Regression case: opencode-runtime
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 19. OpenCode worker identity resolution/backfill and settlement failures.
new_stub_state opencode-identity
P_OC_LATE="$TMP/proj-opencode-late"
make_project "$P_OC_LATE" "" $'[roles]\napply = "opencode"'
seed_change "$P_OC_LATE" "oc-late"
git -C "$P_OC_LATE" add openspec/changes/oc-late
git -C "$P_OC_LATE" commit -qm "seed oc-late"
cat >"$STUB/oc-api-now.sh" <<'EOF'
#!/usr/bin/env bash
now="$(date +%s%3N)"
printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "$OPENCODE_STUB_SESSION_ID" "$now" "$now"
EOF
chmod +x "$STUB/oc-api-now.sh"
(sleep 0.3; : >"$STUB/late-session-marker") &
out="$(BOSS_OPENCODE_SESSION_WAIT_MS=1500 \
  HERDR_STUB_START_MARKER="$STUB/late-started" \
  OPENCODE_STUB_SESSION_ID=ses-late OPENCODE_STUB_SESSION_MARKER="$STUB/late-session-marker" \
  OPENCODE_STUB_SESSION_WAIT_MARKER=1 \
  OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-now.sh" \
  run_boss dispatch oc-late --project "$P_OC_LATE" --runner opencode)"
check_eq "opencode identity: late session dispatch status" "started" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "opencode identity: late session id recorded" "ses-late" "$(jq -r '.workers.apply.session_id // empty' "$P_OC_LATE/.boss/state.json")"
check_eq "opencode identity: late session source recorded" "opencode" "$(jq -r '.workers.apply.session_source // empty' "$P_OC_LATE/.boss/state.json")"
wait 2>/dev/null || true

# The session is listed only after the start wait ended: look again before the prompt.
P_OC_LATER="$TMP/proj-opencode-later"
make_project "$P_OC_LATER" "" $'[roles]\napply = "opencode"'
seed_change "$P_OC_LATER" "oc-later"
git -C "$P_OC_LATER" add openspec/changes/oc-later
git -C "$P_OC_LATER" commit -qm "seed oc-later"
cat >"$STUB/later-list.sh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "session list" ]; then
  [ -f "$P_OC_LATER/.boss/state.json" ] && jq -e '.workers.apply.agent? != null' "$P_OC_LATER/.boss/state.json" >/dev/null 2>&1 || { echo '[]'; exit 0; }
fi
exec "$BIN/opencode" "\$@"
EOF
mkdir -p "$STUB/later-bin"; mv "$STUB/later-list.sh" "$STUB/later-bin/opencode"; chmod +x "$STUB/later-bin/opencode"
out="$(BIN="$STUB/later-bin:$BIN" BOSS_OPENCODE_SESSION_WAIT_MS=0 BOSS_OPENCODE_LATE_SESSION_WAIT_MS=20000 \
  OPENCODE_STUB_SESSION_ID=ses-later OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-now.sh" \
  run_boss dispatch oc-later --project "$P_OC_LATER" --runner opencode)"
check_eq "opencode identity: session after the start wait is found before the prompt" "started" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "opencode identity: session after the start wait recorded" "ses-later" "$(jq -r '.workers.apply.session_id // empty' "$P_OC_LATER/.boss/state.json")"

# Another session that is active in the project directory is never the worker:
# neither an older one nor the bound chat session.
for foreign in older chat; do
  P_OC_FOREIGN="$TMP/proj-opencode-foreign-$foreign"
  make_project "$P_OC_FOREIGN" "" $'[roles]\napply = "opencode"'
  seed_change "$P_OC_FOREIGN" "oc-foreign"
  git -C "$P_OC_FOREIGN" add openspec/changes/oc-foreign
  git -C "$P_OC_FOREIGN" commit -qm "seed oc-foreign"
  created=$(( $(date +%s%3N) - 60000 ))
  if [ "$foreign" = chat ]; then
    created=$(( created + 600000 ))
    mkdir -p "$P_OC_FOREIGN/.boss"
    printf '{"id":"chat-1","pane_id":"pane-chat","kind":"opencode","session_id":"ses-foreign"}\n' >"$P_OC_FOREIGN/.boss/chat.json"
  fi
  : >"$STUB/foreign-api.log"
  out="$(BOSS_OPENCODE_SESSION_WAIT_MS=300 BOSS_OPENCODE_LATE_SESSION_WAIT_MS=300 \
    OPENCODE_STUB_SESSION_ID=ses-foreign OPENCODE_STUB_SESSION_CREATED_MS="$created" \
    OPENCODE_STUB_API_LOG="$STUB/foreign-api.log" OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-now.sh" \
    run_boss dispatch oc-foreign --project "$P_OC_FOREIGN" --runner opencode 2>&1 || true)"
  check_contains "opencode identity: $foreign session is not the worker" "model_mismatch" "$out"
  check_eq "opencode identity: $foreign session not recorded" "" "$(jq -r '.workers.apply.session_id // empty' "$P_OC_FOREIGN/.boss/state.json")"
  check_eq "opencode identity: nothing sent to the $foreign session" "0" "$(grep -c '^post ' "$STUB/foreign-api.log" || true)"
done

P_OC_REUSE="$TMP/proj-opencode-reuse"
make_project "$P_OC_REUSE" "" $'[roles]\napply = "opencode"'
sed -i 's|^command = .*|command = "sleep 3; echo 2 passed, 0 failed"|' "$P_OC_REUSE/boss.toml"
seed_change "$P_OC_REUSE" "oc-reuse"
git -C "$P_OC_REUSE" add openspec/changes/oc-reuse
git -C "$P_OC_REUSE" commit -qm "seed oc-reuse"
git -C "$P_OC_REUSE" checkout -q -b boss/oc-reuse
started_ms=$(( $(date +%s%3N) - 60000 ))
started_iso="$(date '+%Y-%m-%dT%H:%M:%S%z')"
mkdir -p "$P_OC_REUSE/.boss"
jq -n --arg change "oc-reuse" --arg branch "boss/oc-reuse" --arg started "$started_iso" --argjson sms "$started_ms" '
  {version:1, active_change:$change, phase:"apply", branch:$branch, base_branch:"master",
   status:"running", paused:false, stop_requested:false, started_at:$started, updated_at:$started,
   workers:{apply:{role:"apply", agent:"apply-oc-reuse", kind:"opencode", runner:"opencode",
     tab_id:"tab-apply-oc-reuse", pane_id:"pane-1", started_at:$started, started_ms:$sms,
     session_id:null, session_source:null}},
   worker:null, review_worker:null, plan_worker:null, apply_fix_rounds:0,
   review_window_shas:[], pending_fix:null, resume_dispatch:null,
   last_test:null, last_review:null, model:null, next_change:null, derived_from_goal:false,
   active:{change:$change, phase:"apply", branch:$branch, base_branch:"master",
     started_at:$started, worker:null, last_test:null, last_review:null,
     owned_paths:[], owned_fingerprints:{}},
   last_result:{status:"started", change:$change, at:$started}}' >"$P_OC_REUSE/.boss/state.json"
printf '%s\n' "$P_OC_REUSE" >"$HERDR_STUB_CWD_FILE"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_OPENCODE_SESSION_WAIT_MS=500 OPENCODE_STUB_SESSION_ID=ses-reuse \
  OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-now.sh" \
  bash "$ROOT/runtime/bin/boss" run --project "$P_OC_REUSE" --once --json >"$STUB/reuse.out" 2>"$STUB/reuse.err" &
reuse_pid=$!
wait_for_bg "opencode identity: reused worker reaches test gate" '[ -f "$P_OC_REUSE/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_OC_REUSE/.boss/state.json")" = test ]' "$reuse_pid"
run_boss stop --project "$P_OC_REUSE" --json >/dev/null
wait "$reuse_pid" 2>/dev/null || true
check_eq "opencode identity: reused session id backfilled" "ses-reuse" "$(jq -r '.workers.apply.session_id // empty' "$P_OC_REUSE/.boss/state.json")"
check_eq "opencode identity: reused session source backfilled" "opencode" "$(jq -r '.workers.apply.session_source // empty' "$P_OC_REUSE/.boss/state.json")"
check_eq "opencode identity: reuse points worker at role" "apply" "$(jq -r '.worker.role // empty' "$P_OC_REUSE/.boss/state.json")"

P_OC_AFTER="$TMP/proj-opencode-after-prompt"
make_project "$P_OC_AFTER" "" $'[roles]\nplan = "codex"\napply = "opencode"'
python3 - "$P_OC_AFTER/boss.toml" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
text = text.replace('[runners.opencode]\nkind = "opencode"\nmodel = "deepseek/deepseek-flash"\neffort = "max"\n',
                    '[runners.opencode]\nkind = "opencode"\n')
open(path, "w", encoding="utf-8").write(text)
PY
sed -i 's|^command = .*|command = "sleep 3; echo 2 passed, 0 failed"|' "$P_OC_AFTER/boss.toml"
printf -- '- [ ] oc-after — pending\n' >"$P_OC_AFTER/openspec/queue.md"
cat >"$STUB/after-hook.sh" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  *"OpenSpec apply workflow"*) : >"$STUB/session-after-marker" ;;
esac
exit 0
EOF
chmod +x "$STUB/after-hook.sh"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_OPENCODE_SESSION_WAIT_MS=500 HERDR_PROMPT_HOOK="$STUB/after-hook.sh" \
  OPENCODE_STUB_SESSION_ID=ses-after OPENCODE_STUB_SESSION_MARKER="$STUB/session-after-marker" \
  OPENCODE_STUB_SESSION_WAIT_MARKER=1 OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-now.sh" \
  bash "$ROOT/runtime/bin/boss" run --project "$P_OC_AFTER" --once --json >"$STUB/after.out" 2>"$STUB/after.err" &
after_pid=$!
wait_for_bg "opencode identity: prompt-accepted session reaches test gate" '[ -f "$P_OC_AFTER/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_OC_AFTER/.boss/state.json")" = test ]' "$after_pid"
run_boss stop --project "$P_OC_AFTER" --json >/dev/null
wait "$after_pid" 2>/dev/null || true
check_eq "opencode identity: post-prompt backfill records id" "ses-after" "$(jq -r '.workers.apply.session_id // empty' "$P_OC_AFTER/.boss/state.json")"
check_eq "opencode identity: post-prompt backfill source" "opencode" "$(jq -r '.workers.apply.session_source // empty' "$P_OC_AFTER/.boss/state.json")"

new_stub_state opencode-unresolved
P_OC_UNRES="$TMP/proj-opencode-unresolved"
make_project "$P_OC_UNRES" "" $'[roles]\nplan = "codex"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_OC_UNRES/boss.toml"
printf -- '- [ ] oc-unres — pending\n' >"$P_OC_UNRES/openspec/queue.md"
out="$(BOSS_OPENCODE_SESSION_WAIT_MS=0 OPENCODE_STUB_SESSION_WAIT_MARKER=1 \
  run_boss run --project "$P_OC_UNRES" --once --json)"
check_eq "opencode settle: unresolved session fails closed" "model_mismatch" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "opencode settle: unresolved result status" "model_mismatch" "$(printf '%s' "$out" | jq -r '.last_result.status')"
check_eq "opencode settle: unresolved paused" "true" "$(printf '%s' "$out" | jq -r '.paused')"
check_eq "opencode settle: unresolved baseline finished" "null" "$(jq -r '.active.turn_baseline // "null"' "$P_OC_UNRES/.boss/state.json")"
check_eq "opencode settle: unresolved pin failed closed" "failed" "$(jq -r '.model_pin.action // empty' "$P_OC_UNRES/.boss/state.json")"
check_eq "opencode settle: unresolved no apply prompt delivered" "0" "$(grep -c '^agent prompt .*apply-oc-unres' "$HERDR_STUB_LOG" || true)"
check_not_contains "opencode settle: unresolved never ran test gate" "test gate for oc-unres" "$(cat "$P_OC_UNRES/.boss/journal.md")"

new_stub_state opencode-settle-blocks
P_OC_BLOCKS="$TMP/proj-opencode-settle-blocks"
make_project "$P_OC_BLOCKS" "" $'[roles]\nplan = "codex"\napply = "opencode"'
cat >"$STUB/gate-blocks.sh" <<EOF
#!/usr/bin/env bash
if [ -f "$STUB/settled-marker" ]; then echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"
exit 1
EOF
chmod +x "$STUB/gate-blocks.sh"
sed -i "s|^command = .*|command = \"$STUB/gate-blocks.sh\"|" "$P_OC_BLOCKS/boss.toml"
printf -- '- [ ] oc-blocks — pending\n' >"$P_OC_BLOCKS/openspec/queue.md"
cat >"$STUB/oc-api-block.sh" <<EOF
#!/usr/bin/env bash
count_file="\$OPENCODE_STUB_API_COUNT"
now="\$(date +%s%3N)"
if [ -f "$STUB/settled-marker" ]; then
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "\$OPENCODE_STUB_SESSION_ID" "\$now" "\$now"
  exit 0
fi
n=0
[ -f "\$count_file" ] && n="\$(cat "\$count_file" 2>/dev/null || printf 0)"
n=\$((n + 1))
printf '%s\n' "\$n" >"\$count_file"
if [ "\$n" -lt 3 ]; then
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "\$OPENCODE_STUB_SESSION_ID" "\$now" "0"
else
  : >"$STUB/settled-marker"
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "\$OPENCODE_STUB_SESSION_ID" "\$now" "\$now"
fi
EOF
chmod +x "$STUB/oc-api-block.sh"
out="$(BOSS_OPENCODE_SESSION_WAIT_MS=200 \
  HERDR_STUB_START_MARKER="$STUB/blocks-started" \
  OPENCODE_STUB_SESSION_ID=ses-blocks OPENCODE_STUB_SESSION_MARKER="$STUB/blocks-started" \
  OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-block.sh" OPENCODE_STUB_API_COUNT="$STUB/blocks-api.count" \
  run_boss run --project "$P_OC_BLOCKS" --once --json)"
check_eq "opencode settle: busy turn delays test gate" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
blocks_count="$(cat "$STUB/blocks-api.count" 2>/dev/null || printf 0)"
check_eq "opencode settle: busy turn polled to idle" "true" "$([ "${blocks_count:-0}" -ge 3 ] && echo true || echo false)"
check_eq "opencode settle: gate saw settled marker" "present" "$([ -f "$STUB/settled-marker" ] && echo present || echo absent)"

# 20. OpenCode prompt delivery grace: delivery tag, advancing session, lost prompt.
new_stub_state opencode-grace
P_GRACE="$TMP/proj-opencode-grace"
make_project "$P_GRACE" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
out="$(HERDR_STUB_PROMPT_ERROR=agent_prompt_stalled \
  HERDR_STUB_LAST_PROMPT_FILE="$STUB/last-grace-prompt" HERDR_STUB_PANE_SHOW_LAST_PROMPT=1 \
  BOSS_AGENT_PROMPT_GRACE_MS=500 \
  run_boss plan start grace-tag --project "$P_GRACE" --runner opencode)"
check_eq "prompt grace: visible tag accepted" "started" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "prompt grace: visible tag single submission" "1" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"

new_stub_state opencode-grace-session
P_GRACE_S="$TMP/proj-opencode-grace-session"
make_project "$P_GRACE_S" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
cat >"$STUB/oc-api-now.sh" <<'EOF'
#!/usr/bin/env bash
now="$(date +%s%3N)"
printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "$OPENCODE_STUB_SESSION_ID" "$now" "$now"
EOF
chmod +x "$STUB/oc-api-now.sh"
out="$(HERDR_STUB_PROMPT_ERROR=agent_prompt_stalled \
  HERDR_STUB_START_MARKER="$STUB/adv-started" \
  OPENCODE_STUB_SESSION_ID=ses-adv OPENCODE_STUB_SESSION_MARKER="$STUB/adv-started" \
  OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-now.sh" \
  BOSS_AGENT_PROMPT_GRACE_MS=500 \
  run_boss plan start grace-adv --project "$P_GRACE_S" --runner opencode)"
check_eq "prompt grace: advancing session accepted" "started" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "prompt grace: advancing session single submission" "1" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"

new_stub_state opencode-grace-lost
P_GRACE_L="$TMP/proj-opencode-grace-lost"
make_project "$P_GRACE_L" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
err="$(HERDR_STUB_PROMPT_ERROR=agent_prompt_stalled \
  BOSS_AGENT_PROMPT_GRACE_MS=50 \
  run_boss_fail plan start grace-lost --project "$P_GRACE_L" --runner opencode 2>&1)"; rc=$?
check_eq "prompt grace: lost prompt rejected" "1" "$rc"
check_contains "prompt grace: lost prompt token" "prompt_failed" "$err"
check_eq "prompt grace: lost prompt single submission" "1" "$(grep -c '^agent prompt ' "$HERDR_STUB_LOG" || true)"

# 21. Role-scoped worker model/session state updates.
new_stub_state role-scope
P_ROLE="$TMP/proj-role-scope"
make_project "$P_ROLE"
mkdir -p "$P_ROLE/.boss"
jq -n '
  {version:1, active_change:"rs", phase:"review", branch:"boss/rs", status:"running",
   workers:{
     review:{role:"review", agent:"review-rs", kind:"codex", runner:"codex",
       session_id:"ses-review", session_source:"herdr",
       model:{declared:"gpt-6.2-sol", status:"confirmed"}},
     apply:{role:"apply", agent:"apply-rs", kind:"opencode", runner:"opencode",
       session_id:"ses-apply", session_source:"opencode",
       model:{declared:"deepseek/deepseek-flash", status:"confirmed"}}
   },
   worker:{role:"review", agent:"review-rs", kind:"codex", runner:"codex",
     session_id:"ses-review", session_source:"herdr",
     model:{declared:"gpt-6.2-sol", status:"confirmed"}}}' >"$P_ROLE/.boss/state.json"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; verify_worker_model "$2" apply "{\"kind\":\"opencode\",\"model\":\"deepseek/deepseek-flash\",\"effort\":\"max\"}" "2026-01-01T00:00:00+0000" "" >/dev/null; state_update_worker_session "$2" apply "ses-new-apply" "opencode"' \
  _ "$ROOT" "$P_ROLE" 2>/dev/null
check_eq "role scope: review model preserved" "gpt-6.2-sol" "$(jq -r '.workers.review.model.declared' "$P_ROLE/.boss/state.json")"
check_eq "role scope: review session preserved" "ses-review" "$(jq -r '.workers.review.session_id' "$P_ROLE/.boss/state.json")"
check_eq "role scope: review role preserved" "review" "$(jq -r '.workers.review.role' "$P_ROLE/.boss/state.json")"
check_eq "role scope: review pointer not overwritten" "review" "$(jq -r '.worker.role' "$P_ROLE/.boss/state.json")"
check_eq "role scope: review pointer session preserved" "ses-review" "$(jq -r '.worker.session_id' "$P_ROLE/.boss/state.json")"
check_eq "role scope: apply session updated" "ses-new-apply" "$(jq -r '.workers.apply.session_id' "$P_ROLE/.boss/state.json")"

# 22. Late OpenCode edits stay owned and the test gate waits for settlement.
new_stub_state opencode-late-edit
P_LATE_EDIT="$TMP/proj-opencode-late-edit"
make_project "$P_LATE_EDIT" "" $'[roles]\nplan = "codex"\napply = "opencode"'
cat >"$STUB/gate-late-edit.sh" <<EOF
#!/usr/bin/env bash
if [ -f "$STUB/late-settled" ]; then sleep 3; echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"
exit 1
EOF
chmod +x "$STUB/gate-late-edit.sh"
sed -i "s|^command = .*|command = \"$STUB/gate-late-edit.sh\"|" "$P_LATE_EDIT/boss.toml"
printf -- '- [ ] late-edit — pending\n' >"$P_LATE_EDIT/openspec/queue.md"
cat >"$STUB/late-hook.sh" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  *"OpenSpec apply workflow"*)
    ( sleep 0.2; printf 'late worker edit\n' >>"\$2/late.txt" ) >/dev/null 2>&1 &
    ;;
esac
exit 0
EOF
chmod +x "$STUB/late-hook.sh"
cat >"$STUB/oc-api-late.sh" <<EOF
#!/usr/bin/env bash
now="\$(date +%s%3N)"
if ! grep -q "OpenSpec apply workflow" "$STUB/late-prompt" 2>/dev/null; then
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "\$OPENCODE_STUB_SESSION_ID" "\$now" "\$now"
  exit 0
fi
if [ -f "\$OPENCODE_STUB_LATE_FILE" ]; then
  : >"$STUB/late-settled"
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "\$OPENCODE_STUB_SESSION_ID" "\$now" "\$now"
else
  printf '{"data":{"id":"%s","model":{"id":"deepseek-flash","providerID":"deepseek","variant":"max"},"time":{"busy":%s,"idle":%s}}}\n' "\$OPENCODE_STUB_SESSION_ID" "\$now" "0"
fi
EOF
chmod +x "$STUB/oc-api-late.sh"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BOSS_OPENCODE_SESSION_WAIT_MS=200 HERDR_PROMPT_HOOK="$STUB/late-hook.sh" \
  HERDR_STUB_LAST_PROMPT_FILE="$STUB/late-prompt" \
  HERDR_STUB_START_MARKER="$STUB/late-edit-started" \
  OPENCODE_STUB_SESSION_ID=ses-late-edit OPENCODE_STUB_SESSION_MARKER="$STUB/late-edit-started" \
  OPENCODE_STUB_API_SCRIPT="$STUB/oc-api-late.sh" OPENCODE_STUB_LATE_FILE="$P_LATE_EDIT/late.txt" \
  bash "$ROOT/runtime/bin/boss" run --project "$P_LATE_EDIT" --once --json >"$STUB/late-edit.out" 2>"$STUB/late-edit.err" &
late_pid=$!
wait_for_bg "late edit: test gate starts only after settled edit" '[ -f "$P_LATE_EDIT/.boss/state.json" ] && [ "$(jq -r ".phase // empty" "$P_LATE_EDIT/.boss/state.json")" = test ] && [ -f "$P_LATE_EDIT/late.txt" ]' "$late_pid"
run_boss stop --project "$P_LATE_EDIT" --json >/dev/null
wait "$late_pid" 2>/dev/null || true
check_eq "late edit: late file owned" "late.txt" "$(jq -r '.active.owned_paths[0] // empty' "$P_LATE_EDIT/.boss/state.json")"
check_eq "late edit: late file fingerprint recorded" "40" "$(jq -r '.active.owned_fingerprints["late.txt"] // "" | length' "$P_LATE_EDIT/.boss/state.json")"
out="$(run_boss resume --project "$P_LATE_EDIT" --once --json)"
check_eq "late edit: resume does not dirty-pause" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "late edit: late edit archived" "late worker edit" "$(git -C "$P_LATE_EDIT" show "$(git -C "$P_LATE_EDIT" branch --show-current):late.txt" 2>/dev/null | tr -d '\n')"

# 23. Failed OpenCode prompt finishes ownership before pause and resume passes
# the dirty guard.
new_stub_state opencode-prompt-fail-loop
P_PFAIL="$TMP/proj-opencode-prompt-fail-loop"
make_project "$P_PFAIL" "" $'[roles]\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PFAIL/boss.toml"
seed_change "$P_PFAIL" "pfail"
git -C "$P_PFAIL" add openspec/changes/pfail
git -C "$P_PFAIL" commit -qm "seed pfail"
seed_quota_active_state "$P_PFAIL" "pfail" apply
out="$(HERDR_STUB_PROMPT_ERROR=agent_prompt_stalled \
  HERDR_STUB_PROMPT_ERROR_FILE="$P_PFAIL/partial.txt" BOSS_AGENT_PROMPT_GRACE_MS=50 \
  run_boss run --project "$P_PFAIL" --once --json)"; rc=$?
check_eq "prompt fail loop: run exits zero with paused outcome" "0" "$rc"
check_eq "prompt fail loop: outcome prompt_failed" "prompt_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "prompt fail loop: baseline finished" "null" "$(jq -r '.active.turn_baseline // "null"' "$P_PFAIL/.boss/state.json")"
check_eq "prompt fail loop: partial edit owned" "partial.txt" "$(jq -r '.active.owned_paths[0] // empty' "$P_PFAIL/.boss/state.json")"
out="$(run_boss resume --project "$P_PFAIL" --once --json)"
check_eq "prompt fail loop: resume passes dirty guard" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"

# 24. Resumable test-fix and review budgets with distinct-window counters.
new_stub_state budget-test-fix
P_BUDGET_TEST="$TMP/proj-budget-test"
make_project "$P_BUDGET_TEST" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
cat >"$STUB/gate-test.sh" <<EOF
#!/usr/bin/env bash
count_file="$STUB/test-gate-count"
n=0
[ -f "\$count_file" ] && n="\$(cat "\$count_file")"
n=\$((n + 1))
printf '%s\n' "\$n" >"\$count_file"
if [ -f "\$PWD/fixed" ]; then echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"
exit 1
EOF
chmod +x "$STUB/gate-test.sh"
sed -i "s|^command = .*|command = \"$STUB/gate-test.sh\"|" "$P_BUDGET_TEST/boss.toml"
printf -- '- [ ] budget-test — pending\n' >"$P_BUDGET_TEST/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_BUDGET_TEST" --once --json)"
check_eq "budget test: pause after limit" "tests_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "budget test: run reports limits apply" "1" "$(printf '%s' "$out" | jq -r '.limits.max_apply_fix_rounds')"
check_eq "budget test: run reports budget counter" "1/1" "$(printf '%s' "$out" | jq -r '"\(.budgets.apply_fix_rounds)/\(.budgets.max_apply_fix_rounds)"')"
check_eq "budget test: result limit" "1" "$(printf '%s' "$out" | jq -r '.last_result.limit // empty')"
check_eq "budget test: result counter" "1" "$(printf '%s' "$out" | jq -r '.last_result.fix_rounds // empty')"
check_eq "budget test: pending fix stored" "tests_failed" "$(jq -r '.pending_fix.kind // empty' "$P_BUDGET_TEST/.boss/state.json")"
check_eq "budget test: two gates before first pause" "2" "$(cat "$STUB/test-gate-count")"
check_contains "budget test: journal names limit" "budget pause for budget-test: test-fix window 1/1 exhausted; effective limit max_apply_fix_rounds=1" "$(cat "$P_BUDGET_TEST/.boss/journal.md")"
# Non-resume restart with an open request does no work at all.
budget_req_id="$(jq -r '.pending_request.id // empty' "$P_BUDGET_TEST/.boss/state.json")"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_BUDGET_TEST" --once --json)"
check_eq "budget test: plain run returns pending_operator_request" "pending_operator_request" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "budget test: plain run keeps request id" "$budget_req_id" "$(printf '%s' "$out" | jq -r '.pending_request.id')"
check_eq "budget test: plain run re-gated not once" "2" "$(cat "$STUB/test-gate-count")"
check_eq "budget test: plain run keeps counter" "1" "$(jq -r '.apply_fix_rounds' "$P_BUDGET_TEST/.boss/state.json")"
# Explicit resume starts a fresh window, dispatches stored failure directly and
# hard-stops again when the fresh window is exhausted.
out="$(HERDR_NEVER_FIX=1 run_boss resume --project "$P_BUDGET_TEST" --once --json)"
check_eq "budget test: fresh window stops again" "tests_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "budget test: resume skipped gate before fix" "3" "$(cat "$STUB/test-gate-count")"
check_contains "budget test: resume journal" "resuming stored test failure for budget-test; sending fix prompt without re-running the gate" "$(cat "$P_BUDGET_TEST/.boss/journal.md")"
check_eq "budget test: default resume records source resume" "resume" "$(jq -r '.last_request.answer.source // empty' "$P_BUDGET_TEST/.boss/state.json")"
check_eq "budget test: default resume choice continue" "continue" "$(jq -r '.last_request.answer.choice // empty' "$P_BUDGET_TEST/.boss/state.json")"
check_eq "budget test: new request has new id" "true" "$([ "$(jq -r '.pending_request.id // empty' "$P_BUDGET_TEST/.boss/state.json")" != "$budget_req_id" ] && echo true || echo false)"
# The next explicit resume sends the stored failure, the fix works and the loop
# advances to commit/archive.
out="$(run_boss resume --project "$P_BUDGET_TEST" --once --json)"
check_eq "budget test: successful resume archives" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "budget test: total gates after successful resume" "4" "$(cat "$STUB/test-gate-count")"
job_budget_journal="$(cat "$P_BUDGET_TEST/.boss/journal.md")"
check_contains "budget test: successful resume journal" "resuming stored test failure for budget-test" "$job_budget_journal"

# 4.1: a green gate resets the fix counter so a later failure gets a full budget.
new_stub_state reset-door
P_RESET="$TMP/proj-budget-reset"
make_project "$P_RESET" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5' $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
cat >"$STUB/gate-reset.sh" <<EOF
#!/usr/bin/env bash
count_file="$STUB/reset-gate-count"
n=0
[ -f "\$count_file" ] && n="\$(cat "\$count_file")"
n=\$((n + 1))
printf '%s\n' "\$n" >"\$count_file"
if [ "\$n" -eq 2 ] || [ "\$n" -eq 4 ]; then echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"
exit 1
EOF
chmod +x "$STUB/gate-reset.sh"
sed -i "s|^command = .*|command = \"$STUB/gate-reset.sh\"|" "$P_RESET/boss.toml"
printf -- '- [ ] reset-one — pending\n' >"$P_RESET/openspec/queue.md"
out="$(HERDR_REVIEW_FINDINGS=1 BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-missing" \
  run_boss run --project "$P_RESET" --once --json)"
check_eq "budget reset: green gate resets fix counter" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
reset_journal="$(cat "$P_RESET/.boss/journal.md")"
check_eq "budget reset: test-fix prompt sent twice" "2" "$(grep -c 'returning fail test gate for reset-one' "$P_RESET/.boss/journal.md" || true)"
check_eq "budget reset: second window starts at round 1" "2" "$(grep -c 'returning fail test gate for reset-one to the apply worker (round 1/1)' "$P_RESET/.boss/journal.md" || true)"
check_contains "budget reset: final gate passed" "test gate for reset-one: pass" "$reset_journal"

# 4.2/4.3: review limit retains findings, explicit resume dispatches stored
# findings without re-reviewing, and a fresh window reaching the limit stops again.
new_stub_state review-resume
P_REV="$TMP/proj-review-resume"
make_project "$P_REV" $'[limits]\nmax_apply_fix_rounds = 3\nmax_review_rounds = 1' $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_REV/boss.toml"
mkdir -p "$STUB/claude"
printf '{"type":"assistant","sessionId":"ses-stub","message":{"model":"claude-opus-5-5"}}\n' >"$STUB/claude/ses-stub.jsonl"
printf -- '- [ ] review-resume — pending\n' >"$P_REV/openspec/queue.md"
out="$(HERDR_REVIEW_FINDINGS=1 HERDR_REVIEW_FINDINGS_COUNT=2 BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude" \
  run_boss run --project "$P_REV" --once --json)"
check_eq "review budget: pause at review limit" "review_findings" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "review budget: findings retained" "Fix the review bug" "$(printf '%s' "$out" | jq -r '.last_result.findings[0]')"
check_eq "review budget: window counter and limit" "1/1" "$(printf '%s' "$out" | jq -r '"\(.last_result.window_round)/\(.last_result.limit)"')"
check_eq "review budget: pending findings stored" "review_findings" "$(jq -r '.pending_fix.kind // empty' "$P_REV/.boss/state.json")"
check_contains "review budget: journal names limit" "budget pause for review-resume: review window 1/1 exhausted; effective limit max_review_rounds=1" "$(cat "$P_REV/.boss/journal.md")"
check_eq "review budget: one review before resume" "1" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
out="$(HERDR_REVIEW_FINDINGS=1 HERDR_REVIEW_FINDINGS_COUNT=2 BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude" \
  run_boss resume --project "$P_REV" --once --json)"
check_eq "review budget: fresh window reaches limit again" "review_findings" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "review budget: resume did not re-review same commit" "2" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
check_eq "review budget: review fix prompt sent on resume" "1" "$(grep -c '^review-fix$' "$HERDR_STUB_LOG" || true)"
check_contains "review budget: resume journal" "resuming stored review findings for review-resume; sending fix prompt without re-reviewing the commit" "$(cat "$P_REV/.boss/journal.md")"
check_eq "review budget: monotonic round vs window" "2" "$(jq -r '.last_review.round' "$P_REV/.boss/state.json")"
check_eq "review budget: distinct window count after reset" "1" "$(jq -r '.last_review.window_round' "$P_REV/.boss/state.json")"
out="$(BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude" run_boss resume --project "$P_REV" --once --json)"
check_eq "review budget: clean review archives" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"

# Repeated manual review of the same commit does not increase the window count.
new_stub_state review-same-sha
P_RSHA="$TMP/proj-review-same-sha"
make_project "$P_RSHA" "" $'[roles]\nplan = "codex"\napply = "opencode"\nreview = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_RSHA/boss.toml"
printf 'seed\n' >"$P_RSHA/src.txt"
git -C "$P_RSHA" add src.txt
git -C "$P_RSHA" commit -qm "seed"
seed_change "$P_RSHA" "same-sha"
git -C "$P_RSHA" add openspec/changes/same-sha
git -C "$P_RSHA" commit -qm "seed change"
run_boss review start same-sha --project "$P_RSHA" >/dev/null
run_boss review start same-sha --project "$P_RSHA" >/dev/null
check_eq "review budget: same commit window count stays one" "1" "$(jq -r '(.review_window_shas // []) | unique | length' "$P_RSHA/.boss/state.json")"
check_eq "review budget: same commit last window round stays one" "1" "$(jq -r '.last_review.window_round' "$P_RSHA/.boss/state.json")"
check_eq "review budget: monotonic review round increments" "2" "$(jq -r '.last_review.round' "$P_RSHA/.boss/state.json")"

finish_case
