#!/usr/bin/env bash
# Regression case: request-lifecycle
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 27. Request lifecycle with plain run, explicit resume, stop, restart and
# stale ids.
new_stub_state operator-lifecycle
cat >"$STUB/lc-gate.sh" <<EOF
#!/usr/bin/env bash
count_file="$STUB/lc-gate-count"
n=0; [ -f "\$count_file" ] && n="\$(cat "\$count_file")"
n=\$((n + 1)); printf '%s\n' "\$n" >"\$count_file"
if [ -f "\$PWD/fixed" ]; then echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"; exit 1
EOF
chmod +x "$STUB/lc-gate.sh"
P_LC_T="$TMP/proj-lc-test"
make_project "$P_LC_T" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
sed -i "s|^command = .*|command = \"$STUB/lc-gate.sh\"|" "$P_LC_T/boss.toml"
printf -- '- [ ] lc-test — pending\n' >"$P_LC_T/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_LC_T" --once --json)"
lc_id1="$(jq -r '.pending_request.id // empty' "$P_LC_T/.boss/state.json")"
lc_gates="$(cat "$STUB/lc-gate-count")"
lc_herdr="$(wc -l <"$HERDR_STUB_LOG" | tr -d ' ')"
lc_state_hash="$(sha256sum "$P_LC_T/.boss/state.json" | cut -d' ' -f1)"
lc_journal_hash="$(sha256sum "$P_LC_T/.boss/journal.md" | cut -d' ' -f1)"
lc_plain="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_LC_T" --once --json)"
check_eq "or lifecycle: plain run pending outcome" "pending_operator_request" "$(printf '%s' "$lc_plain" | jq -r '.outcome')"
check_eq "or lifecycle: plain run status paused" "paused" "$(printf '%s' "$lc_plain" | jq -r '.status')"
check_eq "or lifecycle: plain run paused true" "true" "$(printf '%s' "$lc_plain" | jq -r '.paused')"
check_eq "or lifecycle: plain run returns request" "$lc_id1" "$(printf '%s' "$lc_plain" | jq -r '.pending_request.id')"
check_eq "or lifecycle: plain run gates untouched" "$lc_gates" "$(cat "$STUB/lc-gate-count")"
check_eq "or lifecycle: plain run workers untouched" "$lc_herdr" "$(wc -l <"$HERDR_STUB_LOG" | tr -d ' ')"
check_eq "or lifecycle: plain run counter untouched" "1" "$(jq -r '.apply_fix_rounds' "$P_LC_T/.boss/state.json")"
check_eq "or lifecycle: plain run pending_fix untouched" "tests_failed" "$(jq -r '.pending_fix.kind' "$P_LC_T/.boss/state.json")"
check_eq "or lifecycle: plain run state unchanged" "$lc_state_hash" "$(sha256sum "$P_LC_T/.boss/state.json" | cut -d' ' -f1)"
check_eq "or lifecycle: plain run journal unchanged" "$lc_journal_hash" "$(sha256sum "$P_LC_T/.boss/journal.md" | cut -d' ' -f1)"
run_boss answer "$lc_id1" continue --project "$P_LC_T" --json >/dev/null
lc_answered_hash="$(sha256sum "$P_LC_T/.boss/state.json" | cut -d' ' -f1)"
lc_answered_journal_hash="$(sha256sum "$P_LC_T/.boss/journal.md" | cut -d' ' -f1)"
lc_plain_ans="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_LC_T" --once --json)"
check_eq "or lifecycle: answered pending plain run outcome" "pending_operator_request" "$(printf '%s' "$lc_plain_ans" | jq -r '.outcome')"
check_eq "or lifecycle: answered pending request status" "answered" "$(printf '%s' "$lc_plain_ans" | jq -r '.pending_request.status')"
check_eq "or lifecycle: answered pending state unchanged" "$lc_answered_hash" "$(sha256sum "$P_LC_T/.boss/state.json" | cut -d' ' -f1)"
check_eq "or lifecycle: answered pending journal unchanged" "$lc_answered_journal_hash" "$(sha256sum "$P_LC_T/.boss/journal.md" | cut -d' ' -f1)"
# Explicit resume consumes continue, resets the window, dispatches the stored
# failure without re-gating first, and pauses again at the fresh limit.
out="$(HERDR_NEVER_FIX=1 run_boss resume --project "$P_LC_T" --once --json)"
lc_id2="$(jq -r '.pending_request.id // empty' "$P_LC_T/.boss/state.json")"
check_eq "or lifecycle: continue resume outcome" "tests_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or lifecycle: continue resume new id" "true" "$([ -n "$lc_id2" ] && [ "$lc_id2" != "$lc_id1" ] && echo true || echo false)"
check_eq "or lifecycle: continue skipped pre-fix gate" "3" "$(cat "$STUB/lc-gate-count")"
check_eq "or lifecycle: continue last_request id" "$lc_id1" "$(jq -r '.last_request.id' "$P_LC_T/.boss/state.json")"
check_eq "or lifecycle: continue last_request answer" "continue|answer|consumed" "$(jq -r '"\(.last_request.answer.choice)|\(.last_request.answer.source)|\(.last_request.resolution)"' "$P_LC_T/.boss/state.json")"
check_contains "or lifecycle: continue consumed journal" "operator request $lc_id1 consumed: choice=continue (source answer)" "$(cat "$P_LC_T/.boss/journal.md")"
# Inspect clears the request, records it and stays paused without work.
run_boss answer "$lc_id2" inspect --project "$P_LC_T" --json >/dev/null
lc_gates_before_inspect="$(cat "$STUB/lc-gate-count")"
out="$(run_boss resume --project "$P_LC_T" --once --json)"
check_eq "or lifecycle: inspect outcome" "operator_inspect" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or lifecycle: inspect cleared request" "null" "$(jq -r '.pending_request // "null"' "$P_LC_T/.boss/state.json")"
check_eq "or lifecycle: inspect last_request choice" "inspect|consumed" "$(jq -r '"\(.last_request.answer.choice)|\(.last_request.resolution)"' "$P_LC_T/.boss/state.json")"
check_eq "or lifecycle: inspect stayed paused" "true" "$(jq -r '.paused' "$P_LC_T/.boss/state.json")"
check_eq "or lifecycle: inspect preserved pending_fix" "tests_failed" "$(jq -r '.pending_fix.kind' "$P_LC_T/.boss/state.json")"
check_eq "or lifecycle: inspect no work gates" "$lc_gates_before_inspect" "$(cat "$STUB/lc-gate-count")"
check_eq "or lifecycle: inspect no archive" "0" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_contains "or lifecycle: inspect consumed journal" "choice=inspect (source answer); outcome operator_inspect" "$(cat "$P_LC_T/.boss/journal.md")"
lc_after_inspect_hash="$(sha256sum "$P_LC_T/.boss/state.json" | cut -d' ' -f1)"
err="$(run_boss_fail answer "$lc_id2" continue --project "$P_LC_T" --json 2>&1)"; rc=$?
check_eq "or lifecycle: consumed id rejected without pending" "1" "$rc"
check_contains "or lifecycle: consumed id request_not_found" "request_not_found" "$err"
check_eq "or lifecycle: consumed id state unchanged" "$lc_after_inspect_hash" "$(sha256sum "$P_LC_T/.boss/state.json" | cut -d' ' -f1)"
# Resume without a request still preserves the old budget resume behaviour.
out="$(run_boss resume --project "$P_LC_T" --once --json)"
check_eq "or lifecycle: resume after inspect finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or lifecycle: resume after inspect archived one" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"

# Explicit resume on an unanswered non-budget request records retry/source
# resume and preserves the old one-command behaviour.
P_LC_DIRTY="$TMP/proj-lc-dirty-retry"
make_project "$P_LC_DIRTY"
printf -- '- [ ] lc-dirty — pending\n' >"$P_LC_DIRTY/openspec/queue.md"
printf 'dirty\n' >"$P_LC_DIRTY/lc-dirty.txt"
out="$(run_boss run --project "$P_LC_DIRTY" --once --json)"
lc_dirty_id="$(jq -r '.pending_request.id // empty' "$P_LC_DIRTY/.boss/state.json")"
rm -f "$P_LC_DIRTY/lc-dirty.txt"
out="$(run_boss resume --project "$P_LC_DIRTY" --once --json)"
check_eq "or lifecycle: dirty default resume finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or lifecycle: dirty default resume archived" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "or lifecycle: dirty default resume last_request" "$lc_dirty_id|retry|resume|consumed" "$(jq -r '"\(.last_request.id)|\(.last_request.answer.choice)|\(.last_request.answer.source)|\(.last_request.resolution)"' "$P_LC_DIRTY/.boss/state.json")"
check_eq "or lifecycle: dirty default resume cleared request" "null" "$(jq -r '.pending_request // "null"' "$P_LC_DIRTY/.boss/state.json")"

# Answered retry resumes the paused phase.
P_LC_RETRY="$TMP/proj-lc-answered-retry"
make_project "$P_LC_RETRY"
printf -- '- [ ] lc-retry — pending\n' >"$P_LC_RETRY/openspec/queue.md"
printf 'dirty\n' >"$P_LC_RETRY/lc-retry.txt"
out="$(run_boss run --project "$P_LC_RETRY" --once --json)"
lc_retry_id="$(jq -r '.pending_request.id // empty' "$P_LC_RETRY/.boss/state.json")"
rm -f "$P_LC_RETRY/lc-retry.txt"
run_boss answer "$lc_retry_id" retry --project "$P_LC_RETRY" --json >/dev/null
out="$(run_boss resume --project "$P_LC_RETRY" --once --json)"
check_eq "or lifecycle: answered retry finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or lifecycle: answered retry last_request" "retry|answer|consumed" "$(jq -r '"\(.last_request.answer.choice)|\(.last_request.answer.source)|\(.last_request.resolution)"' "$P_LC_RETRY/.boss/state.json")"

# Non-budget inspect stays paused and preserves the cause.
P_LC_DI="$TMP/proj-lc-dirty-inspect"
make_project "$P_LC_DI"
printf -- '- [ ] lc-di — pending\n' >"$P_LC_DI/openspec/queue.md"
printf 'dirty\n' >"$P_LC_DI/lc-di.txt"
out="$(run_boss run --project "$P_LC_DI" --once --json)"
lc_di_id="$(jq -r '.pending_request.id // empty' "$P_LC_DI/.boss/state.json")"
run_boss answer "$lc_di_id" inspect --project "$P_LC_DI" --json >/dev/null
out="$(run_boss resume --project "$P_LC_DI" --once --json)"
check_eq "or lifecycle: non-budget inspect outcome" "operator_inspect" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or lifecycle: non-budget inspect pending null" "null" "$(jq -r '.pending_request // "null"' "$P_LC_DI/.boss/state.json")"
check_eq "or lifecycle: non-budget inspect last_request" "inspect|consumed" "$(jq -r '"\(.last_request.answer.choice)|\(.last_request.resolution)"' "$P_LC_DI/.boss/state.json")"
check_eq "or lifecycle: non-budget inspect keeps dirty state" "dirty_workspace" "$(jq -r '.last_result.status' "$P_LC_DI/.boss/state.json")"
check_contains "or lifecycle: non-budget inspect keeps dirty file" "dirty" "$(cat "$P_LC_DI/lc-di.txt")"

# Consuming a decision and immediately hitting the dirty guard creates a new
# request with a new id.
P_LC_NEW="$TMP/proj-lc-new-id"
make_project "$P_LC_NEW" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
rm -f "$STUB/lc-gate-count"
sed -i "s|^command = .*|command = \"$STUB/lc-gate.sh\"|" "$P_LC_NEW/boss.toml"
printf -- '- [ ] lc-new — pending\n' >"$P_LC_NEW/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_LC_NEW" --once --json)"
lc_new_id1="$(jq -r '.pending_request.id // empty' "$P_LC_NEW/.boss/state.json")"
printf 'operator dirty\n' >"$P_LC_NEW/lc-operator-dirty.txt"
run_boss answer "$lc_new_id1" continue --project "$P_LC_NEW" --json >/dev/null
out="$(HERDR_NEVER_FIX=1 run_boss resume --project "$P_LC_NEW" --once --json)"
lc_new_id2="$(jq -r '.pending_request.id // empty' "$P_LC_NEW/.boss/state.json")"
check_eq "or lifecycle: dirty guard after consume outcome" "dirty_workspace" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or lifecycle: dirty guard after consume new request id" "true" "$([ -n "$lc_new_id2" ] && [ "$lc_new_id2" != "$lc_new_id1" ] && echo true || echo false)"
check_eq "or lifecycle: dirty guard after consume kind" "dirty_workspace" "$(jq -r '.pending_request.kind' "$P_LC_NEW/.boss/state.json")"
check_eq "or lifecycle: dirty guard after consume last_request" "$lc_new_id1|continue|answer" "$(jq -r '"\(.last_request.id)|\(.last_request.answer.choice)|\(.last_request.answer.source)"' "$P_LC_NEW/.boss/state.json")"
check_eq "or lifecycle: dirty guard after consume pending_fix kept" "tests_failed" "$(jq -r '.pending_fix.kind' "$P_LC_NEW/.boss/state.json")"
check_eq "or lifecycle: dirty guard after consume no gate" "2" "$(cat "$STUB/lc-gate-count")"
rm -f "$P_LC_NEW/lc-operator-dirty.txt"
run_boss answer "$lc_new_id2" retry --project "$P_LC_NEW" --json >/dev/null
out="$(run_boss resume --project "$P_LC_NEW" --once --json)"
check_eq "or lifecycle: retry after dirty guard finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or lifecycle: retry after dirty guard archived" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
check_eq "or lifecycle: retry after dirty guard cleared" "null" "$(jq -r '.pending_request // "null"' "$P_LC_NEW/.boss/state.json")"
check_eq "or lifecycle: retry after dirty guard last_request" "$lc_new_id2|retry|answer|consumed" "$(jq -r '"\(.last_request.id)|\(.last_request.answer.choice)|\(.last_request.answer.source)|\(.last_request.resolution)"' "$P_LC_NEW/.boss/state.json")"

# Pending request and answer survive process restarts with the same id; a stale
# answer id cannot match a newer request.
P_LC_RESTART="$TMP/proj-lc-restart"
make_project "$P_LC_RESTART" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
rm -f "$STUB/lc-gate-count"
sed -i "s|^command = .*|command = \"$STUB/lc-gate.sh\"|" "$P_LC_RESTART/boss.toml"
printf -- '- [ ] lc-restart — pending\n' >"$P_LC_RESTART/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_LC_RESTART" --once --json)"
lc_rs_id1="$(jq -r '.pending_request.id // empty' "$P_LC_RESTART/.boss/state.json")"
lc_rs_choices="$(jq -c '[.pending_request.choices[].id]' "$P_LC_RESTART/.boss/state.json")"
lc_rs_view="$(run_boss request --project "$P_LC_RESTART" --json)"
check_eq "or restart: request id persists" "$lc_rs_id1" "$(printf '%s' "$lc_rs_view" | jq -r '.pending_request.id')"
check_eq "or restart: choices persist" "$lc_rs_choices" "$(printf '%s' "$lc_rs_view" | jq -c '[.pending_request.choices[].id]')"
run_boss answer "$lc_rs_id1" continue-extra --extra-rounds 2 --project "$P_LC_RESTART" --json >/dev/null
lc_rs_answer="$(jq -c '.pending_request.answer' "$P_LC_RESTART/.boss/state.json")"
lc_rs_plain="$(run_boss run --project "$P_LC_RESTART" --once --json)"
lc_rs_view2="$(run_boss request --project "$P_LC_RESTART" --json)"
check_eq "or restart: plain run still pending_operator_request" "pending_operator_request" "$(printf '%s' "$lc_rs_plain" | jq -r '.outcome')"
check_eq "or restart: answered id persists" "$lc_rs_id1" "$(printf '%s' "$lc_rs_view2" | jq -r '.pending_request.id')"
check_eq "or restart: answered status persists" "answered" "$(printf '%s' "$lc_rs_view2" | jq -r '.pending_request.status')"
check_eq "or restart: answer persists" "$lc_rs_answer" "$(printf '%s' "$lc_rs_view2" | jq -c '.pending_request.answer')"
out="$(HERDR_NEVER_FIX=1 run_boss resume --project "$P_LC_RESTART" --once --json)"
lc_rs_id2="$(jq -r '.pending_request.id // empty' "$P_LC_RESTART/.boss/state.json")"
check_eq "or restart: resume consumed once and paused again" "tests_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or restart: newer request has new id" "true" "$([ -n "$lc_rs_id2" ] && [ "$lc_rs_id2" != "$lc_rs_id1" ] && echo true || echo false)"
check_eq "or restart: continue-extra total gates" "4" "$(cat "$STUB/lc-gate-count")"
check_eq "or restart: override active after resume" "3" "$(jq -r '.budget_overrides.tests_failed.effective_limit' "$P_LC_RESTART/.boss/state.json")"
lc_rs_hash="$(sha256sum "$P_LC_RESTART/.boss/state.json" | cut -d' ' -f1)"
err="$(run_boss_fail answer "$lc_rs_id1" continue --project "$P_LC_RESTART" --json 2>&1)"; rc=$?
check_eq "or restart: stale answer id rejected" "1" "$rc"
check_contains "or restart: stale answer token" "request_not_found" "$err"
check_eq "or restart: stale answer state unchanged" "$lc_rs_hash" "$(sha256sum "$P_LC_RESTART/.boss/state.json" | cut -d' ' -f1)"

# Stop cancels a pending request and keeps active/pending-fix state.
P_STOP_OR="$TMP/proj-stop-or"
make_project "$P_STOP_OR" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
rm -f "$STUB/lc-gate-count"
sed -i "s|^command = .*|command = \"$STUB/lc-gate.sh\"|" "$P_STOP_OR/boss.toml"
printf -- '- [ ] stop-or — pending\n' >"$P_STOP_OR/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_STOP_OR" --once --json)"
stop_or_id="$(jq -r '.pending_request.id // empty' "$P_STOP_OR/.boss/state.json")"
stop_or_gates="$(cat "$STUB/lc-gate-count")"
stop_or_out="$(run_boss stop --project "$P_STOP_OR" --json)"
check_eq "or stop: cancelled request id reported" "$stop_or_id" "$(printf '%s' "$stop_or_out" | jq -r '.cancelled_request_id // empty')"
check_eq "or stop: pending request cleared" "null" "$(jq -r '.pending_request // "null"' "$P_STOP_OR/.boss/state.json")"
check_eq "or stop: last_request cancelled" "$stop_or_id|cancelled|stop_cancelled" "$(jq -r '"\(.last_request.id)|\(.last_request.status)|\(.last_request.resolution)"' "$P_STOP_OR/.boss/state.json")"
check_eq "or stop: active change preserved" "stop-or" "$(jq -r '.active_change' "$P_STOP_OR/.boss/state.json")"
check_eq "or stop: pending_fix preserved" "tests_failed" "$(jq -r '.pending_fix.kind' "$P_STOP_OR/.boss/state.json")"
check_eq "or stop: paused state" "true" "$(jq -r '.paused' "$P_STOP_OR/.boss/state.json")"
check_eq "or stop: no work gates" "$stop_or_gates" "$(cat "$STUB/lc-gate-count")"
check_contains "or stop: cancelled journal" "operator request $stop_or_id (tests_failed) cancelled by stop" "$(cat "$P_STOP_OR/.boss/journal.md")"
out="$(run_boss resume --project "$P_STOP_OR" --once --json)"
check_eq "or stop: later explicit resume finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or stop: later explicit resume archived" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"

# Stopping while an override is active expires the override and preserves the
# stored pending fix.
P_STOP_OV="$TMP/proj-stop-or-override"
make_project "$P_STOP_OV" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
rm -f "$STUB/lc-gate-count"
sed -i "s|^command = .*|command = \"$STUB/lc-gate.sh\"|" "$P_STOP_OV/boss.toml"
printf -- '- [ ] stop-ov — pending\n' >"$P_STOP_OV/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_STOP_OV" --once --json)"
stop_ov_id1="$(jq -r '.pending_request.id // empty' "$P_STOP_OV/.boss/state.json")"
run_boss answer "$stop_ov_id1" continue-extra --extra-rounds 2 --project "$P_STOP_OV" --json >/dev/null
out="$(HERDR_NEVER_FIX=1 run_boss resume --project "$P_STOP_OV" --once --json)"
stop_ov_id2="$(jq -r '.pending_request.id // empty' "$P_STOP_OV/.boss/state.json")"
check_eq "or stop override: second pause has override" "3" "$(jq -r '.budget_overrides.tests_failed.effective_limit' "$P_STOP_OV/.boss/state.json")"
stop_ov_gates="$(cat "$STUB/lc-gate-count")"
run_boss stop --project "$P_STOP_OV" --json >/dev/null
check_eq "or stop override: request cancelled" "null" "$(jq -r '.pending_request // "null"' "$P_STOP_OV/.boss/state.json")"
check_eq "or stop override: last_request cancelled id" "$stop_ov_id2" "$(jq -r '.last_request.id' "$P_STOP_OV/.boss/state.json")"
check_eq "or stop override: override cleared" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_STOP_OV/.boss/state.json")"
check_eq "or stop override: pending_fix preserved" "tests_failed" "$(jq -r '.pending_fix.kind' "$P_STOP_OV/.boss/state.json")"
check_eq "or stop override: no work gates" "$stop_ov_gates" "$(cat "$STUB/lc-gate-count")"
check_contains "or stop override: cleared journal reason" "budget override cleared for tests_failed: base=1 extra=2 effective=3 source=continue-extra request=$stop_ov_id1 reason=cancelled stop" "$(cat "$P_STOP_OV/.boss/journal.md")"
out="$(run_boss resume --project "$P_STOP_OV" --once --json)"
check_eq "or stop override: later resume finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"

# Stop winning the boundary race suppresses request creation.
P_STOP_RACE="$TMP/proj-stop-or-race"
make_project "$P_STOP_RACE" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
cat >"$STUB/race-gate.sh" <<EOF
#!/usr/bin/env bash
count_file="$STUB/lc-gate-count"
n=0; [ -f "\$count_file" ] && n="\$(cat "\$count_file")"
n=\$((n + 1)); printf '%s\n' "\$n" >"\$count_file"
if [ "\$n" -eq 2 ]; then
  bash "$ROOT/runtime/bin/boss" stop --project "\$PWD" --json >/dev/null 2>&1 || true
fi
echo "1 passed, 1 failed"; exit 1
EOF
chmod +x "$STUB/race-gate.sh"
rm -f "$STUB/lc-gate-count"
sed -i "s|^command = .*|command = \"$STUB/race-gate.sh\"|" "$P_STOP_RACE/boss.toml"
printf -- '- [ ] stop-race — pending\n' >"$P_STOP_RACE/openspec/queue.md"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_STOP_RACE" --once --json)"
check_eq "or stop race: stop wins outcome" "stopped" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or stop race: no pending request" "null" "$(jq -r '.pending_request // "null"' "$P_STOP_RACE/.boss/state.json")"
check_eq "or stop race: no last request" "null" "$(jq -r '.last_request // "null"' "$P_STOP_RACE/.boss/state.json")"
check_eq "or stop race: active change kept" "stop-race" "$(jq -r '.active_change' "$P_STOP_RACE/.boss/state.json")"
check_eq "or stop race: paused" "true" "$(jq -r '.paused' "$P_STOP_RACE/.boss/state.json")"
check_contains "or stop race: stop honoured journal" "stop honoured at safe boundary" "$(cat "$P_STOP_RACE/.boss/journal.md")"
check_eq "or stop race: no request created" "0" "$(grep -c 'operator request ' "$P_STOP_RACE/.boss/journal.md" || true)"

# 28. Per-occurrence budget continuation, reporting, expiry and config
# immutability.
new_stub_state operator-extra
cat >"$STUB/ce-gate.sh" <<EOF
#!/usr/bin/env bash
count_file="$STUB/ce-gate-count"
n=0; [ -f "\$count_file" ] && n="\$(cat "\$count_file")"
n=\$((n + 1)); printf '%s\n' "\$n" >"\$count_file"
if [ -f "\$PWD/fixed" ]; then echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"; exit 1
EOF
chmod +x "$STUB/ce-gate.sh"
P_CE="$TMP/proj-or-continue-extra"
make_project "$P_CE" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
sed -i "s|^command = .*|command = \"$STUB/ce-gate.sh\"|" "$P_CE/boss.toml"
printf -- '- [ ] ce-extra — pending\n' >"$P_CE/openspec/queue.md"
ce_cfg_hash="$(sha256sum "$P_CE/boss.toml" | cut -d' ' -f1)"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_CE" --once --json)"
ce_id1="$(jq -r '.pending_request.id // empty' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: initial gates" "2" "$(cat "$STUB/ce-gate-count")"
run_boss answer "$ce_id1" continue-extra --extra-rounds 2 --project "$P_CE" --json >/dev/null
check_eq "or continue-extra: answer keeps counter" "1" "$(jq -r '.apply_fix_rounds' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: answer keeps override absent" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_CE/.boss/state.json")"
out="$(HERDR_NEVER_FIX=1 run_boss resume --project "$P_CE" --once --json)"
ce_id2="$(jq -r '.pending_request.id // empty' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: pause after extra rounds" "tests_failed" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or continue-extra: exact gates after two extra rounds" "4" "$(cat "$STUB/ce-gate-count")"
check_eq "or continue-extra: result counter and limits" "3|3|1|2|3" "$(printf '%s' "$out" | jq -r '"\(.last_result.fix_rounds)|\(.last_result.limit)|\(.last_result.base_limit)|\(.last_result.extra_rounds)|\(.last_result.effective_limit)"')"
check_eq "or continue-extra: pending fix limits" "3|1|2|3" "$(jq -r '"\(.pending_fix.limit)|\(.pending_fix.base_limit)|\(.pending_fix.extra_rounds)|\(.pending_fix.effective_limit)"' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: request context limits" "3|1|1|2|3" "$(jq -r '"\(.pending_request.context.counter)|\(.pending_request.context.configured_limit)|\(.pending_request.context.base_limit)|\(.pending_request.context.extra_rounds)|\(.pending_request.context.effective_limit)"' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: new request id" "true" "$([ "$ce_id2" != "$ce_id1" ] && echo true || echo false)"
check_eq "or continue-extra: override state" "1|2|3|$ce_id1|continue-extra" "$(jq -r '"\(.budget_overrides.tests_failed.base_limit)|\(.budget_overrides.tests_failed.extra_rounds)|\(.budget_overrides.tests_failed.effective_limit)|\(.budget_overrides.tests_failed.request_id)|\(.budget_overrides.tests_failed.source)"' "$P_CE/.boss/state.json")"
ce_status="$(run_boss status --project "$P_CE" --json)"
check_eq "or continue-extra: status base limits" "1" "$(printf '%s' "$ce_status" | jq -r '.limits.max_apply_fix_rounds')"
check_eq "or continue-extra: status effective limits" "3" "$(printf '%s' "$ce_status" | jq -r '.effective_limits.max_apply_fix_rounds')"
check_eq "or continue-extra: status budgets effective" "3" "$(printf '%s' "$ce_status" | jq -r '.budgets.max_apply_fix_rounds')"
check_eq "or continue-extra: status override" "1|2|3|$ce_id1|continue-extra" "$(printf '%s' "$ce_status" | jq -r '"\(.budget_overrides.tests_failed.base_limit)|\(.budget_overrides.tests_failed.extra_rounds)|\(.budget_overrides.tests_failed.effective_limit)|\(.budget_overrides.tests_failed.request_id)|\(.budget_overrides.tests_failed.source)"')"
ce_text="$(run_boss status --project "$P_CE")"
check_contains "or continue-extra: status text base" "limits: max_apply_fix_rounds=1 max_review_rounds=5" "$ce_text"
check_contains "or continue-extra: status text effective" "effective limits: max_apply_fix_rounds=3 max_review_rounds=5" "$ce_text"
check_contains "or continue-extra: status text override" "budget override tests_failed: base=1 extra=2 effective=3 source=continue-extra request=$ce_id1" "$ce_text"
check_eq "or continue-extra: run json effective" "3" "$(printf '%s' "$out" | jq -r '.effective_limits.max_apply_fix_rounds')"
check_eq "or continue-extra: run json override" "$ce_id1" "$(printf '%s' "$out" | jq -r '.budget_overrides.tests_failed.request_id')"
ce_journal="$(cat "$P_CE/.boss/journal.md")"
check_contains "or continue-extra: journal override set" "budget override set for tests_failed: base=1 extra=2 effective=3 source=continue-extra request=$ce_id1" "$ce_journal"
check_contains "or continue-extra: journal consumed" "operator request $ce_id1 consumed: choice=continue-extra --extra-rounds 2 (source answer)" "$ce_journal"
check_eq "or continue-extra: config byte-identical" "$ce_cfg_hash" "$(sha256sum "$P_CE/boss.toml" | cut -d' ' -f1)"
# continue clears the override and resets the window to configured base.
run_boss answer "$ce_id2" continue --project "$P_CE" --json >/dev/null
out="$(HERDR_NEVER_FIX=1 run_boss resume --project "$P_CE" --once --json)"
ce_id3="$(jq -r '.pending_request.id // empty' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: fresh continue gates" "5" "$(cat "$STUB/ce-gate-count")"
check_eq "or continue-extra: fresh continue clears override" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: next pause base context" "1|1|1|0|1" "$(jq -r '"\(.pending_request.context.counter)|\(.pending_request.context.configured_limit)|\(.pending_request.context.base_limit)|\(.pending_request.context.extra_rounds)|\(.pending_request.context.effective_limit)"' "$P_CE/.boss/state.json")"
check_contains "or continue-extra: journal fresh continue clear" "budget override cleared for tests_failed: base=1 extra=2 effective=3 source=continue-extra request=$ce_id1 reason=fresh continue" "$(cat "$P_CE/.boss/journal.md")"
# inspect with an active override clears that override and starts no work.
run_boss answer "$ce_id3" continue-extra --extra-rounds 1 --project "$P_CE" --json >/dev/null
out="$(HERDR_NEVER_FIX=1 run_boss resume --project "$P_CE" --once --json)"
ce_id4="$(jq -r '.pending_request.id // empty' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: second extension effective" "2" "$(jq -r '.budget_overrides.tests_failed.effective_limit' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: second extension gates" "6" "$(cat "$STUB/ce-gate-count")"
run_boss answer "$ce_id4" inspect --project "$P_CE" --json >/dev/null
out="$(run_boss resume --project "$P_CE" --once --json)"
check_eq "or continue-extra: inspect outcome" "operator_inspect" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or continue-extra: inspect clears override" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: inspect keeps pending fix" "tests_failed" "$(jq -r '.pending_fix.kind' "$P_CE/.boss/state.json")"
check_eq "or continue-extra: inspect no extra gates" "6" "$(cat "$STUB/ce-gate-count")"
check_eq "or continue-extra: inspect effective base" "1" "$(run_boss status --project "$P_CE" --json | jq -r '.effective_limits.max_apply_fix_rounds')"
check_contains "or continue-extra: journal inspect clear" "budget override cleared for tests_failed: base=1 extra=1 effective=2 source=continue-extra request=$ce_id3 reason=inspect" "$(cat "$P_CE/.boss/journal.md")"
# Environment overrides stay process-local and never enter boss.toml/state.
ce_env_status="$(BOSS_MAX_APPLY_FIX_ROUNDS=4 run_boss status --project "$P_CE" --json)"
ce_plain_status="$(run_boss status --project "$P_CE" --json)"
check_eq "or continue-extra: env limits process-only" "4|4" "$(printf '%s' "$ce_env_status" | jq -r '"\(.limits.max_apply_fix_rounds)|\(.effective_limits.max_apply_fix_rounds)"')"
check_eq "or continue-extra: env not persisted" "1|1" "$(printf '%s' "$ce_plain_status" | jq -r '"\(.limits.max_apply_fix_rounds)|\(.effective_limits.max_apply_fix_rounds)"')"
check_eq "or continue-extra: config still byte-identical" "$ce_cfg_hash" "$(sha256sum "$P_CE/boss.toml" | cut -d' ' -f1)"
check_eq "or continue-extra: state has no env override name" "0" "$(grep -c 'BOSS_MAX_APPLY_FIX_ROUNDS' "$P_CE/.boss/state.json" || true)"

# Review budget continue-extra keeps the distinct-commit window counter and
# grants exactly the requested extra rounds.
new_stub_state operator-review-extra
P_CER="$TMP/proj-or-review-extra"
make_project "$P_CER" $'[limits]\nmax_apply_fix_rounds = 3\nmax_review_rounds = 1' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_CER/boss.toml"
mkdir -p "$STUB/claude-cer"
printf '{"type":"assistant","sessionId":"ses-stub","message":{"model":"claude-opus-5-5"}}\n' >"$STUB/claude-cer/ses-stub.jsonl"
cat >"$STUB/hook-cer.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  *"reported findings"*) printf 'review fix\n' >>"$2/fix-note.txt" ;;
esac
exit 0
EOF
chmod +x "$STUB/hook-cer.sh"
printf -- '- [ ] cer-one — pending\n' >"$P_CER/openspec/queue.md"
out="$(HERDR_REVIEW_FINDINGS=1 HERDR_REVIEW_FINDINGS_ALWAYS=1 HERDR_PROMPT_HOOK="$STUB/hook-cer.sh" \
  BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-cer" run_boss run --project "$P_CER" --once --json)"
cer_id1="$(jq -r '.pending_request.id // empty' "$P_CER/.boss/state.json")"
check_eq "or review extra: initial outcome" "review_findings" "$(printf '%s' "$out" | jq -r '.outcome')"
run_boss answer "$cer_id1" continue-extra --extra-rounds 1 --project "$P_CER" --json >/dev/null
out="$(HERDR_REVIEW_FINDINGS=1 HERDR_REVIEW_FINDINGS_ALWAYS=1 HERDR_PROMPT_HOOK="$STUB/hook-cer.sh" \
  BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-cer" run_boss resume --project "$P_CER" --once --json)"
cer_id2="$(jq -r '.pending_request.id // empty' "$P_CER/.boss/state.json")"
check_eq "or review extra: second pause at extended window" "review_findings" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or review extra: window round two" "2" "$(jq -r '.last_review.window_round' "$P_CER/.boss/state.json")"
check_eq "or review extra: distinct commits two" "2" "$(jq -r '(.review_window_shas // []) | unique | length' "$P_CER/.boss/state.json")"
check_eq "or review extra: reviews ran twice" "2" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
check_eq "or review extra: review fix prompt once" "1" "$(grep -c '^review-fix$' "$HERDR_STUB_LOG" || true)"
check_eq "or review extra: request context extended" "2|1|1|2" "$(jq -r '"\(.pending_request.context.counter)|\(.pending_request.context.configured_limit)|\(.pending_request.context.extra_rounds)|\(.pending_request.context.effective_limit)"' "$P_CER/.boss/state.json")"
check_eq "or review extra: override state" "1|1|2|$cer_id1|continue-extra" "$(jq -r '"\(.budget_overrides.review_findings.base_limit)|\(.budget_overrides.review_findings.extra_rounds)|\(.budget_overrides.review_findings.effective_limit)|\(.budget_overrides.review_findings.request_id)|\(.budget_overrides.review_findings.source)"' "$P_CER/.boss/state.json")"
check_eq "or review extra: status effective review" "2" "$(run_boss status --project "$P_CER" --json | jq -r '.effective_limits.max_review_rounds')"
check_contains "or review extra: journal set" "budget override set for review_findings: base=1 extra=1 effective=2 source=continue-extra request=$cer_id1" "$(cat "$P_CER/.boss/journal.md")"
check_eq "or review extra: new request id" "true" "$([ "$cer_id2" != "$cer_id1" ] && echo true || echo false)"
# Fresh continue clears the review override and resets the distinct-commit window.
run_boss answer "$cer_id2" continue --project "$P_CER" --json >/dev/null
out="$(HERDR_PROMPT_HOOK="$STUB/hook-cer.sh" BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-cer" \
  run_boss resume --project "$P_CER" --once --json)"
check_eq "or review extra: fresh continue finishes clean" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or review extra: final review clean" "clean" "$(jq -r '.last_review.result' "$P_CER/.boss/state.json")"
check_eq "or review extra: final override cleared" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_CER/.boss/state.json")"
check_contains "or review extra: journal fresh continue clear" "budget override cleared for review_findings: base=1 extra=1 effective=2 source=continue-extra request=$cer_id1 reason=fresh continue" "$(cat "$P_CER/.boss/journal.md")"

# A clean review expires the review override.
new_stub_state operator-review-clean
P_CER2="$TMP/proj-or-review-clean"
make_project "$P_CER2" $'[limits]\nmax_apply_fix_rounds = 3\nmax_review_rounds = 1' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"\nboss = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_CER2/boss.toml"
mkdir -p "$STUB/claude-cer2"
printf '{"type":"assistant","sessionId":"ses-stub","message":{"model":"claude-opus-5-5"}}\n' >"$STUB/claude-cer2/ses-stub.jsonl"
cat >"$STUB/hook-cer2.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  *"reported findings"*) printf 'review fix\n' >>"$2/fix-note.txt" ;;
esac
exit 0
EOF
chmod +x "$STUB/hook-cer2.sh"
printf -- '- [ ] cer2-one — pending\n' >"$P_CER2/openspec/queue.md"
out="$(HERDR_REVIEW_FINDINGS=1 HERDR_PROMPT_HOOK="$STUB/hook-cer2.sh" \
  BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-cer2" run_boss run --project "$P_CER2" --once --json)"
cer2_id1="$(jq -r '.pending_request.id // empty' "$P_CER2/.boss/state.json")"
check_eq "or review clean expire: initial pause" "review_findings" "$(printf '%s' "$out" | jq -r '.outcome')"
run_boss answer "$cer2_id1" continue-extra --extra-rounds 1 --project "$P_CER2" --json >/dev/null
out="$(HERDR_PROMPT_HOOK="$STUB/hook-cer2.sh" BOSS_CLAUDE_PROJECTS_DIR="$STUB/claude-cer2" \
  run_boss resume --project "$P_CER2" --once --json)"
check_eq "or review clean expire: finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or review clean expire: last review clean" "clean" "$(jq -r '.last_review.result' "$P_CER2/.boss/state.json")"
check_eq "or review clean expire: override cleared" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_CER2/.boss/state.json")"
check_contains "or review clean expire: journal clear reason" "budget override cleared for review_findings: base=1 extra=1 effective=2 source=continue-extra request=$cer2_id1 reason=clean review" "$(cat "$P_CER2/.boss/journal.md")"

# Green test gate, commit, archive and new-change expiry paths.
new_stub_state operator-expiry
P_EXP_G="$TMP/proj-exp-green"
make_project "$P_EXP_G" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
printf -- '- [ ] exp-green — pending\n' >"$P_EXP_G/openspec/queue.md"
rm -f "$STUB/exp-pass" "$STUB/ce-gate-count"
cat >"$STUB/exp-count-gate.sh" <<EOF
#!/usr/bin/env bash
count_file="$STUB/ce-gate-count"
n=0; [ -f "\$count_file" ] && n="\$(cat "\$count_file")"
n=\$((n + 1)); printf '%s\n' "\$n" >"\$count_file"
if [ -f "$STUB/exp-pass" ]; then echo "2 passed, 0 failed"; exit 0; fi
echo "1 passed, 1 failed"; exit 1
EOF
chmod +x "$STUB/exp-count-gate.sh"
sed -i "s|^command = .*|command = \"$STUB/exp-count-gate.sh\"|" "$P_EXP_G/boss.toml"
out="$(HERDR_NEVER_FIX=1 run_boss run --project "$P_EXP_G" --once --json)"
exp_g_id="$(jq -r '.pending_request.id // empty' "$P_EXP_G/.boss/state.json")"
run_boss answer "$exp_g_id" continue-extra --extra-rounds 1 --project "$P_EXP_G" --json >/dev/null
: >"$STUB/exp-pass"
out="$(run_boss resume --project "$P_EXP_G" --once --json)"
check_eq "or expiry green: finishes after green gate" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or expiry green: override cleared" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_EXP_G/.boss/state.json")"
check_contains "or expiry green: journal reason" "budget override cleared for tests_failed: base=1 extra=1 effective=2 source=continue-extra request=$exp_g_id reason=green test gate" "$(cat "$P_EXP_G/.boss/journal.md")"

P_EXP_COMMIT="$TMP/proj-exp-commit"
make_project "$P_EXP_COMMIT" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
seed_change "$P_EXP_COMMIT" "exp-commit"
printf -- '- [ ] exp-commit — active\n' >"$P_EXP_COMMIT/openspec/queue.md"
git -C "$P_EXP_COMMIT" add openspec/changes/exp-commit openspec/queue.md
git -C "$P_EXP_COMMIT" commit -qm "seed exp-commit"
git -C "$P_EXP_COMMIT" checkout -q -b boss/exp-commit
mkdir -p "$P_EXP_COMMIT/.boss"
exp_now="$(date '+%Y-%m-%dT%H:%M:%S%z')"
jq -n --arg at "$exp_now" '
  {version:1, active_change:"exp-commit", phase:"commit", branch:"boss/exp-commit",
   base_branch:"master", status:"paused", paused:true, stop_requested:false,
   started_at:$at, updated_at:$at, workers:{}, worker:null,
   review_worker:null, plan_worker:null, apply_fix_rounds:1, review_window_shas:[],
   budget_overrides:{tests_failed:{extra_rounds:1,base_limit:1,effective_limit:2,
     request_id:"req-old-commit",source:"continue-extra",updated_at:$at}},
   pending_fix:null, resume_dispatch:null, last_test:null, last_review:null,
   model:null, next_change:null, derived_from_goal:false,
   active:{change:"exp-commit",phase:"commit",branch:"boss/exp-commit",base_branch:"master",
     started_at:$at,worker:null,last_test:null,last_review:null,owned_paths:[],owned_fingerprints:{}},
   last_result:{status:"tests_passed",change:"exp-commit",at:$at}}' >"$P_EXP_COMMIT/.boss/state.json"
out="$(run_boss run --project "$P_EXP_COMMIT" --once --json)"
check_eq "or expiry commit: outcome" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or expiry commit: override cleared" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_EXP_COMMIT/.boss/state.json")"
check_contains "or expiry commit: journal reason" "budget override cleared for tests_failed: base=1 extra=1 effective=2 source=continue-extra request=req-old-commit reason=commit" "$(cat "$P_EXP_COMMIT/.boss/journal.md")"

P_EXP_ARCH="$TMP/proj-exp-archive"
make_project "$P_EXP_ARCH" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
seed_change "$P_EXP_ARCH" "exp-archive"
printf -- '- [ ] exp-archive — active\n' >"$P_EXP_ARCH/openspec/queue.md"
git -C "$P_EXP_ARCH" add openspec/changes/exp-archive openspec/queue.md
git -C "$P_EXP_ARCH" commit -qm "seed exp-archive"
git -C "$P_EXP_ARCH" checkout -q -b boss/exp-archive
mkdir -p "$P_EXP_ARCH/.boss"
jq -n --arg at "$exp_now" '
  {version:1, active_change:"exp-archive", phase:"archive", branch:"boss/exp-archive",
   base_branch:"master", status:"paused", paused:true, stop_requested:false,
   started_at:$at, updated_at:$at, workers:{}, worker:null,
   review_worker:null, plan_worker:null, apply_fix_rounds:1, review_window_shas:["deadbeef"],
   budget_overrides:{
     tests_failed:{extra_rounds:1,base_limit:1,effective_limit:2,request_id:"req-old-arch-t",source:"continue-extra",updated_at:$at},
     review_findings:{extra_rounds:2,base_limit:1,effective_limit:3,request_id:"req-old-arch-r",source:"continue-extra",updated_at:$at}},
   pending_fix:null, resume_dispatch:null, last_test:null, last_review:null,
   model:null, next_change:null, derived_from_goal:false,
   active:{change:"exp-archive",phase:"archive",branch:"boss/exp-archive",base_branch:"master",
     started_at:$at,worker:null,last_test:null,last_review:null,owned_paths:[],owned_fingerprints:{}},
   last_result:{status:"committed",change:"exp-archive",at:$at}}' >"$P_EXP_ARCH/.boss/state.json"
out="$(run_boss run --project "$P_EXP_ARCH" --once --json)"
check_eq "or expiry archive: outcome" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or expiry archive: overrides cleared" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_EXP_ARCH/.boss/state.json")"
check_contains "or expiry archive: journal test-fix reason" "budget override cleared for tests_failed: base=1 extra=1 effective=2 source=continue-extra request=req-old-arch-t reason=archive" "$(cat "$P_EXP_ARCH/.boss/journal.md")"
check_contains "or expiry archive: journal review reason" "budget override cleared for review_findings: base=1 extra=2 effective=3 source=continue-extra request=req-old-arch-r reason=archive" "$(cat "$P_EXP_ARCH/.boss/journal.md")"

P_EXP_NEW="$TMP/proj-exp-new-change"
make_project "$P_EXP_NEW" $'[limits]\nmax_apply_fix_rounds = 1\nmax_review_rounds = 5'
printf -- '- [ ] exp-new — pending\n' >"$P_EXP_NEW/openspec/queue.md"
mkdir -p "$P_EXP_NEW/.boss"
jq -n --arg at "$exp_now" '
  {version:1, active_change:null, phase:null, branch:null, base_branch:null,
   status:"idle", paused:false, stop_requested:false, started_at:$at, updated_at:$at,
   workers:{}, worker:null, review_worker:null, plan_worker:null, apply_fix_rounds:0,
   review_window_shas:[], pending_fix:null, resume_dispatch:null, last_test:null,
   last_review:null, model:null, next_change:"exp-new", derived_from_goal:false,
   budget_overrides:{tests_failed:{extra_rounds:1,base_limit:1,effective_limit:2,
     request_id:"req-old-new",source:"continue-extra",updated_at:$at}},
   last_result:{status:"archived",change:"old",at:$at}}' >"$P_EXP_NEW/.boss/state.json"
out="$(run_boss run --project "$P_EXP_NEW" --once --json)"
check_eq "or expiry new change: outcome" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "or expiry new change: override cleared" "0" "$(jq -r '(.budget_overrides // {}) | length' "$P_EXP_NEW/.boss/state.json")"
check_contains "or expiry new change: journal reason" "budget override cleared for tests_failed: base=1 extra=1 effective=2 source=continue-extra request=req-old-new reason=new change" "$(cat "$P_EXP_NEW/.boss/journal.md")"

finish_case
