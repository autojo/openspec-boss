#!/usr/bin/env bash
# shellcheck disable=SC2034  # sourced module: globals/functions are shared.
# boss-model -- list runner model metadata and check a runner.

model_list_json() {
  local project="$1" cfg="$2" name runner rkind model effort pinned billing provider vendor limit_usd limit_tokens rows="[]"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    runner="$(resolve_runner_json "$project" "$name")" || exit 1
    rkind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
    model="$(printf '%s' "$runner" | jq -r '.model // empty')"
    effort="$(printf '%s' "$runner" | jq -r '.effort // empty')"
    if [ -n "$model" ]; then pinned=true; else pinned=false; fi
    billing="$(printf '%s' "$runner" | jq -r '.billing // empty')"
    provider="$(printf '%s' "$runner" | jq -r '.provider // empty')"
    vendor="$(printf '%s' "$runner" | jq -r '.vendor // empty')"
    limit_usd="$(printf '%s' "$runner" | jq -c '.limit_usd // null')"
    limit_tokens="$(printf '%s' "$runner" | jq -c '.limit_tokens // null')"
    rows="$(printf '%s' "$rows" | jq -c \
      --arg runner "$name" --arg kind "$rkind" --arg model "$model" --arg effort "$effort" \
      --argjson pinned "$pinned" --arg provider "$provider" --arg billing "$billing" \
      --arg vendor "$vendor" \
      --argjson limit_usd "$limit_usd" --argjson limit_tokens "$limit_tokens" \
      '. + [{runner: $runner, kind: (if $kind == "" then null else $kind end),
             start: "herdr",
             model: (if $model == "" then null else $model end),
             effort: (if $effort == "" then null else $effort end),
             pinned: $pinned,
             provider: (if $provider == "" then null else $provider end),
             vendor: (if $vendor == "" then null else $vendor end),
             billing: (if $billing == "" then null else $billing end),
             limit_usd: $limit_usd, limit_tokens: $limit_tokens}]')"
  done < <(printf '%s' "$cfg" | jq -r '(.runners // {}) | keys[]')
  printf '%s' "$rows"
}

cmd_model() {
  local sub="${1:-}" project_name="" runner_name="" json_only=0 arg project cfg
  [ -n "$sub" ] && shift
  if [ "$sub" = "check" ]; then
    if [ $# -gt 0 ]; then
      case "$1" in --*) ;; *) runner_name="$1"; shift ;; esac
    fi
  fi
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    case "$arg" in
      --project) project_name="${1:-}"; shift ;;
      --json) json_only=1 ;;
      -h|--help) usage ;;
      --*) usage_error "unknown option: $arg" ;;
      *) if [ -z "$runner_name" ]; then runner_name="$arg"; else usage_error "unexpected argument: $arg"; fi ;;
    esac
  done
  [ "$sub" = "list" ] || [ "$sub" = "check" ] || usage_error "usage: boss model list|check <runner> [--project <path>] [--json]"
  project="$(resolve_project "$project_name")"
  cfg="$(config_json "$project")" || exit 1
  if [ "$sub" = "list" ]; then
    local rows
    rows="$(model_list_json "$project" "$cfg")"
    if [ "$json_only" -eq 1 ]; then
      jq -nc --arg project "$project" --argjson runners "$rows" '{project: $project, runners: $runners}'
    else
      printf 'project: %s\n' "$project"
      printf '%s' "$rows" | jq -r '.[] |
        "\(.runner) [\(.kind // "?")]: " + (if .model then .model else "unpinned" end)
        + (if .effort then " effort " + .effort else "" end)
        + (if .billing then " (" + .billing + ", " + (.provider // "?") + "/" + (.vendor // "?") + ")" else " (uncataloged)" end)
        + (if .pinned then " pinned" else "" end)'
    fi
    return 0
  fi
  [ -n "$runner_name" ] || usage_error "usage: boss model check <runner> [--project <path>] [--json]"
  local runner kind model effort pinned out
  runner="$(resolve_runner_json "$project" "$runner_name")" || exit 1
  kind="$(printf '%s' "$runner" | jq -r '.kind // empty')"
  model="$(printf '%s' "$runner" | jq -r '.model // empty')"
  effort="$(printf '%s' "$runner" | jq -r '.effort // empty')"
  pinned=false; [ -n "$model" ] && pinned=true
  out="$(jq -nc --arg runner "$runner_name" --arg kind "$kind" --arg model "$model" \
    --arg effort "$effort" --argjson pinned "$pinned" \
    --arg provider "$(printf '%s' "$runner" | jq -r '.provider // empty')" \
    --arg billing "$(printf '%s' "$runner" | jq -r '.billing // empty')" \
    --arg vendor "$(printf '%s' "$runner" | jq -r '.vendor // empty')" \
    '{runner: $runner, kind: $kind,
      model: (if $model == "" then null else $model end),
      effort: (if $effort == "" then null else $effort end),
      pinned: $pinned,
      provider: (if $provider == "" then null else $provider end),
      vendor: (if $vendor == "" then null else $vendor end),
      billing: (if $billing == "" then null else $billing end),
      status: (if $pinned then "ok" else "unpinned" end),
      message: (if $pinned then "" else "runner declares no model" end)}')"
  if [ "$json_only" -eq 1 ]; then
    printf '%s\n' "$out"
  else
    printf '%s\n' "$out" | jq -r '"runner: " + .runner + " (" + .status + ")"
      + (if .model then " model=" + .model else "" end)
      + (if .effort then " effort=" + .effort else "" end)
      + (if .provider then " provider=" + .provider else "" end)
      + (if .vendor then " vendor=" + .vendor else "" end)
      + (if .billing then " billing=" + .billing else "" end)
      + (if .message != "" then " -- " + .message else "" end)'
  fi
  [ "$pinned" = "true" ]
}
