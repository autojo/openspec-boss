#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-lanes -- parallel changes: a change in its own Git worktree is a lane,
# the unchanged loop with the worktree as its project directory. This module
# creates, prepares and removes worktrees, merges a lane into the base branch,
# and lets the supervisor of the checkout (the home) schedule lanes.
# See openspec/changes/parallel-changes-per-machine/design.md.

LANE_ERROR=""
LANE_WAIT_REASON=""
LANE_SUPERVISOR_PIDS=""

# --- paths and lists ---------------------------------------------------------

lane_state_dir_for() { printf '%s/.boss/changes/%s\n' "$1" "$(normalize_name "$2")"; }

# lanes_root_for <home> -- where worktrees live: [parallel] worktree_dir or the
# state directory of the runtime, then one directory per project. The project
# directory carries a hash of the checkout path, so two checkouts with the same
# folder name never share one.
lanes_root_for() {
  local home="$1" dir
  dir="$(config_json "$home" 2>/dev/null | jq -r '.parallel.worktree_dir // empty' 2>/dev/null || true)"
  if [ -n "$dir" ]; then
    dir="$(expand_home "$dir")"
    case "$dir" in /*) ;; *) dir="$home/$dir" ;; esac
  else
    dir="$BOSS_STATE_DIR/worktrees"
  fi
  printf '%s/%s-%s\n' "$dir" "$(normalize_name "$(basename "$home")")" "$(sha1_hex "$home" | cut -c1-8)"
}

lane_worktree_for() { printf '%s/%s\n' "$(lanes_root_for "$1")" "$(normalize_name "$2")"; }

# lane_names <home> -- the changes that have a lane, one per line.
lane_names() {
  local f
  for f in "$1"/.boss/changes/*/lane.json; do
    [ -f "$f" ] || continue
    jq -r '.change // empty' "$f" 2>/dev/null || true
  done
}

# lane_project_for_change <home> <change> -- the worktree directory of a lane.
lane_project_for_change() {
  local f
  f="$(lane_state_dir_for "$1" "$2")/lane.json"
  [ -f "$f" ] || return 1
  jq -r '.worktree // empty' "$f"
}

# lane_home_waits_for_chat <lane> -- the supervisor of the checkout is alive and
# recorded that the bound chat session is closed. A dead supervisor is not a
# closed session.
lane_home_waits_for_chat() {
  local home
  home="$(project_home "$1")"
  [ "$home" != "$1" ] || return 1
  [ "$(jq -r '.status // empty' "$(supervisor_state_file_for "$home")" 2>/dev/null)" = "waiting_chat_session" ] || return 1
  supervisor_lock_held "$home"
}

lane_done() { [ -n "$(lane_field "$1" .done_at)" ]; }

lane_json_update() {
  local lane="$1" filter="$2" file tmp
  shift 2
  file="$(readlink "$lane/.boss" 2>/dev/null || true)"
  [ -n "$file" ] || file="$lane/.boss"
  file="$file/lane.json"
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  if jq "$@" "$filter" "$file" >"$tmp" 2>/dev/null; then mv "$tmp" "$file"; else rm -f "$tmp"; return 1; fi
}

# lanes_mode <project> -- true when changes may run in lanes: more than one
# change is allowed, or lanes exist. Never inside a queue run.
lanes_mode() {
  local home
  home="$(project_home "$1")"
  [ -z "${BOSS_QUEUE_RUN_ID:-}${BOSS_QUEUE_LAUNCH_ID:-}" ] || return 1
  [ -n "$(lane_names "$home" | head -n 1)" ] && return 0
  [ "$(parallel_max_changes "$home" 2>/dev/null || printf 1)" -gt 1 ] 2>/dev/null
}

# lanes_busy <project> -- a lane exists whose change is not yet archived.
lanes_busy() {
  local home c lane
  home="$(project_home "$1")"
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    lane_done "$lane" || return 0
  done < <(lane_names "$home")
  return 1
}

lane_hold_file() { printf '%s/.boss/lane-held\n' "$1"; }
lane_held() { [ -f "$(lane_hold_file "$1")" ]; }
# lane_release_holds <home> [<change>] -- a new run, resume or start lets held
# lanes go on; the supervisor of a held lane is started again by the scheduler.
lane_release_holds() {
  local home="$1" only="${2:-}" c lane
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    [ -z "$only" ] || [ "$c" = "$only" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    if lane_held "$lane"; then
      rm -f "$(lane_hold_file "$lane")" "$lane/.boss/supervisor.json" 2>/dev/null || true
    fi
  done < <(lane_names "$home")
}

# --- worktree: create, prepare, remove --------------------------------------

lane_base_branch() {
  local home="$1" base
  base="$(git_current_branch "$home")"
  if [ -z "$base" ] || printf '%s' "$base" | grep -q '^boss/'; then
    base="$(state_read_json "$home" | jq -r '.base_branch // empty')"
  fi
  if [ -z "$base" ]; then
    if git_branch_exists "$home" main; then base="main"
    elif git_branch_exists "$home" master; then base="master"
    fi
  fi
  printf '%s\n' "$base"
}

# lane_git_common_dir <home> -- absolute .git directory shared by all worktrees.
lane_git_common_dir() {
  local d
  d="$(git -C "$1" rev-parse --git-common-dir 2>/dev/null)" || return 1
  case "$d" in /*) printf '%s\n' "$d" ;; *) printf '%s/%s\n' "$1" "$d" ;; esac
}

# lane_exclude_links <home> -- the symlinks .boss and boss.toml of a lane are
# never committed and never dirty: a pattern with a trailing slash does not
# match a symlink, so the repository's info/exclude names both without one.
lane_exclude_links() {
  local file
  file="$(lane_git_common_dir "$1")/info/exclude" || return 1
  mkdir -p "$(dirname "$file")" 2>/dev/null || true
  grep -qxF '/.boss' "$file" 2>/dev/null || printf '/.boss\n' >>"$file"
  grep -qxF '/boss.toml' "$file" 2>/dev/null || printf '/boss.toml\n' >>"$file"
}

# lane_create <home> <change> -- worktree, branch boss/<change> from the base,
# state directory, lane.json and the two links. Idempotent. Sets LANE_ERROR.
lane_create() {
  local home="$1" change="$2" norm sdir wt base branch out
  LANE_ERROR=""
  norm="$(normalize_name "$change")"
  branch="boss/$norm"
  sdir="$(lane_state_dir_for "$home" "$change")"
  wt="$(lane_worktree_for "$home" "$change")"
  base="$(lane_base_branch "$home")"
  [ -n "$base" ] || { LANE_ERROR="cannot determine a base branch in $home"; return 1; }
  mkdir -p "$sdir" || { LANE_ERROR="cannot create $sdir"; return 1; }
  git -C "$home" worktree prune >/dev/null 2>&1 || true
  if [ ! -e "$wt/.git" ]; then
    mkdir -p "$(dirname "$wt")" 2>/dev/null || true
    if git_branch_exists "$home" "$branch"; then
      out="$(git -C "$home" worktree add "$wt" "$branch" 2>&1)" || { LANE_ERROR="git worktree add failed: $(one_line "$out")"; return 1; }
    else
      out="$(git -C "$home" worktree add -b "$branch" "$wt" "$base" 2>&1)" || { LANE_ERROR="git worktree add failed: $(one_line "$out")"; return 1; }
    fi
  fi
  wt="$(canonical_path "$wt")"
  if [ ! -f "$sdir/lane.json" ]; then
    jq -nc --arg home "$home" --arg change "$change" --arg branch "$branch" --arg base "$base" \
      --arg wt "$wt" --arg at "$(now_iso)" \
      '{home: $home, change: $change, branch: $branch, base_branch: $base, worktree: $wt,
        created_at: $at, setup_done: false, done_at: null}' >"$sdir/lane.json" ||
      { LANE_ERROR="cannot write lane.json"; return 1; }
  fi
  lane_exclude_links "$home" || true
  ln -sfn "$sdir" "$wt/.boss" || { LANE_ERROR="cannot link $wt/.boss"; return 1; }
  if [ ! -e "$wt/boss.toml" ] || [ -L "$wt/boss.toml" ]; then
    ln -sfn "$home/boss.toml" "$wt/boss.toml" || { LANE_ERROR="cannot link $wt/boss.toml"; return 1; }
  fi
  return 0
}

# lane_path_ignored <repo> <relative-dir> -- Git ignores files below the path.
lane_path_ignored() { git -C "$1" check-ignore -q -- "$2/.boss-probe" 2>/dev/null; }

# lane_copy_tree <from> <to> [only-newer] -- copy files that are missing or
# differ; never deletes. Prints the number of files copied.
lane_copy_tree() {
  python3 - "$1" "$2" <<'PY'
import filecmp, os, shutil, sys
src, dst = sys.argv[1], sys.argv[2]
n = 0
for root, dirs, files in os.walk(src):
    rel = os.path.relpath(root, src)
    target = dst if rel == "." else os.path.join(dst, rel)
    os.makedirs(target, exist_ok=True)
    for name in files:
        s, t = os.path.join(root, name), os.path.join(target, name)
        if os.path.islink(s):
            continue
        if os.path.exists(t) and filecmp.cmp(s, t, shallow=False):
            continue
        shutil.copy2(s, t)
        n += 1
print(n)
PY
}

# lane_tree_manifest <dir> -- "<sha1>  <relative path>" per file, sorted.
lane_tree_manifest() {
  python3 - "$1" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
rows = []
for d, _, files in os.walk(root):
    for n in files:
        p = os.path.join(d, n)
        if os.path.islink(p):
            continue
        with open(p, "rb") as f:
            rows.append("%s  %s" % (hashlib.sha1(f.read()).hexdigest(), os.path.relpath(p, root)))
print("\n".join(sorted(rows)))
PY
}

# lane_seed_openspec <home> <lane> <change> -- planning files that Git does not
# carry into a new worktree: the change directory when it is ignored or not
# committed, and the main specs when they are ignored.
lane_seed_openspec() {
  local home="$1" lane="$2" change="$3" rel
  rel="openspec/changes/$change"
  if [ -d "$home/$rel" ]; then
    if lane_path_ignored "$home" "$rel" ||
       [ -n "$(git -C "$home" status --porcelain --untracked-files=all -- "$rel" 2>/dev/null)" ]; then
      lane_copy_tree "$home/$rel" "$lane/$rel" >/dev/null || true
      lane_tree_manifest "$home/$rel" >"$lane/.boss/seed-manifest" 2>/dev/null || true
    fi
  fi
  if [ -d "$home/openspec/specs" ] && lane_path_ignored "$home" "openspec/specs"; then
    lane_copy_tree "$home/openspec/specs" "$lane/openspec/specs" >/dev/null || true
  fi
}

# lane_ensure_setup <lane> -- seed the planning files and run [parallel] setup
# once per lane; a failure leaves the lane unprepared, so a retry runs it again.
# The output is kept in .boss/setup.log. Sets LANE_ERROR.
lane_ensure_setup() {
  local lane="$1" home change cmd out rc=0 log
  LANE_ERROR=""
  [ "$(lane_field "$lane" .setup_done)" = "true" ] && return 0
  home="$(project_home "$lane")"
  change="$(lane_field "$lane" .change)"
  lane_seed_openspec "$home" "$lane" "$change"
  cmd="$(config_json "$lane" 2>/dev/null | jq -r '.parallel.setup // empty' 2>/dev/null || true)"
  log="$lane/.boss/setup.log"
  if [ -n "$cmd" ]; then
    journal_append "$lane" "running the setup command in the worktree of $change"
    out="$(cd "$lane" && BOSS_LANE_HOME="$home" BOSS_LANE_CHANGE="$change" run_with_deadline "${BOSS_SETUP_TIMEOUT_S:-1800}" bash -c "$cmd" 2>&1 </dev/null)" || rc=$?
    printf '%s\n' "$out" >"$log" 2>/dev/null || true
    if [ "$rc" -ne 0 ]; then
      LANE_ERROR="setup command failed (exit $rc): $(printf '%s' "$out" | tail -c 3000)"
      journal_append "$lane" "setup of the worktree of $change failed (exit $rc)"
      return 1
    fi
  fi
  lane_json_update "$lane" '.setup_done = true' || true
  return 0
}

# lane_remove <home> <change> -- remove the worktree and the branch when
# nothing would be lost: no uncommitted file, no commit the base lacks. Never
# forces. Returns 0 when it is gone, 1 when it stays (LANE_ERROR says why) and
# tells the chat session.
lane_remove() {
  local home="$1" change="$2" lane branch base dirty ahead out
  LANE_ERROR=""
  lane="$(lane_project_for_change "$home" "$change")" || return 0
  branch="$(lane_field "$lane" .branch)"
  base="$(lane_field "$lane" .base_branch)"
  if [ -d "$lane" ]; then
    dirty="$(git -C "$lane" status --porcelain --untracked-files=all 2>/dev/null | head -n 5 | tr '\n' ';')"
    if [ -n "$dirty" ]; then
      LANE_ERROR="uncommitted files: $dirty"
    else
      ahead="$(git -C "$home" rev-list --count "$base..$branch" 2>/dev/null || printf 1)"
      [ "${ahead:-1}" = "0" ] || LANE_ERROR="$ahead commit(s) of $branch are not in $base"
    fi
    if [ -z "$LANE_ERROR" ]; then
      out="$(git -C "$home" worktree remove "$lane" 2>&1)" || LANE_ERROR="git worktree remove refused: $(one_line "$out")"
    fi
  fi
  if [ -n "$LANE_ERROR" ]; then
    journal_append "$home" "worktree of $change stays at $lane: $LANE_ERROR"
    chat_message_add "$home" worktree_kept "$change" \
      "The worktree of change $change stays at $lane because removing it could lose work ($LANE_ERROR)." \
      "Look at it, commit or discard the work yourself, then remove it with: git -C $home worktree remove $lane" \
      "" "worktree-kept:$change:$(lane_field "$lane" .done_at)" || true
    return 1
  fi
  if [ -n "$branch" ] && git_branch_exists "$home" "$branch"; then
    git -C "$home" branch -d "$branch" >/dev/null 2>&1 || log "warning: could not delete change branch $branch"
  fi
  rm -rf "$(lane_state_dir_for "$home" "$change")" 2>/dev/null || true
  areas_release "$home" "$change"
  return 0
}

# lane_finish <home> <change> -- a lane whose change is archived: remove it
# once its processes are gone.
lane_finish() {
  local home="$1" change="$2" lane
  lane="$(lane_project_for_change "$home" "$change")" || return 0
  supervisor_lock_held "$lane" && return 0
  run_lock_held "$lane" && return 0
  if lane_remove "$home" "$change"; then
    journal_append "$home" "lane of $change finished; worktree removed"
  else
    lane_json_update "$lane" '.kept = $e' --arg e "$LANE_ERROR" 2>/dev/null || true
  fi
}

# --- archive and merge in a lane --------------------------------------------

# lane_base_checked_out_elsewhere <home> <branch> -- another worktree than the
# checkout has the branch checked out.
lane_base_checked_out_elsewhere() {
  git -C "$1" worktree list --porcelain 2>/dev/null | awk -v b="refs/heads/$2" -v home="$1" '
    /^worktree / { wt = substr($0, 10) }
    $0 == "branch " b && wt != home { found = 1 }
    END { exit found ? 0 : 1 }'
}

# lane_sync_back <home> <lane> <change> -- what Git does not carry: the archived
# directory of an ignored openspec/changes, and changed main specs when ignored.
lane_sync_back() {
  local home="$1" lane="$2" change="$3" arch rel
  for arch in "$lane"/openspec/changes/archive/*-"$change"; do
    [ -d "$arch" ] || continue
    rel="openspec/changes/archive/$(basename "$arch")"
    [ -d "$home/$rel" ] || lane_copy_tree "$arch" "$home/$rel" >/dev/null || true
  done
  if lane_path_ignored "$home" "openspec/specs" && [ -d "$lane/openspec/specs" ]; then
    lane_copy_tree "$lane/openspec/specs" "$home/openspec/specs" >/dev/null || true
  fi
  if [ -d "$home/openspec/changes/$change" ] && ls -d "$home"/openspec/changes/archive/*-"$change" >/dev/null 2>&1; then
    # The copy that was seeded goes away, but never one the operator edited since.
    if [ -f "$lane/.boss/seed-manifest" ] &&
       [ "$(lane_tree_manifest "$home/openspec/changes/$change")" = "$(cat "$lane/.boss/seed-manifest")" ]; then
      rm -rf "$home/openspec/changes/$change"
    else
      journal_append "$home" "kept openspec/changes/$change in the checkout: it differs from what the worktree was seeded with"
      chat_message_add "$home" change_dir_kept "$change" \
        "The change $change is archived, but its directory openspec/changes/$change in $home stays because it was edited after the worktree was created." \
        "Compare it with the archived copy and delete it yourself when nothing is lost." \
        "" "change-dir-kept:$change" || true
    fi
  fi
}

# merge_slot_enter <cancel-project> <project> <change> <scope> -- take the merge
# slot (one merge at a time). Prints the reason and returns 9 when a stop ended
# the wait, 1 for any other failure: nothing is ever merged without the slot.
merge_slot_enter() {
  local rc=0
  BOSS_SLOT_CANCEL_PROJECT="$1"
  slot_acquire merge merge "$2" "$3" -1 0 "$4" "" slot_stop_wanted || rc=$?
  case "$rc" in
    0) return 0 ;;
    3) printf 'stop requested while waiting for the merge slot'; return 9 ;;
    *) printf 'could not get the merge slot (code %s); nothing was merged' "$rc"; return 1 ;;
  esac
}

# --- merging the base into a change, conflicts, archive ------------------------

# merge_crash_point <name> -- test-only: BOSS_TEST_CRASH_AT=<name> kills the
# whole run process (SIGKILL) at that point. Off unless the variable is set.
merge_crash_point() {
  [ -n "${BOSS_TEST_CRASH_AT:-}" ] && [ "$BOSS_TEST_CRASH_AT" = "$1" ] || return 0
  # The run process and the subshell this may be called from (archive runs in $( )).
  kill -KILL "$$" 2>/dev/null || true
  # The subshell itself: bash 3.2 has no BASHPID, but a direct child sees it as PPID.
  sh -c 'kill -KILL $PPID'
  kill -KILL "${BASHPID:-$$}"
}

merge_git() {
  local dir="$1"
  shift
  git -C "$dir" -c user.name="${BOSS_GIT_AUTHOR_NAME:-boss}" -c user.email="${BOSS_GIT_AUTHOR_EMAIL:-boss@localhost}" "$@"
}

merge_open() { git -C "$1" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; }

merge_conflict_json() { state_read_json "$1" | jq -c '.merge.conflict // null'; }

# merge_conflict_pending <project> -- a conflict waits for the worker: a recorded
# one of the specs, or one of the base while its merge is still open. A recorded
# conflict whose merge is gone is merged again by merge_prepare.
merge_conflict_pending() {
  local c
  c="$(merge_conflict_json "$1")"
  [ "$c" != "null" ] || return 1
  [ "$(jq -r '.kind // "base"' <<<"$c")" = "archive" ] && return 0
  merge_open "$1"
}

# merge_tested_sha <project> -- the commit the full gate really passed on.
merge_tested_sha() {
  state_read_json "$1" | jq -r '
    (.last_test // {}) as $t | (.active.last_test // {}) as $a
    | if ($t.result // $a.result // "") == "pass" then ($t.tested_sha // $a.tested_sha // "") else "" end'
}

# merge_record_conflict <project> <kind> <error> <base-commit> <files...> -- the
# conflict is part of the state, so a restart finds it.
merge_record_conflict() {
  local project="$1" kind="$2" error="$3" tip="$4" files
  shift 4
  files="$(printf '%s\n' "$@" | jq -R . | jq -sc 'map(select(. != ""))')"
  state_update "$project" '
    .merge = ((.merge // {}) + {conflict: {kind: $kind, files: $files, base_commit: $tip, error: $error, at: $at,
      attempts: (.merge.conflict.attempts // 0)}}) | .updated_at = $at' \
    --arg kind "$kind" --argjson files "$files" --arg tip "$tip" --arg error "$error" --arg at "$(now_iso)"
}

merge_clear_conflict() {
  state_update "$1" '.merge.conflict = null | .updated_at = $at' --arg at "$(now_iso)"
}

# merge_resolve_queue_theirs <project> <change> -- the queue file of a change in
# the checkout is the only conflict: the base's version wins. Never in a lane.
merge_resolve_queue_theirs() {
  local project="$1" change="$2"
  project_is_lane "$project" && return 1
  [ "$(git -C "$project" diff --name-only --diff-filter=U 2>/dev/null)" = "openspec/queue.md" ] || return 1
  git -C "$project" checkout --theirs -- openspec/queue.md >/dev/null 2>&1 || return 1
  queue_set_status "$project" "$change" active >/dev/null 2>&1 || true
  git -C "$project" add openspec/queue.md >/dev/null 2>&1
}

# merge_gate <project> <change> -- the full gate on the current state. The result
# is in MANAGED_TEST_RESULT. 0 ran, 9 stop requested, 1 could not run (MERGE_MSG).
MERGE_MSG=""
merge_gate() {
  local project="$1" change="$2" rc=0
  MERGE_MSG=""
  run_managed_test_gate "$project" "$change" || rc=$?
  case "$rc" in
    125) MERGE_MSG='the previous test attempt has not settled; the merged state was not tested'; return 1 ;;
    130) MERGE_MSG='stop requested during the test gate of the merged state'; return 9 ;;
  esac
  jq -e 'type == "object" and has("result")' <<<"${MANAGED_TEST_RESULT:-}" >/dev/null 2>&1 ||
    { MERGE_MSG='the test gate of the merged state could not run'; return 1; }
  return 0
}

# merge_prepare <project> <change> <branch> <base> -- called under the merge
# slot, before openspec archive. The base moves only through the archive of
# another change, so "moved" is judged by the commit the gate really passed on.
#   0   the change branch contains the tested base: archive now
#   1   failure (message on stdout)
#   9   stop requested
#   20  the merged state failed the gate: the failure goes to the test-fix loop
#   21  a conflict is recorded: the worker of the change resolves it
merge_prepare() {
  local project="$1" change="$2" branch="$3" base="$4" tip tested head files out f rc=0
  tip="$(git -C "$project" rev-parse --verify -q "refs/heads/$base" || true)"
  [ -n "$tip" ] || { printf 'base branch %s does not exist in %s' "$base" "$project"; return 1; }
  if merge_open "$project"; then
    if [ "$(merge_conflict_json "$project")" != "null" ]; then
      printf 'a merge conflict is waiting for the worker'
      return 21
    fi
    # An open merge without a recorded conflict is an interrupted merge: redo it.
    merge_git "$project" merge --abort >/dev/null 2>&1 || merge_git "$project" reset -q --merge >/dev/null 2>&1 || true
    merge_open "$project" && { printf 'could not abort an interrupted merge in %s' "$project"; return 1; }
  elif [ "$(merge_conflict_json "$project")" != "null" ] &&
       [ "$(state_read_json "$project" | jq -r '.merge.conflict.kind // ""')" = "base" ]; then
    merge_clear_conflict "$project"
  fi
  head="$(git -C "$project" rev-parse HEAD 2>/dev/null || true)"
  # Everything of the branch is already in the base: nothing left to merge.
  git -C "$project" merge-base --is-ancestor "$head" "$tip" >/dev/null 2>&1 && return 0
  tested="$(merge_tested_sha "$project")"
  [ -n "$tested" ] || tested="$head"
  git -C "$project" merge-base --is-ancestor "$tip" "$tested" >/dev/null 2>&1 && return 0
  if ! git -C "$project" merge-base --is-ancestor "$tip" "$head" >/dev/null 2>&1; then
    out="$(merge_git "$project" merge --no-commit --no-ff "refs/heads/$base" 2>&1)" || rc=$?
    merge_crash_point merge-open
    if merge_open "$project"; then
      files="$(git -C "$project" diff --name-only --diff-filter=U 2>/dev/null)"
      if [ -n "$files" ] && [ "$files" = "openspec/queue.md" ] && merge_resolve_queue_theirs "$project" "$change"; then
        files=""
      fi
      if [ -n "$files" ] || [ -n "$(git -C "$project" ls-files -u 2>/dev/null)" ]; then
        local -a conflict_files=()
        while IFS= read -r f; do [ -z "$f" ] || conflict_files+=("$f"); done <<<"$files"
        merge_record_conflict "$project" base "$(one_line "$out" | cut -c1-500)" "$tip" ${conflict_files[@]+"${conflict_files[@]}"}
        journal_append "$project" "merging $base into $branch for $change conflicts in: $(printf '%s' "$files" | tr '\n' ' '); the worker of the change resolves it"
        merge_crash_point merge-conflict-recorded
        printf 'merging %s into %s conflicts' "$base" "$branch"
        return 21
      fi
      merge_git "$project" commit -q --no-edit -m "merge $base into $branch" >/dev/null 2>&1 ||
        { merge_git "$project" merge --abort >/dev/null 2>&1 || true; printf 'could not commit the merge of %s into %s' "$base" "$branch"; return 1; }
    elif [ "$rc" -ne 0 ]; then
      printf 'merging %s into %s failed: %s' "$base" "$branch" "$(one_line "$out" | cut -c1-500)"
      return 1
    fi
    merge_crash_point merge-committed
    journal_append "$project" "merged $base into $branch for $change; the full gate runs on the merged state"
  fi
  merge_crash_point before-gate
  rc=0
  merge_gate "$project" "$change" || rc=$?
  [ "$rc" -eq 0 ] || { printf '%s' "$MERGE_MSG"; return "$rc"; }
  head="$(git -C "$project" rev-parse HEAD 2>/dev/null || true)"
  if [ "$(jq -r '.result' <<<"$MANAGED_TEST_RESULT")" = "pass" ]; then
    state_update "$project" '
      .last_test = ($t + {tested_sha: $s, tested_at: $at}) | .active.last_test = .last_test | .updated_at = $at' \
      --argjson t "$MANAGED_TEST_RESULT" --arg s "$head" --arg at "$(now_iso)"
    journal_append "$project" "full gate on the merged state of $change: pass (tested $(printf '%s' "$head" | cut -c1-7))"
    merge_crash_point after-gate
    return 0
  fi
  state_update "$project" '
    .last_test = $t | .active.last_test = $t
    | .resume_dispatch = {kind: "tests_failed", source: "merge", test: $t}
    | .apply_fix_rounds = 0 | .updated_at = $at' --argjson t "$MANAGED_TEST_RESULT" --arg at "$(now_iso)"
  journal_append "$project" "full gate on the merged state of $change: $(jq -r '.result' <<<"$MANAGED_TEST_RESULT"); the base stays unchanged and the worker gets the failure"
  printf 'the merged state of %s failed the test gate' "$change"
  return 20
}

# merge_archive_failed <project> <change> <base> <output> -- openspec archive
# failed. When the base was merged into the branch the main specs may have
# changed under the delta: that is a conflict in the specs for the worker, once;
# then it is an ordinary archive failure. Prints the message; 21 or 1.
merge_archive_failed() {
  local project="$1" change="$2" base="$3" out="$4" tip merges tries
  tip="$(git -C "$project" rev-parse --verify -q "refs/heads/$base" || true)"
  merges="$(git -C "$project" rev-list --merges --count "refs/heads/$base..HEAD" 2>/dev/null || printf 0)"
  tries="$(state_read_json "$project" | jq -r '.merge.archive_attempts // 0')"
  if [ "${merges:-0}" -gt 0 ] && [ "$tries" -lt 2 ]; then
    state_update "$project" '.merge.archive_attempts = ((.merge.archive_attempts // 0) + 1)' || true
    merge_record_conflict "$project" archive "$(printf '%s\n' "$out" | grep -iE 'fail|not found|error|abort|conflict|cannot' | head -n 6 | cut -c1-400)" "$tip"
    journal_append "$project" "openspec archive of $change failed after the base was merged (the main specs changed); the worker corrects the delta spec"
    printf 'openspec archive failed for %s after the base was merged: %s' "$change" "$(printf '%s' "$out" | tail -n 3)"
    return 21
  fi
  printf 'openspec archive failed for %s: %s' "$change" "$(printf '%s' "$out" | tail -n 3)"
  return 1
}

# merge_conflict_prompt <project> <change> -- the turn for the worker of the change.
merge_conflict_prompt() {
  local project="$1" change="$2" c kind
  c="$(merge_conflict_json "$project")"
  kind="$(jq -r '.kind // "base"' <<<"$c")"
  if [ "$kind" = "archive" ]; then
    printf 'The base branch was merged into your change branch for "%s", and "openspec archive" now fails because the main specs changed:\n%s\n' \
      "$change" "$(jq -r '.error // ""' <<<"$c")"
    printf 'Correct the delta specs of the change in openspec/changes/%s/specs/ so that they apply to the current main specs in openspec/specs/. Do not edit openspec/specs/ and do not archive; the boss archives after the gate and review.\n' "$change"
  else
    printf 'The base branch was merged into the change branch for "%s" and the merge has conflicts. The merge is open in this working tree; the base branch itself is untouched.\n' "$change"
    printf 'Conflicted files:\n'
    jq -r '.files[]? | "- " + .' <<<"$c"
    printf 'Resolve every conflict so that both sides keep their intent: keep what the base branch added and keep what this change does, and remove all conflict markers. Do not commit, do not abort the merge and do not run git merge again; the boss checks the files and creates the merge commit, then tests and reviews again.\n'
  fi
  worker_question_instruction
  printf 'End your turn when the conflict is resolved, or say why you cannot.\n'
}

# merge_conflict_finish <project> <change> -- after the worker's turn: no
# unmerged entries, no conflict markers in the recorded files, then the merge
# commit. 0 when the conflict is resolved (the state is cleared), 1 with the
# reason on stdout otherwise; the conflict stays recorded.
merge_conflict_finish() {
  local project="$1" change="$2" c kind tip f bad="" files=() missing=""
  c="$(merge_conflict_json "$project")"
  [ "$c" != "null" ] || return 0
  kind="$(jq -r '.kind // "base"' <<<"$c")"
  state_update "$project" '.merge.conflict.attempts = ((.merge.conflict.attempts // 0) + 1)' || true
  if [ "$kind" = "archive" ]; then
    merge_clear_conflict "$project"
    return 0
  fi
  tip="$(jq -r '.base_commit // ""' <<<"$c")"
  while IFS= read -r f; do [ -z "$f" ] || files+=("$f"); done < <(jq -r '.files[]?' <<<"$c")
  if merge_open "$project"; then
    for f in ${files[@]+"${files[@]}"}; do
      if [ -f "$project/$f" ]; then
        grep -qE '^(<<<<<<<|>>>>>>>) ' "$project/$f" 2>/dev/null && bad="$bad $f"
        git -C "$project" add -- "$f" >/dev/null 2>&1 || true
      else
        git -C "$project" add -A -- "$f" >/dev/null 2>&1 || true
      fi
    done
    [ -z "$bad" ] || { printf 'conflict markers are left in:%s' "$bad"; return 1; }
    if [ -n "$(git -C "$project" ls-files -u 2>/dev/null)" ]; then
      printf 'unmerged entries are left: %s' "$(git -C "$project" ls-files -u | awk '{print $4}' | sort -u | tr '\n' ' ')"
      return 1
    fi
    merge_git "$project" commit -q --no-edit >/dev/null 2>&1 ||
      { printf 'could not create the merge commit'; return 1; }
  else
    # The worker committed or aborted the merge itself.
    if [ -z "$tip" ] || ! git -C "$project" merge-base --is-ancestor "$tip" HEAD >/dev/null 2>&1; then
      printf 'the merge of the base branch is not in the change branch (it was aborted)'
      return 1
    fi
    for f in ${files[@]+"${files[@]}"}; do
      [ -f "$project/$f" ] || continue
      grep -qE '^(<<<<<<<|>>>>>>>) ' "$project/$f" 2>/dev/null && bad="$bad $f"
    done
    [ -z "$bad" ] || { printf 'conflict markers are left in:%s' "$bad"; return 1; }
  fi
  merge_clear_conflict "$project"
  journal_append "$project" "merge conflict of $change resolved; test gate and review run again"
  return 0
}

# lane_merge_base_before_apply <lane> <change> -- after a wait for areas the base
# usually moved: merge it into the lane before apply starts. A failure is not
# an error here; the merge before archive does it again.
lane_merge_base_before_apply() {
  local lane="$1" change="$2" base tip
  base="$(lane_field "$lane" .base_branch)"
  [ -n "$base" ] || return 0
  tip="$(git -C "$lane" rev-parse --verify -q "refs/heads/$base" || true)"
  [ -n "$tip" ] || return 0
  git -C "$lane" merge-base --is-ancestor "$tip" HEAD >/dev/null 2>&1 && return 0
  if merge_git "$lane" merge -q --no-edit -m "merge $base into boss/$(normalize_name "$change")" "refs/heads/$base" >/dev/null 2>&1; then
    journal_append "$lane" "merged $base into the branch of $change before apply starts"
  else
    merge_git "$lane" merge --abort >/dev/null 2>&1 || true
    journal_append "$lane" "could not merge $base into the branch of $change before apply; this is done again before archive"
  fi
  return 0
}

# lane_archive_and_merge <lane> <change> <branch> <base> -- same contract as
# archive_change_and_merge: prints the archived JSON, or the reason on failure.
# Codes: 1 failure, 9 stop, 20 the merged state failed the gate (test-fix loop),
# 21 a conflict for the worker. The merge slot is held until the base is updated
# (archive writes the specs). Archive and its commit happen on the change branch;
# the base is only fast-forwarded, so a kill before that leaves it unchanged and
# every step below can be run again after a restart.
lane_archive_and_merge() {
  local lane="$1" change="$2" branch="$3" base="$4" home rc=0 out active_dir archive_dir commit_sha base_tip old new cur msg
  home="$(project_home "$lane")"
  merge_slot_enter "$lane" "$lane" "$change" "$home" || return $?
  # Ignored main specs are not in Git: under the slot, take the specs as the
  # checkout has them now (an earlier lane changed them), then archive on top.
  if lane_path_ignored "$home" "openspec/specs" && [ -d "$home/openspec/specs" ]; then
    lane_copy_tree "$home/openspec/specs" "$lane/openspec/specs" >/dev/null || true
  fi
  msg="$(merge_prepare "$lane" "$change" "$branch" "$base")" || rc=$?
  if [ "$rc" -ne 0 ]; then printf '%s' "$msg"; return "$rc"; fi
  active_dir="$lane/openspec/changes/$change"
  if [ -d "$active_dir" ]; then
    command -v openspec >/dev/null 2>&1 || { printf 'openspec CLI is not available; cannot archive change %s' "$change"; return 1; }
    rc=0
    out="$(cd "$lane" && openspec archive "$change" --yes 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
      msg="$(merge_archive_failed "$lane" "$change" "$base" "$out")" && rc=0 || rc=$?
      printf '%s' "$msg"
      return "$rc"
    fi
    [ ! -d "$active_dir" ] || { printf 'openspec archive reported success but did not archive %s' "$change"; return 1; }
  fi
  merge_crash_point archive-done
  queue_set_status "$lane" "$change" "done"
  archive_dir="$(ls -d "$lane"/openspec/changes/archive/*-"$change" 2>/dev/null | head -n 1 || true)"
  commit_sha="$(git_commit_all "$lane" "chore(openspec): archive $change" "$change")" ||
    { printf 'could not commit archive changes for %s: %s' "$change" "$(git_commit_error_text "$lane")"; return 1; }
  [ -n "$commit_sha" ] || commit_sha="$(git -C "$lane" rev-parse HEAD 2>/dev/null || true)"
  merge_crash_point archive-committed
  base_tip="$(git -C "$home" rev-parse --verify -q "refs/heads/$base" || true)"
  [ -n "$base_tip" ] || { printf 'base branch %s does not exist in %s' "$base" "$home"; return 1; }
  new="$(git -C "$home" rev-parse "refs/heads/$branch")"
  if git -C "$home" merge-base --is-ancestor "$new" "$base_tip" >/dev/null 2>&1; then
    : # an earlier run already moved the base
  else
    if ! git -C "$home" merge-base --is-ancestor "$base_tip" "$branch" >/dev/null 2>&1; then
      printf 'the base branch %s moved while %s was archived (now %s); it was not updated. Retry: the base is merged and tested again' \
        "$base" "$change" "$(printf '%s' "$base_tip" | cut -c1-7)"
      return 1
    fi
    cur="$(git_current_branch "$home")"
    if [ "$cur" = "$base" ]; then
      out="$(git -C "$home" merge --ff-only "$branch" 2>&1)" || {
        printf 'the base branch %s was not updated: %s. Commit or stash your edits in %s, then resume' \
          "$base" "$(one_line "$out" | cut -c1-500)" "$home"
        return 1
      }
    else
      if lane_base_checked_out_elsewhere "$home" "$base"; then
        printf 'the base branch %s is checked out in another worktree; it was not updated' "$base"
        return 1
      fi
      old="$base_tip"
      git -C "$home" update-ref -m "boss: merge $branch" "refs/heads/$base" "$new" "$old" >/dev/null 2>&1 ||
        { printf 'the base branch %s changed while merging; it was not updated' "$base"; return 1; }
    fi
    merge_crash_point ff-done
  fi
  git -C "$home" merge-base --is-ancestor "$branch" "refs/heads/$base" >/dev/null 2>&1 ||
    { printf 'change branch %s is not merged into %s in %s' "$branch" "$base" "$home"; return 1; }
  lane_sync_back "$home" "$lane" "$change"
  jq -nc --arg change "$change" --arg branch "$branch" --arg base "$base" \
    --arg archive "${archive_dir:-}" --arg sha "$commit_sha" --arg at "$(now_iso)" \
    '{status: "archived", change: $change, branch: $branch, base_branch: $base,
      archive: (if $archive == "" then null else $archive end),
      commit: (if $sha == "" then null else $sha end), merged: true, at: $at}'
}

# --- choosing changes ---------------------------------------------------------

# lanes_running <home> -- the changes that are active: the one in the checkout
# and every lane whose change is not archived.
lanes_running() {
  local home="$1" c lane
  state_read_json "$home" | jq -r '.active_change // empty'
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    lane_done "$lane" || printf '%s\n' "$c"
  done < <(lane_names "$home")
}

# lane_can_start <home> <change> -- may a lane be created for this change? A lane
# plans first (that writes only planning files), so the areas are not known yet;
# the overlap check happens before apply starts (lane_area_gate). Held back here:
# an incomplete plan of the operator (plan_held_back), and a change whose areas
# are already known from an earlier run and overlap with a running change that
# also has known areas, unless the operator decided otherwise.
# Sets LANE_WAIT_REASON when it says no.
lane_can_start() {
  local home="$1" change="$2" other
  LANE_WAIT_REASON=""
  if plan_held_back "$home" "$change"; then
    LANE_WAIT_REASON="the plan of $change is incomplete and was not requested"
    return 1
  fi
  [ -f "$home/.boss/areas/$(normalize_name "$change").json" ] || return 0
  while IFS= read -r other; do
    [ -n "$other" ] && [ "$other" != "$change" ] || continue
    if areas_overlap_known "$home" "$change" "$other"; then
      LANE_WAIT_REASON="the areas of $change overlap with $other"
      return 1
    fi
  done < <(lanes_running "$home")
  return 0
}

# --- scheduling in the supervisor of the checkout ---------------------------

lane_supervisor_alive() {
  local lane="$1" pid at now
  supervisor_lock_held "$lane" && return 0
  [ -f "$lane/.boss/lane-launch" ] || return 1
  { IFS=' ' read -r pid at; } 2>/dev/null <"$lane/.boss/lane-launch" || return 1
  case "$pid$at" in *[!0-9]*|"") return 1 ;; esac
  now="$(now_ms)"
  [ $((now - at)) -lt 15000 ] && kill -0 "$pid" 2>/dev/null
}

# lane_supervisor_start <lane> -- one supervisor process per lane; the lock of
# the lane keeps a second one out.
lane_supervisor_start() {
  local lane="$1" log
  log="$lane/.boss/supervisor-start.log"
  (
    cd "$lane" || exit 1
    exec env -u BOSS_SUPERVISOR_STOP_BASELINE -u BOSS_SUPERVISED -u BOSS_QUEUE_RUN_ID -u BOSS_QUEUE_LAUNCH_ID \
      -u BOSS_EXPLICIT_RESUME BOSS_RUNTIME_BIN="$BOSS_RUNTIME_BIN" "$BOSS_RUNTIME_BIN" supervise --project "$lane"
  ) >>"$log" 2>&1 </dev/null 7>&- 8>&- 9>&- &
  printf '%s %s\n' "$!" "$(now_ms)" >"$lane/.boss/lane-launch"
}

# lane_waits_beyond_park <lane> -- the lane waits for an answer (a question or
# any other request) for longer than the parking time of the project rule.
lane_waits_beyond_park() {
  local lane="$1" st cfg secs created
  question_park_due "$lane" timing && return 0
  st="$(state_read_json "$lane")"
  jq -e '.pending_request != null and .pending_request.answer == null and .pending_request.kind != "worker_question"' \
    <<<"$st" >/dev/null 2>&1 || return 1
  cfg="$(config_questions_json "$lane" 2>/dev/null)" || return 1
  if [ "$(jq -r '.unanswered' <<<"$cfg")" = "deadline" ]; then
    secs=$(($(jq -r '.deadline_min' <<<"$cfg") * 60))
  else
    secs="$(chat_int_env "${BOSS_PARK_GRACE_S:-}" 120)"
  fi
  created="$(jq -r '.pending_request.created_at_ms // 0' <<<"$st")"
  case "$created" in ''|*[!0-9]*) return 1 ;; esac
  [ $(($(now_ms) - created)) -ge $((secs * 1000)) ]
}

# lane_counts_active <lane> -- a lane that waits for an answer longer than the
# parking time no longer counts against the number of active changes.
lane_counts_active() {
  local lane="$1"
  lane_done "$lane" && return 1
  lane_area_waiting "$lane" && return 1
  lane_waits_beyond_park "$lane" && return 1
  return 0
}

# lane_report_failed <home> <change> <lane> <status> -- a lane supervisor that
# ended failed or stopped is not started again by this supervisor; the chat
# session hears about it once per ending.
lane_report_failed() {
  local home="$1" change="$2" lane="$3" status="$4" stamp
  stamp="$(jq -r '.updated_at // .at // "unknown"' "$lane/.boss/supervisor.json" 2>/dev/null || printf unknown)"
  [ "$(cat "$lane/.boss/failure-reported" 2>/dev/null)" != "$stamp" ] || return 0
  printf '%s\n' "$stamp" >"$lane/.boss/failure-reported" 2>/dev/null || true
  journal_append "$home" "the supervisor of lane $change ended with status $status; it is not started again until boss start"
  chat_message_add "$home" lane_failed "$change" \
    "The supervisor of the worktree for change $change ended with status $status; the change waits." \
    "Look at $lane/.boss/supervisor-start.log and the journal, then run: boss start (it tries the change again)." \
    "" "lane-ended:$change:$stamp" || true
}

# lane_retry_failed <home> -- a new supervisor of the checkout tries lanes again
# whose supervisor ended failed or stopped, and forgets failed lane creations.
lane_retry_failed() {
  local home="$1" c lane rec
  rm -rf "$home/.boss/lane-retry" 2>/dev/null || true
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    rec="$(jq -r '.status // empty' "$lane/.boss/supervisor.json" 2>/dev/null || true)"
    case "$rec" in failed|stopped) rm -f "$lane/.boss/supervisor.json" ;; esac
  done < <(lane_names "$home")
}

# lane_start_delay_ok <home> <change> -- a failed lane creation is retried with
# a growing delay (2 s, 4 s, ... up to 5 minutes; `BOSS_LANE_RETRY_BASE_MS` sets the first delay).
lane_start_delay_ok() {
  local f count=0 next=0
  f="$1/.boss/lane-retry/$(normalize_name "$2")"
  { IFS=' ' read -r count next; } 2>/dev/null <"$f" || true
  case "$next" in ''|*[!0-9]*) return 0 ;; esac
  [ "$(now_ms)" -ge "$next" ]
}
lane_start_failed_note() {
  local f count=0 next=0 delay
  f="$1/.boss/lane-retry/$(normalize_name "$2")"
  { IFS=' ' read -r count next; } 2>/dev/null <"$f" || true
  case "$count" in ''|*[!0-9]*) count=0 ;; esac
  count=$((count + 1))
  delay=$((${BOSS_LANE_RETRY_BASE_MS:-2000} << (count > 8 ? 8 : count - 1)))
  [ "$delay" -le 300000 ] || delay=300000
  mkdir -p "$(dirname "$f")" 2>/dev/null || true
  printf '%s %s\n' "$count" "$(($(now_ms) + delay))" >"$f"
}

LANES_TICK_AT=0

# lane_needed_by_waiting <home> <change> -- a lane that waits for its areas
# depends on this change.
lane_needed_by_waiting() {
  local home="$1" change="$2" c lane
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    lane_area_waiting "$lane" || continue
    jq -e --arg d "$change" '(.depends_on // []) | index($d) != null' "$home/.boss/areas/$(normalize_name "$c").json" >/dev/null 2>&1 && return 0
  done < <(lane_names "$home")
  return 1
}

# lanes_tick <home> -- called by the supervisor of the checkout about once a
# second: keep every lane's supervisor alive, finish archived lanes and start
# lanes for the next queue entries up to the limit (read again on every call).
lanes_tick() {
  local home="$1" limit active=0 waiting_n=0 c lane cand checkout waits='{}' started=0 rec
  project_is_lane "$home" && return 0
  lanes_mode "$home" || return 0
  limit="$(parallel_max_changes "$home" 2>/dev/null || printf 1)"
  case "$limit" in ''|*[!0-9]*) limit=1 ;; esac
  checkout="$(state_read_json "$home" | jq -r '.active_change // empty')"
  [ -z "$checkout" ] || active=$((active + 1))
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    if lane_done "$lane"; then
      lane_finish "$home" "$c"
      continue
    fi
    if ! lane_held "$lane" && ! lane_supervisor_alive "$lane"; then
      rec="$(jq -r '.status // empty' "$lane/.boss/supervisor.json" 2>/dev/null || true)"
      case "$rec" in
        failed|stopped) lane_report_failed "$home" "$c" "$lane" "$rec" ;;
        *)
          if [ -d "$lane" ]; then
            lane_supervisor_start "$lane"
            journal_append "$home" "lane supervisor for $c started (pid $!)"
          fi
          ;;
      esac
    fi
    if lane_counts_active "$lane"; then
      active=$((active + 1))
    elif lane_area_waiting "$lane"; then
      waiting_n=$((waiting_n + 1))
    fi
  done < <(lane_names "$home")
  supervisor_stop_requested "$home" && return 0
  while IFS= read -r cand; do
    [ "$active" -lt "$limit" ] || break
    [ -n "$cand" ] && [ "$cand" != "$checkout" ] || continue
    lane_project_for_change "$home" "$cand" >/dev/null 2>&1 && continue
    # Planned lanes that wait for their areas do not count against the limit,
    # but no pile of them grows; a change that a waiting one depends on goes first.
    if [ "$waiting_n" -ge "$limit" ] && ! lane_needed_by_waiting "$home" "$cand"; then
      waits="$(jq -c --arg c "$cand" '.[$c] = "enough planned changes already wait for their areas"' <<<"$waits")"
      continue
    fi
    if ! lane_can_start "$home" "$cand"; then
      [ -z "$LANE_WAIT_REASON" ] || waits="$(jq -c --arg c "$cand" --arg r "$LANE_WAIT_REASON" '.[$c] = $r' <<<"$waits")"
      continue
    fi
    lane_start_delay_ok "$home" "$cand" || continue
    if ! lane_create "$home" "$cand"; then
      lane_start_failed_note "$home" "$cand"
      journal_append "$home" "no lane for $cand: $LANE_ERROR"
      chat_message_add "$home" lane_failed "$cand" "The worktree for change $cand could not be created: $LANE_ERROR" \
        "Fix the cause; Boss tries again with a growing delay." "" "lane-failed:$cand" || true
      continue
    fi
    rm -f "$home/.boss/lane-retry/$(normalize_name "$cand")" 2>/dev/null || true
    lane="$(lane_project_for_change "$home" "$cand")"
    queue_set_status "$home" "$cand" active >/dev/null 2>&1 || true
    lane_supervisor_start "$lane"
    journal_append "$home" "started lane for $cand in $lane (limit $limit)"
    active=$((active + 1))
    started=$((started + 1))
  done < <(queue_candidates_json "$home" | jq -r '.[]' 2>/dev/null)
  supervisor_state_update "$home" '.lane_waits = $w' --argjson w "$waits" 2>/dev/null || true
  return 0
}

# --- operator commands --------------------------------------------------------

# lane_find_by_id <home> <id> -- the lane that owns a request or question id.
lane_find_by_id() {
  local home="$1" id="$2" c lane
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    if state_read_json "$lane" | jq -e --arg id "$id" '
        (.pending_request.id? == $id) or any((.questions // [])[]; .id == $id)' >/dev/null 2>&1; then
      printf '%s\n' "$lane"
      return 0
    fi
  done < <(lane_names "$home")
  return 1
}

# lane_route_id <project> <id> -- the project (checkout or lane) that holds the id.
lane_route_id() {
  local project="$1" id="$2" lane
  project_is_lane "$project" && { printf '%s\n' "$project"; return 0; }
  if state_read_json "$project" | jq -e --arg id "$id" '
      (.pending_request.id? == $id) or any((.questions // [])[]; .id == $id)
      or any((.parked // [])[]; .request.id? == $id)' >/dev/null 2>&1; then
    printf '%s\n' "$project"
    return 0
  fi
  lane="$(lane_find_by_id "$project" "$id")" && { printf '%s\n' "$lane"; return 0; }
  printf '%s\n' "$project"
}

# lane_stop_all <home> -- stop every lane; each keeps its work and is held.
lane_stop_all() {
  local home="$1" c lane
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    lane_done "$lane" && continue
    printf '%s\n' "$(now_iso)" >"$(lane_hold_file "$lane")" 2>/dev/null || true
    ( cmd_stop --project "$lane" >/dev/null 2>&1 ) || true
  done < <(lane_names "$home")
}

# lanes_status_json <home> -- one object per lane for boss status.
lanes_status_json() {
  local home="$1" c lane st sup out='[]' pend q
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    st="$(state_read_json "$lane")"
    sup="$(supervisor_overview_json "$lane" 2>/dev/null || printf '{}')"
    pend="$(jq -c '.pending_request // null' <<<"$st")"
    q="$(jq -c '[(.questions // [])[] | select(.answer == null) | .id]' <<<"$st")"
    out="$(jq -c --arg c "$c" --arg wt "$lane" --argjson st "$st" --argjson sup "$sup" --argjson pend "$pend" \
      --argjson q "$q" --argjson isdone "$(lane_done "$lane" && echo true || echo false)" \
      --argjson held "$(lane_held "$lane" && echo true || echo false)" '
      . + [{change: $c, worktree: $wt, branch: ($st.branch // null), phase: ($st.phase // null),
            status: (if $isdone then "archived" elif $held then "held" else ($st.status // "starting") end),
            paused: ($st.paused // false), held: $held, done: $isdone, area_wait: ($st.area_wait // null),
            pending_request: $pend, open_questions: $q,
            supervisor: ($sup.status // null), supervisor_live: ($sup.live // false),
            waiting_for: (if $pend != null then ("request " + $pend.id)
                          elif ($q | length) > 0 then ("answer " + $q[0]) else null end)}]' <<<"$out")"
  done < <(lane_names "$home")
  printf '%s\n' "$out"
}

# lanes_leftovers <home> -- worktrees that nobody works in: archived lanes whose
# worktree stayed, lanes without a live supervisor while the supervisor of the
# checkout is not running, and worktree directories without a lane.
lanes_leftovers() {
  local home="$1" c lane root d known
  local home_sup=0
  supervisor_lock_held "$home" && home_sup=1
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    lane="$(lane_project_for_change "$home" "$c")" || continue
    [ -d "$lane" ] || continue
    if lane_done "$lane"; then
      printf '%s\t%s\tarchived, but the worktree stayed (%s)\n' "$c" "$lane" "$(lane_field "$lane" .kept)"
    elif [ "$home_sup" -eq 0 ] && ! lane_supervisor_alive "$lane" && ! run_lock_held "$lane"; then
      printf '%s\t%s\tno process works on it\n' "$c" "$lane"
    fi
  done < <(lane_names "$home")
  root="$(lanes_root_for "$home")"
  [ -d "$root" ] || return 0
  for d in "$root"/*; do
    [ -d "$d" ] || continue
    known=0
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      [ "$(canonical_path "$(lane_worktree_for "$home" "$c")")" = "$(canonical_path "$d")" ] && known=1
    done < <(lane_names "$home")
    [ "$known" -eq 1 ] || printf '%s\t%s\tworktree without a lane\n' "$(basename "$d")" "$d"
  done
}

# doctor_lane_check <project> -- list leftover worktrees; silent when there are none.
doctor_lane_check() {
  local home left
  project_is_lane "$1" && return 0
  home="$(project_home "$1")"
  left="$(lanes_leftovers "$home" 2>/dev/null | awk -F'\t' '{printf "%s%s at %s (%s)", (NR > 1 ? "; " : ""), $1, $2, $3}')"
  [ -z "$left" ] || doctor_add leftover_worktrees warn "leftover worktrees: $left. Look at them; remove one with git worktree remove <path> once nothing is lost"
}
