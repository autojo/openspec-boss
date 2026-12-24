#!/usr/bin/env python3
"""boss_state -- project queue and goal helpers for the boss runtime.

The durable operator inputs live in the project:
  openspec/queue.md  visible ordered change queue
  openspec/goal.md   optional short goal

The messages for the bound chat session live in .boss/inbox.jsonl, one JSON
object per line, guarded by an OS lock on .boss/inbox.lock.

This helper reads and edits those files without touching any global
configuration or another project's files.
"""

from __future__ import annotations

import fcntl
import json
import os
import re
import sys
import time


QUEUE_HEADER = "# Change queue\n\n"
ROLE_KEYS = ("plan", "apply", "review")
# "parked" marks a change that waits for an answer; it is never picked as next.
VALID_STATUSES = ("pending", "active", "done", "parked")
MESSAGE_KINDS = (
    "worker_question",
    "decision_needed",
    "standstill",
    "long_turn",
    "no_effect",
    "change_finished",
    "run_failed",
    "queue_empty",
)
INBOX_KEEP_HANDLED = 200

# A trailing bracketed role block, either at end of line or immediately before
# the closing pipe of a Markdown table row. Only a block whose contents parse
# completely as supported role=runner pairs counts as an override; anything
# else stays ordinary description text.
TRAILING_ROLE_BLOCK_RE = re.compile(
    r"(?:^|[ \t]+)\[([^\[\]]*)\][ \t]*(?=\|[ \t]*\Z|\Z)"
)
STATUS_WORD_RE = re.compile(
    r"(?i)(?<![A-Za-z0-9_-])"
    r"(pending|parked|in[- ]progress|running|started|active|archived|completed|complete|done)"
    r"(?![A-Za-z0-9_-])"
)


def queue_path(project: str) -> str:
    return os.path.join(project, "openspec", "queue.md")


def goal_path(project: str) -> str:
    return os.path.join(project, "openspec", "goal.md")


def clean_name(raw: str) -> str:
    value = raw.strip()
    value = value.strip("`*_ ")
    value = value.strip()
    if not value:
        return ""
    # Stop at the first whitespace or common separator.
    value = re.split(r"[\s|—–:(\[]", value, maxsplit=1)[0]
    value = value.strip("`*_.,;")
    return value


def parse_role_block(content: str) -> dict | None:
    tokens = content.strip().split()
    if not tokens:
        return None
    runners: dict[str, str] = {}
    for token in tokens:
        if "=" not in token:
            return None
        key, value = token.split("=", 1)
        if key not in ROLE_KEYS or not value or key in runners:
            return None
        runners[key] = value
    return runners or None


def extract_trailing_runners(line: str) -> tuple[str, dict[str, str] | None]:
    match = TRAILING_ROLE_BLOCK_RE.search(line)
    if not match:
        return line, None
    runners = parse_role_block(match.group(1))
    if not runners:
        return line, None
    return line[:match.start()] + line[match.end():], runners


def role_suffix(runners: dict[str, str] | None) -> str:
    if not runners:
        return ""
    parts = [f"{role}={runners[role]}" for role in ROLE_KEYS if runners.get(role)]
    return f" [{' '.join(parts)}]" if parts else ""


def status_from_text(text: str) -> str | None:
    match = STATUS_WORD_RE.search(text)
    if not match:
        return None
    word = match.group(1).lower()
    if word in ("done", "archived", "completed", "complete"):
        return "done"
    if word in ("active", "in-progress", "in progress", "running", "started"):
        return "active"
    if word == "parked":
        return "parked"
    return "pending"


def parse_line(line: str) -> dict | None:
    parse_text, runners = extract_trailing_runners(line)
    stripped = parse_text.strip()
    if not stripped or stripped.startswith("#"):
        return None
    status = None
    name = ""
    if stripped.startswith("|"):
        cells = [c.strip() for c in stripped.strip("|").split("|")]
        if len(cells) < 1:
            return None
        if all(set(c) <= set("-: ") for c in cells if c):
            return None
        first = cells[0].lower()
        if first in ("change", "name", "item"):
            return None
        name = clean_name(cells[0])
        if len(cells) > 1:
            state = cells[1].strip().lower()
            if state in ("x", "✓"):
                status = "done"
            else:
                status = status_from_text(cells[1])
        if not name:
            return None
        item = {"change": name, "status": status or "pending", "raw": line}
        if runners:
            item["runners"] = runners
        return item
    m = re.match(r"^\s*(?:[-*+]|\d+\.)\s+(.*)$", stripped)
    if not m:
        return None
    body = m.group(1).strip()
    if body.startswith("[") and "]" in body:
        box = body[1:body.index("]")].strip().lower()
        body = body[body.index("]") + 1:].strip()
        if box in ("x", "✓"):
            status = "done"
    if not body:
        return None
    name = clean_name(body)
    if not name or name.startswith("<!--"):
        return None
    rest = body[len(name):]
    if status != "done":
        status = status_from_text(rest) or "pending"
    item = {"change": name, "status": status, "raw": line}
    if runners:
        item["runners"] = runners
    return item


def replace_status_word(text: str, new_status: str) -> str | None:
    match = STATUS_WORD_RE.search(text)
    if not match:
        return None
    return text[:match.start()] + new_status + text[match.end():]


def parse_role_args(args: list[str]) -> tuple[dict[str, str], set[str]]:
    updates: dict[str, str] = {}
    cleared: set[str] = set()
    for arg in args:
        if "=" not in arg:
            continue
        role, value = arg.split("=", 1)
        if role not in ROLE_KEYS or not value:
            continue
        if value.lower() == "none":
            cleared.add(role)
            updates.pop(role, None)
        else:
            updates[role] = value
            cleared.discard(role)
    return updates, cleared


def rewrite_table_line(
    line: str,
    change: str,
    status: str,
    status_explicit: bool,
    runners: dict[str, str],
) -> str:
    base, _ = extract_trailing_runners(line)
    stripped = base.strip()
    has_lead = stripped.startswith("|")
    has_trail = stripped.endswith("|")
    inner = stripped[1:] if has_lead else stripped
    if has_trail:
        inner = inner[:-1]
    cells = inner.split("|")
    while len(cells) > 2 and cells[-1].strip() == "":
        cells.pop()
    if len(cells) >= 2:
        cell = cells[1]
        content = cell.strip()
        if status_explicit:
            replaced = replace_status_word(content, status)
            content = replaced if replaced is not None else f"{status} {content}".strip()
        if runners:
            content = content.rstrip() + role_suffix(runners)
        cells[1] = f" {content} "
    elif status_explicit or runners:
        name_cell = cells[0].strip() if cells else change
        content = status
        if runners:
            content = content.rstrip() + role_suffix(runners)
        cells = [f" {name_cell} ", f" {content} "]
    elif cells:
        cells = [f" {cells[0].strip()} "]
    out = ("|" if has_lead else "") + "|".join(cells)
    if has_trail:
        out += "|"
    return out


def rewrite_list_line(
    line: str,
    change: str,
    status: str,
    status_explicit: bool,
    runners: dict[str, str],
) -> str:
    base, _ = extract_trailing_runners(line)
    base = base.rstrip()
    match = re.match(r"^(\s*(?:[-*+]|\d+\.)\s+)\[([^\]]*)\](.*)$", base)
    prefix = ""
    box: str | None = None
    body = ""
    if match and match.group(2).strip().lower() in ("", "x", "✓"):
        prefix = match.group(1)
        box = match.group(2)
        body = match.group(3).strip()
    else:
        match = re.match(r"^(\s*(?:[-*+]|\d+\.)\s+)(.*)$", base)
        if not match:
            box = "x" if status == "done" else " "
            return f"- [{box}] {change} — {status}{role_suffix(runners)}"
        prefix = match.group(1)
        body = match.group(2).strip()
    idx = body.find(change)
    if idx < 0:
        head = change
        tail = body
        if body:
            tail = f" — {body}"
    else:
        head = body[:idx + len(change)]
        tail = body[idx + len(change):]
    if status_explicit:
        if tail.strip():
            replaced = replace_status_word(tail, status)
            if replaced is not None:
                tail = replaced
            else:
                sep = re.match(r"^(\s*[—–:-]\s*)(.*)$", tail)
                if sep:
                    rest = sep.group(2).strip()
                    tail = sep.group(1) + status + (f" {rest}" if rest else "")
                else:
                    tail = f" — {status} {tail.strip()}".rstrip()
        else:
            tail = f" — {status}"
        box = "x" if status == "done" else " "
    if box is None:
        out = prefix.rstrip() + " " + head + tail
    else:
        out = prefix + "[" + box + "]" + " " + head + tail
    return out.rstrip() + role_suffix(runners)


def rewrite_queue_line(
    line: str,
    change: str,
    status: str,
    status_explicit: bool,
    runners: dict[str, str],
) -> str:
    if line.strip().startswith("|"):
        return rewrite_table_line(line, change, status, status_explicit, runners)
    return rewrite_list_line(line, change, status, status_explicit, runners)


def read_lines(path: str) -> list[str]:
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().splitlines()
    except OSError:
        return []


def queue_items(project: str) -> list[dict]:
    items: list[dict] = []
    seen: set[str] = set()
    for line in read_lines(queue_path(project)):
        item = parse_line(line)
        if not item:
            continue
        if item["change"] in seen:
            continue
        seen.add(item["change"])
        items.append(item)
    return items


def write_lines(path: str, lines: list[str]) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        text = "\n".join(lines)
        if text:
            text += "\n"
        handle.write(text)
    os.replace(tmp, path)


def cmd_queue_list(project: str) -> int:
    json.dump(queue_items(project), sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


def cmd_queue_next(project: str) -> int:
    items = queue_items(project)
    for status in ("active", "pending"):
        for item in items:
            if item["status"] == status:
                print(item["change"])
                return 0
    return 0


def ensure_queue_header(lines: list[str]) -> list[str]:
    if not lines:
        return ["# Change queue", ""]
    return lines


def invalid_status(status: str) -> int:
    sys.stderr.write(
        f"boss_state.py: invalid status '{status}'; use pending, active, parked or done\n"
    )
    return 2


def cmd_queue_add(
    project: str,
    change: str,
    status: str = "pending",
    updates: dict[str, str] | None = None,
    cleared: set[str] | None = None,
) -> int:
    if status not in VALID_STATUSES:
        return invalid_status(status)
    path = queue_path(project)
    lines = ensure_queue_header(read_lines(path))
    items = {item["change"]: item for item in queue_items(project)}
    runners = {k: v for k, v in (updates or {}).items() if k not in (cleared or set())}
    if change in items:
        result = {"change": change, "status": items[change]["status"], "added": False}
        if items[change].get("runners"):
            result["runners"] = items[change]["runners"]
        print(json.dumps(result))
        return 0
    if status == "done":
        entry = f"- [x] {change} — done"
    elif status == "active":
        entry = f"- [ ] {change} — active"
    else:
        status = "pending"
        entry = f"- [ ] {change} — pending"
    entry += role_suffix(runners)
    while lines and lines[-1].strip() == "":
        lines.pop()
    lines.append(entry)
    write_lines(path, lines)
    result = {"change": change, "status": status, "added": True}
    if runners:
        result["runners"] = runners
    print(json.dumps(result))
    return 0


def cmd_queue_set(
    project: str,
    change: str,
    status: str = "-",
    updates: dict[str, str] | None = None,
    cleared: set[str] | None = None,
) -> int:
    if status not in ("-", "") and status not in VALID_STATUSES:
        return invalid_status(status)
    path = queue_path(project)
    lines = ensure_queue_header(read_lines(path))
    status_explicit = bool(status) and status != "-"
    changed = False
    final_status = status if status_explicit else "pending"
    final_runners: dict[str, str] = dict(updates or {})
    for idx, line in enumerate(lines):
        item = parse_line(line)
        if item and item["change"] == change:
            runners = dict(item.get("runners") or {})
            for role, value in (updates or {}).items():
                if value.lower() == "none":
                    runners.pop(role, None)
                else:
                    runners[role] = value
            for role in cleared or set():
                if role not in (updates or {}):
                    runners.pop(role, None)
            final_status = status if status_explicit else item["status"]
            final_runners = runners
            lines[idx] = rewrite_queue_line(
                line, change, final_status, status_explicit, runners
            )
            changed = True
            break
    if not changed:
        runners = dict(updates or {})
        for role, value in (updates or {}).items():
            if value.lower() == "none":
                runners.pop(role, None)
        for role in cleared or set():
            if role not in (updates or {}):
                runners.pop(role, None)
        final_status = status if status_explicit else "pending"
        final_runners = runners
        box = "x" if final_status == "done" else " "
        state = final_status if final_status in ("done", "active", "parked") else "pending"
        lines.append(f"- [{box}] {change} — {state}{role_suffix(runners)}")
    write_lines(path, lines)
    result = {"change": change, "status": final_status, "updated": True}
    if final_runners:
        result["runners"] = final_runners
    print(json.dumps(result))
    return 0


def cmd_queue_remove(project: str, change: str) -> int:
    path = queue_path(project)
    lines = ensure_queue_header(read_lines(path))
    kept = []
    removed = False
    for line in lines:
        item = parse_line(line)
        if item and item["change"] == change:
            removed = True
            continue
        kept.append(line)
    write_lines(path, kept)
    print(json.dumps({"change": change, "removed": removed}))
    return 0


def goal_text(project: str) -> str:
    lines = read_lines(goal_path(project))
    body: list[str] = []
    headings: list[str] = []
    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("<!--"):
            continue
        if stripped.startswith("#"):
            heading = stripped.lstrip("#").strip()
            if heading:
                headings.append(heading)
            continue
        body.append(stripped)
    return "\n".join(body if body else headings).strip()


def slugify(text: str) -> str:
    value = text.lower()
    value = re.sub(r"[^a-z0-9]+", "-", value)
    value = re.sub(r"-+", "-", value).strip("-")
    if len(value) > 48:
        value = value[:48].rstrip("-")
    return value


def derived_change(project: str) -> str:
    goal = goal_text(project)
    if not goal:
        return ""
    first = goal.splitlines()[0]
    # Prefer the first sentence/phrase, bounded.
    first = re.split(r"[.!?]", first, maxsplit=1)[0]
    slug = slugify(first)
    if not slug:
        slug = slugify(goal)
    if not slug:
        return ""
    existing = {item["change"] for item in queue_items(project)}
    changes_dir = os.path.join(project, "openspec", "changes")
    archive_dir = os.path.join(changes_dir, "archive")
    try:
        existing.update(os.listdir(changes_dir))
    except OSError:
        pass
    try:
        for name in os.listdir(archive_dir):
            existing.add(name)
            # Strip a leading YYYY-MM-DD- archive prefix when comparing.
            existing.add(re.sub(r"^\d{4}-\d{2}-\d{2}-", "", name))
    except OSError:
        pass
    # A goal produces one concrete derived change per distinct spelling. Once
    # that change exists (queued, active or archived), the goal is exhausted
    # until the operator writes a new goal or an exploration adds a new queue
    # item; never synthesise endless numbered duplicate slugs.
    for name in existing:
        if name == slug or re.match(re.escape(slug) + r"-[0-9]+$", name):
            return ""
    return slug


def cmd_goal_get(project: str) -> int:
    print(goal_text(project))
    return 0


def cmd_goal_derive(project: str) -> int:
    print(derived_change(project))
    return 0


class InboxLock:
    """Exclusive lock around one read-modify-write of the message store."""

    def __init__(self, project: str) -> None:
        self.dir = os.path.join(project, ".boss")

    def __enter__(self) -> "InboxLock":
        os.makedirs(self.dir, exist_ok=True)
        self.handle = open(os.path.join(self.dir, "inbox.lock"), "a+")
        fcntl.flock(self.handle, fcntl.LOCK_EX)
        return self

    def __exit__(self, *_exc: object) -> None:
        self.handle.close()


def inbox_path(project: str) -> str:
    return os.path.join(project, ".boss", "inbox.jsonl")


def inbox_read(project: str) -> list[dict]:
    messages: list[dict] = []
    for line in read_lines(inbox_path(project)):
        try:
            item = json.loads(line)
        except ValueError:
            continue
        if isinstance(item, dict) and isinstance(item.get("id"), str):
            messages.append(item)
    return messages


def inbox_write(project: str, messages: list[dict]) -> None:
    handled = [m for m in messages if m.get("handled_at")]
    drop = {m["id"] for m in handled[:-INBOX_KEEP_HANDLED]}
    path = inbox_path(project)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        for message in messages:
            if message["id"] not in drop:
                handle.write(json.dumps(message, ensure_ascii=False) + "\n")
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, path)


def now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")


def emit(value: object) -> int:
    print(json.dumps(value, ensure_ascii=False, separators=(",", ":")))
    return 0


def cmd_inbox_add(project: str, raw: str) -> int:
    """Store one message unless its dedupe key is already known."""
    try:
        data = json.loads(raw)
    except ValueError:
        data = None
    if not isinstance(data, dict) or data.get("kind") not in MESSAGE_KINDS:
        sys.stderr.write("boss_state.py: invalid message; expected an object with a known kind\n")
        return 2
    key = data.get("dedupe_key") or None
    with InboxLock(project):
        messages = inbox_read(project)
        for message in messages:
            if key and message.get("dedupe_key") == key:
                return emit(message | {"added": False})
        seq = max((int(m.get("seq") or 0) for m in messages), default=0) + 1
        message = {
            "id": f"msg-{seq}-{int(time.time())}",
            "seq": seq,
            "at": now_iso(),
            "kind": data["kind"],
            "change": data.get("change") or None,
            "text": str(data.get("text") or ""),
            "action": str(data.get("action") or ""),
            "request_id": data.get("request_id") or None,
            "data": data.get("data") if isinstance(data.get("data"), dict) else {},
            "dedupe_key": key,
            "delivered_to": None,
            "delivered_at": None,
            "notified_at": None,
            "handled_at": None,
            "handled_by": None,
        }
        inbox_write(project, messages + [message])
    return emit(message | {"added": True})


def cmd_inbox_list(project: str, scope: str = "open") -> int:
    messages = inbox_read(project)
    if scope != "all":
        messages = [m for m in messages if not m.get("handled_at")]
    return emit(messages)


def cmd_inbox_mark(project: str, action: str, value: str, ids: list[str]) -> int:
    """Mark messages as delivered, notified or handled; print the changed ones.

    For "handled-request" the ids are request ids instead of message ids.
    """
    wanted = set(ids)
    changed: list[dict] = []
    with InboxLock(project):
        messages = inbox_read(project)
        known = {m["id"] for m in messages}
        for message in messages:
            if action == "handled-request":
                if message.get("request_id") not in wanted:
                    continue
            elif message["id"] not in wanted:
                continue
            if action == "delivered":
                if message.get("delivered_to") == value:
                    continue
                message["delivered_to"] = value
                message["delivered_at"] = now_iso()
            elif action == "notified":
                message["notified_at"] = now_iso()
            else:
                if message.get("handled_at"):
                    continue
                message["handled_at"] = now_iso()
                message["handled_by"] = value
            changed.append(message)
        if changed:
            inbox_write(project, messages)
    unknown = [] if action == "handled-request" else sorted(wanted - known)
    return emit({"changed": changed, "unknown": unknown})


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        sys.stderr.write("usage: boss_state.py <queue-list|queue-next|queue-add|queue-set|queue-remove|goal-get|goal-derive|inbox-add|inbox-list|inbox-mark> <project> ...\n")
        return 2
    command = argv[1]
    project = argv[2] if len(argv) > 2 else ""
    if not project:
        sys.stderr.write("boss_state.py: missing project\n")
        return 2
    if command == "queue-list":
        return cmd_queue_list(project)
    if command == "queue-next":
        return cmd_queue_next(project)
    if command == "queue-add":
        updates, cleared = parse_role_args(argv[5:])
        return cmd_queue_add(
            project,
            argv[3],
            argv[4] if len(argv) > 4 else "pending",
            updates,
            cleared,
        )
    if command == "queue-set":
        updates, cleared = parse_role_args(argv[5:])
        return cmd_queue_set(
            project,
            argv[3],
            argv[4] if len(argv) > 4 else "-",
            updates,
            cleared,
        )
    if command == "queue-remove":
        return cmd_queue_remove(project, argv[3])
    if command == "goal-get":
        return cmd_goal_get(project)
    if command == "goal-derive":
        return cmd_goal_derive(project)
    if command == "inbox-add":
        return cmd_inbox_add(project, argv[3] if len(argv) > 3 else "")
    if command == "inbox-list":
        return cmd_inbox_list(project, argv[3] if len(argv) > 3 else "open")
    if command == "inbox-mark" and len(argv) > 4:
        return cmd_inbox_mark(project, argv[3], argv[4], argv[5:])
    sys.stderr.write(f"boss_state.py: unknown command {command}\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
