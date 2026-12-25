#!/usr/bin/env bash
# Regression case: codex-guard
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 38. Codex settle evidence and bounded explore artifact guard.
codex_default_quiet="$(env -u BOSS_CODEX_SETTLE_QUIET_MS PATH="$BIN:$PATH" HOME="$HOMEDIR" \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; printf "%s\n" "$BOSS_CODEX_SETTLE_QUIET_MS"' _ "$ROOT")"
check_eq "codex settle: default quiet window is meaningful" "15000" "$codex_default_quiet"

# Early Herdr idle followed by late Codex session activity and late artifacts:
# old behavior paused with artifacts_missing immediately after Herdr idle.
new_stub_state codex-settle-early
P_CSE="$TMP/proj-codex-settle-early"
make_project "$P_CSE" "" $'[roles]\nplan = "codex"\napply = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_CSE/boss.toml"
printf -- '- [ ] codex-early — pending\n' >"$P_CSE/openspec/queue.md"
mkdir -p "$STUB/codex-early/2026/12/22"
EARLY_SESSION="$STUB/codex-early/2026/12/22/rollout-ses-early.jsonl"
printf '{"type":"session_meta","payload":{"id":"ses-early"},"timestamp":%s}\n' "$(test_now_ms)" >"$EARLY_SESSION"
cat >"$STUB/early-hook.sh" <<'EOF'
#!/usr/bin/env bash
text="${1:-}"; dir="${2:-}"
case "$text" in *"Propose the change"*) ;; *) exit 0 ;; esac
session="$CODEX_EARLY_SESSION"
change="$(printf '%s\n' "$text" | sed -n 's/.*change "\([^"]*\)".*/\1/p' | head -n 1)"
[ -n "$change" ] || exit 0
printf '{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"cat .agents/skills/openspec-propose/SKILL.md"},"timestamp":%s}\n' "$(test_now_ms)" >>"$session"
(
  for i in 1 2 3 4 5 6 7 8; do
    sleep 0.15
    printf '{"type":"event_msg","payload":{"type":"token_count"},"timestamp":%s}\n' "$(test_now_ms)" >>"$session"
  done
  sleep 0.1
  printf '{"type":"event_msg","payload":{"type":"task_complete"},"timestamp":%s}\n' "$(test_now_ms)" >>"$session"
) >/dev/null 2>&1 &
(
  sleep 0.45
  mkdir -p "$dir/openspec/changes/$change/specs/core"
  printf '# Proposal late\n' >"$dir/openspec/changes/$change/proposal.md"
  printf '# Spec late\n' >"$dir/openspec/changes/$change/specs/core/spec.md"
  sleep 0.35
  printf '# Design late\n' >"$dir/openspec/changes/$change/design.md"
  sleep 0.35
  printf -- '- [ ] 1.1 Do it late\n' >"$dir/openspec/changes/$change/tasks.md"
  sleep 0.25
) >/dev/null 2>&1 &
EOF
chmod +x "$STUB/early-hook.sh"
out="$(HERDR_NO_ARTIFACTS=1 HERDR_PROMPT_HOOK="$STUB/early-hook.sh" \
  HERDR_STUB_SESSION_ID=ses-early CODEX_EARLY_SESSION="$EARLY_SESSION" \
  BOSS_CODEX_SESSIONS_DIR="$STUB/codex-early" \
  BOSS_CODEX_SETTLE_QUIET_MS=1500 BOSS_CODEX_SETTLE_POLL_MS=50 \
  BOSS_ARTIFACT_GUARD_POLL_MS=50 BOSS_ARTIFACT_GUARD_TIMEOUT_MS=10000 \
  run_boss run --project "$P_CSE" --once --json)"
check_eq "codex settle early: late artifacts reach archive" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "codex settle early: archived change" "codex-early" "$(printf '%s' "$out" | jq -r '.archived[0].change // empty')"
check_not_contains "codex settle early: no premature artifacts_missing" "artifacts_missing" "$(cat "$P_CSE/.boss/journal.md")"
check_eq "codex settle early: turn complete evidence" "turn_complete" "$(jq -r '.settle_diagnostic.reason // empty' "$P_CSE/.boss/state.json")"
check_eq "codex settle early: session evidence readable" "true" "$(jq -r '.settle_diagnostic.session_readable // false' "$P_CSE/.boss/state.json")"
check_eq "codex settle early: diagnostic source" "codex_session+project" "$(jq -r '.settle_diagnostic.source // empty' "$P_CSE/.boss/state.json")"
check_contains "codex settle early: journal records settle evidence" "Codex worker settle evidence: reason=turn_complete" "$(cat "$P_CSE/.boss/journal.md")"
check_eq "codex settle early: artifact guard ready" "artifacts_ready" "$(jq -r '.artifact_guard.outcome // empty' "$P_CSE/.boss/state.json")"

# A genuinely quiet Codex turn still settles normally after the quiet window.
new_stub_state codex-settle-quiet
P_CSQ="$TMP/proj-codex-settle-quiet"
make_project "$P_CSQ" "" $'[roles]\nplan = "codex"\napply = "claude"'
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_CSQ/boss.toml"
printf -- '- [ ] codex-quiet — pending\n' >"$P_CSQ/openspec/queue.md"
mkdir -p "$STUB/codex-quiet/2026/12/22"
printf '{"type":"session_meta","payload":{"id":"ses-quiet"},"timestamp":%s}\n' "$(test_now_ms)" >"$STUB/codex-quiet/2026/12/22/rollout-ses-quiet.jsonl"
out="$(HERDR_STUB_SESSION_ID=ses-quiet BOSS_CODEX_SESSIONS_DIR="$STUB/codex-quiet" \
  BOSS_CODEX_SETTLE_QUIET_MS=200 BOSS_CODEX_SETTLE_POLL_MS=50 BOSS_ARTIFACT_GUARD_POLL_MS=50 \
  run_boss run --project "$P_CSQ" --once --json)"
check_eq "codex settle quiet: finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "codex settle quiet: reason quiet" "quiet" "$(jq -r '.settle_diagnostic.reason // empty' "$P_CSQ/.boss/state.json")"
check_eq "codex settle quiet: session readable" "true" "$(jq -r '.settle_diagnostic.session_readable // false' "$P_CSQ/.boss/state.json")"
check_contains "codex settle quiet: journal evidence" "Codex worker settle evidence: reason=quiet" "$(cat "$P_CSQ/.boss/journal.md")"

# Unreadable Codex session and project evidence falls back to Herdr without
# inventing evidence; the artifact guard still pauses for missing artifacts.
new_stub_state codex-settle-unreadable
P_CSU="$TMP/proj-codex-settle-unreadable"
make_project "$P_CSU" "" $'[roles]\nplan = "codex"\napply = "opencode"'
printf -- '- [ ] codex-unread — pending\n' >"$P_CSU/openspec/queue.md"
out="$(HERDR_NO_ARTIFACTS=1 HERDR_STUB_SESSION_ID=ses-unread \
  BOSS_CODEX_SESSIONS_DIR="$STUB/no-codex-sessions" \
  BOSS_CODEX_SETTLE_QUIET_MS=200 BOSS_CODEX_SETTLE_POLL_MS=50 BOSS_ARTIFACT_GUARD_POLL_MS=50 \
  BOSS_ARTIFACT_GUARD_TIMEOUT_MS=1000 \
  run_boss run --project "$P_CSU" --once --json)"
check_eq "codex settle unreadable: fallback quiet pause" "artifacts_missing" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "codex settle unreadable: fallback reason" "herdr_fallback" "$(jq -r '.settle_diagnostic.reason // empty' "$P_CSU/.boss/state.json")"
check_eq "codex settle unreadable: no invented session" "false" "$(jq -r '.settle_diagnostic.session_readable // false' "$P_CSU/.boss/state.json")"
check_eq "codex settle unreadable: fallback source" "herdr" "$(jq -r '.settle_diagnostic.source // empty' "$P_CSU/.boss/state.json")"
check_contains "codex settle unreadable: journal fallback" "Codex worker settle evidence: reason=herdr_fallback" "$(cat "$P_CSU/.boss/journal.md")"

# Unreadable evidence must not settle a worker whose Herdr state is working;
# fallback only applies after Herdr is terminal.
new_stub_state codex-unreadable-working
P_CUW="$TMP/proj-codex-unreadable-working"
make_project "$P_CUW" "" $'[roles]\nplan = "codex"\napply = "opencode"'
printf -- '- [ ] codex-working — pending\n' >"$P_CUW/openspec/queue.md"
cat >"$STUB/codex-working-hook.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  *"Propose the change"*) printf 'working' >"$HERDR_STUB_AGENT_STATUS_FILE" ;;
esac
exit 0
EOF
chmod +x "$STUB/codex-working-hook.sh"
out="$(HERDR_NO_ARTIFACTS=1 HERDR_PROMPT_HOOK="$STUB/codex-working-hook.sh" \
  HERDR_STUB_AGENT_STATUS_FILE="$STUB/codex-working.status" \
  HERDR_STUB_SESSION_ID=ses-working BOSS_CODEX_SESSIONS_DIR="$STUB/no-codex-sessions" \
  BOSS_CODEX_SETTLE_QUIET_MS=200 BOSS_CODEX_SETTLE_POLL_MS=50 BOSS_WORKERS_STANDSTILL_MS=700 \
  run_boss_decide "$P_CUW" inspect run --project "$P_CUW" --once --json)"
cuw_req="$(jq -c '.pending_request // null' "$P_CUW/.boss/state.json")"
check_eq "codex unreadable working: standstill instead of fallback settle" "standstill" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "codex unreadable working: request kind" "standstill" "$(printf '%s' "$cuw_req" | jq -r '.kind')"
check_eq "codex unreadable working: diagnostic standstill" "standstill" "$(jq -r '.settle_diagnostic.reason // empty' "$P_CUW/.boss/state.json")"
check_eq "codex unreadable working: active change preserved" "codex-working" "$(jq -r '.active_change // empty' "$P_CUW/.boss/state.json")"

# A Codex worker whose session continues to show activity times out with the
# existing named settle-timeout outcome.
new_stub_state codex-settle-stuck
P_CSS="$TMP/proj-codex-settle-stuck"
make_project "$P_CSS" "" $'[roles]\nplan = "codex"\napply = "opencode"'
printf -- '- [ ] codex-stuck — pending\n' >"$P_CSS/openspec/queue.md"
mkdir -p "$STUB/codex-stuck/2026/12/22"
STUCK_SESSION="$STUB/codex-stuck/2026/12/22/rollout-ses-stuck.jsonl"
printf '{"type":"session_meta","payload":{"id":"ses-stuck"},"timestamp":%s}\n' "$(test_now_ms)" >"$STUCK_SESSION"
cat >"$STUB/stuck-hook.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in *"Propose the change"*) ;; *) exit 0 ;; esac
printf 'working' >"$HERDR_STUB_AGENT_STATUS_FILE"
(
  i=0
  while [ "$i" -lt 100 ]; do
    printf '{"type":"event_msg","payload":{"type":"token_count"},"timestamp":%s}\n' "$(test_now_ms)" >>"$CODEX_STUCK_SESSION"
    i=$((i + 1))
    [ -f "$CODEX_STUCK_STOP" ] && break
    sleep 0.1
  done
) >/dev/null 2>&1 &
EOF
chmod +x "$STUB/stuck-hook.sh"
out="$(HERDR_NO_ARTIFACTS=1 HERDR_PROMPT_HOOK="$STUB/stuck-hook.sh" \
  HERDR_STUB_SESSION_ID=ses-stuck CODEX_STUCK_SESSION="$STUCK_SESSION" \
  HERDR_STUB_AGENT_STATUS_FILE="$STUB/stuck.status" \
  CODEX_STUCK_STOP="$STUB/stuck-stop" \
  BOSS_CODEX_SESSIONS_DIR="$STUB/codex-stuck" \
  BOSS_CODEX_SETTLE_QUIET_MS=500 BOSS_CODEX_SETTLE_POLL_MS=50 \
  BOSS_WORKERS_STANDSTILL_MS=1000 \
  run_boss_decide "$P_CSS" inspect run --project "$P_CSS" --once --json)"
: >"$STUB/stuck-stop"
printf '%s' "$out" >"$STUB/stuck.out"
stuck_req="$(jq -c '.pending_request // null' "$P_CSS/.boss/state.json")"
check_eq "codex settle stuck: named standstill outcome" "standstill" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "codex settle stuck: request kind" "standstill" "$(printf '%s' "$stuck_req" | jq -r '.kind')"
check_eq "codex settle stuck: diagnostic standstill" "standstill" "$(jq -r '.settle_diagnostic.reason // empty' "$P_CSS/.boss/state.json")"
check_eq "codex settle stuck: active change preserved" "codex-stuck" "$(jq -r '.active_change // empty' "$P_CSS/.boss/state.json")"
check_contains "codex settle stuck: journal standstill" "standstill" "$(cat "$P_CSS/.boss/journal.md")"

# Bounded artifact guard: activity and late artifact writes extend the guard,
# and it advances as soon as all artifacts are ready.
new_stub_state artifact-guard-late
P_AGL="$TMP/proj-artifact-guard-late"
make_project "$P_AGL"
mkdir -p "$P_AGL/.boss"
AGL_STARTED="$(test_now_ms)"
jq -n --argjson sm "$AGL_STARTED" '{version:1, active_change:"guard-late", phase:"explore", branch:"boss/guard-late",
  status:"running", paused:false,
  workers:{plan:{kind:"codex", agent:"plan-guard-late", pane_id:"pane-guard",
    session_id:"ses-none", runner:"codex", started_ms:$sm}},
  settle_diagnostic:{reason:"old", prompt_start_ms:1}}' >"$P_AGL/.boss/state.json"
(
  sleep 0.15
  mkdir -p "$P_AGL/openspec/changes/guard-late/specs/core"
  printf '# Proposal late\n' >"$P_AGL/openspec/changes/guard-late/proposal.md"
  printf '# Spec late\n' >"$P_AGL/openspec/changes/guard-late/specs/core/spec.md"
  sleep 0.2
  printf '# Design late\n' >"$P_AGL/openspec/changes/guard-late/design.md"
  sleep 0.2
  printf -- '- [ ] 1.1 Do it late\n' >"$P_AGL/openspec/changes/guard-late/tasks.md"
) >/dev/null 2>&1 &
agl_rc=0
guard_out="$(HERDR_STUB_SESSION_ID=ses-none BOSS_CODEX_SESSIONS_DIR="$STUB/no-codex-sessions" \
  BOSS_CODEX_SETTLE_QUIET_MS=400 BOSS_ARTIFACT_GUARD_POLL_MS=50 \
  BOSS_ARTIFACT_GUARD_TIMEOUT_MS=10000 \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-apply.sh"; guard_plan_artifacts "$2" guard-late' \
  _ "$ROOT" "$P_AGL")" || agl_rc=$?
check_eq "artifact guard late: returns ready" "0" "$agl_rc"
check_eq "artifact guard late: outcome ready" "artifacts_ready" "$(printf '%s' "$guard_out" | jq -r '.outcome')"
check_eq "artifact guard late: state outcome ready" "artifacts_ready" "$(jq -r '.artifact_guard.outcome // empty' "$P_AGL/.boss/state.json")"
check_eq "artifact guard late: artifact mtimes recorded" "true" \
  "$(jq -r '(.artifact_guard.artifact_mtimes | length) >= 4' "$P_AGL/.boss/state.json")"
check_eq "artifact guard late: worker evidence recorded" "true" \
  "$(jq -r '.artifact_guard.worker.project_readable == true' "$P_AGL/.boss/state.json")"
check_eq "artifact guard late: prompt start falls back to worker start" "$AGL_STARTED" \
  "$(jq -r '.artifact_guard.worker.prompt_start_ms // empty' "$P_AGL/.boss/state.json")"
check_contains "artifact guard late: journal outcome" "artifact guard for guard-late: outcome=artifacts_ready" \
  "$(cat "$P_AGL/.boss/journal.md")"

# Active worker writes across multiple quiet windows extend the guard only
# while the bounded deadline allows, then complete.
new_stub_state artifact-guard-extend
P_AGX="$TMP/proj-artifact-guard-extend"
make_project "$P_AGX"
mkdir -p "$P_AGX/.boss"
AGX_STARTED="$(test_now_ms)"
jq -n --argjson sm "$AGX_STARTED" '{version:1, active_change:"guard-extend", phase:"explore", branch:"boss/guard-extend",
  status:"running", paused:false,
  workers:{plan:{kind:"codex", agent:"plan-guard-extend", pane_id:"pane-guard",
    session_id:"ses-none", runner:"codex", started_ms:$sm}},
  settle_diagnostic:{reason:"old", prompt_start_ms:1}}' >"$P_AGX/.boss/state.json"
(
  for _ in 1 2 3 4 5 6 7; do
    sleep 0.12
    printf 'activity\n' >>"$P_AGX/worker-activity.txt"
  done
) >/dev/null 2>&1 &
(
  sleep 0.2
  mkdir -p "$P_AGX/openspec/changes/guard-extend/specs/core"
  printf '# Proposal\n' >"$P_AGX/openspec/changes/guard-extend/proposal.md"
  printf '# Spec\n' >"$P_AGX/openspec/changes/guard-extend/specs/core/spec.md"
  sleep 0.35
  printf '# Design\n' >"$P_AGX/openspec/changes/guard-extend/design.md"
  sleep 0.35
  printf -- '- [ ] 1.1 Do it\n' >"$P_AGX/openspec/changes/guard-extend/tasks.md"
) >/dev/null 2>&1 &
agx_rc=0
guard_x_out="$(HERDR_STUB_SESSION_ID=ses-none BOSS_CODEX_SESSIONS_DIR="$STUB/no-codex-sessions" \
  BOSS_CODEX_SETTLE_QUIET_MS=250 BOSS_ARTIFACT_GUARD_POLL_MS=50 \
  BOSS_ARTIFACT_GUARD_TIMEOUT_MS=10000 \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-apply.sh"; guard_plan_artifacts "$2" guard-extend' \
  _ "$ROOT" "$P_AGX")" || agx_rc=$?
check_eq "artifact guard extend: returns ready within bounds" "0" "$agx_rc"
check_eq "artifact guard extend: outcome ready" "artifacts_ready" "$(printf '%s' "$guard_x_out" | jq -r '.outcome')"
check_eq "artifact guard extend: extended past one quiet window" "true" \
  "$(printf '%s' "$guard_x_out" | jq -r '(.elapsed_ms // 0) >= 500')"
check_eq "artifact guard extend: activity evidence recorded" "true" \
  "$(printf '%s' "$guard_x_out" | jq -r '(.artifact_mtimes | length) >= 4 and (.changed_latest_ms != null)')"

# A quiet gap longer than the quiet window must not pause a Codex guard early:
# late artifacts after an 800 ms gap arrive while the bounded guard still runs.
new_stub_state artifact-guard-gap
P_AGG="$TMP/proj-artifact-guard-gap"
make_project "$P_AGG"
mkdir -p "$P_AGG/.boss" "$STUB/codex-gap/2026/12/22"
AGG_STARTED="$(test_now_ms)"
AGG_OLD=$((AGG_STARTED - 60000))
printf '{"type":"session_meta","payload":{"id":"ses-gap"},"timestamp":%s}\n{"type":"event_msg","payload":{"type":"task_complete"},"timestamp":%s}\n' \
  "$AGG_OLD" "$AGG_OLD" >"$STUB/codex-gap/2026/12/22/rollout-ses-gap.jsonl"
printf 'unrelated operator file\n' >"$P_AGG/unrelated-old.txt"
touch -d '2020-01-01 00:00:00' "$P_AGG/unrelated-old.txt"
jq -n --argjson sm "$AGG_STARTED" '{version:1, active_change:"guard-gap", phase:"explore", branch:"boss/guard-gap",
  status:"running", paused:false,
  workers:{plan:{kind:"codex", agent:"plan-guard-gap", pane_id:"pane-guard",
    session_id:"ses-gap", runner:"codex", started_ms:$sm}},
  settle_diagnostic:{reason:"old", prompt_start_ms:1}}' >"$P_AGG/.boss/state.json"
(
  sleep 0.8
  mkdir -p "$P_AGG/openspec/changes/guard-gap/specs/core"
  printf '# Proposal late gap\n' >"$P_AGG/openspec/changes/guard-gap/proposal.md"
  printf '# Spec late gap\n' >"$P_AGG/openspec/changes/guard-gap/specs/core/spec.md"
  sleep 0.1
  printf '# Design late gap\n' >"$P_AGG/openspec/changes/guard-gap/design.md"
  sleep 0.1
  printf -- '- [ ] 1.1 Do it late\n' >"$P_AGG/openspec/changes/guard-gap/tasks.md"
) >/dev/null 2>&1 &
agg_rc=0
guard_gap_out="$(HERDR_STUB_SESSION_ID=ses-gap BOSS_CODEX_SESSIONS_DIR="$STUB/codex-gap" \
  BOSS_CODEX_SETTLE_QUIET_MS=200 BOSS_ARTIFACT_GUARD_POLL_MS=50 \
  BOSS_ARTIFACT_GUARD_TIMEOUT_MS=4000 \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-apply.sh"; guard_plan_artifacts "$2" guard-gap' \
  _ "$ROOT" "$P_AGG")" || agg_rc=$?
check_eq "artifact guard gap: waits past quiet window for late artifacts" "0" "$agg_rc"
check_eq "artifact guard gap: outcome ready" "artifacts_ready" "$(printf '%s' "$guard_gap_out" | jq -r '.outcome')"
check_eq "artifact guard gap: old turn-complete marker ignored" "false" \
  "$(printf '%s' "$guard_gap_out" | jq -r '.worker.turn_complete // false')"
check_eq "artifact guard gap: old unrelated dirty path ignored" "true" \
  "$(printf '%s' "$guard_gap_out" | jq -r '((.changed_paths // []) | index("unrelated-old.txt")) == null')"
check_eq "artifact guard gap: prompt start uses worker start" "$AGG_STARTED" \
  "$(printf '%s' "$guard_gap_out" | jq -r '.worker.prompt_start_ms // empty')"

# Non-Codex plan workers honor project activity and artifact writes too: a
# Claude guard with regular writes must not pause on the first poll.
new_stub_state artifact-guard-claude
P_AGC="$TMP/proj-artifact-guard-claude"
make_project "$P_AGC"
mkdir -p "$P_AGC/.boss"
AGC_STARTED="$(test_now_ms)"
jq -n --argjson sm "$AGC_STARTED" '{version:1, active_change:"guard-claude", phase:"explore", branch:"boss/guard-claude",
  status:"running", paused:false,
  workers:{plan:{kind:"claude", agent:"plan-guard-claude", pane_id:"pane-guard",
    runner:"claude", started_ms:$sm}},
  settle_diagnostic:{reason:"old", prompt_start_ms:1}}' >"$P_AGC/.boss/state.json"
cat >"$STUB/claude-guard-activity.sh" <<'EOF'
#!/usr/bin/env bash
dir="$1"
stop="$2"
change="$3"
i=0
while [ "$i" -lt 100 ] && [ ! -f "$stop" ]; do
  printf 'activity\n' >>"$dir/worker-activity.txt"
  case "$i" in
    1) mkdir -p "$dir/openspec/changes/$change/specs/core"; printf '# Proposal\n' >"$dir/openspec/changes/$change/proposal.md"; printf '# Spec\n' >"$dir/openspec/changes/$change/specs/core/spec.md" ;;
    4) printf '# Design\n' >"$dir/openspec/changes/$change/design.md" ;;
    7) printf -- '- [ ] 1.1 Do it\n' >"$dir/openspec/changes/$change/tasks.md" ;;
  esac
  i=$((i + 1))
  sleep 0.1
done
EOF
chmod +x "$STUB/claude-guard-activity.sh"
"$STUB/claude-guard-activity.sh" "$P_AGC" "$STUB/claude-guard.stop" guard-claude >/dev/null 2>&1 &
agc_rc=0
guard_c_out="$(HERDR_STUB_SESSION_ID=ses-none \
  BOSS_CODEX_SETTLE_QUIET_MS=250 BOSS_ARTIFACT_GUARD_POLL_MS=50 \
  BOSS_ARTIFACT_GUARD_TIMEOUT_MS=5000 \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-apply.sh"; guard_plan_artifacts "$2" guard-claude' \
  _ "$ROOT" "$P_AGC")" || agc_rc=$?
: >"$STUB/claude-guard.stop"
check_eq "artifact guard claude: activity prevents early pause" "0" "$agc_rc"
check_eq "artifact guard claude: outcome ready" "artifacts_ready" "$(printf '%s' "$guard_c_out" | jq -r '.outcome')"
check_eq "artifact guard claude: activity evidence recorded" "true" \
  "$(printf '%s' "$guard_c_out" | jq -r '(.changed_latest_ms != null)')"

# Activity continuing past the initial guard deadline extends the deadline up to
# the bounded cap and still accepts the late artifacts.
new_stub_state artifact-guard-extend-deadline
P_AGE="$TMP/proj-artifact-guard-extend-deadline"
make_project "$P_AGE"
mkdir -p "$P_AGE/.boss"
AGE_STARTED="$(test_now_ms)"
jq -n --argjson sm "$AGE_STARTED" '{version:1, active_change:"guard-deadline", phase:"explore", branch:"boss/guard-deadline",
  status:"running", paused:false,
  workers:{plan:{kind:"codex", agent:"plan-guard-deadline", pane_id:"pane-guard",
    session_id:"ses-none", runner:"codex", started_ms:$sm}},
  settle_diagnostic:{reason:"old", prompt_start_ms:1}}' >"$P_AGE/.boss/state.json"
cat >"$STUB/deadline-activity.sh" <<'EOF'
#!/usr/bin/env bash
dir="$1"
stop="$2"
change="$3"
i=0
while [ "$i" -lt 100 ] && [ ! -f "$stop" ]; do
  printf 'activity\n' >>"$dir/worker-activity.txt"
  case "$i" in
    11)
      mkdir -p "$dir/openspec/changes/$change/specs/core"
      printf '# Proposal late deadline\n' >"$dir/openspec/changes/$change/proposal.md"
      printf '# Spec late deadline\n' >"$dir/openspec/changes/$change/specs/core/spec.md"
      printf '# Design late deadline\n' >"$dir/openspec/changes/$change/design.md"
      printf -- '- [ ] 1.1 Do it late\n' >"$dir/openspec/changes/$change/tasks.md"
      ;;
  esac
  i=$((i + 1))
  sleep 0.15
done
EOF
chmod +x "$STUB/deadline-activity.sh"
"$STUB/deadline-activity.sh" "$P_AGE" "$STUB/deadline-activity.stop" guard-deadline >/dev/null 2>&1 &
age_rc=0
guard_age_out="$(HERDR_STUB_SESSION_ID=ses-none BOSS_CODEX_SESSIONS_DIR="$STUB/no-codex-sessions" \
  BOSS_CODEX_SETTLE_QUIET_MS=200 BOSS_ARTIFACT_GUARD_POLL_MS=50 \
  BOSS_ARTIFACT_GUARD_TIMEOUT_MS=800 \
  bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-apply.sh"; guard_plan_artifacts "$2" guard-deadline' \
  _ "$ROOT" "$P_AGE")" || age_rc=$?
: >"$STUB/deadline-activity.stop"
check_eq "artifact guard deadline: activity extends past initial timeout" "0" "$age_rc"
check_eq "artifact guard deadline: outcome ready" "artifacts_ready" "$(printf '%s' "$guard_age_out" | jq -r '.outcome')"
check_eq "artifact guard deadline: elapsed exceeds initial timeout" "true" \
  "$(printf '%s' "$guard_age_out" | jq -r '(.elapsed_ms // 0) >= 900')"
check_eq "artifact guard deadline: extension recorded within cap" "true" \
  "$(printf '%s' "$guard_age_out" | jq -r '(.extended_ms // 0) > 0 and (.timeout_ms == 800)')"

# Active worker never becomes quiet: guard ends in the existing settle timeout
# outcome through the explore branch, preserving the active change.
new_stub_state artifact-guard-timeout
P_AGT="$TMP/proj-artifact-guard-timeout"
make_project "$P_AGT" "" $'[roles]\nplan = "claude"\napply = "opencode"'
printf -- '- [ ] guard-timeout — pending\n' >"$P_AGT/openspec/queue.md"
cat >"$STUB/guard-timeout-hook.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  # The worker gets busy again once its propose turn was judged, so that the
  # guard sees it at work on slow and on fast machines.
  *"Propose the change"*)
    (
      i=0
      while [ "$i" -lt 600 ] && ! grep -q 'in the propose turn' "$2/.boss/journal.md" 2>/dev/null; do i=$((i + 1)); sleep 0.05; done
      printf 'working' >"$HERDR_STUB_AGENT_STATUS_FILE"
    ) >/dev/null 2>&1 &
    ;;
esac
exit 0
EOF
chmod +x "$STUB/guard-timeout-hook.sh"
out="$(HERDR_NO_ARTIFACTS=1 HERDR_PROMPT_HOOK="$STUB/guard-timeout-hook.sh" \
  HERDR_STUB_AGENT_STATUS_FILE="$STUB/guard-timeout.status" \
  BOSS_ARTIFACT_GUARD_TIMEOUT_MS=700 \
  BOSS_ARTIFACT_GUARD_POLL_MS=50 BOSS_CODEX_SETTLE_QUIET_MS=300 \
  run_boss run --project "$P_AGT" --once --json)"
agt_req="$(jq -c '.pending_request // null' "$P_AGT/.boss/state.json")"
check_eq "artifact guard timeout: outcome" "standstill" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "artifact guard timeout: request kind" "standstill" "$(printf '%s' "$agt_req" | jq -r '.kind')"
check_eq "artifact guard timeout: guard outcome" "standstill" \
  "$(jq -r '.artifact_guard.outcome // empty' "$P_AGT/.boss/state.json")"
check_eq "artifact guard timeout: window recorded, no cap" "700" \
  "$(jq -r '.artifact_guard.timeout_ms' "$P_AGT/.boss/state.json")"
check_eq "artifact guard timeout: last result carries guard" "standstill" \
  "$(jq -r '.last_result.artifact_guard.outcome // empty' "$P_AGT/.boss/state.json")"
check_eq "artifact guard timeout: active change preserved" "guard-timeout" \
  "$(jq -r '.active_change // empty' "$P_AGT/.boss/state.json")"
check_eq "artifact guard timeout: phase preserved" "explore" \
  "$(jq -r '.phase // empty' "$P_AGT/.boss/state.json")"
check_eq "artifact guard timeout: apply never started" "0" \
  "$(grep -c '^apply$' "$HERDR_STUB_LOG" || true)"
check_contains "artifact guard timeout: journal outcome" "artifact guard for guard-timeout: outcome=standstill" \
  "$(cat "$P_AGT/.boss/journal.md")"

# A quiet worker with genuinely missing artifacts still pauses with
# artifacts_missing and carries the guard evidence in the request context.
new_stub_state artifact-guard-missing
P_AGM="$TMP/proj-artifact-guard-missing"
make_project "$P_AGM" "" $'[roles]\nplan = "codex"\napply = "opencode"'
printf -- '- [ ] guard-missing — pending\n' >"$P_AGM/openspec/queue.md"
out="$(HERDR_NO_ARTIFACTS=1 HERDR_STUB_SESSION_ID=ses-missing \
  BOSS_CODEX_SESSIONS_DIR="$STUB/no-codex-sessions" \
  BOSS_CODEX_SETTLE_QUIET_MS=200 BOSS_CODEX_SETTLE_POLL_MS=50 \
  BOSS_ARTIFACT_GUARD_POLL_MS=50 BOSS_ARTIFACT_GUARD_TIMEOUT_MS=1000 \
  run_boss run --project "$P_AGM" --once --json)"
agm_req="$(jq -c '.pending_request // null' "$P_AGM/.boss/state.json")"
check_eq "artifact guard missing: pause outcome" "artifacts_missing" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "artifact guard missing: guard outcome" "artifacts_missing" \
  "$(jq -r '.artifact_guard.outcome // empty' "$P_AGM/.boss/state.json")"
check_eq "artifact guard missing: request context guard evidence" "artifacts_missing" \
  "$(printf '%s' "$agm_req" | jq -r '.context.artifact_guard.outcome // empty')"
check_eq "artifact guard missing: active change inspectable" "guard-missing|explore" \
  "$(jq -r '"\(.active_change // "")|\(.phase // "")"' "$P_AGM/.boss/state.json")"
check_eq "artifact guard missing: journal outcome" "1" \
  "$(grep -c 'artifact guard for guard-missing: outcome=artifacts_missing' "$P_AGM/.boss/journal.md" || true)"

# Complete prewritten changes still skip exploration and the guard.
new_stub_state artifact-guard-skip
P_AGS="$TMP/proj-artifact-guard-skip"
make_project "$P_AGS"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_AGS/boss.toml"
seed_change "$P_AGS" "guard-skip"
git -C "$P_AGS" add openspec
git -C "$P_AGS" commit -qm "seed guard-skip"
printf -- '- [ ] guard-skip — pending\n' >"$P_AGS/openspec/queue.md"
out="$(run_boss run --project "$P_AGS" --once --json)"
check_eq "artifact guard skip: complete prewritten finishes" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_contains "artifact guard skip: exploration skipped" "exploration skipped for guard-skip: change artifacts already present" \
  "$(cat "$P_AGS/.boss/journal.md")"
check_eq "artifact guard skip: no plan worker prompt" "0" \
  "$(grep -c '^agent prompt .*plan-guard-skip' "$HERDR_STUB_LOG" || true)"

finish_case
