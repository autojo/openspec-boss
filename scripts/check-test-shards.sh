#!/usr/bin/env bash
# check-test-shards.sh -- verify the CI test-shard matrix covers every case.
# The union of the matrix `cases:` selections must equal `./tests/run.sh --list`.

set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORKFLOW="$ROOT/.github/workflows/ci.yml"

python3 - "$ROOT" "$WORKFLOW" <<'PY'
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
workflow = Path(sys.argv[2])
text = workflow.read_text(encoding="utf-8")

sharded = []
for match in re.finditer(r'^\s+cases:\s*"?([^"\n]+)"?\s*$', text, re.M):
    sharded.extend(match.group(1).split())

listed = subprocess.run(
    ["bash", str(root / "tests" / "run.sh"), "--list"],
    check=True,
    capture_output=True,
    text=True,
).stdout.split()

if sorted(sharded) != sorted(listed):
    missing = sorted(set(listed) - set(sharded))
    extra = sorted(set(sharded) - set(listed))
    duplicates = sorted({name for name in sharded if sharded.count(name) > 1})
    if missing:
        print("CI test shards missing cases: " + ", ".join(missing), file=sys.stderr)
    if extra:
        print("CI test shards name unknown cases: " + ", ".join(extra), file=sys.stderr)
    if duplicates:
        print("CI test shards repeat cases: " + ", ".join(duplicates), file=sys.stderr)
    sys.exit(1)

print(f"CI test shards cover all {len(listed)} cases")
PY
