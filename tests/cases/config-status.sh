#!/usr/bin/env bash
# Regression case: config-status
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# 1. Project-local config, no global fallback, isolation.
new_stub_state config
P_A="$TMP/proj-a"
P_B="$TMP/proj-b"
mkdir -p "$P_A/openspec" "$P_B/openspec" "$HOMEDIR/.config/openspec-boss"
cat >"$HOMEDIR/.config/openspec-boss/boss.toml" <<'EOF'
[roles]
apply = "global-junk"
[runners.global-junk]
kind = "codex"
model = "global-junk-model"
EOF
cat >"$P_A/boss.toml" <<'EOF'
[roles]
apply = "a-runner"
[runners.a-runner]
kind = "codex"
model = "model-a"
[tests]
command = "echo 1 passed, 0 failed"
timeout_s = 5
EOF
cat >"$P_B/boss.toml" <<'EOF'
[roles]
apply = "b-runner"
[runners.b-runner]
kind = "claude"
model = "model-b"
[tests]
command = "echo 1 passed, 0 failed"
timeout_s = 5
EOF
out="$(run_boss config-json --project "$P_A")"
check_eq "config: A runner" "a-runner" "$(printf '%s' "$out" | jq -r '.roles.apply')"
check_eq "config: A kind" "codex" "$(printf '%s' "$out" | jq -r '.runners["a-runner"].kind')"
out="$(run_boss config-json --project "$P_B")"
check_eq "config: B runner" "b-runner" "$(printf '%s' "$out" | jq -r '.roles.apply')"
check_eq "config: B kind" "claude" "$(printf '%s' "$out" | jq -r '.runners["b-runner"].kind')"
mkdir -p "$TMP/proj-missing"
err="$(run_boss_fail config-json --project "$TMP/proj-missing")"; rc=$?
check_eq "config: missing project rejected" "1" "$rc"
check_contains "config: missing error token" "config_missing" "$err"
check_not_contains "config: missing does not use global runner" "global-junk" "$err"
check_not_contains "config: missing does not list other project" "b-runner" "$err"
check_eq "config: no global boss.toml created" "unchanged" "$(head -n 1 "$HOMEDIR/.config/openspec-boss/boss.toml" | sed 's/\[roles\]/unchanged/')"

# 2. Slim schema validation: old global tables and ACP paths rejected.
new_stub_state schema
P_OLD="$TMP/proj-old"
mkdir -p "$P_OLD"
cat >"$P_OLD/boss.toml" <<'EOF'
[roles]
apply = "x"
[runners.x]
kind = "codex"
[projects]
p = "/tmp"
EOF
err="$(run_boss_fail config-json --project "$P_OLD")"; rc=$?
check_eq "schema: old projects rejected" "1" "$rc"
check_contains "schema: legacy token" "legacy_config" "$err"
for tbl in profiles agents missions; do
  cp "$P_OLD/boss.toml" "$P_OLD/boss.toml.tmp"
  sed -i "s/^\[projects\]/[$tbl]/" "$P_OLD/boss.toml.tmp"
  mv "$P_OLD/boss.toml.tmp" "$P_OLD/boss.toml"
  err="$(run_boss_fail config-json --project "$P_OLD")"
  check_contains "schema: old $tbl rejected" "legacy_config" "$err"
done
cat >"$P_OLD/boss.toml" <<'EOF'
default = "x"
[roles]
apply = "x"
[runners.x]
kind = "codex"
EOF
err="$(run_boss_fail config-json --project "$P_OLD")"
check_contains "schema: global default rejected" "legacy_config" "$err"
cat >"$P_OLD/boss.toml" <<'EOF'
[roles]
apply = "x"
[runners.x]
start = "acp"
command = "opencode"
model = "m"
EOF
err="$(run_boss_fail config-json --project "$P_OLD")"
check_contains "schema: acp runner rejected" "acp_removed" "$err"
cat >"$P_OLD/boss.toml" <<'EOF'
[roles]
apply = "x"
[runners.x]
kind = "opencode"
model = "m"
args = ["--model", "other"]
EOF
err="$(run_boss_fail config-json --project "$P_OLD")"
check_contains "schema: duplicate model flag rejected" "invalid_runner_model" "$err"
cat >"$P_OLD/boss.toml" <<'EOF'
[roles]
apply = "x"
[runners.x]
kind = "opencode"
model = "m"
[tests]
command = "true"
timeout_s = 0
EOF
err="$(run_boss_fail config-json --project "$P_OLD")"
check_contains "schema: invalid timeout rejected" "invalid_test_timeout" "$err"
cat >"$P_OLD/boss.toml" <<'EOF'
[roles]
apply = "x"
[runners.x]
kind = "opencode"
model = "m"
[tests]
command = "echo 1 passed"
timeout_s = 5
EOF
out="$(run_boss config-json --project "$P_OLD")"
check_eq "schema: optional review omitted valid" "null" "$(printf '%s' "$out" | jq -r '.roles.review // "null"')"
cat >"$P_OLD/boss.toml" <<'EOF'
[roles]
apply = "x"
[runners.x]
kind = "opencode"
model = "m"
[review]
runner = "x"
EOF
out="$(run_boss config-json --project "$P_OLD")"
check_eq "schema: optional review runner valid" "x" "$(printf '%s' "$out" | jq -r '.review.runner')"
cat >"$P_OLD/boss.toml" <<'EOF'
[roles]
apply = "codex"
[runners.codex]
kind = "codex"
model = "gpt-6.2-sol"
effort = "high"
args = ["-c", "model_reasoning_effort=low"]
EOF
err="$(run_boss_fail config-json --project "$P_OLD")"
check_contains "schema: codex effort duplicate rejected" "invalid_runner_model" "$err"
cat >"$P_OLD/boss.toml" <<'EOF'
[roles]
apply = "codex"
[runners.codex]
kind = "codex"
model = "gpt-6.2-sol"
profile = "work"
args = ["-p", "other"]
EOF
err="$(run_boss_fail config-json --project "$P_OLD")"
check_contains "schema: codex profile duplicate rejected" "invalid_runner_model" "$err"

# 3. Generated template/gitignore, immutability and tracked warning.
new_stub_state init
P_INIT="$TMP/proj-init"
mkdir -p "$P_INIT/openspec" "$P_INIT/tests"
printf '#!/bin/sh\necho 2 passed, 0 failed\n' >"$P_INIT/tests/run.sh"
chmod +x "$P_INIT/tests/run.sh"
out="$(run_boss init --project "$P_INIT" 2>"$STUB/init.err")"
check_eq "init: created" "created" "$(printf '%s' "$out" | jq -r '.status')"
check_eq "init: gitignored" "true" "$(printf '%s' "$out" | jq -r '.gitignored')"
check_eq "init: warns unpinned" "false" "$(printf '%s' "$out" | jq -r '.pinned')"
check_contains "init: warning names unpinned" "unpinned" "$(printf '%s' "$out" | jq -r '.warnings[0]')"
check_contains "init: stderr warning" "unpinned" "$(cat "$STUB/init.err")"
check_contains "init: template model comment" "# model =" "$(cat "$P_INIT/boss.toml")"
check_contains "init: gitignore has .boss" ".boss/" "$(cat "$P_INIT/.gitignore")"
check_contains "init: gitignore has boss.toml" "boss.toml" "$(cat "$P_INIT/.gitignore")"
check_contains "init: template has codex runner" 'kind = "codex"' "$(cat "$P_INIT/boss.toml")"
check_contains "init: template has claude runner" 'kind = "claude"' "$(cat "$P_INIT/boss.toml")"
check_contains "init: template has opencode runner" 'kind = "opencode"' "$(cat "$P_INIT/boss.toml")"
check_contains "init: claude apply uses installed skill name" 'apply = "/openspec-apply-change {change}"' "$(cat "$P_INIT/boss.toml")"
check_not_contains "init: no legacy claude apply default" '/opsx:apply' "$(cat "$P_INIT/boss.toml")"
init_oc_apply="$(awk '/^\[runners\.opencode\]$/{f=1;next} /^\[/{f=0} f && /^apply = /{print; exit}' "$P_INIT/boss.toml")"
check_eq "init: opencode apply uses installed skill name" 'apply = "/openspec-apply-change {change}"' "$init_oc_apply"
check_not_contains "init: no legacy opencode apply default" '/opsx-apply' "$(cat "$P_INIT/boss.toml")"
check_eq "init: generated config validates" "plan=codex apply=opencode review=claude boss=none" \
  "$(run_boss config-json --project "$P_INIT" | jq -r '"plan=\(.roles.plan) apply=\(.roles.apply) review=\(.roles.review) boss=\(.roles.boss // "none")"')"
check_contains "init: no global boss.toml path in template" "# This file is operator-owned" "$(cat "$P_INIT/boss.toml")"
h1="$(sha256sum "$P_INIT/boss.toml" | cut -d' ' -f1)"
out="$(run_boss init --project "$P_INIT")"
check_eq "init: second call exists" "exists" "$(printf '%s' "$out" | jq -r '.status')"
h2="$(sha256sum "$P_INIT/boss.toml" | cut -d' ' -f1)"
check_eq "init: existing config unchanged" "$h1" "$h2"
mkdir -p "$TMP/proj-tracked/openspec"
cp "$P_INIT/boss.toml" "$TMP/proj-tracked/boss.toml"
git -C "$TMP/proj-tracked" init -q
git -C "$TMP/proj-tracked" config user.name T
git -C "$TMP/proj-tracked" config user.email t@e
git -C "$TMP/proj-tracked" add boss.toml
git -C "$TMP/proj-tracked" commit -qm cfg
out="$(run_boss doctor --project "$TMP/proj-tracked" --json)"
check_eq "doctor: tracked config warns" "warn" "$(printf '%s' "$out" | jq -r '.checks[] | select(.id=="config_tracked") | .status')"
check_contains "doctor: tracked hint names gitignore" "gitignored" "$(printf '%s' "$out" | jq -r '.checks[] | select(.id=="config_tracked") | .hint')"
check_eq "doctor: did not modify config" "$h1" "$(sha256sum "$TMP/proj-tracked/boss.toml" | cut -d' ' -f1)"
# Claude apply template spelling doctor checks: advisory, read-only.
P_CLDOC="$TMP/proj-claude-doctor"
make_project "$P_CLDOC"
sed -i 's|^apply = "/openspec-apply-change {change}"|apply = "/opsx:apply {change}"|' "$P_CLDOC/boss.toml"
h_cl_legacy="$(sha256sum "$P_CLDOC/boss.toml" | cut -d' ' -f1)"
doc_cl_legacy="$(run_boss doctor --project "$P_CLDOC" --json)"
check_eq "claude doctor legacy: warning" "warn" "$(printf '%s' "$doc_cl_legacy" | jq -r '.checks[] | select(.id=="claude_apply_spelling:claude") | .status')"
cl_legacy_hint="$(printf '%s' "$doc_cl_legacy" | jq -r '.checks[] | select(.id=="claude_apply_spelling:claude") | .hint')"
check_contains "claude doctor legacy: names runner" "claude" "$cl_legacy_hint"
check_contains "claude doctor legacy: names template" "/opsx:apply {change}" "$cl_legacy_hint"
check_contains "claude doctor legacy: names expected command" "/openspec-apply-change {change}" "$cl_legacy_hint"
check_eq "claude doctor legacy: advisory not fail" "advisory" "$(printf '%s' "$doc_cl_legacy" | jq -r 'if .status == "fail" then "fail" else "advisory" end')"
check_eq "claude doctor legacy: no changed files" "false" "$(printf '%s' "$doc_cl_legacy" | jq -r '.changed_files')"
check_eq "claude doctor legacy: config byte-identical" "$h_cl_legacy" "$(sha256sum "$P_CLDOC/boss.toml" | cut -d' ' -f1)"
sed -i 's|^apply = "/opsx:apply {change}"|apply = "/openspec-apply-change {change}"|' "$P_CLDOC/boss.toml"
h_cl_valid="$(sha256sum "$P_CLDOC/boss.toml" | cut -d' ' -f1)"
doc_cl_valid="$(run_boss doctor --project "$P_CLDOC" --json)"
check_eq "claude doctor valid: ok" "ok" "$(printf '%s' "$doc_cl_valid" | jq -r '.checks[] | select(.id=="claude_apply_spelling:claude") | .status')"
check_eq "claude doctor valid: config byte-identical" "$h_cl_valid" "$(sha256sum "$P_CLDOC/boss.toml" | cut -d' ' -f1)"
sed -i 's|^apply = "/openspec-apply-change {change}"|apply = "custom-wrapper {change}"|' "$P_CLDOC/boss.toml"
h_cl_custom="$(sha256sum "$P_CLDOC/boss.toml" | cut -d' ' -f1)"
doc_cl_custom="$(run_boss doctor --project "$P_CLDOC" --json)"
check_eq "claude doctor custom: warning" "warn" "$(printf '%s' "$doc_cl_custom" | jq -r '.checks[] | select(.id=="claude_apply_spelling:claude") | .status')"
cl_custom_hint="$(printf '%s' "$doc_cl_custom" | jq -r '.checks[] | select(.id=="claude_apply_spelling:claude") | .hint')"
check_contains "claude doctor custom: names template" "custom-wrapper {change}" "$cl_custom_hint"
check_contains "claude doctor custom: names expected command" "/openspec-apply-change {change}" "$cl_custom_hint"
check_eq "claude doctor custom: advisory not fail" "advisory" "$(printf '%s' "$doc_cl_custom" | jq -r 'if .status == "fail" then "fail" else "advisory" end')"
check_eq "claude doctor custom: config byte-identical" "$h_cl_custom" "$(sha256sum "$P_CLDOC/boss.toml" | cut -d' ' -f1)"
sed -i 's|^apply = "custom-wrapper {change}"|apply = "custom-wrapper /openspec-apply-change {change}"|' "$P_CLDOC/boss.toml"
doc_cl_custom_ok="$(run_boss doctor --project "$P_CLDOC" --json)"
check_eq "claude doctor custom skill: ok" "ok" "$(printf '%s' "$doc_cl_custom_ok" | jq -r '.checks[] | select(.id=="claude_apply_spelling:claude") | .status')"
grep -v '^apply = "custom-wrapper /openspec-apply-change {change}"$' "$P_CLDOC/boss.toml" >"$P_CLDOC/boss.toml.tmp"
mv "$P_CLDOC/boss.toml.tmp" "$P_CLDOC/boss.toml"
h_cl_default="$(sha256sum "$P_CLDOC/boss.toml" | cut -d' ' -f1)"
doc_cl_default="$(run_boss doctor --project "$P_CLDOC" --json)"
check_eq "claude doctor default: ok" "ok" "$(printf '%s' "$doc_cl_default" | jq -r '.checks[] | select(.id=="claude_apply_spelling:claude") | .status')"
check_contains "claude doctor default: fallback template" "apply template: /openspec-apply-change {change}" \
  "$(printf '%s' "$doc_cl_default" | jq -r '.checks[] | select(.id=="claude_apply_spelling:claude") | .hint')"
check_eq "claude doctor default: config byte-identical" "$h_cl_default" "$(sha256sum "$P_CLDOC/boss.toml" | cut -d' ' -f1)"
# OpenCode apply template spelling doctor checks: advisory, read-only.
P_OCDOC="$TMP/proj-opencode-doctor"
make_project "$P_OCDOC"
oc_apply_edit() {
  local line="${1:-}"
  awk -v line="$line" '
    /^\[/ { in_oc = ($0 == "[runners.opencode]") }
    in_oc && /^apply = / { if (line != "") print line; next }
    { print }
  ' "$P_OCDOC/boss.toml" >"$P_OCDOC/boss.toml.tmp" && mv "$P_OCDOC/boss.toml.tmp" "$P_OCDOC/boss.toml"
}
for oc_legacy in "/opsx-apply {change}" "/opsx:apply {change}"; do
  oc_apply_edit "apply = \"$oc_legacy\""
  h_oc_legacy="$(sha256sum "$P_OCDOC/boss.toml" | cut -d' ' -f1)"
  doc_oc_legacy="$(run_boss doctor --project "$P_OCDOC" --json)"
  check_eq "opencode doctor legacy ($oc_legacy): warning" "warn" \
    "$(printf '%s' "$doc_oc_legacy" | jq -r '.checks[] | select(.id=="opencode_apply_spelling:opencode") | .status')"
  oc_legacy_hint="$(printf '%s' "$doc_oc_legacy" | jq -r '.checks[] | select(.id=="opencode_apply_spelling:opencode") | .hint')"
  check_contains "opencode doctor legacy ($oc_legacy): names runner" "opencode" "$oc_legacy_hint"
  check_contains "opencode doctor legacy ($oc_legacy): names template" "$oc_legacy" "$oc_legacy_hint"
  check_contains "opencode doctor legacy ($oc_legacy): names expected command" "/openspec-apply-change {change}" "$oc_legacy_hint"
  check_contains "opencode doctor legacy ($oc_legacy): read-only hint" "changed no file" "$oc_legacy_hint"
  check_eq "opencode doctor legacy ($oc_legacy): advisory not fail" "advisory" \
    "$(printf '%s' "$doc_oc_legacy" | jq -r 'if .status == "fail" then "fail" else "advisory" end')"
  check_eq "opencode doctor legacy ($oc_legacy): no changed files" "false" \
    "$(printf '%s' "$doc_oc_legacy" | jq -r '.changed_files')"
  check_eq "opencode doctor legacy ($oc_legacy): config byte-identical" "$h_oc_legacy" \
    "$(sha256sum "$P_OCDOC/boss.toml" | cut -d' ' -f1)"
done
oc_apply_edit 'apply = "/openspec-apply-change {change}"'
h_oc_valid="$(sha256sum "$P_OCDOC/boss.toml" | cut -d' ' -f1)"
doc_oc_valid="$(run_boss doctor --project "$P_OCDOC" --json)"
check_eq "opencode doctor valid: ok" "ok" \
  "$(printf '%s' "$doc_oc_valid" | jq -r '.checks[] | select(.id=="opencode_apply_spelling:opencode") | .status')"
check_contains "opencode doctor valid: reports template" "apply template: /openspec-apply-change {change}" \
  "$(printf '%s' "$doc_oc_valid" | jq -r '.checks[] | select(.id=="opencode_apply_spelling:opencode") | .hint')"
check_eq "opencode doctor valid: config byte-identical" "$h_oc_valid" \
  "$(sha256sum "$P_OCDOC/boss.toml" | cut -d' ' -f1)"
oc_apply_edit 'apply = "custom-wrapper {change}"'
h_oc_custom="$(sha256sum "$P_OCDOC/boss.toml" | cut -d' ' -f1)"
doc_oc_custom="$(run_boss doctor --project "$P_OCDOC" --json)"
check_eq "opencode doctor custom: warning" "warn" \
  "$(printf '%s' "$doc_oc_custom" | jq -r '.checks[] | select(.id=="opencode_apply_spelling:opencode") | .status')"
oc_custom_hint="$(printf '%s' "$doc_oc_custom" | jq -r '.checks[] | select(.id=="opencode_apply_spelling:opencode") | .hint')"
check_contains "opencode doctor custom: names runner" "opencode" "$oc_custom_hint"
check_contains "opencode doctor custom: names template" "custom-wrapper {change}" "$oc_custom_hint"
check_contains "opencode doctor custom: names expected command" "/openspec-apply-change {change}" "$oc_custom_hint"
check_eq "opencode doctor custom: advisory not fail" "advisory" \
  "$(printf '%s' "$doc_oc_custom" | jq -r 'if .status == "fail" then "fail" else "advisory" end')"
check_eq "opencode doctor custom: config byte-identical" "$h_oc_custom" \
  "$(sha256sum "$P_OCDOC/boss.toml" | cut -d' ' -f1)"
oc_apply_edit ""
h_oc_default="$(sha256sum "$P_OCDOC/boss.toml" | cut -d' ' -f1)"
doc_oc_default="$(run_boss doctor --project "$P_OCDOC" --json)"
check_eq "opencode doctor default: ok" "ok" \
  "$(printf '%s' "$doc_oc_default" | jq -r '.checks[] | select(.id=="opencode_apply_spelling:opencode") | .status')"
check_contains "opencode doctor default: fallback template" "apply template: /openspec-apply-change {change}" \
  "$(printf '%s' "$doc_oc_default" | jq -r '.checks[] | select(.id=="opencode_apply_spelling:opencode") | .hint')"
check_eq "opencode doctor default: config byte-identical" "$h_oc_default" \
  "$(sha256sum "$P_OCDOC/boss.toml" | cut -d' ' -f1)"
P_PYTEST="$TMP/proj-pytest"
mkdir -p "$P_PYTEST/openspec"
printf '[pytest]\n' >"$P_PYTEST/pytest.ini"
run_boss init --project "$P_PYTEST" >"$STUB/init-pytest.json" 2>/dev/null
check_contains "init: detects pytest.ini" 'command = "pytest"' "$(cat "$P_PYTEST/boss.toml")"
# init followed by run must not pause because init wrote .gitignore lines.
new_stub_state init-run
P_INITRUN="$TMP/proj-init-run"
mkdir -p "$P_INITRUN/openspec" "$P_INITRUN/tests"
printf '# project ignores\n*.tmp\n' >"$P_INITRUN/.gitignore"
printf 'schema: spec-driven\n' >"$P_INITRUN/openspec/config.yaml"
printf '#!/bin/sh\necho 2 passed, 0 failed\n' >"$P_INITRUN/tests/run.sh"
chmod +x "$P_INITRUN/tests/run.sh"
git -C "$P_INITRUN" init -q
git -C "$P_INITRUN" config user.name T
git -C "$P_INITRUN" config user.email t@e
git -C "$P_INITRUN" add .gitignore openspec/config.yaml tests/run.sh
git -C "$P_INITRUN" commit -qm init
run_boss init --project "$P_INITRUN" >"$STUB/init-run.json" 2>/dev/null
check_contains "init-run: init wrote gitignore" "boss.toml" "$(cat "$P_INITRUN/.gitignore")"
check_contains "init-run: gitignore is dirty" " M .gitignore" "$(git -C "$P_INITRUN" status --porcelain)"
printf -- '- [ ] init-run-one — pending\n' >"$P_INITRUN/openspec/queue.md"
out="$(run_boss run --project "$P_INITRUN" --once --json)"
check_eq "init-run: not dirty_workspace" "finished" "$(printf '%s' "$out" | jq -r '.outcome')"
check_eq "init-run: archived one" "1" "$(printf '%s' "$out" | jq -r '.archived | length')"
init_base="$(git -C "$P_INITRUN" branch --show-current)"
check_eq "init-run: gitignore committed on base" "present" "$(git -C "$P_INITRUN" show "$init_base:.gitignore" | grep -q '^boss.toml$' && echo present || echo absent)"

# 4. Queue, goal, state, status, journal views.
new_stub_state status
P_STAT="$TMP/proj-status"
make_project "$P_STAT"
printf -- '- [ ] queued-first — pending\n- [ ] queued-second — pending\n' >"$P_STAT/openspec/queue.md"
printf '# Goal\n\nImprove reliability\n' >"$P_STAT/openspec/goal.md"
out="$(run_boss queue --project "$P_STAT" --json)"
check_eq "queue: first item" "queued-first" "$(printf '%s' "$out" | jq -r '.queue[0].change')"
check_eq "queue: next picks queued" "queued-first" "$(run_boss queue next --project "$P_STAT")"
rm -f "$P_STAT/openspec/queue.md"
out="$(run_boss status --project "$P_STAT" --json)"
# The runtime derives no change name from the goal any more (change 3).
check_eq "status: a goal alone gives no next change" "null" "$(printf '%s' "$out" | jq -r '.next_change')"
run_boss goal set "Keep the app fast" --project "$P_STAT" >/dev/null
check_contains "goal: set writes file" "Keep the app fast" "$(cat "$P_STAT/openspec/goal.md")"
run_boss journal "first note" --project "$P_STAT" >/dev/null
check_contains "journal: append visible" "first note" "$(run_boss journal --project "$P_STAT")"
# seeded state for status text and JSON
mkdir -p "$P_STAT/.boss"
jq -n --arg p "$P_STAT" '{status:"running", active_change:"seeded", phase:"test", branch:"boss/seeded",
  worker:{role:"apply",runner:"opencode",kind:"opencode",agent:"apply-seeded",model_status:"confirmed"},
  last_test:{result:"pass",count:7,failed:0}, last_review:{result:"clean",round:1},
  next_change:"queued-next"}' >"$P_STAT/.boss/state.json"
out="$(run_boss status --project "$P_STAT" --json)"
check_eq "status json: active" "seeded" "$(printf '%s' "$out" | jq -r '.active_change')"
check_eq "status json: phase" "test" "$(printf '%s' "$out" | jq -r '.phase')"
check_eq "status json: branch" "boss/seeded" "$(printf '%s' "$out" | jq -r '.branch')"
check_eq "status json: worker" "apply-seeded" "$(printf '%s' "$out" | jq -r '.worker.agent')"
check_eq "status json: last test count" "7" "$(printf '%s' "$out" | jq -r '.last_test.count')"
check_eq "status json: last review" "clean" "$(printf '%s' "$out" | jq -r '.last_review.result')"
check_eq "status json: next" "queued-next" "$(printf '%s' "$out" | jq -r '.next_change')"
jq '.next_change = "seeded"' "$P_STAT/.boss/state.json" >"$P_STAT/.boss/state.json.tmp" && mv "$P_STAT/.boss/state.json.tmp" "$P_STAT/.boss/state.json"
out="$(run_boss status --project "$P_STAT" --json)"
check_eq "status json: active never reported as next" "null" "$(printf '%s' "$out" | jq -r '.next_change // "null"')"
jq '.next_change = "queued-next"' "$P_STAT/.boss/state.json" >"$P_STAT/.boss/state.json.tmp" && mv "$P_STAT/.boss/state.json.tmp" "$P_STAT/.boss/state.json"
text="$(run_boss status --project "$P_STAT")"
check_contains "status text: active" "seeded" "$text"
check_contains "status text: phase" "test" "$text"
check_contains "status text: branch" "boss/seeded" "$text"
check_contains "status text: worker" "apply-seeded" "$text"
check_contains "status text: last test" "last test: pass" "$text"
check_contains "status text: last review" "last review: clean" "$text"
check_contains "status text: next" "queued-next" "$text"

finish_case
