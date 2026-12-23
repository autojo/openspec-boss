#!/usr/bin/env bash
# ci-test-annotations.sh -- surface regression-suite failures as CI annotations.
# Usage: ci-test-annotations.sh <exit-code> <log-file>

set -u

rc="${1:-}"
log="${2:-}"

if [ -z "$rc" ] || [ -z "$log" ]; then
  printf 'usage: %s <exit-code> <log-file>\n' "${0##*/}" >&2
  exit 2
fi
[ -f "$log" ] || { printf 'error: log file not found: %s\n' "$log" >&2; exit 2; }

if [ "$rc" = "0" ]; then
  exit 0
fi

grep -E '^FAIL: ' "$log" | head -25 | while IFS= read -r line; do
  printf '::error::%s\n' "$line"
done

# The lines before the first failure carry the stderr of the command
# that produced nothing, which is what the check reports.
n="$(grep -n '^FAIL: ' "$log" | head -1 | cut -d: -f1)"
if [ -n "$n" ]; then
  start=$((n > 12 ? n - 12 : 1))
  sed -n "${start},${n}p" "$log" | while IFS= read -r ctx; do
    printf '::notice::ctx: %s\n' "$ctx"
  done
fi
