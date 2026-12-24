#!/usr/bin/env bash
# Regression case: quota-gating
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 15k. Documentation and skill text cover quota schema, defaults, unknown data,
# waiting_quota, automatic resume and the legacy Claude hook migration note.
q_docs="$(cat "$ROOT/README.md")"
q_skill="$(cat "$ROOT/boss/SKILL.md")"
q_changelog="$(cat "$ROOT/CHANGELOG.md")"
check_contains "quota docs: README schema" "[quota]" "$q_docs"
check_contains "quota docs: README default five hour" "five_hour_stop_percent = 90" "$q_docs"
check_contains "quota docs: README default week" "week_stop_percent = 97" "$q_docs"
check_contains "quota docs: README poll" "poll_s = 60" "$q_docs"
check_contains "quota docs: README claude override" "[quota.claude]" "$q_docs"
check_contains "quota docs: README codex override" "[quota.codex]" "$q_docs"
check_contains "quota docs: README unknown behavior" "unknown" "$q_docs"
check_contains "quota docs: README waiting_quota" "waiting_quota" "$q_docs"
check_contains "quota docs: README usage-guard migration" "usage-guard.sh" "$q_docs"
check_contains "quota docs: README stale warning semantics" "stale observation with a future reset" "$q_docs"
check_contains "quota skill: [quota]" "[quota]" "$q_skill"
check_contains "quota skill: thresholds" "90" "$q_skill"
check_contains "quota skill: week threshold" "97" "$q_skill"
check_contains "quota skill: waiting_quota" "waiting_quota" "$q_skill"
check_contains "quota skill: automatic resume" "automatic" "$q_skill"
check_contains "quota skill: no manual resume" "no manual" "$q_skill"
check_contains "quota changelog: 2.1.0" "## 2.1.0" "$q_changelog"
check_contains "quota changelog: monitoring" "quota" "$q_changelog"
make_quota_doc_project
CACHE_TMP="$STUB/cache-tmp"
mkdir -p "$CACHE_TMP"
env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 TMPDIR="$CACHE_TMP" \
  BOSS_CODEX_SESSIONS_DIR="$QSTUB/no-codex-cache" BOSS_CLAUDE_RATE_LIMITS_FILE="$QSTUB/no-claude-cache" \
  bash "$ROOT/runtime/bin/boss" config-json --project "$P_QDOC" >/dev/null 2>&1
check_eq "quota config cache: private cache cleaned on exit" "0" "$(find "$CACHE_TMP" -type f 2>/dev/null | wc -l | tr -d ' ')"
QREAD="$TMP/proj-readme-quota"
mkdir -p "$QREAD/openspec"
python3 - "$ROOT/README.md" "$QREAD/boss.toml" <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
match = re.search(r"```toml\n(.*?)```", text, re.S)
if not match:
    sys.exit("no toml block")
open(sys.argv[2], "w", encoding="utf-8").write(match.group(1))
PY
readme_cfg="$(quota_boss "$QSTUB/no-codex-readme" "$QSTUB/no-claude-readme" "" config-json --project "$QREAD" 2>"$QSTUB/readme.err")"
rrc=$?
check_eq "quota docs: README example config-json" "0" "$rrc"
check_eq "quota docs: README example quota defaults" "90/97/60" "$(printf '%s' "$readme_cfg" | jq -r '"\(.quota.five_hour_stop_percent)/\(.quota.week_stop_percent)/\(.quota.poll_s)"')"
if [ -n "$REAL_OPENSPEC" ] && [ -d "$ROOT/openspec/changes/boss-quota-monitoring" ]; then
  QARCH="$TMP/archive-quota-copy"
  rm -rf "$QARCH"
  mkdir -p "$QARCH"
  cp -r "$ROOT/openspec" "$QARCH/openspec"
  qarch_out="$(cd "$QARCH" && "$REAL_OPENSPEC" archive boss-quota-monitoring --yes --json 2>&1)"; qarc=$?
  check_eq "quota archive: dry-run succeeds" "0" "$qarc"
  check_contains "quota archive: output names change" "boss-quota-monitoring" "$qarch_out"
  check_eq "quota archive: archived directory" "1" "$(ls -d "$QARCH"/openspec/changes/archive/*-boss-quota-monitoring 2>/dev/null | wc -l | tr -d ' ')"
fi

# 15l. Gating matrix: blocked preflight/post-turn paths, fix mismatches,
# bounded waits and the generic prompt hook fixtures.

# Blocked preflight before explore.
new_stub_state quota-pre-explore
P_PE="$TMP/proj-quota-pre-explore"
make_project "$P_PE" $'[quota]\npoll_s = 1' $'[roles]\nplan = "claude"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PE/boss.toml"
seed_quota_active_state "$P_PE" "q-pre-explore" explore
PE_CLAUDE="$STUB/pre-explore-claude.json"
QNOW_PE="$(date +%s)"
write_claude_quota_file "$PE_CLAUDE" 95 10 "$((QNOW_PE + 3600))" "$((QNOW_PE + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
quota_boss_bg "$STUB/no-codex-pe" "$PE_CLAUDE" "" run --project "$P_PE" --once --json >"$STUB/out" 2>"$STUB/err" &
pepid=$!
wait_for_bg "quota preflight explore: waiting" '[ -f "$P_PE/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_PE/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".phase // empty" "$P_PE/.boss/state.json")" = explore ]' "$pepid"
pe_state="$(cat "$P_PE/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota preflight explore: context" "pre_start" "$(printf '%s' "$pe_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota preflight explore: wait phase" "explore" "$(printf '%s' "$pe_state" | jq -r '.quota_wait.phase // empty')"
check_eq "quota preflight explore: no explore prompt" "0" "$(grep -c '^explore$' "$HERDR_STUB_LOG" || true)"
check_eq "quota preflight explore: no tab" "0" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
quota_kill_bg "$pepid"

# Blocked preflight before the test-fix worker.
new_stub_state quota-pre-testfix
P_PTF="$TMP/proj-quota-pre-testfix"
make_project "$P_PTF" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "claude"'
seed_quota_active_state "$P_PTF" "q-pre-testfix" test
PTF_CLAUDE="$STUB/pre-testfix-claude.json"
QNOW_PTF="$(date +%s)"
write_claude_quota_file "$PTF_CLAUDE" 95 10 "$((QNOW_PTF + 3600))" "$((QNOW_PTF + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
quota_boss_bg "$STUB/no-codex-ptf" "$PTF_CLAUDE" "" run --project "$P_PTF" --once --json >"$STUB/out" 2>"$STUB/err" &
ptfpid=$!
wait_for_bg "quota preflight test-fix: waiting" '[ -f "$P_PTF/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_PTF/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".phase // empty" "$P_PTF/.boss/state.json")" = test ]' "$ptfpid"
ptf_state="$(cat "$P_PTF/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota preflight test-fix: context" "pre_start" "$(printf '%s' "$ptf_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota preflight test-fix: wait phase" "test" "$(printf '%s' "$ptf_state" | jq -r '.quota_wait.phase // empty')"
check_eq "quota preflight test-fix: no fix prompt" "0" "$(grep -c '^test-fix$' "$HERDR_STUB_LOG" || true)"
check_eq "quota preflight test-fix: no tab" "0" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
quota_kill_bg "$ptfpid"

# Blocked preflight before review.
new_stub_state quota-pre-review
P_PRV="$TMP/proj-quota-pre-review"
make_project "$P_PRV" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PRV/boss.toml"
seed_quota_active_state "$P_PRV" "q-pre-review" review
PRV_CLAUDE="$STUB/pre-review-claude.json"
QNOW_PRV="$(date +%s)"
write_claude_quota_file "$PRV_CLAUDE" 95 10 "$((QNOW_PRV + 3600))" "$((QNOW_PRV + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
quota_boss_bg "$STUB/no-codex-prv" "$PRV_CLAUDE" "" run --project "$P_PRV" --once --json >"$STUB/out" 2>"$STUB/err" &
prvpid=$!
wait_for_bg "quota preflight review: waiting" '[ -f "$P_PRV/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_PRV/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".phase // empty" "$P_PRV/.boss/state.json")" = review ]' "$prvpid"
prv_state="$(cat "$P_PRV/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota preflight review: context" "pre_start" "$(printf '%s' "$prv_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota preflight review: wait phase" "review" "$(printf '%s' "$prv_state" | jq -r '.quota_wait.phase // empty')"
check_eq "quota preflight review: no review prompt" "0" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
check_eq "quota preflight review: no tab" "0" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
quota_kill_bg "$prvpid"

# Blocked preflight before review-fix (review findings from an unmonitored reviewer).
new_stub_state quota-pre-reviewfix
P_PRF="$TMP/proj-quota-pre-reviewfix"
make_project "$P_PRF" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "claude"\nreview = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PRF/boss.toml"
seed_quota_active_state "$P_PRF" "q-pre-reviewfix" review
PRF_CLAUDE="$STUB/pre-reviewfix-claude.json"
QNOW_PRF="$(date +%s)"
write_claude_quota_file "$PRF_CLAUDE" 95 10 "$((QNOW_PRF + 3600))" "$((QNOW_PRF + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
export HERDR_REVIEW_FINDINGS=1
quota_boss_bg "$STUB/no-codex-prf" "$PRF_CLAUDE" "" run --project "$P_PRF" --once --json >"$STUB/out" 2>"$STUB/err" &
prfpid=$!
unset HERDR_REVIEW_FINDINGS
wait_for_bg "quota preflight review-fix: waiting" '[ -f "$P_PRF/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_PRF/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".phase // empty" "$P_PRF/.boss/state.json")" = review ]' "$prfpid"
prf_state="$(cat "$P_PRF/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota preflight review-fix: context" "pre_start" "$(printf '%s' "$prf_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota preflight review-fix: review ran" "1" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
check_eq "quota preflight review-fix: no fix prompt" "0" "$(grep -c '^review-fix$' "$HERDR_STUB_LOG" || true)"
quota_kill_bg "$prfpid"

# Post-turn quota exhaustion after explore and after review.
new_stub_state quota-post-explore
P_POE="$TMP/proj-quota-post-explore"
make_project "$P_POE" $'[quota]\npoll_s = 1' $'[roles]\nplan = "claude"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_POE/boss.toml"
seed_quota_active_state "$P_POE" "q-post-explore" explore
POE_CLAUDE="$STUB/post-explore-claude.json"
QNOW_POE="$(date +%s)"
write_claude_quota_file "$POE_CLAUDE" 10 10 "$((QNOW_POE + 3600))" "$((QNOW_POE + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
quota_hook_export "Explore the change" "$POE_CLAUDE" "$STUB/post-explore-marker"
quota_boss_bg "$STUB/no-codex-poe" "$POE_CLAUDE" "" run --project "$P_POE" --once --json >"$STUB/out" 2>"$STUB/err" &
poepid=$!
quota_hook_unset
wait_for_bg "quota post-turn explore: waiting" '[ -f "$P_POE/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_POE/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".phase // empty" "$P_POE/.boss/state.json")" = explore ]' "$poepid"
poe_state="$(cat "$P_POE/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota post-turn explore: context" "post_turn" "$(printf '%s' "$poe_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota post-turn explore: wait phase" "explore" "$(printf '%s' "$poe_state" | jq -r '.quota_wait.phase // empty')"
check_eq "quota post-turn explore: goal not advanced" "0" "$(grep -c '^apply$' "$HERDR_STUB_LOG" || true)"
quota_kill_bg "$poepid"

new_stub_state quota-post-review
P_POR="$TMP/proj-quota-post-review"
make_project "$P_POR" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_POR/boss.toml"
seed_quota_active_state "$P_POR" "q-post-review" review
POR_CLAUDE="$STUB/post-review-claude.json"
QNOW_POR="$(date +%s)"
write_claude_quota_file "$POR_CLAUDE" 10 10 "$((QNOW_POR + 3600))" "$((QNOW_POR + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
quota_hook_export "Independently review" "$POR_CLAUDE" "$STUB/post-review-marker"
quota_boss_bg "$STUB/no-codex-por" "$POR_CLAUDE" "" run --project "$P_POR" --once --json >"$STUB/out" 2>"$STUB/err" &
porpid=$!
quota_hook_unset
wait_for_bg "quota post-turn review: waiting" '[ -f "$P_POR/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_POR/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".phase // empty" "$P_POR/.boss/state.json")" = review ]' "$porpid"
por_state="$(cat "$P_POR/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota post-turn review: context" "post_turn" "$(printf '%s' "$por_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota post-turn review: wait phase" "review" "$(printf '%s' "$por_state" | jq -r '.quota_wait.phase // empty')"
check_eq "quota post-turn review: review ran" "1" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
check_eq "quota post-turn review: not archived" "0" "$(ls -d "$P_POR"/openspec/changes/archive/*-q-post-review 2>/dev/null | wc -l | tr -d ' ')"
quota_kill_bg "$porpid"

# Verified settled reviews survive the quota gate and are tied to the commit
# and configured reviewer. The findings case also restarts the loop mid-wait.
for checkpoint_case in clean findings stale-commit stale-runner; do
  new_stub_state "review-checkpoint-$checkpoint_case"
  P_CHECKPOINT="$TMP/proj-review-checkpoint-$checkpoint_case"
  make_project "$P_CHECKPOINT" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
  sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_CHECKPOINT/boss.toml"
  seed_change "$P_CHECKPOINT" checkpoint
  git -C "$P_CHECKPOINT" add openspec
  git -C "$P_CHECKPOINT" commit -qm "seed checkpoint"
  seed_quota_active_state "$P_CHECKPOINT" checkpoint review
  checkpoint_sha="$(git -C "$P_CHECKPOINT" rev-parse HEAD)"
  mkdir -p "$STUB/projects"
  printf '{"type":"assistant","message":{"model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":2}}}\n' >"$STUB/projects/ses-stub.jsonl"
  checkpoint_quota="$STUB/quota.json"
  checkpoint_now="$(date +%s)"
  write_claude_quota_file "$checkpoint_quota" 10 10 "$((checkpoint_now + 3600))" "$((checkpoint_now + 7200))"
  quota_hook_export "Independently review" "$checkpoint_quota" "$STUB/quota-blocked"
  checkpoint_findings=0
  [ "$checkpoint_case" != "findings" ] || checkpoint_findings=1
  BOSS_CLAUDE_PROJECTS_DIR="$STUB/projects" HERDR_REVIEW_FINDINGS="$checkpoint_findings" \
    quota_boss_bg "$STUB/no-codex" "$checkpoint_quota" "" run --project "$P_CHECKPOINT" --once --json >"$STUB/first" 2>"$STUB/first.err" &
  checkpoint_pid=$!
  quota_hook_unset
  wait_for_bg "review checkpoint $checkpoint_case: quota wait reached" '[ "$(jq -r .status "$P_CHECKPOINT/.boss/state.json")" = waiting_quota ]' "$checkpoint_pid"
  check_eq "review checkpoint $checkpoint_case: saved before waiting" "pending" "$(jq -r .review_checkpoint.state "$P_CHECKPOINT/.boss/state.json")"
  if [ "$checkpoint_case" != "clean" ]; then
    run_boss stop --project "$P_CHECKPOINT" >/dev/null
    wait_bounded "$checkpoint_pid" 10
    case "$checkpoint_case" in
      stale-commit) git -C "$P_CHECKPOINT" commit --allow-empty -qm "replace reviewed commit" ;;
      stale-runner) sed -i 's|"bypassPermissions"\]|"bypassPermissions", "--fresh-review-fixture"\]|' "$P_CHECKPOINT/boss.toml" ;;
    esac
  fi
  write_claude_quota_file "$checkpoint_quota" 10 10 "$((checkpoint_now - 1))" "$((checkpoint_now + 7200))"
  if [ "$checkpoint_case" = "clean" ]; then
    wait_bounded "$checkpoint_pid" 15
    checkpoint_out="$(cat "$STUB/first")"
  else
    checkpoint_out="$(BOSS_CLAUDE_PROJECTS_DIR="$STUB/projects" BOSS_CLAUDE_RATE_LIMITS_FILE="$checkpoint_quota" \
      HERDR_REVIEW_FINDINGS="$checkpoint_findings" run_boss run --project "$P_CHECKPOINT" --once --json)"
  fi
  check_eq "review checkpoint $checkpoint_case: change archived" "checkpoint" "$(jq -r '.archived[0].change' <<<"$checkpoint_out")"
  check_eq "review checkpoint $checkpoint_case: consumed state cleared" "null" "$(jq -r .review_checkpoint "$P_CHECKPOINT/.boss/state.json")"
  case "$checkpoint_case" in
    clean|findings)
      check_eq "review checkpoint $checkpoint_case: accepted commit prompted once" "1" "$(grep -c "at $checkpoint_sha started" "$P_CHECKPOINT/.boss/journal.md" || true)"
      check_eq "review checkpoint $checkpoint_case: saved evidence consumed once" "1" "$(grep -c 'using the saved verified review' "$P_CHECKPOINT/.boss/journal.md" || true)"
      ;;
    stale-*)
      check_eq "review checkpoint $checkpoint_case: fresh review done" "2" "$(grep -c '^review$' "$HERDR_STUB_LOG" || true)"
      check_eq "review checkpoint $checkpoint_case: stale review not consumed" "0" "$(grep -c 'using the saved verified review' "$P_CHECKPOINT/.boss/journal.md" || true)"
      ;;
  esac
  check_eq "review checkpoint $checkpoint_case: expected fix prompt count" "$checkpoint_findings" "$(grep -c '^review-fix$' "$HERDR_STUB_LOG" || true)"
done

# Mismatch + quota exhaustion after the test-fix worker: the mismatch must be
# enforced after the wait resumes instead of running tests or committing.
new_stub_state quota-fix-test-mismatch
P_PTM="$TMP/proj-quota-fix-test-mismatch"
make_project "$P_PTM" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "claude"'
seed_quota_active_state "$P_PTM" "q-fix-test-m" apply
PTM_CLAUDE="$STUB/fix-test-mismatch-claude.json"
QNOW_PTM="$(date +%s)"
write_claude_quota_file "$PTM_CLAUDE" 10 10 "$((QNOW_PTM + 3600))" "$((QNOW_PTM + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
PTM_PROJECTS="$STUB/fix-test-mismatch-projects"
quota_hook_export "test gate for change" "$PTM_CLAUDE" "$STUB/fix-test-mismatch-marker" "$PTM_PROJECTS"
quota_boss_bg "$STUB/no-codex-ptm" "$PTM_CLAUDE" "" run --project "$P_PTM" --once --json >"$STUB/out" 2>"$STUB/err" &
ptmpid=$!
quota_hook_unset
wait_for_bg "quota test-fix mismatch: waiting" '[ -f "$P_PTM/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_PTM/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".phase // empty" "$P_PTM/.boss/state.json")" = test ]' "$ptmpid"
ptm_state="$(cat "$P_PTM/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota test-fix mismatch: context" "post_turn" "$(printf '%s' "$ptm_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota test-fix mismatch: fix prompt sent" "1" "$(grep -c '^test-fix$' "$HERDR_STUB_LOG" || true)"
write_claude_quota_file "$PTM_CLAUDE" 10 10 "$((QNOW_PTM - 1))" "$((QNOW_PTM + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
wait_bounded "$ptmpid" 25; ptmrc=$?
check_eq "quota test-fix mismatch: run exits zero" "0" "$ptmrc"
ptm_out="$(cat "$STUB/out")"
check_eq "quota test-fix mismatch: outcome" "model_mismatch" "$(printf '%s' "$ptm_out" | jq -r '.outcome')"
check_eq "quota test-fix mismatch: not archived" "0" "$(printf '%s' "$ptm_out" | jq -r '.archived | length')"
check_eq "quota test-fix mismatch: active kept" "q-fix-test-m" "$(printf '%s' "$ptm_out" | jq -r '.active_change')"
check_eq "quota test-fix mismatch: phase stays test" "test" "$(printf '%s' "$ptm_out" | jq -r '.phase')"
check_eq "quota test-fix mismatch: state mismatch" "mismatch" "$(jq -r '.model.status // empty' "$P_PTM/.boss/state.json")"
check_contains "quota test-fix mismatch: journal" "on model mismatch during test fix" "$(cat "$P_PTM/.boss/journal.md")"
check_eq "quota test-fix mismatch: no commit" "0" "$(git -C "$P_PTM" log master --oneline --grep='apply q-fix-test-m' | wc -l | tr -d ' ')"

# Mismatch + quota exhaustion after the review-fix worker.
new_stub_state quota-fix-review-mismatch
P_PRM="$TMP/proj-quota-fix-review-mismatch"
make_project "$P_PRM" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "claude"\nreview = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_PRM/boss.toml"
seed_quota_active_state "$P_PRM" "q-fix-review-m" review
PRM_CLAUDE="$STUB/fix-review-mismatch-claude.json"
QNOW_PRM="$(date +%s)"
write_claude_quota_file "$PRM_CLAUDE" 10 10 "$((QNOW_PRM + 3600))" "$((QNOW_PRM + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
PRM_PROJECTS="$STUB/fix-review-mismatch-projects"
export HERDR_REVIEW_FINDINGS=1
quota_hook_export "reported findings" "$PRM_CLAUDE" "$STUB/fix-review-mismatch-marker" "$PRM_PROJECTS"
quota_boss_bg "$STUB/no-codex-prm" "$PRM_CLAUDE" "" run --project "$P_PRM" --once --json >"$STUB/out" 2>"$STUB/err" &
prmpid=$!
quota_hook_unset
unset HERDR_REVIEW_FINDINGS
wait_for_bg "quota review-fix mismatch: waiting" '[ -f "$P_PRM/.boss/state.json" ] && [ "$(jq -r ".status // empty" "$P_PRM/.boss/state.json")" = waiting_quota ] && [ "$(jq -r ".phase // empty" "$P_PRM/.boss/state.json")" = review ]' "$prmpid"
prm_state="$(cat "$P_PRM/.boss/state.json" 2>/dev/null || printf '{}')"
check_eq "quota review-fix mismatch: context" "post_turn" "$(printf '%s' "$prm_state" | jq -r '.quota_wait.context // empty')"
check_eq "quota review-fix mismatch: fix prompt sent" "1" "$(grep -c '^review-fix$' "$HERDR_STUB_LOG" || true)"
write_claude_quota_file "$PRM_CLAUDE" 10 10 "$((QNOW_PRM - 1))" "$((QNOW_PRM + 7200))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
wait_bounded "$prmpid" 25; prmrc=$?
check_eq "quota review-fix mismatch: run exits zero" "0" "$prmrc"
prm_out="$(cat "$STUB/out")"
check_eq "quota review-fix mismatch: outcome" "model_mismatch" "$(printf '%s' "$prm_out" | jq -r '.outcome')"
check_eq "quota review-fix mismatch: not archived" "0" "$(printf '%s' "$prm_out" | jq -r '.archived | length')"
check_eq "quota review-fix mismatch: active kept" "q-fix-review-m" "$(printf '%s' "$prm_out" | jq -r '.active_change')"
check_eq "quota review-fix mismatch: phase stays review" "review" "$(printf '%s' "$prm_out" | jq -r '.phase')"
check_eq "quota review-fix mismatch: state mismatch" "mismatch" "$(jq -r '.model.status // empty' "$P_PRM/.boss/state.json")"
check_contains "quota review-fix mismatch: journal" "on model mismatch during review fix" "$(cat "$P_PRM/.boss/journal.md")"
check_not_contains "quota review-fix mismatch: no test gate" "test gate for q-fix-review-m" "$(cat "$P_PRM/.boss/journal.md")"

# 15m. Manual quota clearing must leave unrelated paused states untouched and
# must not invent a state file for non-monitored plan/review starts.
new_stub_state quota-manual-preserve
P_QPRES="$TMP/proj-quota-manual-preserve"
make_project "$P_QPRES" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QPRES/boss.toml"
mkdir -p "$P_QPRES/.boss"
jq -n '{status: "paused", paused: true, stop_requested: true,
  pause_reason: "dirty_workspace", active_change: "c1", phase: "apply",
  last_result: {status: "tests_failed", change: "c1"},
  quota_wait: {provider: "claude", resume_at: 12345},
  quota_resume: {phase: "apply"}}' >"$P_QPRES/.boss/state.json"
qpres_before="$(sha256sum "$P_QPRES/.boss/state.json" | cut -d' ' -f1)"
qpres_plan="$(quota_boss "$QSTUB/no-codex-pres" "$QSTUB/no-claude-pres" "" plan start scope-p --project "$P_QPRES")"
check_eq "quota manual preserve: plan starts" "started" "$(printf '%s' "$qpres_plan" | jq -r '.status')"
check_eq "quota manual preserve: plan leaves state untouched" "$qpres_before" "$(sha256sum "$P_QPRES/.boss/state.json" | cut -d' ' -f1)"
qpres_rev="$(quota_boss "$QSTUB/no-codex-pres" "$QSTUB/no-claude-pres" "" review start q-pres --project "$P_QPRES" --runner opencode)"
check_eq "quota manual preserve: review starts" "started" "$(printf '%s' "$qpres_rev" | jq -r '.status')"
qpres_state="$(cat "$P_QPRES/.boss/state.json")"
check_eq "quota manual preserve: status paused" "paused" "$(printf '%s' "$qpres_state" | jq -r '.status')"
check_eq "quota manual preserve: paused true" "true" "$(printf '%s' "$qpres_state" | jq -r '.paused')"
check_eq "quota manual preserve: stop_requested true" "true" "$(printf '%s' "$qpres_state" | jq -r '.stop_requested')"
check_eq "quota manual preserve: pause reason" "dirty_workspace" "$(printf '%s' "$qpres_state" | jq -r '.pause_reason')"
check_eq "quota manual preserve: last_result kept" "tests_failed" "$(printf '%s' "$qpres_state" | jq -r '.last_result.status')"
check_eq "quota manual preserve: quota_wait kept" "claude" "$(printf '%s' "$qpres_state" | jq -r '.quota_wait.provider')"
check_eq "quota manual preserve: quota_resume kept" "apply" "$(printf '%s' "$qpres_state" | jq -r '.quota_resume.phase')"
qpres_text="$(quota_boss "$QSTUB/no-codex-pres" "$QSTUB/no-claude-pres" "" status --project "$P_QPRES")"
check_contains "quota manual preserve: text keeps paused marker" "status: paused (paused)" "$qpres_text"
new_stub_state quota-manual-nostate
P_QNS="$TMP/proj-quota-manual-nostate"
make_project "$P_QNS" "" $'[roles]\nplan = "opencode"\napply = "opencode"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QNS/boss.toml"
quota_boss "$QSTUB/no-codex-ns" "$QSTUB/no-claude-ns" "" plan start scope-n --project "$P_QNS" >/dev/null
check_eq "quota manual preserve: no state file invented" "absent" "$([ -e "$P_QNS/.boss/state.json" ] && echo present || echo absent)"

# 2.5 A Claude worker hits its usage limit in the middle of the apply turn (a
# structured limit record, as in project A): the change waits until the reset
# time, no gate runs and no fix attempt is counted, and the same session is
# then told to continue.
new_stub_state quota-limit-turn
P_QLT="$TMP/proj-quota-limit-turn"
make_project "$P_QLT" $'[quota]\npoll_s = 1' $'[roles]\nplan = "opencode"\napply = "claude"'
cat >"$STUB/qlt-gate.sh" <<GATEEOF
#!/usr/bin/env bash
n=0; [ -f "$STUB/qlt-gates" ] && n="\$(cat "$STUB/qlt-gates")"
printf '%s' "\$((n + 1))" >"$STUB/qlt-gates"
[ -f "$STUB/qlt-applied-twice" ] || { echo "1 passed, 1 failed"; exit 1; }
echo "2 passed, 0 failed"
GATEEOF
chmod +x "$STUB/qlt-gate.sh"
sed -i "s|^command = .*|command = \"$STUB/qlt-gate.sh\"|" "$P_QLT/boss.toml"
seed_change "$P_QLT" "q-limit"
git -C "$P_QLT" add openspec/changes/q-limit && git -C "$P_QLT" commit -qm "seed q-limit"
seed_quota_active_state "$P_QLT" "q-limit" apply
QLT_DIR="$STUB/qlt-claude"; mkdir -p "$QLT_DIR"
cat >"$STUB/qlt-hook.sh" <<HOOKEOF
#!/usr/bin/env bash
case "\${1:-}" in *"OpenSpec apply workflow"*) ;; *) exit 0 ;; esac
n=0; [ -f "$STUB/qlt-prompts" ] && n="\$(cat "$STUB/qlt-prompts")"
n=\$((n + 1)); printf '%s' "\$n" >"$STUB/qlt-prompts"
at="\$(python3 -c 'import datetime;print(datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3]+"Z")')"
if [ "\$n" -eq 1 ]; then
  reset=\$((\$(date +%s) + 3))
  jq -nc --arg t "\$at" --argjson r "\$reset" '{type:"assistant",timestamp:\$t,apiError:"usage_limit_reached",error:"rate_limit",apiErrorStatus:429,isApiErrorMessage:true,quotaLimits:{resetsAt:\$r},message:{role:"assistant",model:"<synthetic>",stop_reason:"stop_sequence",content:[{type:"text",text:"You have reached your limit"}]}}' >>"$QLT_DIR/ses-qlt.jsonl"
else
  : >"$STUB/qlt-applied-twice"
  jq -nc --arg t "\$at" '{type:"assistant",timestamp:\$t,message:{role:"assistant",model:"claude-opus-5-5",stop_reason:"end_turn",content:[{type:"text",text:"All tasks are done."}]}}' >>"$QLT_DIR/ses-qlt.jsonl"
fi
exit 0
HOOKEOF
chmod +x "$STUB/qlt-hook.sh"
QLT_CLAUDE="$STUB/qlt-quota.json"
write_claude_quota_file "$QLT_CLAUDE" 10 10 "$(( $(date +%s) + 3600 ))" "$(( $(date +%s) + 7200 ))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
out="$(HERDR_PROMPT_HOOK="$STUB/qlt-hook.sh" HERDR_STUB_SESSION_ID=ses-qlt BOSS_CLAUDE_PROJECTS_DIR="$QLT_DIR" \
  quota_boss "$STUB/no-codex-qlt" "$QLT_CLAUDE" "" run --project "$P_QLT" --once --json)"
qlt_journal="$(cat "$P_QLT/.boss/journal.md")"
check_eq "limit in a turn: the change finished after the wait" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_contains "limit in a turn: quota pause with the reset time" "quota pause waiting_quota (post_turn)" "$qlt_journal"
check_eq "limit in a turn: worker outcome recorded" "1" "$(grep -c 'worker turn outcome: limit_reached' "$P_QLT/.boss/journal.md" || true)"
check_eq "limit in a turn: no gate ran before the continue" "1" "$(cat "$STUB/qlt-gates")"
check_eq "limit in a turn: the same session got both prompts" "2" "$(cat "$STUB/qlt-prompts")"
check_eq "limit in a turn: no second worker tab" "1" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
check_not_contains "limit in a turn: no failed attempt counted" "returning" "$qlt_journal"
check_eq "limit in a turn: fix counter untouched" "0" "$(jq -r '.apply_fix_rounds // 0' "$P_QLT/.boss/state.json")"

finish_case
