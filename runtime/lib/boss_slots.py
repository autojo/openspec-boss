#!/usr/bin/env python3
"""Machine limits and slots shared by every project on one machine.

A slot is an exclusive flock(2) on a lock file below the host state directory.
The operating system frees it when the process holding the descriptor dies.
Waiting requests queue up as ticket files (each ticket is itself locked by its
waiter, so tickets of dead waiters are recognised and removed) and are served
in ticket order across projects.

Slot types: "worker" (limit workers), "test" (limit test_runs) and any other
name (merge, ...) with an explicit limit. The first slot of the "test" type is
the old suite lock file, so a runtime that still uses that file excludes the
new one and the other way round.

Command line (all output is one JSON document):
  limits                         limits in effect and where they come from
  status [--project P]           limits, held slots and waiting requests
  set key=value ...              change limits in the machine file
  hold ...                       acquire a slot and keep it until the parent
                                 process ends or this process is terminated
"""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import random
import re
import signal
import sys
import tempfile
import time
import tomllib

DEFAULT_LIMITS = {"workers": 2, "changes_per_project": 1, "test_runs": 1}
TYPE_LIMIT = {"worker": "workers", "test": "test_runs"}
POLL = 0.1


def timestamp():
    import datetime
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def home():
    return Path(os.environ.get("HOME") or os.path.expanduser("~"))


def state_dir():
    explicit = os.environ.get("BOSS_STATE_DIR")
    if explicit:
        return Path(explicit)
    base = os.environ.get("XDG_STATE_HOME")
    return (Path(base) if base else home() / ".local/state") / "openspec-boss"


def machine_file():
    explicit = os.environ.get("BOSS_MACHINE_FILE")
    if explicit:
        return Path(explicit)
    base = os.environ.get("XDG_CONFIG_HOME")
    return (Path(base) if base else home() / ".config") / "openspec-boss" / "machine.toml"


def write_json(path, data):
    path = Path(path)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(data, file)
            file.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


# --- machine limits ----------------------------------------------------------

def validate_limits(data):
    """Return (limits, error); an error means that no value of the file counts."""
    if not isinstance(data, dict):
        return None, "the machine file must be a TOML table"
    for key in data:
        if key not in DEFAULT_LIMITS:
            hint = ("; runners, roles and models belong in the project boss.toml"
                    if isinstance(data[key], dict) or key in ("runners", "roles", "models")
                    else "")
            return None, (f"unknown key {key!r}; the machine file may only contain "
                          f"{', '.join(DEFAULT_LIMITS)}{hint}")
    limits = dict(DEFAULT_LIMITS)
    for key, value in data.items():
        if isinstance(value, bool) or not isinstance(value, int) or value < 1:
            return None, f"{key} must be a positive integer, got {value!r}"
        limits[key] = value
    return limits, None


def read_limits(path=None):
    path = Path(path) if path else machine_file()
    result = {"file": str(path), "status": "missing", "error": None,
              "limits": dict(DEFAULT_LIMITS),
              "sources": {key: "default" for key in DEFAULT_LIMITS}}
    try:
        with path.open("rb") as file:
            data = tomllib.load(file)
    except FileNotFoundError:
        return result
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError) as error:
        result.update(status="invalid", error={"code": "invalid_machine_config",
                                               "message": f"cannot read {path}: {error}"})
        return result
    limits, error = validate_limits(data)
    if error:
        result.update(status="invalid", error={"code": "invalid_machine_config",
                                               "message": f"{path}: {error}"})
        return result
    result.update(status="ok", limits=limits,
                  sources={key: "file" if key in data else "default" for key in DEFAULT_LIMITS})
    return result


def set_limits(updates, path=None):
    """Change limits in the machine file; the only writer of that file."""
    path = Path(path) if path else machine_file()
    current = read_limits(path)
    if current["status"] == "invalid":
        return {"error": current["error"]["message"], "code": "invalid_machine_config"}
    parsed = {}
    for key, raw in updates.items():
        if key not in DEFAULT_LIMITS:
            return {"code": "invalid_machine_config",
                    "error": f"unknown limit {key!r}; use {', '.join(DEFAULT_LIMITS)}"}
        if not re.fullmatch(r"[0-9]+", str(raw)) or int(raw) < 1:
            return {"code": "invalid_machine_config",
                    "error": f"{key} must be a positive integer, got {raw!r}"}
        parsed[key] = int(raw)
    try:
        lines = path.read_text().splitlines()
    except FileNotFoundError:
        lines = []
    for key, value in parsed.items():
        pattern = re.compile(rf"^\s*{key}\s*=")
        for index, line in enumerate(lines):
            if pattern.match(line):
                lines[index] = f"{key} = {value}"
                break
        else:
            lines.append(f"{key} = {value}")
    path.parent.mkdir(parents=True, exist_ok=True)
    write_text = "\n".join(lines) + "\n"
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
        temporary = Path(file.name)
        try:
            file.write(write_text)
            file.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)
    return read_limits(path)


def limit_of(slot_type, explicit=None):
    if explicit:
        return explicit
    key = TYPE_LIMIT.get(slot_type)
    return read_limits()["limits"][key] if key else 1


# --- slots -------------------------------------------------------------------

def slot_dir(slot_type, scope=""):
    name = re.sub(r"[^A-Za-z0-9_.-]", "_", slot_type) or "slot"
    path = state_dir() / "slots" / name
    if scope:
        digest = hashlib.sha1(scope.encode()).hexdigest()[:12]
        path = path / f"scope-{digest}"
    return path


def slot_path(slot_type, scope, index):
    if slot_type == "test" and not scope and index == 0:
        return state_dir() / "locks" / "suite.lock"
    return slot_dir(slot_type, scope) / f"slot-{index}.lock"


def slot_paths(slot_type, scope=""):
    """Existing slot files of one type (the legacy suite lock included)."""
    found = []
    if slot_type == "test" and not scope:
        legacy = slot_path(slot_type, scope, 0)
        if legacy.exists():
            found.append((0, legacy))
    try:
        names = os.listdir(slot_dir(slot_type, scope))
    except FileNotFoundError:
        names = []
    for name in names:
        match = re.fullmatch(r"slot-([0-9]+)\.lock", name)
        if match and not (slot_type == "test" and not scope and match.group(1) == "0"):
            found.append((int(match.group(1)), slot_dir(slot_type, scope) / name))
    return sorted(found)


def is_held(path):
    """True while some process holds the lock; a probe never blocks anyone long."""
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except BlockingIOError:
        return True
    finally:
        os.close(fd)


def read_meta(path):
    try:
        data = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def held_slots(slot_type, scope=""):
    held = []
    for index, path in slot_paths(slot_type, scope):
        if is_held(path):
            held.append({"index": index, "path": str(path), "holder": read_meta(path)})
    return held


class Lease:
    """A slot held by this process."""

    def __init__(self, fd, path, slot_type, index):
        self.fd, self.path, self.type, self.index = fd, path, slot_type, index

    def fileno(self):
        return self.fd

    def write_meta(self, meta):
        data = json.dumps({**meta, "type": self.type, "index": self.index}).encode()
        os.ftruncate(self.fd, 0)
        os.pwrite(self.fd, data, 0)

    def release(self, clear=True):
        if self.fd is None:
            return
        try:
            if clear:
                os.ftruncate(self.fd, 0)
        except OSError:
            pass
        os.close(self.fd)
        self.fd = None


def try_take(slot_type, scope, limit, reserve):
    """One attempt: take the first free slot below the limit, or None."""
    for index in range(limit):
        path = slot_path(slot_type, scope, index)
        path.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            continue
        # Lowered limits and slots with a higher index may still be in use; the
        # running work counts, so a start waits until fewer than the limit run.
        if len(held_slots(slot_type, scope)) + reserve > limit:
            os.close(fd)
            return None
        return Lease(fd, path, slot_type, index)
    return None


def live_tickets(queue):
    """Tickets of waiters that still live, oldest first; dead ones are removed.

    A ticket is removed while the probe still holds its lock, so a waiter cannot
    lock it between the probe and the removal; a waiter that loses the race
    notices it (its path no longer matches its descriptor) and queues again.
    """
    live = []
    try:
        names = sorted(os.listdir(queue))
    except FileNotFoundError:
        return live
    for name in names:
        path = queue / name
        if not name.endswith(".ticket"):
            continue
        try:
            fd = os.open(path, os.O_RDONLY)
        except OSError:
            continue
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                live.append((name, read_meta(path)))
                continue
            try:
                if os.stat(path).st_ino == os.fstat(fd).st_ino:
                    os.unlink(path)
            except OSError:
                pass
        finally:
            os.close(fd)
    return live


def ticket_intact(queue, name, fd):
    try:
        return os.stat(queue / name).st_ino == os.fstat(fd).st_ino
    except OSError:
        return False


def make_ticket(queue, info):
    queue.mkdir(parents=True, exist_ok=True)
    while True:
        name = f"{time.time_ns():020d}-{os.getpid()}-{random.randrange(10**6):06d}.ticket"
        path = queue / name
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            continue
        try:
            same = os.fstat(fd).st_ino == os.stat(path).st_ino
        except FileNotFoundError:
            same = False
        if not same:
            # A probe removed the new file before it was locked.
            os.close(fd)
            continue
        os.pwrite(fd, json.dumps({**info, "ticket": name}).encode(), 0)
        return name, fd


def acquire(slot_type, scope="", limit=None, wait=0.0, reserve=0, meta=None,
            on_wait=None, cancelled=lambda: False):
    """Take a slot; return a Lease, or None when none was free in time.

    wait == 0 makes one attempt (a few, against races) and never waits; it does
    not overtake requests that already wait. A negative wait lasts forever.
    reserve keeps that many slots free for others (planning ahead uses 1).
    """
    meta = meta or {}
    queue = slot_dir(slot_type, scope) / "queue"
    ticket = ticket_fd = None
    started = time.monotonic()
    deadline = None if wait < 0 else started + wait
    notified = False
    try:
        attempts = 0
        while True:
            current = limit_of(slot_type, limit)
            tickets = live_tickets(queue)
            if ticket is not None and not ticket_intact(queue, ticket, ticket_fd):
                # The ticket was removed from outside: queue up again.
                os.close(ticket_fd)
                ticket = ticket_fd = None
                continue
            if ticket is None and wait != 0 and tickets:
                ticket, ticket_fd = make_ticket(queue, {**meta, "since": timestamp(),
                                                        "pid": meta.get("pid", os.getpid())})
                continue
            head = (not tickets) if ticket is None else (tickets and tickets[0][0] == ticket)
            if head:
                lease = try_take(slot_type, scope, current, reserve)
                if lease:
                    lease.write_meta({**meta, "holder_pid": os.getpid(), "started_at": timestamp()})
                    return lease
            if wait == 0:
                attempts += 1
                if attempts >= 3 or not head:
                    return None
                time.sleep(random.uniform(0.02, 0.08))
                continue
            if ticket is None:
                ticket, ticket_fd = make_ticket(queue, {**meta, "since": timestamp(),
                                                        "pid": meta.get("pid", os.getpid())})
                continue
            if not notified:
                notified = True
                if on_wait:
                    on_wait(held_slots(slot_type, scope))
            if cancelled() or (deadline is not None and time.monotonic() >= deadline):
                return None
            time.sleep(POLL)
    finally:
        if ticket_fd is not None:
            try:
                os.unlink(queue / ticket)
            except OSError:
                pass
            os.close(ticket_fd)


# --- reports -----------------------------------------------------------------

def slot_types_present():
    names = set(TYPE_LIMIT)
    try:
        names.update(os.listdir(state_dir() / "slots"))
    except FileNotFoundError:
        pass
    return sorted(names)


def status(project=None):
    machine = read_limits()
    report = {"machine": machine, "slots": {}, "waiting": []}
    for slot_type in slot_types_present():
        held = held_slots(slot_type)
        waiting = [info or {} for _, info in live_tickets(slot_dir(slot_type) / "queue")]
        key = TYPE_LIMIT.get(slot_type)
        report["slots"][slot_type] = {
            "limit": machine["limits"][key] if key else None,
            "used": len(held), "held": held, "waiting": waiting,
        }
        for info in waiting:
            report["waiting"].append({**info, "type": slot_type})
    if project:
        report["waiting_here"] = [w for w in report["waiting"] if w.get("project") == project]
    return report


# --- command line ------------------------------------------------------------

def option(args, name, default=""):
    return args[args.index(name) + 1] if name in args else default


def cmd_hold(args):
    """Hold a slot for as long as the parent process lives."""
    ready = option(args, "--ready")
    original_parent = os.getppid()
    stop = []
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, lambda *_: stop.append(sig))
    slot_type = option(args, "--type", "worker")
    meta = {"pid": int(option(args, "--owner-pid", original_parent) or original_parent),
            "project": option(args, "--project"), "change": option(args, "--change") or None,
            "label": option(args, "--label"), "command": option(args, "--command") or None,
            "sha": option(args, "--sha") or None}

    def parent_gone():
        return bool(stop) or os.getppid() != original_parent

    def announce(holders):
        holder = holders[0]["holder"] if holders else None
        if option(args, "--quiet") != "1":
            noun = "suite lock" if slot_type == "test" else f"{slot_type} slot"
            who = "project={} change={} pid={} command={}".format(
                *(((holder or {}).get(k) or "-") for k in ("project", "change", "pid", "command")))
            print(f"waiting for {noun} held by {who}", file=sys.stderr, flush=True)

    lease = acquire(slot_type, option(args, "--scope"),
                    int(option(args, "--limit", 0) or 0) or None,
                    float(option(args, "--wait", 0)), int(option(args, "--reserve", 0)),
                    meta, announce, parent_gone)
    if ready:
        if lease:
            write_json(ready, {"status": "acquired", "type": slot_type, "index": lease.index,
                               "holder_pid": os.getpid()})
        else:
            write_json(ready, {"status": "cancelled" if parent_gone() else "busy"})
    if not lease:
        return 0
    try:
        while not parent_gone():
            time.sleep(0.2)
    finally:
        lease.release()
    return 0


def main(args):
    command = args[0] if args else ""
    if command == "limits":
        print(json.dumps(read_limits()))
    elif command == "status":
        print(json.dumps(status(option(args, "--project") or None)))
    elif command == "set":
        updates = {}
        for item in args[1:]:
            key, _, value = item.partition("=")
            updates[key] = value
        result = set_limits(updates)
        print(json.dumps(result))
        return 1 if result.get("code") else 0
    elif command == "hold":
        return cmd_hold(args[1:])
    else:
        print("usage: boss_slots.py limits|status|set|hold", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
