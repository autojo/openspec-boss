#!/usr/bin/env bash
# Regression case: queue-overrides
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 37. Per-change queue runner overrides: parsing, CLI, precedence, snapshot
# immutability, visibility, early validation and read-only doctor checks.
new_stub_state queue-runner-overrides
P_QRO="$TMP/proj-queue-runner-overrides"
make_project "$P_QRO" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
cat >>"$P_QRO/boss.toml" <<'EOF'

[runners.claude-core]
kind = "claude"
model = "claude-opus-5-5"
apply = "/openspec-apply-change {change}"
EOF
cat >"$P_QRO/openspec/queue.md" <<'EOF'
# Change queue
- [ ] example-change — pending [apply=claude-core]
- [ ] second-change — pending [plan=claude apply=claude-core review=claude]
- [ ] prose-brackets — pending mention [apply=fake] inside prose
- [ ] trailing-prose — pending see [note]
- [ ] malformed — pending [apply=]
- [ ] keep-note — pending — operator note [apply=claude-core]
- [ ] note-done — pending — operator note: done later [apply=claude]
| table-one | pending [apply=claude-core] |
| table-two | active | [plan=claude review=claude] |
| single [apply=claude] |
EOF
qjson="$(run_boss queue --project "$P_QRO" --json)"
check_eq "queue override: list apply parsed" "claude-core" \
  "$(printf '%s' "$qjson" | jq -r '.queue[] | select(.change=="example-change") | .runners.apply')"
check_eq "queue override: list status unchanged" "pending" \
  "$(printf '%s' "$qjson" | jq -r '.queue[] | select(.change=="example-change") | .status')"
check_eq "queue override: all roles parsed" "claude/claude-core/claude" \
  "$(printf '%s' "$qjson" | jq -r '.queue[] | select(.change=="second-change") | "\(.runners.plan)/\(.runners.apply)/\(.runners.review)"')"
check_eq "queue override: prose brackets ignored" "true" \
  "$(printf '%s' "$qjson" | jq -r '(.queue[] | select(.change=="prose-brackets") | has("runners")) | not')"
check_eq "queue override: trailing prose ignored" "true" \
  "$(printf '%s' "$qjson" | jq -r '(.queue[] | select(.change=="trailing-prose") | has("runners")) | not')"
check_eq "queue override: malformed block ignored" "true" \
  "$(printf '%s' "$qjson" | jq -r '(.queue[] | select(.change=="malformed") | has("runners")) | not')"
check_eq "queue override: table trailing block parsed" "claude-core" \
  "$(printf '%s' "$qjson" | jq -r '.queue[] | select(.change=="table-one") | .runners.apply')"
check_eq "queue override: table last cell parsed" "active/claude/claude" \
  "$(printf '%s' "$qjson" | jq -r '.queue[] | select(.change=="table-two") | "\(.status)/\(.runners.plan)/\(.runners.review)"')"
check_eq "queue override: one-column table parsed" "claude" \
  "$(printf '%s' "$qjson" | jq -r '.queue[] | select(.change=="single") | .runners.apply')"
check_eq "queue override: description status word does not win" "pending" \
  "$(printf '%s' "$qjson" | jq -r '.queue[] | select(.change=="note-done") | .status')"
run_boss queue add cli-added --review claude --plan codex --apply claude --project "$P_QRO" >/dev/null
check_contains "queue override: add renders canonical suffix" \
  "- [ ] cli-added — pending [plan=codex apply=claude review=claude]" "$(cat "$P_QRO/openspec/queue.md")"
run_boss queue set cli-added --status active --project "$P_QRO" >/dev/null
check_contains "queue override: status update preserves suffix" \
  "- [ ] cli-added — active [plan=codex apply=claude review=claude]" "$(cat "$P_QRO/openspec/queue.md")"
run_boss queue set cli-added --apply none --project "$P_QRO" >/dev/null
check_contains "queue override: none clears role and keeps order" \
  "- [ ] cli-added — active [plan=codex review=claude]" "$(cat "$P_QRO/openspec/queue.md")"
qafter="$(run_boss queue --project "$P_QRO" --json)"
check_eq "queue override: cleared role absent" "null" \
  "$(printf '%s' "$qafter" | jq -r '.queue[] | select(.change=="cli-added") | .runners.apply // "null"')"
run_boss queue set keep-note --status active --project "$P_QRO" >/dev/null
check_contains "queue override: status rewrite keeps unrelated text" \
  "- [ ] keep-note — active — operator note [apply=claude-core]" "$(cat "$P_QRO/openspec/queue.md")"
run_boss queue set keep-note --review claude --project "$P_QRO" >/dev/null
check_contains "queue override: role update keeps unrelated text" \
  "- [ ] keep-note — active — operator note [apply=claude-core review=claude]" "$(cat "$P_QRO/openspec/queue.md")"
run_boss queue set table-one --status active --project "$P_QRO" >/dev/null
check_contains "queue override: table status update preserves override" \
  "| table-one | active [apply=claude-core] |" "$(cat "$P_QRO/openspec/queue.md")"
run_boss queue set single --review codex --project "$P_QRO" >/dev/null
check_contains "queue override: one-column table keeps suffix" \
  "| single | pending [apply=claude review=codex] |" "$(cat "$P_QRO/openspec/queue.md")"
qsingle="$(run_boss queue --project "$P_QRO" --json)"
check_eq "queue override: one-column table runners exposed" "claude/codex" \
  "$(printf '%s' "$qsingle" | jq -r '.queue[] | select(.change=="single") | "\(.runners.apply)/\(.runners.review)"')"
run_boss queue set note-done --status active --project "$P_QRO" >/dev/null
check_eq "queue override: preserved description status round-trips" "active" \
  "$(run_boss queue --project "$P_QRO" --json | jq -r '.queue[] | select(.change=="note-done") | .status')"
check_contains "queue override: preserved description text remains" \
  "- [ ] note-done — active — operator note: done later [apply=claude]" "$(cat "$P_QRO/openspec/queue.md")"
qhash_invalid_before="$(sha256sum "$P_QRO/openspec/queue.md" | cut -d' ' -f1)"
err="$(run_boss_fail queue set keep-note --status bogus --project "$P_QRO")"; rc=$?
check_eq "queue override: invalid status rejected" "2" "$rc"
check_contains "queue override: invalid status message" "pending, done or active" "$err"
check_eq "queue override: invalid status leaves queue" "$qhash_invalid_before" \
  "$(sha256sum "$P_QRO/openspec/queue.md" | cut -d' ' -f1)"
run_boss queue add review-check --review claude --project "$P_QRO" >/dev/null
run_boss review start review-check --project "$P_QRO" --runner claude --json >/dev/null
check_contains "queue override: explicit review journals cli source" \
  "(reviewer claude, source cli)" "$(cat "$P_QRO/.boss/journal.md")"
qhash_before="$(sha256sum "$P_QRO/openspec/queue.md" | cut -d' ' -f1)"
qdoc="$(run_boss doctor --project "$P_QRO" --json)"
check_eq "queue override: doctor valid overrides ok" "ok" \
  "$(printf '%s' "$qdoc" | jq -r '.checks[] | select(.id=="queue_runners") | .status')"
check_eq "queue override: doctor read-only queue" "$qhash_before" \
  "$(sha256sum "$P_QRO/openspec/queue.md" | cut -d' ' -f1)"
check_contains "queue override docs: README annotation" "- [ ] example-change — pending [apply=claude-core]" "$(cat "$ROOT/README.md")"
check_contains "queue override docs: README clear flag" "boss queue set example-change --apply none" "$(cat "$ROOT/README.md")"
check_contains "queue override docs: skill annotation" "[plan=claude apply=claude-core review=claude]" "$(cat "$ROOT/boss/SKILL.md")"

# Precedence and snapshot resolution (direct runtime helpers, no worker loops).
P_QRES="$TMP/proj-queue-resolution"
make_project "$P_QRES" "" $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "codex"'
cat >>"$P_QRES/boss.toml" <<'EOF'

[runners.claude-core]
kind = "claude"
model = "claude-opus-5-5"
apply = "/openspec-apply-change {change}"
EOF
printf -- '- [ ] res-change — pending [plan=codex apply=claude-core review=claude]\n' >"$P_QRES/openspec/queue.md"
resolve_roles="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; for r in plan apply review; do role_runner_name_and_source "$2" "$r" "" "$3"; done' _ "$ROOT" "$P_QRES" res-change)"
check_eq "queue override resolution: plan/apply/review from queue" \
  $'codex\tqueue\nclaude-core\tqueue\nclaude\tqueue' "$resolve_roles"
resolved_json="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; for r in plan apply review; do resolve_role_runner "$2" "$r" "" "$3" | jq -r .name; done' _ "$ROOT" "$P_QRES" res-change)"
check_eq "queue override resolution: each role selects runner" $'codex\nclaude-core\nclaude' "$resolved_json"
explicit_pair="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; role_runner_name_and_source "$2" apply opencode "$3"' _ "$ROOT" "$P_QRES" res-change)"
check_eq "queue override resolution: explicit CLI wins" $'opencode\tcli' "$explicit_pair"
explicit_name="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; resolve_role_runner "$2" apply opencode "$3" | jq -r .name' _ "$ROOT" "$P_QRES" res-change)"
check_eq "queue override resolution: explicit runner JSON" "opencode" "$explicit_name"
mkdir -p "$P_QRES/.boss"
jq -n '{version:1, active_change:"res-change", phase:"apply", status:"running"}' >"$P_QRES/.boss/state.json"
bash -c '. "$1/runtime/bin/boss-lib.sh"; ensure_active_change_runners_snapshot "$2" res-change' _ "$ROOT" "$P_QRES"
check_eq "queue override snapshot: built from queue" "res-change/queue/claude-core" \
  "$(jq -r '"\(.change_runners.change)/\(.change_runners.source)/\(.change_runners.runners.apply)"' "$P_QRES/.boss/state.json")"
run_boss queue set res-change --apply opencode --project "$P_QRES" >/dev/null
qres="$(run_boss queue --project "$P_QRES" --json)"
check_eq "queue override snapshot: queue edit visible" "opencode" \
  "$(printf '%s' "$qres" | jq -r '.queue[] | select(.change=="res-change") | .runners.apply')"
st_res="$(run_boss status --project "$P_QRES" --json)"
check_eq "queue override snapshot: status keeps snapshot runner" "claude-core/queue-snapshot" \
  "$(printf '%s' "$st_res" | jq -r '"\(.effective_runners.apply.runner)/\(.effective_runners.apply.source)"')"
snap_plan="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; role_runner_name_and_source "$2" plan "" res-change' _ "$ROOT" "$P_QRES")"
check_eq "queue override snapshot: plan snapshot source" $'codex\tqueue-snapshot' "$snap_plan"
snap_review="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; role_runner_name_and_source "$2" review "" res-change' _ "$ROOT" "$P_QRES")"
check_eq "queue override snapshot: review snapshot source" $'claude\tqueue-snapshot' "$snap_review"
eff_json="$(bash -c '. "$1/runtime/bin/boss-lib.sh"; effective_runners_json "$2" res-change' _ "$ROOT" "$P_QRES")"
check_eq "queue override snapshot: effective runners JSON" "claude-core/queue-snapshot" \
  "$(printf '%s' "$eff_json" | jq -r '"\(.apply.runner)/\(.apply.source)"')"
# Older active state without a snapshot rebuilds it on first resume.
jq 'del(.change_runners)' "$P_QRES/.boss/state.json" >"$STUB/res-state"
mv "$STUB/res-state" "$P_QRES/.boss/state.json"
run_boss queue set res-change --apply claude-core --project "$P_QRES" >/dev/null
bash -c '. "$1/runtime/bin/boss-lib.sh"; ensure_active_change_runners_snapshot "$2" res-change' _ "$ROOT" "$P_QRES"
check_eq "queue override snapshot: older active rebuilt on resume" "claude-core" \
  "$(jq -r '.change_runners.runners.apply' "$P_QRES/.boss/state.json")"
check_contains "queue override snapshot: rebuild journaled" \
  "runner overrides snapshotted for res-change (source queue): plan=codex apply=claude-core review=claude" \
  "$(cat "$P_QRES/.boss/journal.md")"

# Complete artifacts with an apply override skip exploration and use it.
new_stub_state queue-override-run
P_QOR_RUN="$TMP/proj-queue-override-run"
make_project "$P_QOR_RUN"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QOR_RUN/boss.toml"
cat >>"$P_QOR_RUN/boss.toml" <<'EOF'

[runners.claude-core]
kind = "claude"
model = "claude-opus-5-5"
apply = "/openspec-apply-change {change}"
EOF
seed_change "$P_QOR_RUN" "example-change"
git -C "$P_QOR_RUN" add openspec
git -C "$P_QOR_RUN" commit -qm "seed example-change"
printf -- '- [ ] example-change — pending [apply=claude-core]\n' >"$P_QOR_RUN/openspec/queue.md"
st_before="$(run_boss status --project "$P_QOR_RUN" --json)"
check_eq "queue override status: next queue runners" "claude-core" \
  "$(printf '%s' "$st_before" | jq -r '.next_queue_runners.runners.apply')"
check_eq "queue override status: effective apply" "claude-core/queue" \
  "$(printf '%s' "$st_before" | jq -r '"\(.effective_runners.apply.runner)/\(.effective_runners.apply.source)"')"
st_text="$(run_boss status --project "$P_QOR_RUN")"
check_contains "queue override status text: effective runner" "effective runners:" "$st_text"
check_contains "queue override status text: runner source" "apply=claude-core[queue]" "$st_text"
out="$(run_boss run --project "$P_QOR_RUN" --once --json)"
check_eq "queue override run: finished" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "queue override run: effective apply runner" "claude-core" \
  "$(printf '%s' "$out" | jq -r '.effective_runners.apply.runner')"
check_eq "queue override run: effective apply source" "queue-snapshot" \
  "$(printf '%s' "$out" | jq -r '.effective_runners.apply.source')"
check_contains "queue override run: skip journal names apply runner" \
  "exploration skipped for example-change: change artifacts already present; apply uses claude-core (source queue-snapshot)" \
  "$(cat "$P_QOR_RUN/.boss/journal.md")"
check_contains "queue override run: apply phase journal runner" \
  "apply runner claude-core, source queue-snapshot" "$(cat "$P_QOR_RUN/.boss/journal.md")"
check_eq "queue override run: no plan prompt" "0" \
  "$(grep -c '^agent prompt .*plan-example-change' "$HERDR_STUB_LOG" || true)"
check_eq "queue override run: apply starts claude" "1" \
  "$(grep -c 'agent start apply-example-change --kind claude' "$HERDR_AGENT_START_LOG" || true)"
check_eq "queue override run: apply not global opencode" "0" \
  "$(grep -c 'agent start apply-example-change --kind opencode' "$HERDR_AGENT_START_LOG" || true)"
check_eq "queue override run: snapshot cleared after archive" "null" \
  "$(jq -r '.change_runners // "null"' "$P_QOR_RUN/.boss/state.json")"
check_contains "queue override run: done line keeps override" \
  "- [x] example-change — done [apply=claude-core]" "$(cat "$P_QOR_RUN/openspec/queue.md")"

# Unknown override runner fails before any branch, tab or worker and doctor
# reports it read-only.
new_stub_state queue-override-unknown
P_QOR_UK="$TMP/proj-queue-override-unknown"
make_project "$P_QOR_UK"
sed -i 's|^command = .*|command = "echo 2 passed, 0 failed"|' "$P_QOR_UK/boss.toml"
seed_change "$P_QOR_UK" "unknown-runner-change"
git -C "$P_QOR_UK" add openspec
git -C "$P_QOR_UK" commit -qm "seed unknown-runner-change"
printf -- '- [ ] unknown-runner-change — pending [apply=missing-runner]\n' >"$P_QOR_UK/openspec/queue.md"
err="$(run_boss_fail run --project "$P_QOR_UK" --once --json)"; rc=$?
check_eq "queue override unknown: run fails" "1" "$rc"
check_contains "queue override unknown: error token" "unknown_runner" "$err"
check_contains "queue override unknown: names missing runner" "missing-runner" "$err"
check_eq "queue override unknown: no branch" "0" \
  "$(git -C "$P_QOR_UK" branch --format='%(refname:short)' | grep -c '^boss/' || true)"
check_eq "queue override unknown: no tab" "0" \
  "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
check_eq "queue override unknown: no worker start" "0" \
  "$(wc -l <"$HERDR_AGENT_START_LOG" | tr -d ' ')"
check_contains "queue override unknown: queue untouched" \
  "- [ ] unknown-runner-change — pending [apply=missing-runner]" "$(cat "$P_QOR_UK/openspec/queue.md")"
uk_hash_before="$(sha256sum "$P_QOR_UK/openspec/queue.md" | cut -d' ' -f1)"
uk_doc="$(run_boss doctor --project "$P_QOR_UK" --json)"
check_eq "queue override unknown: doctor fails" "fail" \
  "$(printf '%s' "$uk_doc" | jq -r '.checks[] | select(.id=="queue_runners") | .status')"
check_contains "queue override unknown: doctor names runner" "missing-runner" \
  "$(printf '%s' "$uk_doc" | jq -r '.checks[] | select(.id=="queue_runners") | .hint')"
check_eq "queue override unknown: doctor read-only" "$uk_hash_before" \
  "$(sha256sum "$P_QOR_UK/openspec/queue.md" | cut -d' ' -f1)"
err="$(run_boss_fail queue run --project "$P_QOR_UK" --json)"; rc=$?
check_eq "queue override unknown: queue run fails" "1" "$rc"
check_contains "queue override unknown: queue run error token" "unknown_runner" "$err"
check_contains "queue override unknown: queue run names runner" "missing-runner" "$err"
check_eq "queue override unknown: queue run starts no supervisor" "absent" \
  "$([ -f "$P_QOR_UK/.boss/supervisor.json" ] && echo present || echo absent)"
check_eq "queue override unknown: queue run opens no status tab" "0" \
  "$(grep -c 'Boss queue' "$HERDR_STUB_LOG" || true)"

# Origin and scope next to runner overrides (change 3): old lines stay readable.
new_stub_state queue-origin
P_QOS="$TMP/proj-queue-origin"
make_project "$P_QOS"
printf -- '# Change queue\n\n- [ ] plain — pending\n- [ ] with-runner — pending [apply=claude]\n- [ ] derived-a — pending [apply=claude] {derived: adds the flag; "done" and active are only words}\n| derived-b | pending {derived: table row} |\n' >"$P_QOS/openspec/queue.md"
qos="$(run_boss queue --project "$P_QOS" --json)"
check_eq "queue origin: line without a block is the operator's" "operator" "$(printf '%s' "$qos" | jq -r '.queue[] | select(.change == "plain") | .origin')"
check_eq "queue origin: runner block alone" "claude operator" "$(printf '%s' "$qos" | jq -r '.queue[] | select(.change == "with-runner") | "\(.runners.apply) \(.origin)"')"
check_eq "queue origin: both blocks" "claude derived" "$(printf '%s' "$qos" | jq -r '.queue[] | select(.change == "derived-a") | "\(.runners.apply) \(.origin)"')"
check_eq "queue origin: status words in the scope are not read" "pending" "$(printf '%s' "$qos" | jq -r '.queue[] | select(.change == "derived-a") | .status')"
check_eq "queue origin: table row" "derived table row" "$(printf '%s' "$qos" | jq -r '.queue[] | select(.change == "derived-b") | "\(.origin) \(.scope)"')"
check_eq "queue origin: the operator's entries are first, then the derived" "plain" "$(run_boss queue next --project "$P_QOS")"
run_boss queue set derived-a --status active --apply none --project "$P_QOS" >/dev/null
check_contains "queue origin: a rewrite keeps scope and drops the cleared runner" "- [ ] derived-a — active {derived: adds the flag;" "$(cat "$P_QOS/openspec/queue.md")"

# Precedence with levels: explicit CLI > queue override > level of the change > roles.
P_QLV="$TMP/proj-qlevel"
make_project "$P_QLV" $'[levels.hard]\napply = ["claude@medium", "claude@high"]\nreview = "codex"' $'[roles]\nplan = "opencode"\napply = "opencode"\nreview = "claude"'
mkdir -p "$P_QLV/.boss"
printf '{"active_change":"lv-a","phase":"apply"}\n' >"$P_QLV/.boss/state.json"
printf -- '- [ ] lv-a — pending [level=hard]\n- [ ] lv-b — pending [apply=codex level=hard]\n' >"$P_QLV/openspec/queue.md"
qlv() { env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 bash -c '. "$1/runtime/bin/boss-lib.sh"; . "$1/runtime/bin/boss-escalation.sh"; shift; "$@"' _ "$ROOT" "$@"; }
qlv escalation_ensure "$P_QLV" lv-a >/dev/null
check_eq "level precedence: level beats the role default" "claude	level" "$(qlv role_runner_name_and_source "$P_QLV" apply "" lv-a)"
check_eq "level precedence: the level names the reviewer" "codex	level" "$(qlv role_runner_name_and_source "$P_QLV" review "" lv-a)"
check_eq "level precedence: the plan role falls back to the roles" "opencode	default" "$(qlv role_runner_name_and_source "$P_QLV" plan "" lv-a)"
check_eq "level precedence: explicit CLI beats the level" "opencode	cli" "$(qlv role_runner_name_and_source "$P_QLV" apply opencode lv-a)"
printf '{"active_change":"lv-b","phase":"apply","change_runners":{"change":"lv-b","runners":{"apply":"codex"},"apply":"codex"}}\n' >"$P_QLV/.boss/state.json"
qlv escalation_ensure "$P_QLV" lv-b >/dev/null
check_eq "level precedence: queue override beats the level" "codex	queue-snapshot" "$(qlv role_runner_name_and_source "$P_QLV" apply "" lv-b)"
check_eq "level precedence: the override leaves a single step" "codex|1" "$(jq -r '.escalation | "\(.ladder[0].runner)|\(.ladder | length)"' "$P_QLV/.boss/state.json")"

finish_case
