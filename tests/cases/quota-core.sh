#!/usr/bin/env bash
# Regression case: quota-core
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 15. Subscription quota monitoring: adapters, evaluator, config, gating,
# waiting/stop/resume, status/run output and doctor.
new_stub_state quota

# 15a. Read-only adapters: Codex rollouts and Claude statusline state.
QAD="$QSTUB/adapters"
mkdir -p "$QAD/codex/2026/12/18" "$QAD/claude"
QAD_CLAUDE="$QAD/claude/rate-limits.json"
cat >"$QAD/codex/2026/12/18/rollout-a.jsonl" <<EOF
{"timestamp":"$QOBS","type":"event_msg","payload":{"info":{"rate_limits":{"primary":{"used_percent":41,"window_minutes":300,"resets_at":$((QNOW + 3600))},"secondary":{"used_percent":30,"window_minutes":10080,"resets_at":$((QNOW + 7200))}}}}}
EOF
write_claude_quota_file "$QAD_CLAUDE" 45 30 "$((QNOW + 3600))" "$((QNOW + 7200))" "$QOBS"
out="$(quota_py "$QAD/codex" "$QAD_CLAUDE" evaluate --kind codex --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: codex eligible" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: codex five hour used" "41" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent')"
check_eq "quota adapter: codex five hour window" "300" "$(printf '%s' "$out" | jq -r '.windows.five_hour.window_minutes')"
check_eq "quota adapter: codex five hour reset" "$((QNOW + 3600))" "$(printf '%s' "$out" | jq -r '.windows.five_hour.resets_at')"
check_eq "quota adapter: codex week used" "30" "$(printf '%s' "$out" | jq -r '.windows.week.used_percent')"
check_eq "quota adapter: codex week window" "10080" "$(printf '%s' "$out" | jq -r '.windows.week.window_minutes')"
check_eq "quota adapter: codex remaining" "59" "$(printf '%s' "$out" | jq -r '.windows.five_hour.remaining_percent')"
check_contains "quota adapter: codex source" "rollout-a.jsonl" "$(printf '%s' "$out" | jq -r '.source')"
check_eq "quota adapter: codex observed" "$QOBS" "$(printf '%s' "$out" | jq -r '.observed_at')"
# A newer-mtime session whose last rate_limits record is older must not hide
# a newer snapshot from another session (early quota-resume regression).
QMT="$QSTUB/adapters-mtime"
write_codex_quota_file "$QMT/newer-file/2026/12/20/rollout-a.jsonl" 85 44 "$((QNOW + 5000))" "$((QNOW + 7200))" "2026-12-20T14:22:16Z"
write_codex_quota_file "$QMT/older-file/2026/12/20/rollout-b.jsonl" 98 46 "$((QNOW + 5000))" "$((QNOW + 7200))" "2026-12-20T15:29:04Z"
touch -d '2026-12-20 18:33:33' "$QMT/newer-file/2026/12/20/rollout-a.jsonl"
touch -d '2026-12-20 16:29:04' "$QMT/older-file/2026/12/20/rollout-b.jsonl"
out="$(quota_py "$QMT" "$QSTUB/no-claude" evaluate --kind codex --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: newest record wins over mtime" "blocked" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: newest record used percent" "98" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent')"
check_contains "quota adapter: newest record source" "rollout-b.jsonl" "$(printf '%s' "$out" | jq -r '.source')"
out="$(quota_py "$QAD/codex" "$QAD_CLAUDE" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: claude eligible" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: claude five hour used" "45" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent')"
check_eq "quota adapter: claude week used" "30" "$(printf '%s' "$out" | jq -r '.windows.week.used_percent')"
check_eq "quota adapter: claude reset" "$((QNOW + 7200))" "$(printf '%s' "$out" | jq -r '.windows.week.resets_at')"
check_eq "quota adapter: claude observed" "$QOBS" "$(printf '%s' "$out" | jq -r '.observed_at')"
check_eq "quota adapter: claude source" "$QAD_CLAUDE" "$(printf '%s' "$out" | jq -r '.source')"

# Missing and malformed sources/windows are unknown, never zero.
tmp_missing="$QSTUB/adapters-missing"
out="$(quota_py "$tmp_missing/codex" "$tmp_missing/claude.json" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: missing source unknown" "unknown" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: missing five hour null" "null" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent // "null"')"
check_eq "quota adapter: missing week null" "null" "$(printf '%s' "$out" | jq -r '.windows.week.used_percent // "null"')"
check_contains "quota adapter: missing warning" "missing" "$(printf '%s' "$out" | jq -r '.warnings | join(" ")')"
out="$(quota_py "$QSTUB/no-codex" "$QONE" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: present window used" "10" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent')"
check_eq "quota adapter: missing window unknown" "unknown" "$(printf '%s' "$out" | jq -r '.windows.week.status')"
check_eq "quota adapter: missing window null used" "null" "$(printf '%s' "$out" | jq -r '.windows.week.used_percent // "null"')"
check_eq "quota adapter: missing window null remaining" "null" "$(printf '%s' "$out" | jq -r '.windows.week.remaining_percent // "null"')"
check_contains "quota adapter: missing window warning" "window(s) unknown: week" "$(printf '%s' "$out" | jq -r '.warnings | join(" ")')"
QMALW="$QSTUB/claude-malformed-window.json"
jq -nc --arg at "$QOBS" --argjson r "$((QNOW + 3600))" '{at: $at, rate_limits: {five_hour: {used_percentage: "abc", resets_at: "nope"}, seven_day: {used_percentage: 10, resets_at: $r}}}' >"$QMALW"
out="$(quota_py "$QSTUB/no-codex" "$QMALW" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: malformed window null" "null" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent // "null"')"
check_eq "quota adapter: malformed window unknown" "unknown" "$(printf '%s' "$out" | jq -r '.windows.five_hour.status')"
check_eq "quota adapter: malformed other window kept" "10" "$(printf '%s' "$out" | jq -r '.windows.week.used_percent')"
QBAD="$QSTUB/claude-malformed.json"
printf '{not-json\n' >"$QBAD"
out="$(quota_py "$QSTUB/no-codex" "$QBAD" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: malformed unknown" "unknown" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_contains "quota adapter: malformed warning" "malformed" "$(printf '%s' "$out" | jq -r '.warnings | join(" ")')"
QBIGC="$QSTUB/claude-oversized.json"
python3 - "$QBIGC" <<'PY'
import sys
open(sys.argv[1], "w").write('{"pad":"' + ("x" * (1024 * 1024 + 100)) + '"}')
PY
out="$(quota_py "$QSTUB/no-codex" "$QBIGC" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: oversized claude unknown" "unknown" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_contains "quota adapter: oversized claude bound" "exceeds" "$(printf '%s' "$out" | jq -r '.warnings | join(" ")')"
QBIGX="$QSTUB/codex-oversized/2026/rollout-big.jsonl"
mkdir -p "$(dirname "$QBIGX")"
python3 - "$QBIGX" "$QOBS" "$((QNOW + 3600))" <<'PY'
import sys
path, obs, reset = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(path, "w") as fh:
    fh.write('{"timestamp":"%s","payload":{"info":{"rate_limits":{"primary":{"used_percent":41,"resets_at":%d}}}}}\n' % (obs, reset))
    filler = '{"type":"filler","pad":"' + ("y" * 900) + '"}\n'
    while fh.tell() < 2 * 1024 * 1024:
        fh.write(filler)
PY
out="$(quota_py "$QSTUB/codex-oversized" "$QSTUB/no-claude" evaluate --kind codex --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: oversized codex unknown" "unknown" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: oversized codex bounded null" "null" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent // "null"')"

# Past reset time makes a window fresh (used reset to zero, no stale block).
QEXP="$QSTUB/claude-expired.json"
write_claude_quota_file "$QEXP" 99 99 "$((QNOW - 100))" "$((QNOW - 50))" "$QOBS"
out="$(quota_py "$QSTUB/no-codex" "$QEXP" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: expired reset eligible" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: expired reset fresh five hour" "0" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent')"
check_eq "quota adapter: expired reset fresh week" "0" "$(printf '%s' "$out" | jq -r '.windows.week.used_percent')"
check_eq "quota adapter: expired reset flag" "true" "$(printf '%s' "$out" | jq -r '.windows.five_hour.reset_passed')"
QXEXP="$QSTUB/codex-expired-reached/2026/rollout.jsonl"
mkdir -p "$(dirname "$QXEXP")"
cat >"$QXEXP" <<EOF
{"timestamp":"$QOBS","payload":{"info":{"rate_limit_reached_type":"primary","rate_limits":{"primary":{"used_percent":100,"resets_at":$((QNOW - 10))},"secondary":{"used_percent":10,"resets_at":$((QNOW + 1000))}}}}}
EOF
out="$(quota_py "$QSTUB/codex-expired-reached" "$QSTUB/no-claude" evaluate --kind codex --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: reached past reset eligible" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: reached past reset fresh" "0" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent')"

# Explicit limit-reached flags block even without percentages.
QLIM="$QSTUB/claude-limit-reached.json"
jq -nc --arg at "$QOBS" '{at: $at, rate_limits: {rate_limit_reached_type: "five_hour"}}' >"$QLIM"
out="$(quota_py "$QSTUB/no-codex" "$QLIM" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: claude reached blocked" "blocked" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: claude reached flag" "true" "$(printf '%s' "$out" | jq -r '.blocking_windows[0].reached')"
check_eq "quota adapter: claude reached no percent" "null" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent // "null"')"
QX_LIM="$QSTUB/codex-limit-reached/2026/rollout.jsonl"
mkdir -p "$(dirname "$QX_LIM")"
jq -nc --arg at "$QOBS" '{timestamp: $at, payload: {info: {rate_limit_reached_type: "primary", rate_limits: {}}}}' >"$QX_LIM"
out="$(quota_py "$QSTUB/codex-limit-reached" "$QSTUB/no-claude" evaluate --kind codex --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: codex reached blocked" "blocked" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: codex reached flag" "true" "$(printf '%s' "$out" | jq -r '.blocking_windows[0].reached')"
# Sentinel reached strings are not a reached limit.
QSENT="$QSTUB/claude-sentinel-reached.json"
jq -nc --arg at "$QOBS" --argjson r "$((QNOW + 3600))" '{at: $at, rate_limits: {rate_limit_reached_type: "none", five_hour: {used_percentage: 10, resets_at: $r}, seven_day: {used_percentage: 20, resets_at: $r}}}' >"$QSENT"
out="$(quota_py "$QSTUB/no-codex" "$QSENT" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: sentinel none eligible" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
QSENT2="$QSTUB/claude-sentinel-false.json"
jq -nc --arg at "$QOBS" --argjson r "$((QNOW + 3600))" '{at: $at, rate_limits: {rate_limit_reached_type: "false", five_hour: {used_percentage: 10, resets_at: $r}, seven_day: {used_percentage: 20, resets_at: $r}}}' >"$QSENT2"
out="$(quota_py "$QSTUB/no-codex" "$QSENT2" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: sentinel false eligible" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
# A Codex record carrying only an enclosing reached flag (no rate_limits) blocks.
QX_REACHED_ONLY="$QSTUB/codex-reached-only/2026/rollout.jsonl"
mkdir -p "$(dirname "$QX_REACHED_ONLY")"
jq -nc --arg at "$QOBS" '{timestamp: $at, type: "event_msg", payload: {info: {rate_limit_reached_type: "primary"}}}' >"$QX_REACHED_ONLY"
out="$(quota_py "$QSTUB/codex-reached-only" "$QSTUB/no-claude" evaluate --kind codex --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: reached-only codex blocked" "blocked" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: reached-only codex flag" "true" "$(printf '%s' "$out" | jq -r '.blocking_windows[0].reached')"
# MAX_CODEX_LINES bounds the scanned tail: an old rate_limits record beyond
# the last 5000 lines is not read and the provider stays unknown.
QX_LINES="$QSTUB/codex-many-lines/2026/rollout.jsonl"
mkdir -p "$(dirname "$QX_LINES")"
python3 - "$QX_LINES" "$QOBS" "$((QNOW + 3600))" <<'PY'
import json, sys
path, obs, reset = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(path, "w") as fh:
    fh.write(json.dumps({"timestamp": obs, "payload": {"info": {"rate_limits": {"primary": {"used_percent": 41, "resets_at": reset}}}}}) + "\n")
    for i in range(5100):
        fh.write(json.dumps({"type": "filler", "n": i}) + "\n")
PY
out="$(quota_py "$QSTUB/codex-many-lines" "$QSTUB/no-claude" evaluate --kind codex --now "$QNOW" --config-json "$QCFG")"
check_eq "quota adapter: max codex lines bounded" "unknown" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota adapter: max codex lines null" "null" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent // "null"')"

# Read-only: adapter checks never change provider files.
QAD_BEFORE="$(quota_tree_state "$QAD")"
quota_py "$QAD/codex" "$QAD_CLAUDE" evaluate --kind codex --now "$QNOW" --config-json "$QCFG" >/dev/null
quota_py "$QAD/codex" "$QAD_CLAUDE" evaluate --kind claude --now "$QNOW" --config-json "$QCFG" >/dev/null
QAD_AFTER="$(quota_tree_state "$QAD")"
check_eq "quota adapter: provider files untouched" "$QAD_BEFORE" "$QAD_AFTER"

# 15b. Shared eligibility evaluator fixtures.
QEV="$QSTUB/evaluator"
mkdir -p "$QEV"
write_claude_quota_file "$QEV/below.json" 89 96 "$((QNOW + 100))" "$((QNOW + 1000))" "$QOBS"
out="$(quota_py "$QSTUB/no-codex" "$QEV/below.json" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota eval: below threshold eligible" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota eval: below threshold no blocking" "0" "$(printf '%s' "$out" | jq -r '.blocking_windows | length')"
check_eq "quota eval: thresholds defaults" "90/97/60" "$(printf '%s' "$out" | jq -r '"\(.thresholds.five_hour_stop_percent)/\(.thresholds.week_stop_percent)/\(.thresholds.poll_s)"')"
check_eq "quota eval: source and observed" "$QEV/below.json|$QOBS" "$(printf '%s' "$out" | jq -r '"\(.source)|\(.observed_at)"')"
check_eq "quota eval: below threshold resume null" "null" "$(printf '%s' "$out" | jq -r '.resume_at // "null"')"
write_claude_quota_file "$QEV/at.json" 90 10 "$((QNOW + 100))" "$((QNOW + 1000))" "$QOBS"
out="$(quota_py "$QSTUB/no-codex" "$QEV/at.json" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota eval: threshold reached blocked" "blocked" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota eval: threshold blocking window" "claude/five_hour/90/90" "$(printf '%s' "$out" | jq -r '.blocking_windows[0] | "\(.provider)/\(.window)/\(.used_percent)/\(.threshold_percent)"')"
check_eq "quota eval: threshold resume_at" "$((QNOW + 100))" "$(printf '%s' "$out" | jq -r '.resume_at')"
write_codex_quota_file "$QEV/multi/2026/rollout.jsonl" 95 99 "$((QNOW + 100))" "$((QNOW + 500))" "$QOBS"
out="$(quota_py "$QEV/multi" "$QSTUB/no-claude" evaluate --kind codex --now "$QNOW" --config-json "$QCFG")"
check_eq "quota eval: multiple windows blocked" "blocked" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota eval: multiple blocking count" "2" "$(printf '%s' "$out" | jq -r '.blocking_windows | length')"
check_eq "quota eval: max reset chosen" "$((QNOW + 500))" "$(printf '%s' "$out" | jq -r '.resume_at')"
write_claude_quota_file "$QEV/override.json" 10 96 "$((QNOW + 100))" "$((QNOW + 1000))" "$QOBS"
out="$(quota_py "$QSTUB/no-codex" "$QEV/override.json" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota eval: default allows week 96" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
out="$(quota_py "$QSTUB/no-codex" "$QEV/override.json" evaluate --kind claude --now "$QNOW" --config-json "$QCFG_OVERRIDE")"
check_eq "quota eval: override blocks week 96" "blocked" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota eval: override threshold value" "95" "$(printf '%s' "$out" | jq -r '.blocking_windows[0].threshold_percent')"
out="$(quota_py "$QSTUB/no-codex" "$QEV/override.json" evaluate --kind claude --now "$QNOW" --config-json "$QCFG_DISABLED")"
check_eq "quota eval: disabled allows work" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota eval: disabled threshold flag" "false" "$(printf '%s' "$out" | jq -r '.thresholds.enabled')"
write_claude_quota_file "$QEV/expired.json" 99 99 "$((QNOW - 100))" "$((QNOW - 50))" "$QOBS"
out="$(quota_py "$QSTUB/no-codex" "$QEV/expired.json" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota eval: expired reset eligible" "eligible" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota eval: expired reset fresh" "0" "$(printf '%s' "$out" | jq -r '.windows.five_hour.used_percent')"
out="$(quota_py "$QSTUB/no-codex" "$QSTUB/no-claude" evaluate --kind claude --now "$QNOW" --config-json "$QCFG")"
check_eq "quota eval: unknown data" "unknown" "$(printf '%s' "$out" | jq -r '.eligibility')"
check_eq "quota eval: unknown flag" "true" "$(printf '%s' "$out" | jq -r '.unknown')"
check_contains "quota eval: unknown warning" "unknown" "$(printf '%s' "$out" | jq -r '.warnings | join(" ")')"

# 15c. Project [quota] config validation, defaults and template keys.
write_quota_cfg "" ""
out="$(run_boss config-json --project "$QCFGPROJ")"
check_eq "quota config: default enabled" "true" "$(printf '%s' "$out" | jq -r '.quota.enabled')"
check_eq "quota config: default five hour" "90" "$(printf '%s' "$out" | jq -r '.quota.five_hour_stop_percent')"
check_eq "quota config: default week" "97" "$(printf '%s' "$out" | jq -r '.quota.week_stop_percent')"
check_eq "quota config: default poll" "60" "$(printf '%s' "$out" | jq -r '.quota.poll_s')"
check_eq "quota config: defaults inherited claude" "90/97" "$(printf '%s' "$out" | jq -r '"\(.quota.claude.five_hour_stop_percent)/\(.quota.claude.week_stop_percent)"')"
check_eq "quota config: defaults inherited codex" "90/97" "$(printf '%s' "$out" | jq -r '"\(.quota.codex.five_hour_stop_percent)/\(.quota.codex.week_stop_percent)"')"
write_quota_cfg $'[quota]\nenabled = true\nfive_hour_stop_percent = 80\nweek_stop_percent = 95\npoll_s = 5\n[quota.claude]\nweek_stop_percent = 90\n[quota.codex]\nfive_hour_stop_percent = 85' ""
out="$(run_boss config-json --project "$QCFGPROJ")"
check_eq "quota config: overrides accepted" "true/80/95/5" "$(printf '%s' "$out" | jq -r '"\(.quota.enabled)/\(.quota.five_hour_stop_percent)/\(.quota.week_stop_percent)/\(.quota.poll_s)"')"
check_eq "quota config: claude override" "80/90" "$(printf '%s' "$out" | jq -r '"\(.quota.claude.five_hour_stop_percent)/\(.quota.claude.week_stop_percent)"')"
check_eq "quota config: codex override" "85/95" "$(printf '%s' "$out" | jq -r '"\(.quota.codex.five_hour_stop_percent)/\(.quota.codex.week_stop_percent)"')"
write_quota_cfg $'[quota]\nenabled = false' ""
out="$(run_boss config-json --project "$QCFGPROJ")"
check_eq "quota config: disabled accepted" "false" "$(printf '%s' "$out" | jq -r '.quota.enabled')"
qbad=0
for snippet in \
  $'[quota]\nfive_hour_stop_percent = 0' \
  $'[quota]\nfive_hour_stop_percent = 101' \
  $'[quota]\nfive_hour_stop_percent = 90.5' \
  $'[quota]\npoll_s = 0' \
  $'[quota]\npoll_s = 1.5' \
  $'[quota]\nenabled = "yes"' \
  $'[quota]\nunknown_key = 1' \
  $'[quota]\nclaude = "x"' \
  $'[quota.claude]\nweek_stop_percent = 0' \
  $'[quota.claude]\npoll_s = 5'; do
  qbad=$((qbad + 1))
  write_quota_cfg "$snippet" ""
  err="$(run_boss_fail config-json --project "$QCFGPROJ")"; rc=$?
  check_eq "quota config: invalid $qbad rejected" "1" "$rc"
  check_contains "quota config: invalid $qbad token" "invalid_quota_config" "$err"
done
cat >"$QCFGPROJ/boss.toml" <<'EOF'
quota = "nope"
[roles]
apply = "codex"
[runners.codex]
kind = "codex"
model = "m"
EOF
err="$(run_boss_fail config-json --project "$QCFGPROJ")"; rc=$?
check_eq "quota config: non-table quota rejected" "1" "$rc"
check_contains "quota config: non-table token" "invalid_quota_config" "$err"
write_quota_cfg "" $'quota = true'
err="$(run_boss_fail config-json --project "$QCFGPROJ")"; rc=$?
check_eq "quota config: tests quota rejected" "1" "$rc"
check_contains "quota config: tests quota token" "invalid_quota_config" "$err"
QINIT="$TMP/proj-quota-init"
mkdir -p "$QINIT/openspec"
run_boss init --project "$QINIT" >/dev/null 2>&1
qinit_cfg="$(cat "$QINIT/boss.toml")"
for qkey in '# [quota]' '# enabled = true' '# five_hour_stop_percent = 90' '# week_stop_percent = 97' '# poll_s = 60' '# [quota.claude]' '# [quota.codex]'; do
  check_contains "quota template: $qkey" "$qkey" "$qinit_cfg"
done

finish_case
