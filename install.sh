#!/usr/bin/env bash
set -euo pipefail

src="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
boss_skill_src="$src/boss"
runtime_src="$src/runtime/bin"
runtime_lib_src="$src/runtime/lib"
opencode_src="$src/commands/opencode"
opencode_agents_src="$src/config/opencode/agents"
claude_src="$src/commands/claude/boss"

opencode_dir="$HOME/.config/opencode"
claude_dir="$HOME/.claude"
bin_dir="$HOME/.local/bin"

boss_skill_dirs=(
  "$opencode_dir/skills/boss"
  "$claude_dir/skills/boss"
  "$HOME/.agents/skills/boss"
)
old_vision_skill_dirs=(
  "$opencode_dir/skills/vision"
  "$claude_dir/skills/vision"
)
boss_skill_marker=".boss-managed"
runtime_files=(boss boss-lib.sh
  boss-apply.sh boss-status.sh boss-review.sh boss-run.sh boss-doctor.sh
  boss-model.sh boss-test.sh boss-request.sh boss-supervisor.sh boss-chat.sh boss-escalation.sh boss-machine.sh boss-lanes.sh boss-areas.sh)
runtime_lib_files=(boss_model.py boss_state.py boss_quota.py boss_process.py boss_turn.py boss_escalation.py boss_slots.py boss_areas.py)
opencode_commands_dir="$opencode_dir/commands"
opencode_agents_dir="$opencode_dir/agents"
claude_commands_dir="$claude_dir/commands/boss"

force_boss_skill=0
uninstall=0

info() { printf 'install: %s\n' "$*"; }
warn() { printf 'install: warning: %s\n' "$*" >&2; }
fail() { printf 'install: error: %s\n' "$*" >&2; }

usage() {
  cat <<'EOF'
Usage: ./install.sh [--force-boss-skill] [--help | --uninstall]

Installs the single boss skill, the boss native-worker runtime and the
generated command wrappers as regular files. Nothing is installed as a
symbolic link. Project configuration stays project-local: no global
~/.config/openspec-boss/boss.toml is created or read; create a project file
with 'boss init' inside the project.

  --force-boss-skill  Replace a foreign boss skill directory that this
                      installer does not own.
  --help              Show this help and exit.
  --uninstall         Remove the installed skill, runtime binaries and command
                      wrappers. Project files and the legacy config/state
                      directories are kept.

The installer requires bash, jq, python3 >= 3.11, openspec and herdr.
EOF
}

copy_file() {
  local file="$1" dest="$2" mode="$3" tmp
  mkdir -p -- "$(dirname -- "$dest")"
  tmp="$(mktemp "${dest}.XXXXXX")" || { fail "cannot create temp file for $dest"; return 1; }
  if install -m "$mode" -- "$file" "$tmp"; then
    if mv -f -- "$tmp" "$dest"; then
      return 0
    fi
  fi
  rm -f -- "$tmp"
  fail "cannot install $file to $dest"
  return 1
}

check_prereqs() {
  local missing=() cmd
  for cmd in bash jq python3 openspec herdr; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$cmd")
    fi
  done
  if command -v python3 >/dev/null 2>&1; then
    if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
      missing+=("python3 >= 3.11 (tomllib)")
    fi
  fi
  if [ "${#missing[@]}" -gt 0 ]; then
    local joined
    joined="$(printf '%s, ' "${missing[@]}")"
    fail "missing prerequisites: ${joined%, }"
    return 1
  fi
}

install_integrations() {
  local tool status
  for tool in opencode claude codex; do
    if ! herdr integration install "$tool"; then
      fail "cannot install the Herdr integration for $tool"
      return 1
    fi
    if [ "$tool" = "opencode" ]; then
      status="$(herdr integration status 2>/dev/null || true)"
      if ! printf '%s\n' "$status" | grep -q '^opencode: current'; then
        fail "the Herdr opencode integration is not current; update Herdr to a version with opencode integration v13 or newer and run ./install.sh again"
        return 1
      fi
    fi
    if [ "$tool" = "codex" ]; then
      status="$(herdr integration status 2>/dev/null || true)"
      if ! printf '%s\n' "$status" | grep -q '^codex: current'; then
        fail "the Herdr codex integration is not current; update Herdr to a version with the codex integration, run 'herdr integration install codex' and ./install.sh again"
        return 1
      fi
    fi
    info "Herdr integration ready for $tool"
  done
}

install_skill() {
  local src="$1" dir="$2" file rel
  [ -d "$src" ] || { fail "missing directory $src"; return 1; }
  [ -f "$src/SKILL.md" ] || { fail "missing $src/SKILL.md"; return 1; }
  rm -rf -- "$dir"
  mkdir -p -- "$dir"
  while IFS= read -r -d '' file; do
    rel="${file#"$src"/}"
    copy_file "$file" "$dir/$rel" 0644
  done < <(find "$src" -type f -print0)
  info "installed $dir"
}

remove_old_vision_skills() {
  local dir
  for dir in "${old_vision_skill_dirs[@]}"; do
    if [ -d "$dir" ]; then
      if [ -f "$dir/.vision-managed" ]; then
        rm -rf -- "$dir"
        info "removed retired vision skill $dir"
      else
        warn "left foreign directory in place: $dir (the vision skill is retired; remove it manually if unused)"
      fi
    fi
  done
}

install_boss_skill() {
  local dir
  [ -d "$boss_skill_src" ] || { fail "missing directory $boss_skill_src"; return 1; }
  [ -f "$boss_skill_src/SKILL.md" ] || { fail "missing $boss_skill_src/SKILL.md"; return 1; }
  for dir in "${boss_skill_dirs[@]}"; do
    if [ -L "$dir" ]; then
      rm -f -- "$dir"
      info "removed old boss skill symlink $dir"
    elif [ -e "$dir" ] && [ ! -d "$dir" ]; then
      if [ "$force_boss_skill" -eq 1 ]; then
        rm -f -- "$dir"
      else
        warn "left foreign boss skill file in place: $dir (use --force-boss-skill to replace it)"
        continue
      fi
    elif [ -d "$dir" ] && [ ! -f "$dir/$boss_skill_marker" ] && [ ! -f "$dir/.vision-managed" ]; then
      if [ "$force_boss_skill" -eq 1 ]; then
        rm -rf -- "$dir"
      else
        warn "left foreign boss skill directory in place: $dir (use --force-boss-skill to replace it)"
        continue
      fi
    fi
    install_skill "$boss_skill_src" "$dir" || return 1
    printf 'managed by the boss installer; safe to replace\n' >"$dir/$boss_skill_marker"
  done
}

install_runtime() {
  local name commit origin_prev=""
  mkdir -p -- "$bin_dir"
  if [ -f "$bin_dir/boss" ] && [ -f "$bin_dir/.boss-runtime-origin" ]; then
    origin_prev="$(cat "$bin_dir/.boss-runtime-origin" 2>/dev/null || true)"
  elif [ -f "$bin_dir/boss" ]; then
    origin_prev="an installer that left no origin marker"
  fi
  if [ -n "$origin_prev" ] && [ "$origin_prev" != "vision-skill" ]; then
    warn "replacing the boss runtime in $bin_dir (previous origin: $origin_prev)"
  fi
  for name in "${runtime_files[@]}"; do
    [ -f "$runtime_src/$name" ] || { fail "missing $runtime_src/$name"; return 1; }
    copy_file "$runtime_src/$name" "$bin_dir/$name" 0755
  done
  # Python helpers live next to the installed boss scripts so boss_py_file
  # finds them without the checkout.
  for name in "${runtime_lib_files[@]}"; do
    [ -f "$runtime_lib_src/$name" ] || { fail "missing $runtime_lib_src/$name"; return 1; }
    copy_file "$runtime_lib_src/$name" "$bin_dir/$name" 0644
  done
  # Remove runtime files from earlier installations that no longer exist.
  for name in boss-acp boss-agent.sh boss-mission.sh boss-jobs.sh boss-waiter boss_acp.py; do
    rm -f -- "$bin_dir/$name"
  done
  commit="$(git -C "$src" rev-parse --short HEAD 2>/dev/null || true)"
  if [ -n "$commit" ] && [ -n "$(git -C "$src" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    commit="$commit-dirty"
  fi
  printf '%s\n' "${commit:-unknown}" >"$bin_dir/.boss-runtime-commit"
  printf '%s\n' "vision-skill" >"$bin_dir/.boss-runtime-origin"
  info "installed the boss runtime into $bin_dir${commit:+ (commit $commit)}"
}

install_wrappers() {
  local file name
  mkdir -p -- "$opencode_commands_dir"
  # Remove wrappers for commands that no longer exist in commands.tsv.
  for file in "$opencode_commands_dir"/boss-*.md; do
    [ -e "$file" ] || continue
    name="$(basename -- "$file" .md)"; name="${name#boss-}"
    cut -f1 "$src/commands/commands.tsv" | grep -qx -- "$name" || rm -f -- "$file"
  done
  for file in "$opencode_src"/boss-*.md; do
    [ -e "$file" ] || continue
    copy_file "$file" "$opencode_commands_dir/$(basename -- "$file")" 0644
  done
  if [ -L "$claude_commands_dir" ]; then
    rm -f -- "$claude_commands_dir"
  fi
  mkdir -p -- "$claude_commands_dir"
  for file in "$claude_commands_dir"/*.md; do
    [ -e "$file" ] || continue
    name="$(basename -- "$file" .md)"
    cut -f1 "$src/commands/commands.tsv" | grep -qx -- "$name" || rm -f -- "$file"
  done
  for file in "$claude_src"/*.md; do
    [ -e "$file" ] || continue
    copy_file "$file" "$claude_commands_dir/$(basename -- "$file")" 0644
  done
  info "installed the boss command wrappers"
}

install_agents() {
  local file
  mkdir -p -- "$opencode_agents_dir"
  for file in "$opencode_agents_src"/boss-*.md; do
    [ -e "$file" ] || continue
    copy_file "$file" "$opencode_agents_dir/$(basename -- "$file")" 0644
  done
  info "installed the boss OpenCode agents"
}

verify_install() {
  local bad=0 dir name file target
  for dir in "${boss_skill_dirs[@]}"; do
    target="$dir/SKILL.md"
    if [ ! -f "$target" ] || [ -L "$target" ]; then
      fail "verification failed: $target is not a regular file"
      bad=1
    fi
  done
  for name in "${runtime_files[@]}"; do
    target="$bin_dir/$name"
    if [ ! -f "$target" ] || [ -L "$target" ] || { [ "$name" = boss ] && [ ! -x "$target" ]; }; then
      fail "verification failed: $target is not a regular executable file"
      bad=1
    fi
  done
  for name in "${runtime_lib_files[@]}"; do
    target="$bin_dir/$name"
    if [ ! -f "$target" ] || [ -L "$target" ]; then
      fail "verification failed: $target is not a regular file"
      bad=1
    fi
  done
  for file in "$opencode_src"/boss-*.md; do
    [ -e "$file" ] || continue
    target="$opencode_commands_dir/$(basename -- "$file")"
    if [ ! -f "$target" ] || [ -L "$target" ]; then
      fail "verification failed: $target is not a regular file"
      bad=1
    fi
  done
  for file in "$claude_src"/*.md; do
    [ -e "$file" ] || continue
    target="$claude_commands_dir/$(basename -- "$file")"
    if [ ! -f "$target" ] || [ -L "$target" ]; then
      fail "verification failed: $target is not a regular file"
      bad=1
    fi
  done
  for file in "$opencode_agents_src"/boss-*.md; do
    [ -e "$file" ] || continue
    target="$opencode_agents_dir/$(basename -- "$file")"
    if [ ! -f "$target" ] || [ -L "$target" ]; then
      fail "verification failed: $target is not a regular file"
      bad=1
    fi
  done
  [ "$bad" -eq 0 ]
}

install_all() {
  check_prereqs
  mkdir -p -- "$opencode_dir" "$claude_dir"
  install_integrations
  remove_old_vision_skills
  install_boss_skill
  install_agents
  install_runtime
  install_wrappers
  verify_install
  info "done; project config is <project>/boss.toml (create it with 'boss init'); no global boss.toml is created or read"
}

remove_wrappers() {
  local file target
  for file in "$opencode_src"/boss-*.md; do
    [ -e "$file" ] || continue
    target="$opencode_commands_dir/$(basename -- "$file")"
    rm -f -- "$target"
  done
  if [ -L "$claude_commands_dir" ]; then
    rm -f -- "$claude_commands_dir"
  elif [ -d "$claude_commands_dir" ]; then
    for file in "$claude_src"/*.md; do
      [ -e "$file" ] || continue
      rm -f -- "$claude_commands_dir/$(basename -- "$file")"
    done
    rmdir --ignore-fail-on-non-empty -- "$claude_commands_dir" 2>/dev/null || true
  fi
  info "removed the boss command wrappers"
}

uninstall_all() {
  local dir name
  for dir in "${boss_skill_dirs[@]}"; do
    if [ -L "$dir" ]; then
      warn "left boss skill symlink in place: $dir (not installed by this installer)"
    elif [ -d "$dir" ]; then
      if [ -f "$dir/$boss_skill_marker" ] || [ -f "$dir/.vision-managed" ]; then
        rm -rf -- "$dir"
        info "removed $dir"
      else
        warn "left foreign boss skill directory in place: $dir"
      fi
    elif [ -e "$dir" ]; then
      warn "left foreign boss skill file in place: $dir"
    fi
  done
  for name in "${runtime_files[@]}"; do
    rm -f -- "$bin_dir/$name"
  done
  for name in "${runtime_lib_files[@]}"; do
    rm -f -- "$bin_dir/$name"
  done
  rm -f -- "$bin_dir/.boss-runtime-commit" "$bin_dir/.boss-runtime-origin"
  info "removed the boss runtime from $bin_dir"
  if [ -d "$opencode_agents_dir" ]; then
    rm -f -- "$opencode_agents_dir"/boss-*.md
    info "removed the boss OpenCode agents"
  fi
  remove_wrappers
  info "kept project files, legacy config and state"
}

parse_args() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --force-boss-skill) force_boss_skill=1 ;;
      --uninstall) uninstall=1 ;;
      --help|-h) usage; exit 0 ;;
      *)
        fail "unknown argument: $arg"
        usage >&2
        exit 2
        ;;
    esac
  done
}

parse_args "$@"
if [ "$uninstall" -eq 1 ]; then
  uninstall_all
else
  install_all
fi
