#!/usr/bin/env bash
# Regression case: parallel-worktrees
# Lanes: create, prepare (setup, ignored planning files), archive and merge on
# the change branch with a fast-forward of the base, and removal that never
# loses work.
# shellcheck source=../lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)/lib.sh"

# rt <project> <script> -- run bash code with the whole runtime loaded.
rt() {
  env PATH="$BIN:$PATH" HOME="$HOMEDIR" BOSS_STATE_DIR="$STATE" BOSS_LOG_FILE="$TMP/boss.log" HERDR_ENV=1 \
    BIN_DIR="$ROOT/runtime/bin" bash -c '
      . "$BIN_DIR/boss-lib.sh"
      for m in apply status review run doctor model test request supervisor chat escalation lanes areas; do . "$BIN_DIR/boss-$m.sh"; done
      '"$2"
}
new_stub_state worktrees

P="$TMP/proj-wt"
make_project "$P" $'[parallel]\nmax_changes = 2'
seed_change "$P" alpha
printf -- '- [ ] alpha — pending\n' >"$P/openspec/queue.md"

# 1. Create: location, branch, links, nothing dirty and nothing committed.
rt "$P" "lane_create '$P' alpha; echo rc=\$? err=\$LANE_ERROR" >"$TMP/c1.out" 2>&1
WT="$(rt "$P" "lane_project_for_change '$P' alpha")"
check_contains "create: worktree below the state directory" "$STATE/worktrees/proj-wt-" "$WT"
check_eq "create: worktree ends in the change" "alpha" "$(basename "$WT")"
check_eq "create: branch" "boss/alpha" "$(git -C "$WT" branch --show-current)"
check_eq "create: .boss is a link into the checkout" "$P/.boss/changes/alpha" "$(readlink "$WT/.boss")"
check_eq "create: boss.toml is a link" "$P/boss.toml" "$(readlink "$WT/boss.toml")"
check_eq "create: lane.json names the home" "$P" "$(jq -r .home "$P/.boss/changes/alpha/lane.json")"
check_eq "create: project_home of the lane" "$P" "$(rt "$P" "project_home '$WT'")"
check_eq "create: lane is not dirty" "" "$(git -C "$WT" status --porcelain --untracked-files=all)"
check_eq "create: no unrelated dirty paths" "" "$(rt "$P" "git_unrelated_dirty_paths '$WT'")"
check_eq "create: the checkout has no extra files" "?? openspec/changes/" "$(git -C "$P" status --porcelain --untracked-files=normal | grep -v 'queue.md' | head -n 1)"
printf 'x\n' >"$WT/code.txt"
rt "$P" "git_commit_all '$WT' 'work' alpha >/dev/null"
check_eq "create: commit holds only the work" "code.txt" "$(git -C "$WT" show --name-only --format= HEAD)"
check_eq "create: links never tracked" "" "$(git -C "$WT" ls-files | grep -E '^(\.boss|boss\.toml)$' || true)"
rt "$P" "journal_append '$WT' 'from the lane'; queue_set_status '$WT' alpha active >/dev/null"
check_contains "routes: journal of a lane is the checkout's" "from the lane" "$(cat "$P/.boss/journal.md")"
check_contains "routes: queue of a lane is the checkout's" "alpha — active" "$(cat "$P/openspec/queue.md")"
check_eq "routes: no queue edit in the worktree" "" "$(git -C "$WT" diff --name-only HEAD -- openspec/queue.md)"
rt "$P" "event_emit '$WT' lane-test alpha apply ok '' 'from the lane'"
check_contains "routes: events of a lane are the checkout's" "lane-test" "$(cat "$P/.boss/events.jsonl")"
check_eq "routes: resolve_project accepts a lane directory" "$WT" "$(cd "$WT" && run_boss status --json | jq -r .project)"
check_eq "routes: status of a lane names its home" "$P" "$(run_boss status --project "$WT" --json | jq -r .lane.home)"

# 2. Two projects with the same folder name never share a worktree directory.
mkdir -p "$TMP/x1" "$TMP/x2"
P1="$TMP/x1/same"; P2="$TMP/x2/same"
make_project "$P1"; make_project "$P2"
check_eq "same names: different roots" "different" "$([ "$(rt "$P1" "lanes_root_for '$P1'")" != "$(rt "$P2" "lanes_root_for '$P2'")" ] && echo different || echo same)"
check_eq "same names: configured directory" "$TMP/wtdir/same-$(rt "$P1" "sha1_hex '$P1'" | cut -c1-8)" \
  "$({ cat "$P1/boss.toml"; printf '\n[parallel]\nworktree_dir = "%s"\n' "$TMP/wtdir"; } >"$TMP/b.toml"; cp "$TMP/b.toml" "$P1/boss.toml"; rt "$P1" "lanes_root_for '$P1'")"

# 3. Setup: output captured, a failure blocks, a retry runs it again.
P3="$TMP/proj-setup"
make_project "$P3" $'[parallel]\nsetup = "echo setup-output-line; echo ran >>../setup-runs.$$; exit 3"'
seed_change "$P3" sfail
rt "$P3" "lane_create '$P3' sfail"
WT3="$(rt "$P3" "lane_project_for_change '$P3' sfail")"
rc=0; out="$(rt "$P3" "lane_ensure_setup '$WT3'; rc=\$?; printf '%s' \"\$LANE_ERROR\"; exit \$rc")" || rc=$?
check_eq "setup: failure returns an error" "1" "$rc"
check_contains "setup: output is in the error" "setup-output-line" "$out"
check_contains "setup: output kept in the log" "setup-output-line" "$(cat "$P3/.boss/changes/sfail/setup.log")"
check_eq "setup: lane stays unprepared" "false" "$(jq -r .setup_done "$P3/.boss/changes/sfail/lane.json")"
{ cat "$P3/boss.toml" | grep -v '^setup' | grep -v '^\[parallel\]'; printf '[parallel]\nsetup = "echo ok >setup-marker; echo n >>.boss/setup-count"\n'; } >"$TMP/p3.toml"
cp "$TMP/p3.toml" "$P3/boss.toml"
rt "$P3" "lane_ensure_setup '$WT3'"
check_eq "setup: retry runs it" "ok" "$(cat "$WT3/setup-marker" 2>/dev/null)"
check_eq "setup: prepared after success" "true" "$(jq -r .setup_done "$P3/.boss/changes/sfail/lane.json")"
rt "$P3" "lane_ensure_setup '$WT3'"
check_eq "setup: runs only once when it worked" "1" "$(wc -l <"$P3/.boss/changes/sfail/setup-count" | tr -d ' ')"
check_contains "setup: planning files carried over" "Proposal sfail" "$(cat "$WT3/openspec/changes/sfail/proposal.md")"
# A failed setup in a run: no worker starts, an operator request carries the output.
P3B="$TMP/proj-setup-run"
make_project "$P3B" $'[parallel]\nsetup = "echo broken-setup-text; exit 4"'
seed_change "$P3B" sfail2
printf -- '- [ ] sfail2 — pending\n' >"$P3B/openspec/queue.md"
rt "$P3B" "lane_create '$P3B' sfail2"
WT3B="$(rt "$P3B" "lane_project_for_change '$P3B' sfail2")"
out="$(run_boss run --project "$WT3B" --json 2>/dev/null)"
check_eq "setup run: no worker started" "0" "$(grep -c '^tab create ' "$HERDR_STUB_LOG" || true)"
check_eq "setup run: request kind" "setup_failed" "$(jq -r .pending_request.kind "$WT3B/.boss/state.json")"
check_contains "setup run: request holds the output" "broken-setup-text" "$(jq -r .pending_request.context.output "$WT3B/.boss/state.json")"
check_contains "setup run: request id has the change" "sfail2" "$(jq -r .pending_request.id "$WT3B/.boss/state.json")"
check_eq "setup run: pending outcome" "setup_failed" "$(jq -r .outcome <<<"$out")"

# 4. Planning files that Git ignores come along and come back after archive.
P4="$TMP/proj-ignored"
make_project "$P4"
printf 'openspec/changes/\n' >>"$P4/.gitignore"
git -C "$P4" add .gitignore; git -C "$P4" commit -qm ignore
seed_change "$P4" igno
BASE4="$(git -C "$P4" branch --show-current)"
rt "$P4" "lane_create '$P4' igno && lane_ensure_setup \"\$(lane_project_for_change '$P4' igno)\""
WT4="$(rt "$P4" "lane_project_for_change '$P4' igno")"
check_contains "ignored: change copied into the worktree" "Proposal igno" "$(cat "$WT4/openspec/changes/igno/proposal.md" 2>/dev/null)"
check_eq "ignored: the worktree is not dirty" "" "$(git -C "$WT4" status --porcelain --untracked-files=all)"
printf 'feature\n' >"$WT4/feature.txt"
rt "$P4" "git_commit_all '$WT4' 'apply igno' igno >/dev/null"
res="$(rt "$P4" "lane_archive_and_merge '$WT4' igno boss/igno '$BASE4'")"
check_eq "ignored: archived" "archived" "$(jq -r .status <<<"$res")"
check_eq "ignored: archived result back in the checkout" "1" "$(ls -d "$P4"/openspec/changes/archive/*-igno | wc -l | tr -d ' ')"
check_eq "ignored: active directory gone from the checkout" "absent" "$([ -e "$P4/openspec/changes/igno" ] && echo present || echo absent)"
check_eq "ignored: base fast-forwarded" "feature.txt" "$(git -C "$P4" ls-files feature.txt)"
check_eq "ignored: checkout was on the base and has the file" "feature" "$(cat "$P4/feature.txt")"
rt "$P4" "lane_json_update '$WT4' '.done_at = \"x\"'"
rt "$P4" "lane_remove '$P4' igno"
check_eq "ignored: worktree removed after merge" "absent" "$([ -e "$WT4" ] && echo present || echo absent)"
check_eq "ignored: branch removed" "" "$(git -C "$P4" branch --list boss/igno)"
check_eq "ignored: lane state removed" "absent" "$([ -e "$P4/.boss/changes/igno" ] && echo present || echo absent)"

# 5. Unsaved work and unmerged commits are never removed.
P5="$TMP/proj-keep"
make_project "$P5"
rt "$P5" "lane_create '$P5' keep"
WT5="$(rt "$P5" "lane_project_for_change '$P5' keep")"
printf 'unsaved\n' >"$WT5/unsaved.txt"
rc=0; rt "$P5" "lane_remove '$P5' keep" || rc=$?
check_eq "keep: uncommitted file keeps the worktree" "1" "$rc"
check_eq "keep: file still there" "unsaved" "$(cat "$WT5/unsaved.txt")"
check_contains "keep: the chat session is told" "worktree_kept" "$(rt "$P5" "inbox_py inbox-list '$P5'" | jq -r '.[0].kind')"
check_contains "keep: message names the path" "$WT5" "$(rt "$P5" "inbox_py inbox-list '$P5'" | jq -r '.[0].text')"
git -C "$WT5" add unsaved.txt; git -C "$WT5" -c user.name=t -c user.email=t@t commit -qm unmerged
rc=0; rt "$P5" "lane_remove '$P5' keep" || rc=$?
check_eq "keep: unmerged commit keeps the worktree" "1" "$rc"
check_eq "keep: branch kept" "boss/keep" "$(git -C "$P5" for-each-ref --format='%(refname:short)' refs/heads/boss/keep)"

# 6. A moved base is merged into the change branch and gated before the archive.
P6="$TMP/proj-moved"
make_project "$P6"
BASE6="$(git -C "$P6" branch --show-current)"
rt "$P6" "lane_create '$P6' moved"
WT6="$(rt "$P6" "lane_project_for_change '$P6' moved")"
printf 'a\n' >"$WT6/a.txt"; rt "$P6" "git_commit_all '$WT6' 'work' >/dev/null"
printf 'other\n' >"$P6/other.txt"; git -C "$P6" add other.txt; git -C "$P6" commit -qm "operator commit"
printf 'fixed\n' >"$WT6/fixed"; rt "$P6" "git_commit_all '$WT6' 'fixed' >/dev/null"
rc=0; out="$(rt "$P6" "lane_archive_and_merge '$WT6' moved boss/moved '$BASE6'")" || rc=$?
check_eq "moved: merged" "0" "$rc"
check_eq "moved: no base_moved text" "0" "$(printf '%s' "$out" | grep -c base_moved || true)"
check_eq "moved: base has the operator commit and the work" "a.txt other.txt" "$(git -C "$P6" ls-files a.txt other.txt | tr '\n' ' ' | sed 's/ $//')"
# 7. Operator edits in the checkout: unrelated kept, overlapping refused with a message.
P7="$TMP/proj-edits"
make_project "$P7"
BASE7="$(git -C "$P7" branch --show-current)"
printf 'one\n' >"$P7/shared.txt"; printf 'two\n' >"$P7/other.txt"
git -C "$P7" add shared.txt other.txt; git -C "$P7" commit -qm files
rt "$P7" "lane_create '$P7' edits"
WT7="$(rt "$P7" "lane_project_for_change '$P7' edits")"
printf 'lane\n' >"$WT7/shared.txt"; printf 'new\n' >"$WT7/new.txt"
rt "$P7" "git_commit_all '$WT7' 'work' >/dev/null"
printf 'operator edit\n' >"$P7/shared.txt"
rc=0; out="$(rt "$P7" "lane_archive_and_merge '$WT7' edits boss/edits '$BASE7'")" || rc=$?
check_eq "edits: overlapping edit refuses the base update" "1" "$rc"
check_contains "edits: message names the base" "the base branch $BASE7 was not updated" "$out"
check_contains "edits: message tells what to do" "Commit or stash" "$out"
check_eq "edits: operator edit kept" "operator edit" "$(cat "$P7/shared.txt")"
check_eq "edits: base unchanged" "files" "$(git -C "$P7" log -1 --format=%s "$BASE7")"
git -C "$P7" checkout -q -- shared.txt
printf 'unrelated edit\n' >"$P7/other.txt"
res="$(rt "$P7" "lane_archive_and_merge '$WT7' edits boss/edits '$BASE7'")"
check_eq "edits: retry merges" "archived" "$(jq -r .status <<<"$res")"
check_eq "edits: unrelated operator edit kept" "unrelated edit" "$(cat "$P7/other.txt")"
check_eq "edits: lane work arrived" "lane" "$(cat "$P7/shared.txt")"
# The same with the base not checked out in the checkout: the ref moves.
git -C "$P7" checkout -q -b elsewhere
rt "$P7" "lane_create '$P7' second"
WT7B="$(rt "$P7" "lane_project_for_change '$P7' second")"
printf 'z\n' >"$WT7B/z.txt"; rt "$P7" "git_commit_all '$WT7B' 'work' >/dev/null"
res="$(rt "$P7" "lane_archive_and_merge '$WT7B' second boss/second '$BASE7'")"
check_eq "ref: archived with the base elsewhere" "archived" "$(jq -r .status <<<"$res")"
check_eq "ref: base ref moved" "z.txt" "$(git -C "$P7" ls-tree --name-only "$BASE7" z.txt)"
check_eq "ref: the checkout branch is untouched" "elsewhere" "$(git -C "$P7" branch --show-current)"

# 8. A merge in two lanes at once waits for the merge slot.
P8="$TMP/proj-slot"
make_project "$P8"
BASE8="$(git -C "$P8" branch --show-current)"
rt "$P8" "lane_create '$P8' s1; lane_create '$P8' s2"
W81="$(rt "$P8" "lane_project_for_change '$P8' s1")"; W82="$(rt "$P8" "lane_project_for_change '$P8' s2")"
printf '1\n' >"$W81/f1"; rt "$P8" "git_commit_all '$W81' w >/dev/null"
printf '2\n' >"$W82/f2"; rt "$P8" "git_commit_all '$W82' w >/dev/null"
hold_out="$TMP/slot-hold.out"
rt "$P8" "slot_acquire merge merge '$W81' s1 0 0 '$P8' && echo held >'$hold_out' && sleep 3" &
holder=$!
wait_for_bg "merge slot taken" '[ -s "$hold_out" ]' "$holder"
t0="$(date +%s)"
res="$(rt "$P8" "lane_archive_and_merge '$W82' s2 boss/s2 '$BASE8'")"
t1="$(date +%s)"
check_eq "slot: second merge archived once the slot was free" "archived" "$(jq -r .status <<<"$res")"
check_eq "slot: it had to wait" "true" "$([ $((t1 - t0)) -ge 2 ] && echo true || echo false)"
wait "$holder" 2>/dev/null || true
# 9. boss doctor lists a worktree that nobody works in.
doc="$(run_boss doctor --project "$P5" --json)"
check_eq "doctor: leftover worktree warned" "warn" "$(jq -r '.checks[] | select(.id == "leftover_worktrees") | .status' <<<"$doc")"
check_contains "doctor: names the worktree" "$WT5" "$(jq -r '.checks[] | select(.id == "leftover_worktrees") | .hint' <<<"$doc")"
mkdir -p "$(rt "$P5" "lanes_root_for '$P5'")/abandoned"
check_contains "doctor: worktree directory without a lane" "worktree without a lane" "$(run_boss doctor --project "$P5" --json | jq -r '.checks[] | select(.id == "leftover_worktrees") | .hint')"
# 10. Without the merge slot nothing is merged, whatever the reason.
P10="$TMP/proj-noslot"
make_project "$P10"
BASE10="$(git -C "$P10" branch --show-current)"
rt "$P10" "lane_create '$P10' ns"
WT10="$(rt "$P10" "lane_project_for_change '$P10' ns")"
printf 'w\n' >"$WT10/w.txt"; rt "$P10" "git_commit_all '$WT10' work >/dev/null"
for slot_rc in 1 2 4; do
  rc=0; out="$(rt "$P10" "slot_acquire() { return $slot_rc; }; lane_archive_and_merge '$WT10' ns boss/ns '$BASE10'")" || rc=$?
  check_eq "no slot (rc $slot_rc): lane archive fails" "1" "$rc"
  check_contains "no slot (rc $slot_rc): reason names the slot" "merge slot (code $slot_rc)" "$out"
  rc=0; out="$(rt "$P10" "slot_acquire() { return $slot_rc; }; archive_change_and_merge '$P10' ns boss/ns '$BASE10'")" || rc=$?
  check_eq "no slot (rc $slot_rc): checkout archive fails" "1" "$rc"
  check_contains "no slot (rc $slot_rc): checkout reason names the slot" "merge slot (code $slot_rc)" "$out"
done
rc=0; rt "$P10" "slot_acquire() { return 3; }; lane_archive_and_merge '$WT10' ns boss/ns '$BASE10' >/dev/null" || rc=$?
check_eq "no slot (cancelled): stop code" "9" "$rc"
check_eq "no slot: base unchanged" "initial code" "$(git -C "$P10" log -1 --format=%s "$BASE10")"
check_eq "no slot: nothing archived" "0" "$(ls -d "$WT10"/openspec/changes/archive/*-ns 2>/dev/null | wc -l | tr -d ' ')"

# 11. Ignored main specs: the second lane starts from what the first one wrote.
P11="$TMP/proj-specs"
make_project "$P11"
printf 'openspec/changes/\nopenspec/specs/\n' >>"$P11/.gitignore"
git -C "$P11" add .gitignore; git -C "$P11" commit -qm ignore
BASE11="$(git -C "$P11" branch --show-current)"
mkdir -p "$P11/openspec/specs/core"; printf 'base\n' >"$P11/openspec/specs/core/spec.md"
seed_change "$P11" s1; seed_change "$P11" s2
for c in s1 s2; do rt "$P11" "lane_create '$P11' $c && lane_ensure_setup \"\$(lane_project_for_change '$P11' $c)\""; done
export OPENSPEC_STUB_SPEC_APPEND=1
for c in s1 s2; do
  w="$(rt "$P11" "lane_project_for_change '$P11' $c")"
  printf '%s\n' "$c" >"$w/$c.txt"; rt "$P11" "git_commit_all '$w' work $c >/dev/null"
  git -C "$w" -c user.name=t -c user.email=t@t merge -q --no-edit "$BASE11" >/dev/null 2>&1  # the base moved with the first merge
  res="$(rt "$P11" "lane_archive_and_merge '$w' $c boss/$c '$BASE11'")"
  check_eq "specs: $c archived" "archived" "$(jq -r .status <<<"$res")"
done
unset OPENSPEC_STUB_SPEC_APPEND
check_eq "specs: both lanes' changes are in the main specs" "base s1 s2" "$(tr '\n' ' ' <"$P11/openspec/specs/core/spec.md" | sed 's/ $//')"
check_eq "specs: nothing else changed in the checkout" "" "$(git -C "$P11" status --porcelain | grep -v queue.md || true)"

# 12. The directory of the change in the checkout is only deleted when nobody edited it.
P12="$TMP/proj-edited"
make_project "$P12"
printf 'openspec/changes/\n' >>"$P12/.gitignore"
git -C "$P12" add .gitignore; git -C "$P12" commit -qm ignore
BASE12="$(git -C "$P12" branch --show-current)"
seed_change "$P12" ed
rt "$P12" "lane_create '$P12' ed && lane_ensure_setup \"\$(lane_project_for_change '$P12' ed)\""
WT12="$(rt "$P12" "lane_project_for_change '$P12' ed")"
printf 'operator note\n' >>"$P12/openspec/changes/ed/proposal.md"
printf 'f\n' >"$WT12/f.txt"; rt "$P12" "git_commit_all '$WT12' work ed >/dev/null"
res="$(rt "$P12" "lane_archive_and_merge '$WT12' ed boss/ed '$BASE12'")"
check_eq "edited: archived" "archived" "$(jq -r .status <<<"$res")"
check_contains "edited: the operator's edit is kept" "operator note" "$(cat "$P12/openspec/changes/ed/proposal.md" 2>/dev/null)"
check_eq "edited: the chat session is told" "change_dir_kept" "$(rt "$P12" "inbox_py inbox-list '$P12'" | jq -r '.[0].kind')"
check_eq "edited: archive copy is there too" "1" "$(ls -d "$P12"/openspec/changes/archive/*-ed | wc -l | tr -d ' ')"
# 13. Waiting for any answer longer than the parking time frees the place.
P13="$TMP/proj-park"
make_project "$P13"
rt "$P13" "lane_create '$P13' wait"
WT13="$(rt "$P13" "lane_project_for_change '$P13' wait")"
set_pending() {  # set_pending <kind> <age-ms>
  jq -nc --arg k "$1" --argjson age "$2" --argjson now "$(python3 -c 'import time; print(int(time.time()*1000))')" \
    '{status: "paused", paused: true, pending_request: {id: "req-wait-1-1", status: "pending", kind: $k, answer: null, created_at_ms: ($now - $age)}}' >"$WT13/.boss/state.json"
}
counts() { rt "$P13" "BOSS_PARK_GRACE_S=5; lane_counts_active '$WT13' && echo yes || echo no"; }
set_pending standstill 1000
check_eq "park: a young request still counts" "yes" "$(counts)"
set_pending standstill 60000
check_eq "park: an old standstill request frees the place" "no" "$(counts)"
set_pending tests_failed 60000
check_eq "park: an old test request frees the place" "no" "$(counts)"
set_pending merge_conflict 60000
check_eq "park: an old merge request frees the place" "no" "$(counts)"
printf '{"status":"running"}\n' >"$WT13/.boss/state.json"
check_eq "park: a running lane counts" "yes" "$(counts)"

# 14. A lane that could not be created is retried with a growing delay.
P14="$TMP/proj-retry"
make_project "$P14"
seed_change "$P14" nolane
printf -- '- [ ] nolane — pending\n' >"$P14/openspec/queue.md"
mkdir -p "$(dirname "$BOSS_MACHINE_FILE")"; printf 'changes_per_project = 2\n' >"$BOSS_MACHINE_FILE"
CALLS="$TMP/create-calls"; : >"$CALLS"
export BOSS_LANE_RETRY_BASE_MS=60000   # a slow machine must not run into the first delay
rt "$P14" "lane_create() { echo x >>'$CALLS'; LANE_ERROR=boom; return 1; }; for i in 1 2 3 4 5; do lanes_tick '$P14'; done"
check_eq "retry: tried once in five ticks" "1" "$(wc -l <"$CALLS" | tr -d ' ')"
check_eq "retry: the chat session hears once" "1" "$(rt "$P14" "inbox_py inbox-list '$P14'" | jq '[.[] | select(.kind == "lane_failed")] | length')"
read -r cnt nxt <"$P14/.boss/lane-retry/nolane"
d1=$((nxt - $(python3 -c 'import time; print(int(time.time()*1000))')))
check_eq "retry: first delay is the base" "true" "$([ "$d1" -gt 50000 ] && [ "$d1" -le 60100 ] && echo true || echo false)"
printf '1 0\n' >"$P14/.boss/lane-retry/nolane"
rt "$P14" "lane_create() { echo x >>'$CALLS'; LANE_ERROR=boom; return 1; }; lanes_tick '$P14'"
read -r cnt nxt <"$P14/.boss/lane-retry/nolane"
d2=$((nxt - $(python3 -c 'import time; print(int(time.time()*1000))')))
check_eq "retry: second delay doubles" "true" "$([ "$cnt" = 2 ] && [ "$d2" -gt 110000 ] && [ "$d2" -le 120100 ] && echo true || echo false)"
check_eq "retry: tried again after the delay" "2" "$(wc -l <"$CALLS" | tr -d ' ')"
unset BOSS_LANE_RETRY_BASE_MS
rm -f "$BOSS_MACHINE_FILE"

# 15. A lane supervisor that ended failed or stopped is not started again, until a new supervisor of the checkout.
P15="$TMP/proj-ended"
make_project "$P15"
printf 'changes_per_project = 2\n' >"$BOSS_MACHINE_FILE"
seed_change "$P15" ended
printf -- '- [ ] ended — active\n' >"$P15/openspec/queue.md"
rt "$P15" "lane_create '$P15' ended"
WT15="$(rt "$P15" "lane_project_for_change '$P15' ended")"
for st15 in failed stopped; do
  : >"$TMP/starts"; rm -f "$WT15/.boss/failure-reported"
  printf '{"status":"%s","updated_at":"t-%s"}\n' "$st15" "$st15" >"$WT15/.boss/supervisor.json"
  rt "$P15" "lane_supervisor_start() { echo s >>'$TMP/starts'; }; for i in 1 2 3; do lanes_tick '$P15'; done"
  check_eq "ended $st15: never started again by the running supervisor" "0" "$(wc -l <"$TMP/starts" | tr -d ' ')"
  rt "$P15" "lane_supervisor_start() { echo s >>'$TMP/starts'; }; lane_retry_failed '$P15'; lanes_tick '$P15'"
  check_eq "ended $st15: a new supervisor tries it again" "1" "$(wc -l <"$TMP/starts" | tr -d ' ')"
done
check_eq "ended: the chat session was told once per ending" "2" "$(rt "$P15" "inbox_py inbox-list '$P15'" | jq '[.[] | select(.kind == "lane_failed")] | length')"
rm -f "$BOSS_MACHINE_FILE"

# 16. Holds: only the operator's own run releases them, not the child of the supervisor.
P16="$TMP/proj-holds"
make_project "$P16"
printf 'changes_per_project = 2\n' >"$BOSS_MACHINE_FILE"
seed_change "$P16" held
rt "$P16" "lane_create '$P16' held"
WT16="$(rt "$P16" "lane_project_for_change '$P16' held")"
printf 'x\n' >"$WT16/.boss/lane-held"
BOSS_SUPERVISED=1 run_boss run --project "$P16" --once --json >/dev/null 2>&1 || true
check_eq "holds: the child of the supervisor leaves the hold" "present" "$([ -f "$WT16/.boss/lane-held" ] && echo present || echo gone)"
run_boss run --project "$P16" --once --json >/dev/null 2>&1 || true
check_eq "holds: an explicit run releases it" "gone" "$([ -f "$WT16/.boss/lane-held" ] && echo present || echo gone)"
printf 'x\n' >"$WT16/.boss/lane-held"
BOSS_SUPERVISED=1 run_boss resume --project "$P16" --json >/dev/null 2>&1 || true
check_eq "holds: the supervisor's resume leaves the hold" "present" "$([ -f "$WT16/.boss/lane-held" ] && echo present || echo gone)"
run_boss resume --project "$P16" --json >/dev/null 2>&1 || true
check_eq "holds: an explicit resume releases it" "gone" "$([ -f "$WT16/.boss/lane-held" ] && echo present || echo gone)"
rm -f "$BOSS_MACHINE_FILE"

# 17. A closed chat session: a lane reads what the supervisor of the checkout recorded.
P17="$TMP/proj-chatgone"
make_project "$P17"
rt "$P17" "lane_create '$P17' cg"
WT17="$(rt "$P17" "lane_project_for_change '$P17' cg")"
g() { rt "$P17" "$1; chat_session_gone '$WT17' && echo gone || echo here"; }
check_eq "chat: no record, no hold" "here" "$(g :)"
printf '{"status":"waiting_chat_session"}\n' >"$P17/.boss/supervisor.json"
check_eq "chat: a dead supervisor is not a closed session" "here" "$(g :)"
check_eq "chat: a live supervisor that waits holds the lane" "gone" "$(g 'supervisor_lock_held() { return 0; }')"
check_eq "chat: the tick says the same" "0" "$(rt "$P17" "supervisor_lock_held() { return 0; }; chat_tick '$WT17'; echo \$?")"
printf '{"status":"running"}\n' >"$P17/.boss/supervisor.json"
check_eq "chat: after attach the lane goes on" "here" "$(g 'supervisor_lock_held() { return 0; }')"
# 18. Areas: what a plan may name, how they compare, and what the operator can set.
P18="$TMP/proj-areas"
make_project "$P18" $'[parallel]\nmax_changes = 2'
mkareas() {  # mkareas <project> <change> <paths-json> [specs-json] [depends-json]
  mkdir -p "$1/.boss/areas"
  jq -nc --argjson p "$3" --argjson s "${4:-[]}" --argjson d "${5:-[]}" '{paths: $p, specs: $s, depends_on: $d}' >"$1/.boss/areas/$2.json"
}
ov() { rt "$P18" "areas_run overlap --home '$P18' --a $1 --b $2 >/dev/null; echo \$?"; }
mkareas "$P18" a '["src/a"]'; mkareas "$P18" ab '["src/ab"]'; mkareas "$P18" ax '["src/a/x.py"]'
mkareas "$P18" glob '["src/*.py"]'; mkareas "$P18" sp1 '["lib"]' '["core"]'; mkareas "$P18" sp2 '["other"]' '["core"]'
mkareas "$P18" empty '[]'; mkareas "$P18" root '["."]'
check_eq "areas: separate directories are apart" "1" "$(ov a sp2)"
check_eq "areas: src/a and src/ab are different directories" "1" "$(ov a ab)"
check_eq "areas: a file below a directory overlaps it" "0" "$(ov a ax)"
check_eq "areas: a glob counts by its fixed directory" "0" "$(ov glob a)"
check_eq "areas: the same spec overlaps" "0" "$(ov sp1 sp2)"
check_eq "areas: the project root overlaps everything" "0" "$(ov root sp2)"
check_eq "areas: empty paths are unknown" "2" "$(ov empty a)"
check_eq "areas: a missing file is unknown" "2" "$(ov nothing a)"
mkdir -p "$P18/openspec/changes/val/specs/core" "$P18/openspec/changes/val/specs/extra"
ing() { rt "$P18" "areas_run ingest --home '$P18' --change val --project '$P18' --src '$TMP/areas-in.json'"; }
printf '{"paths":["../etc"]}' >"$TMP/areas-in.json"
check_eq "ingest: a path with .. is refused" "false" "$(ing | jq -r .ok)"
printf '{"paths":["/abs/dir"]}' >"$TMP/areas-in.json"
check_eq "ingest: an absolute path is refused" "false" "$(ing | jq -r .ok)"
printf '{"paths":[]}' >"$TMP/areas-in.json"
check_eq "ingest: empty paths are refused (unknown)" "false" "$(ing | jq -r .ok)"
printf 'not json' >"$TMP/areas-in.json"
check_eq "ingest: invalid JSON is refused" "false" "$(ing | jq -r .ok)"
printf '{"paths":["./src//val/","lib/*.js"],"specs":["q"],"depends_on":["a","val"]}' >"$TMP/areas-in.json"
ing >/dev/null
check_eq "ingest: normalised paths" '["src/val","lib"]' "$(jq -c .paths "$P18/.boss/areas/val.json")"
check_eq "ingest: the specs of the change are always added" '["q","core","extra"]' "$(jq -c .specs "$P18/.boss/areas/val.json")"
check_eq "ingest: a change never depends on itself" '["a"]' "$(jq -c .depends_on "$P18/.boss/areas/val.json")"
check_contains "areas: the propose prompt of a lane asks for the file" ".boss/areas.json" "$(rt "$P18" "areas_prompt_text val")"
run_boss areas val --path src/v --spec s9 --depends-on a --project "$P18" >/dev/null
check_eq "boss areas: the operator sets areas" "operator" "$(jq -r .source "$P18/.boss/areas/val.json")"
check_eq "boss areas: set values" "src/v s9 a" "$(jq -r '[.paths[0], .specs[0], .depends_on[0]] | join(" ")' "$P18/.boss/areas/val.json")"
check_eq "boss areas: a plan never overwrites the operator" "operator" "$({ ing >/dev/null; jq -r .source "$P18/.boss/areas/val.json"; })"
check_contains "boss areas: shows" "paths: src/v" "$(run_boss areas val --project "$P18")"
check_eq "boss areas: json" "true" "$(run_boss areas val --json --project "$P18" | jq -r .known)"
rc=0; run_boss areas val --path ../x --project "$P18" >/dev/null 2>&1 || rc=$?
check_eq "boss areas: a bad path is an error" "true" "$([ "$rc" -ne 0 ] && echo true || echo false)"
rc=0; run_boss areas val --with a --project "$P18" >/dev/null 2>&1 || rc=$?
check_eq "boss areas: a decision needs its reason" "true" "$([ "$rc" -ne 0 ] && echo true || echo false)"

# 19. The check before apply: separate, overlapping, dependent, unknown, decision, order, at once.
P19="$TMP/proj-gate"
make_project "$P19" $'[parallel]\nmax_changes = 3'
printf -- '- [ ] one — pending\n- [ ] two — pending\n- [ ] three — pending\n- [ ] four — pending\n' >"$P19/openspec/queue.md"
for c in one two three four; do rt "$P19" "lane_create '$P19' $c" >/dev/null; done
lw() { rt "$P19" "lane_project_for_change '$P19' $1"; }
W1="$(lw one)"
gate() { rt "$P19" "lane_area_gate '$(lw "$1")' $1; echo \"\$? \$AREA_WAIT_REASON\$AREA_ERROR\""; }
mkareas "$P19" one '["src/a"]'; mkareas "$P19" two '["src/b"]'; mkareas "$P19" three '["src/a/deep"]'
check_eq "gate: the first change claims" "0 " "$(gate one)"
check_eq "gate: separate areas run together" "0 " "$(gate two)"
check_contains "gate: overlapping areas wait and name the other change" "overlap with one" "$(gate three)"
check_eq "gate: the wait does not claim" "no" "$([ -e "$P19/.boss/area-claims/three" ] && echo yes || echo no)"
check_eq "gate: a claimed change stays claimed" "0 " "$(gate one)"
# the operator decides: only the named change is lifted
run_boss areas three --with one --reason "different layers" --project "$P19" >/dev/null
check_eq "gate: after the decision it runs" "0 " "$(gate three)"
check_contains "gate: the decision is journaled with the reason" "different layers" "$(cat "$P19/.boss/journal.md")"
mkareas "$P19" four '["src/a"]'
check_contains "gate: the decision did not lift the overlap with another change" "overlap with" "$(gate four)"
# unknown areas wait for everyone
rm -f "$P19/.boss/areas/four.json" "$P19/.boss/area-waiting/four"
check_contains "gate: unknown areas count as overlapping" "unknown" "$(gate four)"
# a dependency waits until the change is archived; unknown and cyclic ones need the operator
mkareas "$P19" four '["src/d"]' '[]' '["one"]'
check_contains "gate: depends on a running change waits" "waits until one is archived" "$(gate four)"
rt "$P19" "lane_json_update '$W1' '.done_at = \"x\"'; queue_set_status '$P19' one done"
check_eq "gate: the dependency archived, the change goes on" "0 " "$(gate four)"
rm -f "$P19/.boss/area-claims/four"
mkareas "$P19" four '["src/d"]' '[]' '["ghost"]'
check_contains "gate: an unknown dependency is a question for the operator" "ghost" "$(gate four | grep '^2 ')"
mkareas "$P19" two '["src/b"]' '[]' '["four"]'; mkareas "$P19" four '["src/d"]' '[]' '["two"]'
rm -f "$P19/.boss/area-claims/four" "$P19/.boss/area-claims/two"
check_contains "gate: a cycle is a question for the operator" "cycle" "$(gate four | grep '^2 ')"
# order: an earlier waiting change that overlaps goes first
P20="$TMP/proj-order"
make_project "$P20" $'[parallel]\nmax_changes = 3'
printf -- '- [ ] runner — pending\n- [ ] early — pending\n- [ ] late — pending\n' >"$P20/openspec/queue.md"
for c in runner early late; do rt "$P20" "lane_create '$P20' $c" >/dev/null; done
mkareas "$P20" runner '["m"]'; mkareas "$P20" early '["m/x","n"]'; mkareas "$P20" late '["n/y"]'
g20() { rt "$P20" "lane_area_gate \"\$(lane_project_for_change '$P20' $1)\" $1; echo \"\$? \$AREA_WAIT_REASON\""; }
g20 runner >/dev/null; g20 early >/dev/null
check_contains "order: late does not overtake early which waits and overlaps with it" "behind the earlier change early" "$(g20 late)"
rt "$P20" "lane_json_update \"\$(lane_project_for_change '$P20' runner)\" '.done_at = \"x\"'"
check_eq "order: when runner is archived early goes first" "0 " "$(g20 early)"
check_eq "order: then late may follow (early runs, they overlap: it waits for it)" "1" "$(g20 late | cut -c1)"
# two lanes at once: exactly one claim
P21="$TMP/proj-race"
make_project "$P21" $'[parallel]\nmax_changes = 3'
printf -- '- [ ] r1 — pending\n- [ ] r2 — pending\n' >"$P21/openspec/queue.md"
for c in r1 r2; do rt "$P21" "lane_create '$P21' $c" >/dev/null; done
mkareas "$P21" r1 '["same"]'; mkareas "$P21" r2 '["same"]'
for c in r1 r2; do
  ( rt "$P21" "lane_area_gate \"\$(lane_project_for_change '$P21' $c)\" $c; echo \$?" >"$TMP/race-$c.out" 2>/dev/null ) &
done
wait
check_eq "race: exactly one of two overlapping lanes claimed" "1" "$(cat "$TMP/race-r1.out" "$TMP/race-r2.out" | grep -c '^0$')"
check_eq "race: one claim file" "1" "$(ls "$P21/.boss/area-claims" | wc -l | tr -d ' ')"
# before a lane is created: only what is known without a plan
P22="$TMP/proj-start"
make_project "$P22" $'[parallel]\nmax_changes = 2'
printf -- '- [ ] s1 — pending\n- [ ] s2 — pending\n' >"$P22/openspec/queue.md"
seed_change "$P22" s1; seed_change "$P22" s2
check_eq "start: no areas file, a lane may be created and plans first" "0" "$(rt "$P22" "lane_can_start '$P22' s2; echo \$?")"
rt "$P22" "lane_create '$P22' s1" >/dev/null
mkareas "$P22" s1 '["x"]'; mkareas "$P22" s2 '["x/y"]'
check_eq "start: known overlap with a running change holds the creation back" "1" "$(rt "$P22" "lane_can_start '$P22' s2; echo \$?")"
mkareas "$P22" s2 '["z"]'
check_eq "start: known separate areas start" "0" "$(rt "$P22" "lane_can_start '$P22' s2; echo \$?")"
# waiting lanes do not count against the limit; one waiting change is needed by another
W22="$(rt "$P22" "lane_project_for_change '$P22' s1")"
printf '{"status":"waiting_area","area_wait":{"reason":"x","since":"now"}}\n' >"$W22/.boss/state.json"
check_eq "limit: a lane that waits for its areas does not count" "no" "$(rt "$P22" "lane_counts_active '$W22' && echo yes || echo no")"
check_eq "limit: it is a waiting lane" "yes" "$(rt "$P22" "lane_area_waiting '$W22' && echo yes || echo no")"
mkareas "$P22" s1 '["x"]' '[]' '["s2"]'
check_eq "limit: a change a waiting lane depends on may still start" "yes" "$(rt "$P22" "lane_needed_by_waiting '$P22' s2 && echo yes || echo no")"
check_eq "limit: another change may not" "no" "$(rt "$P22" "lane_needed_by_waiting '$P22' other && echo yes || echo no")"
printf '{"status":"running"}\n' >"$W22/.boss/state.json"
check_eq "limit: a running lane counts" "yes" "$(rt "$P22" "lane_counts_active '$W22' && echo yes || echo no")"

finish_case
