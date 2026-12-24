#!/usr/bin/env bash
# Regression case: parallel-merge
# Merging one change at a time: an unchanged base needs no second gate, a moved
# base is merged into the change branch and gated before the archive, a red
# merged state goes back to the worker, conflicts (in code and in the specs) go
# to the worker of the change, and a kill at any step leaves the base without a
# half-finished state. All with real Git and the stub openspec in strict mode.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

mkdir -p "$(dirname "$BOSS_MACHINE_FILE")"
printf 'workers = 4\nchanges_per_project = 2\ntest_runs = 1\n' >"$BOSS_MACHINE_FILE"
export OPENSPEC_STUB_STRICT=1

# rt <script> -- run bash code with the whole runtime loaded (PATH has the stubs).
rt() {
  env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    BIN_DIR="$ROOT/runtime/bin" bash -c '
      . "$BIN_DIR/boss-lib.sh"
      for m in apply status review run doctor model test request supervisor chat escalation lanes areas; do . "$BIN_DIR/boss-$m.sh"; done
      '"$1"
}

# new_proj <name> -- a project whose gate counts its runs and is red while a file "red" exists.
new_proj() {  # sets NP (the project) and GATELOG; never call it in $( )
  local d="$TMP/proj-$1"
  make_project "$d" $'[parallel]\nmax_changes = 2'
  GATELOG="$TMP/gate-$1.log"; : >"$GATELOG"
  awk -v cmd="echo run >>$GATELOG; if [ -f red ]; then echo '1 passed, 1 failed'; exit 1; fi; echo '2 passed, 0 failed'" \
    '/^command = /{print "command = \"" cmd "\""; next} {print}' "$d/boss.toml" >"$d/boss.toml.new" && mv "$d/boss.toml.new" "$d/boss.toml"
  mkdir -p "$d/openspec/specs/core"
  printf '# core Specification\n\n## Purpose\nCore things.\n\n## Requirements\n\n### Requirement: Base thing\nThe system SHALL do the base thing.\n\n#### Scenario: Base\n- **WHEN** x\n- **THEN** y\n' >"$d/openspec/specs/core/spec.md"
  printf 'one\ntwo\nthree\n' >"$d/shared.txt"
  git -C "$d" add -A
  git -C "$d" commit -qm "specs and shared file"
  git -C "$d" branch -m main
  NP="$d"
}
gates() { wc -l <"$GATELOG" | tr -d ' '; }

# mk_lane <project> <change> -- a lane with one commit of work and a green gate recorded on it.
mk_lane() {
  local p="$1" c="$2" wt
  rt "lane_create '$p' $c" >/dev/null
  wt="$(rt "lane_project_for_change '$p' $c")"
  mkdir -p "$wt/openspec/changes/$c/specs/core"
  printf '# Proposal %s\n' "$c" >"$wt/openspec/changes/$c/proposal.md"
  printf -- '- [x] 1.1 done\n' >"$wt/openspec/changes/$c/tasks.md"
  printf '## ADDED Requirements\n\n### Requirement: Thing %s\nThe system SHALL do %s.\n\n#### Scenario: S\n- **WHEN** a\n- **THEN** b\n' "$c" "$c" >"$wt/openspec/changes/$c/specs/core/spec.md"
  printf 'work of %s\n' "$c" >"$wt/w-$c.txt"
  rt "git_commit_all '$wt' 'work $c' $c >/dev/null; state_update '$wt' '.last_test = {result: \"pass\", count: 2} | .active = {last_test: .last_test}'" >/dev/null
  record_tested "$p" "$wt" >/dev/null
  printf '%s\n' "$wt"
}
record_tested() {  # record_tested <project> <lane> -- the commit the gate passed on
  rt "state_update '$2' '.last_test.result = \"pass\" | .last_test.tested_sha = \$s | .active.last_test = .last_test' --arg s \"\$(git -C '$2' rev-parse HEAD)\""
}
base_moves() {  # base_moves <project> <file> <content>
  printf '%s\n' "$3" >"$1/$2"; git -C "$1" add "$2"; git -C "$1" commit -qm "base moves: $2"
}
archive() {  # archive <project> <lane> <change> -- sets OUT (stdout) and ARC (exit code)
  ARC=0
  OUT="$(rt "lane_archive_and_merge '$2' $3 boss/$3 main" 2>/dev/null)" || ARC=$?
}

# 1. Unchanged base: no second gate.
new_proj one; P="$NP"
WT="$(mk_lane "$P" alpha)"
archive "$P" "$WT" alpha; out="$OUT"
check_eq "unchanged: archived" "archived" "$(jq -r .status <<<"$out")"
check_eq "unchanged: no gate ran" "0" "$(gates)"
check_eq "unchanged: base has the work" "w-alpha.txt" "$(git -C "$P" ls-files w-alpha.txt)"
check_eq "unchanged: the spec reached the base" "1" "$(git -C "$P" show main:openspec/specs/core/spec.md | grep -c 'Thing alpha')"
check_eq "unchanged: no merge commit" "0" "$(git -C "$P" log --merges --format=%s main | wc -l | tr -d ' ')"

# 2. Moved base, green: merged into the branch, gated once, tested commit recorded.
new_proj two; P="$NP"
WT="$(mk_lane "$P" beta)"
base_moves "$P" other.txt other
archive "$P" "$WT" beta; out="$OUT"
check_eq "moved green: archived" "archived" "$(jq -r .status <<<"$out")"
check_eq "moved green: exactly one gate" "1" "$(gates)"
check_eq "moved green: base has both" "other.txt w-beta.txt" "$(git -C "$P" ls-files other.txt w-beta.txt | tr '\n' ' ' | sed 's/ $//')"
check_eq "moved green: the base was merged into the change branch" "1" "$(git -C "$P" log --merges --format=%s main | grep -c '^merge main into boss/beta$')"
check_eq "moved green: base moved only by fast-forward" "1" "$(git -C "$P" log --format=%p -1 main | wc -w | tr -d ' ')"

# 3. Moved base, red: the base stays, the worker gets the failure, a fix is gated and merged.
new_proj three; P="$NP"
WT="$(mk_lane "$P" gamma)"
base_moves "$P" red x
BEFORE="$(git -C "$P" rev-parse main)"
archive "$P" "$WT" gamma; out="$OUT"
check_eq "moved red: code 20 (back to the test-fix loop)" "20" "$ARC"
check_eq "moved red: base unchanged" "$BEFORE" "$(git -C "$P" rev-parse main)"
check_eq "moved red: the failure is the dispatch for the worker" "tests_failed merge fail" "$(jq -r '[.resume_dispatch.kind, .resume_dispatch.source, .last_test.result] | join(" ")' "$WT/.boss/state.json")"
check_eq "moved red: nothing half archived on the base" "0" "$(git -C "$P" ls-tree -r --name-only main | grep -c 'archive/.*gamma' || true)"
# The worker fixes it: red goes away, test and commit record the new tested commit.
git -C "$WT" rm -q -f red
rt "git_commit_all '$WT' 'fix red' gamma >/dev/null; run_managed_test_gate '$WT' gamma >/dev/null"
record_tested "$P" "$WT"
archive "$P" "$WT" gamma; out="$OUT"
check_eq "moved red: archived after the fix" "archived" "$(jq -r .status <<<"$out")"
check_eq "moved red: two gates in all (red merge, green fix), none more" "2" "$(gates)"

# 4. Conflict in code: the worker resolves in the open merge, the runtime checks and commits.
new_proj four; P="$NP"
WT="$(mk_lane "$P" delta)"
printf 'one\nlane\nthree\n' >"$WT/shared.txt"
rt "git_commit_all '$WT' 'lane edit' delta >/dev/null"; record_tested "$P" "$WT"
base_moves "$P" shared.txt $'one\nbase\nthree'
BEFORE="$(git -C "$P" rev-parse main)"
archive "$P" "$WT" delta; out="$OUT"
check_eq "conflict: code 21" "21" "$ARC"
check_eq "conflict: base unchanged" "$BEFORE" "$(git -C "$P" rev-parse main)"
check_eq "conflict: files recorded in the state" "shared.txt" "$(jq -r '.merge.conflict.files | join(",")' "$WT/.boss/state.json")"
check_eq "conflict: base commit recorded" "$BEFORE" "$(jq -r '.merge.conflict.base_commit' "$WT/.boss/state.json")"
check_eq "conflict: the merge stays open in the worktree" "yes" "$(git -C "$WT" rev-parse -q --verify MERGE_HEAD >/dev/null && echo yes || echo no)"
check_eq "conflict: it is pending for the worker" "yes" "$(rt "merge_conflict_pending '$WT' && echo yes || echo no")"
check_contains "conflict: the prompt names the file and the rule" "shared.txt" "$(rt "merge_conflict_prompt '$WT' delta")"
check_contains "conflict: the prompt forbids committing" "Do not commit" "$(rt "merge_conflict_prompt '$WT' delta")"
rc=0; why="$(rt "merge_conflict_finish '$WT' delta")" || rc=$?
check_eq "conflict: markers left are refused" "1" "$rc"
check_contains "conflict: the reason names the file" "shared.txt" "$why"
check_eq "conflict: still recorded after a refusal" "shared.txt" "$(jq -r '.merge.conflict.files | join(",")' "$WT/.boss/state.json")"
printf 'one\nlane\nbase\nthree\n' >"$WT/shared.txt"
rc=0; rt "merge_conflict_finish '$WT' delta" >/dev/null || rc=$?
check_eq "conflict: resolved is accepted" "0" "$rc"
check_eq "conflict: the merge commit has two parents" "2" "$(git -C "$WT" log -1 --format=%p | wc -w | tr -d ' ')"
check_eq "conflict: no merge left open" "no" "$(git -C "$WT" rev-parse -q --verify MERGE_HEAD >/dev/null && echo yes || echo no)"
check_eq "conflict: state cleared" "null" "$(jq -c '.merge.conflict' "$WT/.boss/state.json")"
check_eq "conflict: the change still holds its own work" "lane base" "$(sed -n '2,3p' "$WT/shared.txt" | tr '\n' ' ' | sed 's/ $//')"
# After test, commit and review the loop is back here; the tested commit is the merge commit.
rt "run_managed_test_gate '$WT' delta >/dev/null"; record_tested "$P" "$WT"
G0="$(gates)"
archive "$P" "$WT" delta; out="$OUT"
check_eq "conflict: archived after the resolution" "archived" "$(jq -r .status <<<"$out")"
check_eq "conflict: no second gate after the tested merge" "$G0" "$(gates)"

# 4b. A worker that aborts the merge: the runtime merges again instead of waiting forever.
new_proj four-b; P="$NP"
WT="$(mk_lane "$P" epsilon)"
printf 'one\nlane\nthree\n' >"$WT/shared.txt"; rt "git_commit_all '$WT' 'lane edit' epsilon >/dev/null"; record_tested "$P" "$WT"
base_moves "$P" shared.txt $'one\nbase\nthree'
archive "$P" "$WT" epsilon; out="$OUT"
git -C "$WT" merge --abort
check_eq "aborted: no longer pending for the worker" "no" "$(rt "merge_conflict_pending '$WT' && echo yes || echo no")"
rc=0; why="$(rt "merge_conflict_finish '$WT' epsilon")" || rc=$?
check_eq "aborted: the finish refuses" "1" "$rc"
check_contains "aborted: says so" "aborted" "$why"
archive "$P" "$WT" epsilon; out="$OUT"
check_eq "aborted: merged again, the conflict is back" "21" "$ARC"

# 4c. A line of "=======" alone (a heading underline) is no conflict marker.
new_proj four-c; P="$NP"
WT="$(mk_lane "$P" eta)"
printf 'one\nlane\nthree\n' >"$WT/shared.txt"; rt "git_commit_all '$WT' 'lane edit' eta >/dev/null"; record_tested "$P" "$WT"
base_moves "$P" shared.txt $'one\nbase\nthree'
archive "$P" "$WT" eta
printf 'Title\n=======\nlane\nbase\n' >"$WT/shared.txt"
rc=0; rt "merge_conflict_finish '$WT' eta" >/dev/null || rc=$?
check_eq "marker: a lone ======= line is accepted" "0" "$rc"
# 4d. The merge and area state of a change never reaches the next one.
check_eq "state: archive clears merge and area_wait" "2" "$(grep -c 'del(.merge, .area_wait)' "$ROOT/runtime/bin/boss-run.sh")"

# 5. Conflict in the specs: the archive fails after the base was merged.
new_proj five; P="$NP"
rt "lane_create '$P' zeta" >/dev/null; WT="$(rt "lane_project_for_change '$P' zeta")"
mkdir -p "$WT/openspec/changes/zeta/specs/core"
printf '# Proposal\n' >"$WT/openspec/changes/zeta/proposal.md"; printf -- '- [x] 1.1 d\n' >"$WT/openspec/changes/zeta/tasks.md"
printf '## MODIFIED Requirements\n\n### Requirement: Base thing\nThe system SHALL do the base thing better.\n\n#### Scenario: Base\n- **WHEN** x\n- **THEN** z\n' >"$WT/openspec/changes/zeta/specs/core/spec.md"
rt "git_commit_all '$WT' work zeta >/dev/null; state_update '$WT' '.last_test = {result: \"pass\", count: 2}'"; record_tested "$P" "$WT"
sed -i.bak 's/Base thing/Renamed thing/' "$P/openspec/specs/core/spec.md"; rm -f "$P/openspec/specs/core/spec.md.bak"
git -C "$P" commit -qam "main spec renames the requirement"
BEFORE="$(git -C "$P" rev-parse main)"
archive "$P" "$WT" zeta; out="$OUT"
check_eq "specs: code 21" "21" "$ARC"
check_contains "specs: the message names the archive" "openspec archive failed" "$out"
check_eq "specs: recorded as a conflict of the specs" "archive" "$(jq -r '.merge.conflict.kind' "$WT/.boss/state.json")"
check_contains "specs: the error text is kept" "not found" "$(jq -r '.merge.conflict.error' "$WT/.boss/state.json")"
check_eq "specs: base unchanged" "$BEFORE" "$(git -C "$P" rev-parse main)"
check_contains "specs: the prompt asks for the delta spec" "delta specs of the change" "$(rt "merge_conflict_prompt '$WT' zeta")"
check_contains "specs: and quotes the error" "not found" "$(rt "merge_conflict_prompt '$WT' zeta")"
check_eq "specs: pending for the worker" "yes" "$(rt "merge_conflict_pending '$WT' && echo yes || echo no")"
rt "merge_conflict_finish '$WT' zeta" >/dev/null
sed -i.bak 's/Base thing/Renamed thing/' "$WT/openspec/changes/zeta/specs/core/spec.md"; rm -f "$WT/openspec/changes/zeta/specs/core/spec.md.bak"
rt "git_commit_all '$WT' 'correct the delta' zeta >/dev/null; run_managed_test_gate '$WT' zeta >/dev/null"; record_tested "$P" "$WT"
archive "$P" "$WT" zeta; out="$OUT"
check_eq "specs: archived after the correction" "archived" "$(jq -r .status <<<"$out")"
check_eq "specs: the main spec has the correction" "1" "$(git -C "$P" show main:openspec/specs/core/spec.md | grep -c 'better')"

# 6. An unresolved conflict does not block another lane; the base moves again and step 2 repeats.
new_proj six; P="$NP"
WX="$(mk_lane "$P" xray)"
printf 'one\nxray\nthree\n' >"$WX/shared.txt"; rt "git_commit_all '$WX' 'xray edit' xray >/dev/null"; record_tested "$P" "$WX"
WY="$(mk_lane "$P" yankee)"
base_moves "$P" shared.txt $'one\nbase\nthree'
archive "$P" "$WX" xray
check_eq "unresolved: xray waits with a conflict" "21" "$ARC"
G0="$(gates)"
archive "$P" "$WY" yankee; out="$OUT"
check_eq "unresolved: the other lane merges meanwhile" "archived" "$(jq -r .status <<<"$out")"
check_eq "unresolved: it ran its own gate on its merged state" "$((G0 + 1))" "$(gates)"
check_eq "unresolved: xray still has its open merge and its record" "yes shared.txt" "$(git -C "$WX" rev-parse -q --verify MERGE_HEAD >/dev/null && echo yes) $(jq -r '.merge.conflict.files | join(",")' "$WX/.boss/state.json")"
printf 'one\nxray\nbase\nthree\n' >"$WX/shared.txt"
rt "merge_conflict_finish '$WX' xray" >/dev/null; rt "run_managed_test_gate '$WX' xray >/dev/null"; record_tested "$P" "$WX"
G1="$(gates)"
archive "$P" "$WX" xray; out="$OUT"
check_eq "unresolved: after the resolution the moved base is merged and gated again" "archived $((G1 + 1))" "$(jq -r .status <<<"$out") $(gates)"
check_eq "unresolved: both archives on the base" "2" "$(git -C "$P" ls-tree -r --name-only main | grep -c 'archive/.*/proposal.md')"

# 7. Kill at each step: nothing half finished on the base, the lane goes on after a restart.
crash_case() {  # crash_case <point> <moves 0|1> -- kill the run at <point>, then run again
  local point="$1" moves="$2" c="k$3" p wt mid open status
  new_proj "k$3"; p="$NP"
  wt="$(mk_lane "$p" "$c")"
  [ "$moves" -eq 0 ] || base_moves "$p" "m-$c.txt" m
  BEFORE="$(git -C "$p" rev-parse main)"
  env BOSS_TEST_CRASH_AT="$point" PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    BIN_DIR="$ROOT/runtime/bin" bash -c '
      . "$BIN_DIR/boss-lib.sh"
      for m in apply status review run doctor model test request supervisor chat escalation lanes areas; do . "$BIN_DIR/boss-$m.sh"; done
      lane_archive_and_merge "$1" "$2" "boss/$2" main' _ "$wt" "$c" >/dev/null 2>&1
  CRASH_RC=$?
  mid="$(git -C "$p" rev-parse main)"
  open="$(git -C "$wt" rev-parse -q --verify MERGE_HEAD >/dev/null && echo open || echo none)"
  archive "$p" "$wt" "$c"; out="$OUT"
  status="$(jq -r .status <<<"$out" 2>/dev/null)"
  CRASH_MID_BASE_MOVED="$([ "$mid" != "$BEFORE" ] && echo yes || echo no)"
  CRASH_OPEN="$open"
  CRASH_STATUS="$status"
  CRASH_GATES="$(wc -l <"$TMP/gate-k$3.log" | tr -d ' ')"
  CRASH_P="$p"; CRASH_WT="$wt"; CRASH_C="$c"
}
crash_final() {  # crash_final <label> -- what must hold after the restart
  check_eq "$1: killed" "137" "$CRASH_RC"
  check_eq "$1: archived after the restart" "archived" "$CRASH_STATUS"
  check_eq "$1: the change is merged into the base" "yes" "$(git -C "$CRASH_P" merge-base --is-ancestor "boss/$CRASH_C" main && echo yes || echo no)"
  check_eq "$1: archived exactly once on the base" "1" "$(git -C "$CRASH_P" ls-tree -r --name-only main | grep -c "archive/.*-$CRASH_C/proposal.md")"
  check_eq "$1: the worktree is clean" "" "$(git -C "$CRASH_WT" status --porcelain | head -n 3)"
  check_eq "$1: no merge left open" "no" "$(git -C "$CRASH_WT" rev-parse -q --verify MERGE_HEAD >/dev/null && echo yes || echo no)"
}
crash_case merge-open 1 1
check_eq "kill during the merge: an open merge without a record" "open" "$CRASH_OPEN"
check_eq "kill during the merge: base untouched meanwhile" "no" "$CRASH_MID_BASE_MOVED"
check_eq "kill during the merge: one gate on the redone merge" "1" "$CRASH_GATES"
crash_final "kill during the merge"
crash_case merge-committed 1 2
check_eq "kill after the merge commit: one gate (it was not tested yet)" "1" "$CRASH_GATES"
crash_final "kill after the merge commit"
crash_case before-gate 1 3
check_eq "kill before the gate: base untouched" "no" "$CRASH_MID_BASE_MOVED"
check_eq "kill before the gate: one gate" "1" "$CRASH_GATES"
crash_final "kill before the gate"
crash_case after-gate 1 4
check_eq "kill after the gate: no second gate" "1" "$CRASH_GATES"
crash_final "kill after the gate"
crash_case archive-done 1 5
check_eq "kill after openspec archive: base untouched" "no" "$CRASH_MID_BASE_MOVED"
crash_final "kill after openspec archive"
crash_case archive-committed 0 6
check_eq "kill after the archive commit: base untouched" "no" "$CRASH_MID_BASE_MOVED"
check_eq "kill after the archive commit: no gate at all" "0" "$CRASH_GATES"
crash_final "kill after the archive commit"
crash_case ff-done 1 7
check_eq "kill after the fast-forward: base already moved, once" "yes" "$CRASH_MID_BASE_MOVED"
check_eq "kill after the fast-forward: the restart recognises the archived change (no new gate)" "1" "$CRASH_GATES"
crash_final "kill after the fast-forward"

# 7b. Kill with a conflict open: the record and the worker's edit survive.
new_proj kc; P="$NP"
WT="$(mk_lane "$P" kc)"
printf 'one\nlane\nthree\n' >"$WT/shared.txt"; rt "git_commit_all '$WT' 'lane edit' kc >/dev/null"; record_tested "$P" "$WT"
base_moves "$P" shared.txt $'one\nbase\nthree'
env BOSS_TEST_CRASH_AT=merge-conflict-recorded PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
  BIN_DIR="$ROOT/runtime/bin" bash -c '
    . "$BIN_DIR/boss-lib.sh"
    for m in apply status review run doctor model test request supervisor chat escalation lanes areas; do . "$BIN_DIR/boss-$m.sh"; done
    lane_archive_and_merge "$1" kc boss/kc main' _ "$WT" >/dev/null 2>&1
check_eq "kill with a conflict: record kept" "shared.txt" "$(jq -r '.merge.conflict.files | join(",")' "$WT/.boss/state.json")"
printf 'one\nlane\nbase\nthree\n' >"$WT/shared.txt"   # the worker's edit while the process is dead
archive "$P" "$WT" kc; out="$OUT"
check_eq "kill with a conflict: after the restart it is still the worker's" "21" "$ARC"
check_contains "kill with a conflict: the worker's edit is not lost" "lane" "$(sed -n 2p "$WT/shared.txt")"
check_eq "kill with a conflict: the merge is still open (not redone over the edit)" "yes" "$(git -C "$WT" rev-parse -q --verify MERGE_HEAD >/dev/null && echo yes || echo no)"

# 8. A change built in the checkout merges the same way while lanes are possible.
new_proj eight; P="$NP"
git -C "$P" checkout -q -b boss/chk
printf 'checkout work\n' >"$P/w-chk.txt"; git -C "$P" add w-chk.txt; git -C "$P" commit -qm "work chk"
rt "state_update '$P' '.active_change = \"chk\" | .phase = \"archive\" | .last_test = {result: \"pass\", count: 2, tested_sha: \$s} | .active = {last_test: .last_test}' --arg s \"\$(git -C '$P' rev-parse HEAD)\""
git -C "$P" checkout -q main
printf 'other\n' >"$P/other.txt"; git -C "$P" add other.txt; git -C "$P" commit -qm "base moves"
git -C "$P" checkout -q boss/chk
out="$(rt "archive_change_and_merge '$P' chk boss/chk main" 2>/dev/null)" || true
check_eq "checkout: archived" "archived" "$(jq -r .status <<<"$out")"
check_eq "checkout: the base was merged and gated once" "1" "$(gates)"
check_eq "checkout: base has both" "other.txt w-chk.txt" "$(git -C "$P" ls-files other.txt w-chk.txt | tr '\n' ' ' | sed 's/ $//')"

finish_case
