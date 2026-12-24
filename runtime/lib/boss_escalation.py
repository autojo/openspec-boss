#!/usr/bin/env python3
"""boss_escalation -- levels, ladders, review findings and escalation decisions.

Everything here is a plain function of its input: no file, state or process is
touched, so recorded cases can be used as tests. The shell side reads and writes
the project state and calls these helpers through small JSON commands:

  ladder    config + level (+ fixed runner)  -> the steps of one change
  normalize one review result                -> findings with id, kind, text
  judge     history + review                 -> progressing | stuck, with reasons
  decide    escalation state + judgement     -> continue | raise | handover | ask
  cosmetic  findings + round                 -> true when they may be accepted
  handover  facts                            -> the handover file text
  context   harness + session id             -> context usage, when readable
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import sys

KINDS = ("behaviour", "test", "spec", "cosmetic")
LEVEL_NAMES = ("simple", "hard")
LEVEL_KEYS = ("apply", "plan", "review")
# Efforts the harness accepts. OpenCode variants are defined by the provider, so
# any plain identifier passes there.
EFFORTS = {
    "claude": ("low", "medium", "high", "xhigh", "max"),
    "codex": ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"),
}
EFFORT_ID_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
STUCK_REASONS = ("returned", "open_after_fix", "not_fewer")


def parse_step(text: str) -> tuple[str, str | None]:
    """'runner@effort' or 'runner' -> (runner, effort)."""
    if "@" in text:
        runner, effort = text.split("@", 1)
        return runner.strip(), effort.strip()
    return text.strip(), None


def validate_levels(config: dict) -> str | None:
    """The first problem in the [levels] table as 'code<TAB>message', or None."""
    levels = config.get("levels")
    if levels is None:
        return None
    runners = config.get("runners") or {}

    def bad(message: str) -> str:
        return "invalid_levels_config\t" + message

    if not isinstance(levels, dict):
        return bad("levels must be a table with [levels.simple] and [levels.hard]")
    for name, level in levels.items():
        if name not in LEVEL_NAMES:
            return bad(f"unknown level {name}; use simple or hard")
        if not isinstance(level, dict):
            return bad(f"levels.{name} must be a table with apply and optional plan and review")
        for key in level:
            if key not in LEVEL_KEYS:
                return bad(f"unknown levels.{name} setting {key}; use apply, plan or review")
        apply = level.get("apply")
        if not isinstance(apply, list) or not apply:
            return bad(f"levels.{name}.apply must be a non-empty list of steps (runner or runner@effort)")
        for index, step in enumerate(apply):
            where = f"levels.{name}.apply step {index + 1}"
            if not isinstance(step, str) or not step.strip():
                return bad(f"{where} must be a string")
            runner, effort = parse_step(step)
            if runner not in runners:
                return bad(f"{where} names unknown runner '{runner}'")
            if "@" in step:
                kind = (runners.get(runner) or {}).get("kind")
                if not effort or not EFFORT_ID_RE.match(effort):
                    return bad(f"{where} has an empty or invalid effort in '{step}'")
                allowed = EFFORTS.get(kind)
                if allowed is not None and effort not in allowed:
                    return bad(f"{where}: effort '{effort}' is not supported by {kind} (use {', '.join(allowed)})")
        for key in ("plan", "review"):
            if key in level:
                value = level[key]
                if not isinstance(value, str) or value not in runners:
                    return bad(f"levels.{name}.{key} names unknown runner '{value}'")
    return None


def build_ladder(config: dict, level: str, fixed_runner: str = "") -> dict:
    """The ladder of one change from the configuration at its start.

    With a fixed runner (named by the queue entry or the command line) only the
    steps that use it stay; without any, the runner alone is the single step.
    """
    levels = config.get("levels") or {}
    entry = levels.get(level) if isinstance(levels, dict) else None
    if not isinstance(entry, dict):
        return {"level": level, "ladder": [], "plan": None, "review": None, "fixed": bool(fixed_runner)}
    steps = []
    for text in entry.get("apply") or []:
        runner, effort = parse_step(text)
        steps.append({"runner": runner, "effort": effort})
    if fixed_runner:
        kept = [step for step in steps if step["runner"] == fixed_runner]
        steps = kept or [{"runner": fixed_runner, "effort": None}]
    return {"level": level, "ladder": steps, "plan": entry.get("plan"),
            "review": entry.get("review"), "fixed": bool(fixed_runner)}


def finding_id(text: str) -> str:
    return "f-" + hashlib.sha1(text.encode("utf-8", "replace")).hexdigest()[:8]


def normalize_findings(raw: object) -> list[dict]:
    """Findings with id, kind, text and state; a missing or unknown kind is behaviour."""
    out: list[dict] = []
    seen: set[str] = set()
    for item in raw if isinstance(raw, list) else []:
        if isinstance(item, str):
            text, fid, kind, state = item, "", "", ""
        elif isinstance(item, dict):
            text = item.get("description") or item.get("text") or item.get("finding") or ""
            if not isinstance(text, str):
                text = json.dumps(text, sort_keys=True)
            fid = item.get("id") if isinstance(item.get("id"), str) else ""
            kind = item.get("kind") if isinstance(item.get("kind"), str) else ""
            state = item.get("state") if isinstance(item.get("state"), str) else ""
        else:
            continue
        text = text.strip()
        if not text and not fid:
            continue
        fid = fid.strip() or finding_id(text)
        if fid in seen:
            continue
        seen.add(fid)
        kind = kind.strip().lower()
        if kind not in KINDS:
            kind = "behaviour"
        state = state.strip().lower()
        if state not in ("new", "open", "fixed"):
            state = ""
        out.append({"id": fid, "kind": kind, "text": text, "state": state})
    return out


def normalize_earlier(raw: object) -> list[dict]:
    out = []
    for item in raw if isinstance(raw, list) else []:
        if isinstance(item, dict) and isinstance(item.get("id"), str):
            state = str(item.get("state") or "").strip().lower()
            if state in ("fixed", "open"):
                out.append({"id": item["id"].strip(), "state": state})
    return out


def normalize_review(review: dict) -> dict:
    """Findings that are still unresolved plus the verdict on the earlier ones.

    A finding the reviewer marks as fixed is not a finding of this round. An old
    result without ids and kinds is read as findings of the kind behaviour.
    """
    findings = [f for f in normalize_findings(review.get("findings")) if f["state"] != "fixed"]
    earlier = normalize_earlier(review.get("earlier"))
    for f in normalize_findings(review.get("findings")):
        if f["state"] == "fixed" and not any(e["id"] == f["id"] for e in earlier):
            earlier.append({"id": f["id"], "state": "fixed"})
    return {"findings": findings, "earlier": earlier}


def round_record(round_number: int, review: dict, history: list[dict]) -> dict:
    """What the next judgement needs to know about this round."""
    norm = normalize_review(review)
    return {
        "round": round_number,
        "ids": [f["id"] for f in norm["findings"]],
        "fixed_ids": [e["id"] for e in norm["earlier"] if e["state"] == "fixed"],
        "open_ids": [e["id"] for e in norm["earlier"] if e["state"] == "open"],
        "non_cosmetic": sum(1 for f in norm["findings"] if f["kind"] != "cosmetic"),
        "cosmetic": sum(1 for f in norm["findings"] if f["kind"] == "cosmetic"),
    }


def judge(history: list[dict], review: dict, round_number: int, escalate_after: int = 3) -> dict:
    """progressing or stuck for one round with findings; no side effects."""
    norm = normalize_review(review)
    findings = norm["findings"]
    if not findings:
        return {"judgement": "clean", "reasons": [], "round": round_number}
    if round_number < escalate_after:
        return {"judgement": "normal", "reasons": [], "round": round_number}
    fixed_before = {i for h in history for i in h.get("fixed_ids", [])}
    returning = sorted(f["id"] for f in findings if f["id"] in fixed_before)
    still_open = sorted({e["id"] for e in norm["earlier"] if e["state"] == "open"}
                        | {f["id"] for f in findings if f["state"] == "open"})
    non_cosmetic = sum(1 for f in findings if f["kind"] != "cosmetic")
    previous = history[-1].get("non_cosmetic") if history else None
    reasons = []
    if returning:
        reasons.append({"reason": "returned", "ids": returning})
    if still_open:
        reasons.append({"reason": "open_after_fix", "ids": still_open})
    if previous is not None and non_cosmetic >= previous:
        reasons.append({"reason": "not_fewer", "now": non_cosmetic, "before": previous})
    return {"judgement": "stuck" if reasons else "progressing", "reasons": reasons,
            "round": round_number, "non_cosmetic": non_cosmetic}


def only_cosmetic(review: dict) -> bool:
    findings = normalize_review(review)["findings"]
    return bool(findings) and all(f["kind"] == "cosmetic" for f in findings)


def accept_cosmetic(review: dict, round_number: int, escalate_after: int = 3) -> bool:
    """Only cosmetic findings after the normal rounds count as clean."""
    return round_number > escalate_after and only_cosmetic(review)


def decide(state: dict) -> dict:
    """The next step of a change that has findings.

    Input: ladder, step, step_round (round at which the step began), round,
    judgement, escalate_after, rounds_per_step, max_review_rounds, overrule
    (None or {round, reason}) and context_percent / context_handover_percent.
    """
    ladder = state.get("ladder") or []
    step = int(state.get("step") or 0)
    round_number = int(state.get("round") or 0)
    judgement = state.get("judgement")
    rounds_per_step = int(state.get("rounds_per_step") or 2)
    max_rounds = int(state.get("max_review_rounds") or 10)
    overrule = state.get("overrule")
    percent = state.get("context_percent")
    limit = state.get("context_handover_percent")
    out = {"action": "continue", "reason": "", "step": step}
    if round_number >= max_rounds:
        return {**out, "action": "ask", "why": "round_limit",
                "reason": f"{round_number} review rounds reached the limit of {max_rounds}"}
    if percent is not None and limit is not None and ladder and percent >= limit:
        return {**out, "action": "handover", "why": "context_full", "to_step": step,
                "reason": f"the context is {percent:.0f}% full (limit {limit}%)"}
    if judgement != "stuck":
        return {**out, "reason": "the change is not stuck"}
    if overrule and int(overrule.get("round") or round_number) <= round_number:
        return {**out, "overruled": True, "reason": "overruled: " + str(overrule.get("reason") or "no reason")}
    since = round_number - int(state.get("step_round") or 0)
    if since < rounds_per_step:
        return {**out, "reason": f"only {since} round(s) since the last step; {rounds_per_step} are due"}
    if not ladder:
        return {**out, "action": "report", "why": "no_ladder",
                "reason": "the change is stuck and the project has no ladder"}
    if step + 1 >= len(ladder):
        return {**out, "action": "ask", "why": "ladder_end",
                "reason": "the change is stuck on the last step of its ladder"}
    here, there = ladder[step], ladder[step + 1]
    action = "raise" if here.get("runner") == there.get("runner") else "handover"
    return {**out, "action": action, "why": "stuck", "to_step": step + 1,
            "reason": "the change is stuck", "from": here, "to": there}


def handover_text(facts: dict) -> str:
    """The handover file: state, open findings, what was tried and why it failed."""
    def line(value: object) -> str:
        return str(value).replace("\n", " ").strip()

    src, dst = facts.get("from") or {}, facts.get("to") or {}

    def step(s: dict) -> str:
        return (s.get("runner") or "?") + (("@" + s["effort"]) if s.get("effort") else "")

    out = [f"# Handover for {facts.get('change', '?')}", "",
           f"From step: {step(src)}", f"To step: {step(dst)}",
           f"Reason: {line(facts.get('reason', ''))}",
           f"Review round: {facts.get('round', '?')}", "",
           "## State", ""]
    out.append(f"- Branch: {facts.get('branch') or 'unknown'}")
    out.append(f"- Phase: {facts.get('phase') or 'unknown'}")
    if facts.get("test"):
        out.append(f"- Last test gate: {line(facts['test'])}")
    out += ["", "## Open findings", ""]
    findings = facts.get("findings") or []
    out += [f"- [{f.get('id')}] ({f.get('kind')}) {line(f.get('text', ''))}" for f in findings] or ["- none recorded"]
    out += ["", "## What was tried", ""]
    attempts = facts.get("attempts") or []
    for a in attempts:
        ids = ", ".join(a.get("ids") or []) or "none"
        out.append(f"- Round {a.get('round')}: findings {ids}; judged {a.get('judgement') or 'normal'}"
                   + (f"; step {a.get('step')}" if a.get("step") is not None else ""))
    if not attempts:
        out.append("- no earlier rounds recorded")
    files = facts.get("files") or []
    if files:
        out += ["", "## Important files", ""] + [f"- {f}" for f in files]
    help_text = (facts.get("help") or "").strip()
    out += ["", "## From the old session", ""]
    out.append(help_text if help_text else "The old session gave no account; this file was built from the recorded facts.")
    out.append("")
    return "\n".join(out)


def codex_context(session_id: str, root: str) -> dict:
    """Context usage of a Codex session from its rollout record, when readable."""
    best = None
    for dirpath, _dirs, files in os.walk(root):
        for name in files:
            if session_id in name and name.endswith(".jsonl"):
                path = os.path.join(dirpath, name)
                if best is None or os.path.getmtime(path) > os.path.getmtime(best):
                    best = path
    if best is None:
        return {"readable": False, "reason": "no session record"}
    used = window = None
    try:
        with open(best, encoding="utf-8", errors="replace") as handle:
            for raw in handle:
                if '"token_count"' not in raw:
                    continue
                try:
                    payload = json.loads(raw).get("payload") or {}
                except json.JSONDecodeError:
                    continue
                info = payload.get("info") if isinstance(payload, dict) else None
                if isinstance(info, dict):
                    last = info.get("last_token_usage") or {}
                    if isinstance(last.get("total_tokens"), int) and isinstance(info.get("model_context_window"), int):
                        used, window = last["total_tokens"], info["model_context_window"]
    except OSError:
        return {"readable": False, "reason": "record not readable"}
    if not used or not window:
        return {"readable": False, "reason": "no token count in the record"}
    return {"readable": True, "used": used, "window": window, "percent": round(100.0 * used / window, 1)}


def context_usage(kind: str, session_id: str, codex_dir: str = "") -> dict:
    """Only Codex reports both the tokens in use and the size of its window."""
    if kind != "codex" or not session_id:
        return {"readable": False, "reason": f"{kind or 'this harness'} does not report its context window"}
    root = codex_dir or os.environ.get("BOSS_CODEX_SESSIONS_DIR") or os.path.join(os.path.expanduser("~"), ".codex", "sessions")
    return codex_context(session_id, root)


def main(argv: list[str]) -> int:
    if not argv:
        sys.stderr.write("usage: boss_escalation.py ladder|validate|normalize|record|judge|decide|cosmetic|handover|context\n")
        return 2
    command = argv[0]
    if command == "context":
        kind, sid = (argv[1:] + ["", ""])[:2]
        json.dump(context_usage(kind, sid, argv[3] if len(argv) > 3 else ""), sys.stdout, separators=(",", ":"))
        sys.stdout.write("\n")
        return 0
    data = json.load(sys.stdin)
    if command == "validate":
        problem = validate_levels(data)
        if problem:
            sys.stdout.write(problem + "\n")
        return 0
    if command == "ladder":
        result = build_ladder(data.get("config") or {}, data.get("level") or "hard", data.get("fixed_runner") or "")
    elif command == "normalize":
        result = normalize_review(data)
    elif command == "record":
        result = round_record(int(data.get("round") or 0), data.get("review") or {}, data.get("history") or [])
    elif command == "judge":
        result = judge(data.get("history") or [], data.get("review") or {}, int(data.get("round") or 0),
                       int(data.get("escalate_after") or 3))
    elif command == "decide":
        result = decide(data)
    elif command == "cosmetic":
        result = {"accept": accept_cosmetic(data.get("review") or {}, int(data.get("round") or 0),
                                            int(data.get("escalate_after") or 3))}
    elif command == "handover":
        sys.stdout.write(handover_text(data))
        return 0
    else:
        sys.stderr.write(f"unknown command {command}\n")
        return 2
    json.dump(result, sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
