#!/usr/bin/env python3
"""Areas of changes for parallel work (see boss-areas.sh).

Files below <home>/.boss:
  areas/<change>.json        {"paths": [...], "specs": [...], "depends_on": [...],
                              "source": "plan"|"operator", "at": "..."}
  areas-together.json        [{"a", "b", "reason", "at"}]  operator decisions
  area-claims/<change>       the change has passed the check and may apply
  area-waiting/<change>      the change waits (touched about every second)
  areas.lock                 held while checking and claiming

Exit codes of `overlap`: 0 overlapping, 1 apart, 2 unknown (counts as overlap).
"""
import argparse
import fcntl
import json
import os
import re
import sys
import time

NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
STALE_WAIT_S = 30


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")


def boss_dir(home):
    return os.path.join(home, ".boss")


def areas_path(home, change):
    return os.path.join(boss_dir(home), "areas", change + ".json")


def normalize_path(raw):
    """Normalised relative path, or None when it is not acceptable.

    A glob counts by its fixed directory part. '' means the whole project."""
    if not isinstance(raw, str):
        return None
    p = raw.strip().replace("\\", "/")
    if not p or p.startswith("/") or re.match(r"^[A-Za-z]:", p) or p.startswith("~"):
        return None
    parts = []
    for comp in p.split("/"):
        if comp in ("", "."):
            continue
        if comp == "..":
            return None
        if any(ch in comp for ch in "*?["):
            break
        parts.append(comp)
    return "/".join(parts)


def clean_list(values, check):
    out = []
    for v in values if isinstance(values, list) else []:
        if isinstance(v, str) and check(v.strip()) and v.strip() not in out:
            out.append(v.strip())
    return out


def spec_dirs(project, change):
    base = os.path.join(project, "openspec", "changes", change, "specs")
    try:
        return sorted(d for d in os.listdir(base) if os.path.isdir(os.path.join(base, d)))
    except OSError:
        return []


def load(path):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return None
        raw = data.get("paths")
        if not isinstance(raw, list) or not raw:
            return None
        paths = []
        for p in raw:
            n = normalize_path(p)
            if n is None:
                return None
            paths.append(n)
        specs = [str(s) for s in data.get("specs", []) if isinstance(s, str)]
        deps = [str(s) for s in data.get("depends_on", []) if isinstance(s, str)]
        return {"paths": paths, "specs": specs, "depends_on": deps}
    except (OSError, ValueError, TypeError, AttributeError):
        return None


def near(x, y):
    return x == "" or y == "" or x == y or x.startswith(y + "/") or y.startswith(x + "/")


def overlap(a, b):
    """0 overlapping, 1 apart, 2 unknown."""
    if a is None or b is None:
        return 2
    for p in a["paths"]:
        for q in b["paths"]:
            if near(p, q):
                return 0
    if set(a["specs"]) & set(b["specs"]):
        return 0
    return 1


def read_together(home):
    try:
        with open(os.path.join(boss_dir(home), "areas-together.json"), encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, list) else []
    except (OSError, ValueError):
        return []


def together(home, a, b):
    for d in read_together(home):
        if isinstance(d, dict) and {d.get("a"), d.get("b")} == {a, b}:
            return True
    return False


def write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = "%s.%d.tmp" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, separators=(",", ":"))
        f.write("\n")
    os.replace(tmp, path)


class Lock:
    def __init__(self, home):
        os.makedirs(boss_dir(home), exist_ok=True)
        self.handle = open(os.path.join(boss_dir(home), "areas.lock"), "a+")

    def __enter__(self):
        fcntl.flock(self.handle, fcntl.LOCK_EX)
        return self

    def __exit__(self, *_):
        fcntl.flock(self.handle, fcntl.LOCK_UN)
        self.handle.close()


def cmd_ingest(args):
    """Validate the file of a plan and store it as home/.boss/areas/<change>.json."""
    existing = None
    try:
        with open(areas_path(args.home, args.change), encoding="utf-8") as f:
            existing = json.load(f)
    except (OSError, ValueError):
        pass
    if isinstance(existing, dict) and existing.get("source") == "operator":
        print(json.dumps({"ok": True, "kept": "operator"}))
        return 0
    specs_found = spec_dirs(args.project, args.change)
    try:
        with open(args.src, encoding="utf-8") as f:
            data = json.load(f)
    except OSError:
        print(json.dumps({"ok": False, "error": "no areas file"}))
        return 1
    except ValueError as exc:
        print(json.dumps({"ok": False, "error": "not valid JSON: %s" % exc}))
        return 1
    if not isinstance(data, dict):
        print(json.dumps({"ok": False, "error": "not a JSON object"}))
        return 1
    raw = data.get("paths")
    if not isinstance(raw, list) or not raw:
        print(json.dumps({"ok": False, "error": "paths missing or empty"}))
        return 1
    paths = []
    for p in raw:
        n = normalize_path(p)
        if n is None:
            print(json.dumps({"ok": False, "error": "path not accepted: %r" % (p,)}))
            return 1
        if n not in paths:
            paths.append(n)
    specs = clean_list(data.get("specs"), lambda s: bool(NAME.match(s)))
    for s in specs_found:
        if s not in specs:
            specs.append(s)
    deps = clean_list(data.get("depends_on"), lambda s: bool(NAME.match(s)))
    deps = [d for d in deps if d != args.change]
    out = {"paths": paths, "specs": specs, "depends_on": deps, "source": "plan", "at": now_iso()}
    write_json(areas_path(args.home, args.change), out)
    print(json.dumps({"ok": True, "areas": out}))
    return 0


def cmd_overlap(args):
    a = load(areas_path(args.home, args.a))
    b = load(areas_path(args.home, args.b))
    rc = overlap(a, b)
    if rc != 1 and together(args.home, args.a, args.b):
        return 1
    return rc


def cmd_show(args):
    path = areas_path(args.home, args.change)
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        data = None
    valid = load(path) is not None
    decisions = [d for d in read_together(args.home) if args.change in (d.get("a"), d.get("b"))]
    print(json.dumps({"change": args.change, "known": valid, "areas": data, "together": decisions}))
    return 0


def cmd_set(args):
    path = areas_path(args.home, args.change)
    current = {"paths": [], "specs": [], "depends_on": []}
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            for k in current:
                if isinstance(data.get(k), list):
                    current[k] = data[k]
    except (OSError, ValueError):
        pass
    if args.path:
        paths = []
        for p in args.path:
            n = normalize_path(p)
            if n is None:
                print(json.dumps({"ok": False, "error": "path not accepted: %r (relative, no '..')" % p}))
                return 1
            if n not in paths:
                paths.append(n)
        current["paths"] = paths
    if args.spec:
        bad = [s for s in args.spec if not NAME.match(s)]
        if bad:
            print(json.dumps({"ok": False, "error": "spec name not accepted: %r" % bad[0]}))
            return 1
        current["specs"] = list(dict.fromkeys(args.spec))
    if args.depends_on:
        bad = [s for s in args.depends_on if not NAME.match(s) or s == args.change]
        if bad:
            print(json.dumps({"ok": False, "error": "change name not accepted: %r" % bad[0]}))
            return 1
        current["depends_on"] = list(dict.fromkeys(args.depends_on))
    current.update(source="operator", at=now_iso())
    with Lock(args.home):
        write_json(path, current)
    print(json.dumps({"ok": True, "areas": current}))
    return 0


def cmd_together(args):
    if args.a == args.b:
        print(json.dumps({"ok": False, "error": "a change cannot run together with itself"}))
        return 1
    with Lock(args.home):
        rows = [d for d in read_together(args.home)
                if not (isinstance(d, dict) and {d.get("a"), d.get("b")} == {args.a, args.b})]
        row = {"a": args.a, "b": args.b, "reason": args.reason, "at": now_iso()}
        rows.append(row)
        write_json(os.path.join(boss_dir(args.home), "areas-together.json"), rows)
    print(json.dumps({"ok": True, "decision": row}))
    return 0


def fresh(path):
    try:
        return time.time() - os.path.getmtime(path) < STALE_WAIT_S
    except OSError:
        return False


def touch(path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a"):
        pass
    os.utime(path, None)


def depends_cycle(home, change):
    """True when change depends on itself through depends_on."""
    seen = set()
    stack = list((load(areas_path(home, change)) or {}).get("depends_on", []))
    while stack:
        d = stack.pop()
        if d == change:
            return True
        if d in seen:
            continue
        seen.add(d)
        stack.extend((load(areas_path(home, d)) or {}).get("depends_on", []))
    return False


def cmd_claim(args):
    """Check the change against all running ones and claim, in one step."""
    home, change = args.home, args.change
    order = json.loads(args.order)
    live = set(json.loads(args.live))
    known = set(json.loads(args.known))
    archived = set(json.loads(args.archived))
    claims_dir = os.path.join(boss_dir(home), "area-claims")
    wait_dir = os.path.join(boss_dir(home), "area-waiting")
    claim_file = os.path.join(claims_dir, change)

    def result(status, reason="", blockers=None):
        print(json.dumps({"status": status, "reason": reason, "blockers": blockers or []}))
        return 0

    with Lock(home):
        mine = load(areas_path(home, change))
        if os.path.exists(claim_file) and change in live:
            return result("claimed")
        deps = (mine or {}).get("depends_on", [])
        if deps and depends_cycle(home, change):
            return result("error", "the dependencies of %s form a cycle" % change)
        for d in deps:
            if d in archived:
                continue
            if d not in known:
                return result("error", "%s depends on %s, which is neither queued nor archived" % (change, d))
        pending = [d for d in deps if d not in archived]
        if pending:
            touch(os.path.join(wait_dir, change))
            return result("wait", "waits until %s is archived" % ", ".join(pending), pending)
        running = set()
        try:
            for n in os.listdir(claims_dir):
                if n in live and n != change:
                    running.add(n)
        except OSError:
            pass
        if args.checkout and args.checkout != change:
            running.add(args.checkout)
        blockers = []
        for r in sorted(running):
            if together(home, change, r):
                continue
            if overlap(mine, load(areas_path(home, r))) != 1:
                blockers.append(r)
        if blockers:
            touch(os.path.join(wait_dir, change))
            why = "unknown areas" if mine is None else "overlap with"
            if mine is None:
                reason = "the areas of %s are unknown; it runs alone, waiting for %s" % (change, ", ".join(blockers))
            else:
                reason = "its areas %s %s" % (why, ", ".join(blockers))
            return result("wait", reason, blockers)
        # Starvation: an earlier waiting change that overlaps goes first.
        if change in order:
            behind = []
            for e in order[:order.index(change)]:
                if e == change or e not in live or os.path.exists(os.path.join(claims_dir, e)):
                    continue
                if not fresh(os.path.join(wait_dir, e)):
                    continue
                if together(home, change, e):
                    continue
                if overlap(mine, load(areas_path(home, e))) != 1:
                    behind.append(e)
            if behind:
                touch(os.path.join(wait_dir, change))
                return result("wait", "waits behind the earlier change %s" % ", ".join(behind), behind)
        touch(claim_file)
        try:
            os.unlink(os.path.join(wait_dir, change))
        except OSError:
            pass
        return result("claimed")


def cmd_release(args):
    with Lock(args.home):
        for d in ("area-claims", "area-waiting"):
            try:
                os.unlink(os.path.join(boss_dir(args.home), d, args.change))
            except OSError:
                pass
    return 0


def main(argv):
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)

    def add(name, fn, *opts, **kw):
        p = sub.add_parser(name)
        p.add_argument("--home", required=True)
        for o in opts:
            p.add_argument("--" + o.replace("_", "-"), dest=o, required=True)
        p.set_defaults(fn=fn)
        return p

    add("ingest", cmd_ingest, "change", "project", "src")
    p = add("overlap", cmd_overlap, "a", "b")
    add("show", cmd_show, "change")
    p = add("set", cmd_set, "change")
    p.add_argument("--path", action="append", default=[])
    p.add_argument("--spec", action="append", default=[])
    p.add_argument("--depends-on", action="append", default=[], dest="depends_on")
    p = add("together", cmd_together, "a", "b", "reason")
    p = add("claim", cmd_claim, "change", "order", "live", "known", "archived")
    p.add_argument("--checkout", default="")
    add("release", cmd_release, "change")
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
