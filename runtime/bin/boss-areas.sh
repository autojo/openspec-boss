#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-areas -- which parallel changes may run together. The plan of a change
# in a lane names the files, directories and specs it will touch; before its
# apply starts the runtime checks them against all running changes and claims
# its place in the same step. See runtime/lib/boss_areas.py and
# openspec/changes/parallel-changes-per-machine/design.md.

AREA_WAIT_REASON=""
AREA_ERROR=""

boss_areas_py() { boss_py_file boss_areas.py; }

areas_run() { python3 "$(boss_areas_py)" "$@"; }

# areas_prompt_text <change> -- what the propose prompt of a lane adds.
areas_prompt_text() {
  local change="$1"
  printf 'Several changes run in parallel in separate worktrees. After the four artifacts, write a small JSON file .boss/areas.json in the project directory (outside openspec/) with the areas that applying "%s" will probably touch:\n' "$change"
  printf '{"paths":["dir/or/file"],"specs":["capability-name"],"depends_on":["other-change"]}\n'
  printf 'paths: files or directories relative to the project (no absolute paths, no ..; a glob counts by its fixed directory part), as narrow as is honest. specs: capabilities whose spec you change. depends_on: only changes that must be archived first; leave it empty otherwise. Do not guess wide: an unknown or empty list makes the change run alone.\n'
}

# areas_ingest <project> <change> -- take .boss/areas.json of a lane into the
# home's areas/<change>.json after validation; the specs found under
# openspec/changes/<change>/specs/ are always added. Returns 0 when the areas
# of the change are known afterwards.
areas_ingest() {
  local project="$1" change="$2" home out src
  home="$(project_home "$project")"
  src="$project/.boss/areas.json"
  [ -f "$src" ] || return 1
  out="$(areas_run ingest --home "$home" --change "$change" --project "$project" --src "$src" 2>/dev/null)" || {
    AREA_ERROR="$(jq -r '.error // "invalid"' <<<"$out" 2>/dev/null || printf invalid)"
    return 1
  }
  return 0
}

areas_release() { areas_run release --home "$1" --change "$2" >/dev/null 2>&1 || true; }

# areas_overlap_known <home> <a> <b> -- 0 only when both areas are known and overlap.
areas_overlap_known() {
  local rc=0
  areas_run overlap --home "$1" --a "$2" --b "$3" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ]
}

areas_archived_json() {
  local home="$1" d n
  {
    queue_list_json "$home" | jq -r '.[] | select(.status == "done") | .change'
    for d in "$home"/openspec/changes/archive/*; do
      [ -d "$d" ] || continue
      n="$(basename "$d")"
      printf '%s\n' "$n" | sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}-//'
    done
  } | jq -R . | jq -sc 'unique'
}

# lane_area_gate <lane> <change> -- before apply starts: check the change
# against all running changes in apply or later and claim, in one step under a
# lock of the home. 0 claimed, 1 waits (AREA_WAIT_REASON), 2 operator decision
# needed (AREA_ERROR: unknown or cyclic dependency).
lane_area_gate() {
  local project="$1" change="$2" home out order live known archived checkout phase status
  AREA_WAIT_REASON=""
  AREA_ERROR=""
  home="$(project_home "$project")"
  areas_ingest "$project" "$change" >/dev/null 2>&1 || true
  order="$(queue_list_json "$home" | jq -c '[.[] | select(.status != "done") | .change]')"
  known="$(queue_list_json "$home" | jq -c '[.[].change]')"
  live="$(lanes_running "$home" | jq -R . | jq -sc 'map(select(. != ""))')"
  archived="$(areas_archived_json "$home")"
  checkout="$(state_read_json "$home" | jq -r '.active_change // empty')"
  phase="$(state_read_json "$home" | jq -r '.phase // empty')"
  case "$phase" in apply|test|commit|review|archive) ;; *) checkout="" ;; esac
  out="$(areas_run claim --home "$home" --change "$change" --order "$order" --live "$live" --known "$known" \
    --archived "$archived" ${checkout:+--checkout "$checkout"} 2>/dev/null)" || { AREA_ERROR="the area check failed"; return 2; }
  status="$(jq -r '.status' <<<"$out")"
  case "$status" in
    claimed) return 0 ;;
    wait) AREA_WAIT_REASON="$(jq -r '.reason' <<<"$out")"; return 1 ;;
    *) AREA_ERROR="$(jq -r '.reason' <<<"$out")"; return 2 ;;
  esac
}

# lane_area_waiting <lane> -- the lane waits for its areas (it holds no worker slot
# and does not count against the number of active changes).
lane_area_waiting() {
  [ "$(jq -r '.status // empty' "$1/.boss/state.json" 2>/dev/null)" = "waiting_area" ]
}

# --- boss areas -----------------------------------------------------------------

areas_usage() {
  usage_error "usage: boss areas <change> [--path <p>]... [--spec <s>]... [--depends-on <c>]... [--with <other> --reason <text>] [--json] [--project <path>]"
}

cmd_areas() {
  local project_name="" json_only=0 change="" other="" reason="" arg project home out
  local -a set_args=()
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; [ $# -gt 0 ] && shift ;;
      --json) json_only=1 ;;
      --path|--spec|--depends-on)
        [ $# -gt 0 ] && [ -n "$1" ] || usage_error "$arg needs a value"
        set_args+=("$arg" "$1"); shift
        ;;
      --with) other="${1:-}"; [ $# -gt 0 ] && shift ;;
      --reason) reason="${1:-}"; [ $# -gt 0 ] && shift ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) [ -z "$change" ] || usage_error "unexpected argument: $arg"; change="$arg" ;;
    esac
  done
  [ -n "$change" ] || areas_usage
  if [ -n "$other" ] && [ -z "$reason" ]; then usage_error "--with needs --reason <text>: the decision is recorded with its reason"; fi
  if [ -n "$reason" ] && [ -z "$other" ]; then usage_error "--reason belongs to --with <other>"; fi
  project="$(resolve_project "$project_name")"
  home="$(project_home "$project")"
  change="$(normalize_name "$change")"
  other="$(normalize_name "$other")"
  if [ "${#set_args[@]}" -gt 0 ]; then
    out="$(areas_run set --home "$home" --change "$change" ${set_args[@]+"${set_args[@]}"})" ||
      die_json "areas_invalid" "$(jq -r '.error // "invalid areas"' <<<"$out")"
    journal_append "$home" "areas of $change set by the operator: $(jq -r '.areas | "paths \(.paths | join(",")); specs \(.specs | join(",")); depends on \(.depends_on | join(","))"' <<<"$out")"
  fi
  if [ -n "$other" ]; then
    out="$(areas_run together --home "$home" --a "$change" --b "$other" --reason "$reason")" ||
      die_json "areas_invalid" "$(jq -r '.error // "invalid decision"' <<<"$out")"
    journal_append "$home" "operator decision: $change and $other may run together although their areas overlap ($reason)"
  fi
  out="$(areas_run show --home "$home" --change "$change")"
  if [ "$json_only" -eq 1 ]; then printf '%s\n' "$out"; return 0; fi
  jq -r '
    "Areas of \(.change): " + (if .known then "known (\(.areas.source // "plan"))" else "unknown (counts as overlapping)" end),
    (if .areas != null then
      "  paths: \((.areas.paths // []) | join(", "))",
      "  specs: \((.areas.specs // []) | join(", "))",
      "  depends on: \((.areas.depends_on // []) | join(", "))"
     else empty end),
    (.together[]? | "  runs together with \(if .a == $c then .b else .a end) by decision of the operator (\(.at)): \(.reason)")' --arg c "$change" <<<"$out"
}
