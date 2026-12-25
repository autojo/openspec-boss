#!/usr/bin/env python3
"""Outcome of one worker turn.

Pure helpers without waiting and without side effects, so that recorded real
cases can serve as tests. The shell wait loop gathers the signals, this module
decides.

  adapt <claude|codex|opencode> [--since-ms N]   record on stdin -> evidence
  classify                                       evidence on stdin -> outcome
  own-processes                                  process table on stdin
  late-files                                     changed files on stdin
  dialog                                         pane text on stdin
  skills <claude|codex|opencode> [--since-ms N]  record on stdin -> skills invoked
  skills-read <claude|codex> <session> [--since-ms N]
  skill-proof <name>                             skills result on stdin -> verified|not_run|unverifiable
  nothing-open                                   last answer on stdin -> true|false

Evidence fields (all adapters): readable, ended, running, last_answer,
last_activity_ms, limit (message or null), reset_epoch, reset_text, failed,
error, asked.
"""

import json
import os
import re
import sys

OUTCOMES = ("finished", "question", "limit_reached", "dialog_open", "standstill", "crashed")

# Only looked for in error records of a harness, never in ordinary answers: a
# worker that writes a rate limiter must not be mistaken for a limit.
LIMIT_RE = re.compile(
    r"(usage limit|hit your (?:usage )?limit|limit reached|rate[ _-]?limit|"
    r"insufficient[_ ]quota|quota[ _]exceeded|usagelimitexceeded|too many requests|"
    r"out of (?:extra )?usage|credit balance is too low)",
    re.I,
)
RESET_EPOCH_RE = re.compile(r"\|\s*(\d{10})\b")
RESET_TEXT_RE = re.compile(r"resets?\s+(?:at\s+)?([0-9]{1,2}(?::[0-9]{2})?\s*(?:am|pm)?[^.\n]{0,30})", re.I)

DIALOGS = (
    (re.compile(r"do you want to (?:proceed|make this edit|create|run)|allow (?:once|always|this)|"
                r"\(y/n\)|\[y/n\]|approve|permission", re.I),
     "a permission dialog waits for an answer; answer it in the worker pane, or restart the worker with the runner's permission settings"),
    (re.compile(r"trust the files in this folder|do you trust|press enter to continue|"
                r"choose the text style|select login method|sign in|log in", re.I),
     "a start-up dialog waits for an answer; answer it once in the worker pane"),
)


def _int(value):
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return None


def _epoch_ms(value):
    """Epoch milliseconds from a number or an ISO timestamp."""
    if value is None or value == "":
        return None
    if isinstance(value, (int, float)):
        number = float(value)
        return int(number if number > 1e11 else number * 1000)
    text = str(value).strip()
    if re.fullmatch(r"\d+(\.\d+)?", text):
        return _epoch_ms(float(text))
    try:
        from datetime import datetime
        return int(datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp() * 1000)
    except ValueError:
        return None


def _blank(readable=False):
    return {
        "readable": readable, "ended": False, "running": False, "last_answer": "",
        "last_activity_ms": None, "limit": None, "reset_epoch": None, "reset_text": None,
        "failed": False, "error": None, "asked": False, "files": [],
    }


def limit_info(text):
    """(message, reset_epoch, reset_text) when text is a limit message."""
    if not text or not LIMIT_RE.search(text):
        return None, None, None
    epoch = RESET_EPOCH_RE.search(text)
    reset_text = RESET_TEXT_RE.search(text)
    return (text.strip()[:400], int(epoch.group(1)) if epoch else None,
            reset_text.group(1).strip() if reset_text else None)


def _apply_limit(ev, text):
    message, epoch, reset_text = limit_info(text)
    if message:
        ev["limit"], ev["reset_epoch"], ev["reset_text"] = message, epoch, reset_text


def parse_jsonl(text):
    out = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if isinstance(record, dict):
            out.append(record)
    return out


def _text_of(content):
    if isinstance(content, str):
        return content
    parts = []
    for block in content or []:
        if isinstance(block, dict) and block.get("type") == "text":
            parts.append(str(block.get("text") or ""))
    return "\n".join(parts)


# --- Claude: ~/.claude/projects/<project>/<session>.jsonl ------------------

END_STOPS = ("end_turn", "stop_sequence", "max_tokens", "refusal")


def _claude_limit(record, text):
    """(message, reset_epoch, reset_text) of a usage limit. The structured
    fields of the record come first (apiError, error, apiErrorStatus,
    quotaLimits.resetsAt), the wording is only a fallback."""
    structured = (record.get("apiError") == "usage_limit_reached"
                  or record.get("error") == "rate_limit"
                  or record.get("apiErrorStatus") == 429)
    reset = None
    quota = record.get("quotaLimits") if isinstance(record.get("quotaLimits"), dict) else {}
    info = (record.get("apiErrorParams") or {}).get("rate_limit_info") if isinstance(record.get("apiErrorParams"), dict) else None
    for source in (quota, info if isinstance(info, dict) else {}):
        if reset is None and isinstance(source.get("resetsAt"), (int, float)):
            reset = int(source["resetsAt"])
    message, epoch, reset_text = limit_info(text)
    if structured:
        return (text.strip()[:400] or "usage limit reached"), (reset if reset is not None else epoch), reset_text
    return message, epoch, reset_text


TASK_ID_RE = re.compile(r"<task-id>\s*([A-Za-z0-9_-]+)\s*</task-id>")


def _claude_jobs(record, jobs):
    """Keep `jobs` (id -> True) at the background commands and subagents that
    Claude Code still waits for. A job counts until its end was handed to the
    model: Claude then goes on by itself, so an end that is only queued
    (queue-operation) still means more work. Monitor events carry no status."""
    result = record.get("toolUseResult")
    if isinstance(result, dict):
        if result.get("backgroundTaskId"):
            jobs[str(result["backgroundTaskId"])] = True
        elif result.get("isAsync") and result.get("agentId"):
            jobs[str(result["agentId"])] = True
        elif result.get("task_id") and result.get("task_type"):  # TaskStop
            jobs.pop(str(result["task_id"]), None)
    text = ""
    if record.get("type") == "user":
        text = _text_of((record.get("message") or {}).get("content"))
    elif record.get("type") == "attachment":
        text = json.dumps(record.get("attachment"))
    if "<task-notification>" in text and "<status>" in text:
        for job in TASK_ID_RE.findall(text):
            jobs.pop(job, None)


def adapt_claude(records, since_ms=0):
    """Claude Code writes one record per content block. A record whose
    stop_reason is tool_use (also a text or thinking block before a tool call)
    means the turn runs on. A text record with end_turn/stop_sequence/max_tokens
    ends it. A thinking-only record or a missing stop_reason is undecided: the
    text record usually follows, so the caller waits and falls back to Herdr
    being idle for a stable period. Usage limits arrive as synthetic API-error
    records and end the turn. An answer that ends while a background command or
    subagent of this turn is open does not end it: Claude Code goes on when the
    job ends."""
    ev = _blank(readable=bool(records))
    ev["undecided"] = False
    ev["background_jobs"] = []
    last = None
    jobs = {}
    for record in records:
        stamp = _epoch_ms(record.get("timestamp"))
        if stamp is not None and stamp < since_ms:
            continue
        _claude_jobs(record, jobs)
        if record.get("type") not in ("user", "assistant"):
            continue
        last = record
        if stamp is not None:
            ev["last_activity_ms"] = max(ev["last_activity_ms"] or 0, stamp)
        message = record.get("message") if isinstance(record.get("message"), dict) else {}
        if record.get("type") == "assistant":
            text = _text_of(message.get("content"))
            synthetic = record.get("isApiErrorMessage") or message.get("model") == "<synthetic>"
            if synthetic:
                limit, epoch, reset_text = _claude_limit(record, text)
                if limit:
                    ev["limit"], ev["reset_epoch"], ev["reset_text"] = limit, epoch, reset_text
                else:
                    ev["failed"], ev["error"] = True, text[:400]
            elif text.strip():
                ev["last_answer"] = text.strip()
                ev["limit"] = None
            content = message.get("content")
            for block in content if isinstance(content, list) else []:
                if isinstance(block, dict) and block.get("type") == "tool_use":
                    tool_input = block.get("input") if isinstance(block.get("input"), dict) else {}
                    if "boss ask" in json.dumps(tool_input):
                        ev["asked"] = True
                    for key in ("file_path", "notebook_path", "path"):
                        if isinstance(tool_input.get(key), str) and block.get("name") in (
                                "Edit", "Write", "MultiEdit", "NotebookEdit"):
                            ev["files"].append(tool_input[key])
    if last is None:
        return ev
    message = last.get("message") if isinstance(last.get("message"), dict) else {}
    if last.get("type") == "user":
        ev["running"] = True
        return ev
    stop = message.get("stop_reason")
    synthetic = last.get("isApiErrorMessage") or message.get("model") == "<synthetic>"
    content = message.get("content")
    blocks = content if isinstance(content, list) else []
    has_tool = any(isinstance(b, dict) and b.get("type") == "tool_use" for b in blocks)
    has_text = bool(_text_of(content).strip())
    ev["background_jobs"] = list(jobs)
    if synthetic:
        ev["ended"] = True
    elif stop == "tool_use" or has_tool or jobs:
        ev["running"] = True
    elif stop in END_STOPS and has_text:
        ev["ended"] = True
    else:
        ev["undecided"] = True
    return ev


# --- Codex: ~/.codex/sessions/.../rollout-*.jsonl --------------------------

CODEX_DONE = {"task_complete", "turn_complete", "turn_completed", "response_completed"}


def adapt_codex(records, since_ms=0):
    ev = _blank(readable=bool(records))
    state = None
    for record in records:
        payload = record.get("payload") if isinstance(record.get("payload"), dict) else {}
        stamp = _epoch_ms(record.get("timestamp") or payload.get("timestamp"))
        if stamp is not None and stamp < since_ms:
            continue
        if stamp is not None:
            ev["last_activity_ms"] = max(ev["last_activity_ms"] or 0, stamp)
        kind = str(payload.get("type") or record.get("type") or "").lower()
        if kind in ("task_started", "turn_started"):
            state = "running"
            ev["limit"], ev["failed"], ev["error"] = None, False, None
        elif kind in CODEX_DONE:
            state = "ended"
            last_message = payload.get("last_agent_message")
            if isinstance(last_message, str) and last_message.strip():
                ev["last_answer"] = last_message.strip()
        elif kind == "turn_aborted":
            # An interrupted turn did not finish its work.
            state = "ended"
            ev["failed"], ev["error"] = True, "turn aborted: %s" % (payload.get("reason") or "no reason given")
        elif kind == "agent_message":
            text = str(payload.get("message") or "")
            if text.strip():
                ev["last_answer"] = text.strip()
        elif kind == "error":
            text = str(payload.get("message") or payload.get("error") or "")
            # The app-server protocol names the structured cause
            # (usageLimitExceeded); the wording is the fallback.
            info = json.dumps(payload.get("codex_error_info") or payload.get("codexErrorInfo") or "").lower()
            _apply_limit(ev, text)
            if not ev["limit"] and ("usagelimit" in info or "usage_limit" in info):
                ev["limit"] = text.strip()[:400] or "usage limit reached"
            if not ev["limit"]:
                ev["failed"], ev["error"] = True, text[:400]
            state = "ended"
        elif kind in ("patch_apply_begin", "patch_apply_end"):
            changes = payload.get("changes")
            if isinstance(changes, dict):
                ev["files"].extend(str(k) for k in changes)
            state = "running"
        elif kind in ("function_call", "custom_tool_call", "exec_command_begin", "mcp_tool_call_begin"):
            ev["files"].extend(re.findall(r"\*\*\* (?:Add|Update|Delete) File: ([^\\\"\n]+)", json.dumps(payload)))
            if "boss ask" in json.dumps(payload):
                ev["asked"] = True
            state = "running"
        elif kind in ("token_count", "agent_reasoning", "exec_command_end", "function_call_output",
                      "custom_tool_call_output"):
            if state == "ended":
                state = "running"
    ev["ended"] = state == "ended"
    ev["running"] = state == "running"
    return ev


# --- OpenCode: /api/session/<id>/message and /api/session/<id> -------------

def adapt_opencode(messages, session=None, since_ms=0):
    """messages: the message list of the OpenCode API (any order). The turn is
    over when an `idle` marker follows the prompt; its outcome tells whether
    it succeeded or failed (a provider error carries the message)."""
    ev = _blank(readable=isinstance(messages, list))
    if not isinstance(messages, list):
        return ev
    rows = sorted((m for m in messages if isinstance(m, dict)),
                  key=lambda m: _epoch_ms((m.get("time") or {}).get("created")) or 0)
    ended = None
    for message in rows:
        created = _epoch_ms((message.get("time") or {}).get("created")) or 0
        if created < since_ms:
            continue
        ev["last_activity_ms"] = max(ev["last_activity_ms"] or 0, created)
        kind = message.get("type")
        if kind == "assistant":
            text = _text_of(message.get("content"))
            if text.strip():
                ev["last_answer"] = text.strip()
            ended = None
            # Only a tool call counts; the reasoning of a worker often quotes
            # the instruction to use boss ask.
            for block in message.get("content") or []:
                if isinstance(block, dict) and block.get("type") in ("tool", "tool_use", "tool-call") \
                        and "boss ask" in json.dumps(block):
                    ev["asked"] = True
        elif kind == "user":
            ended = None
            ev["last_answer"] = ""
            ev["limit"] = None
            ev["failed"], ev["error"] = False, None
        elif kind == "idle":
            ended = message
    if ended is not None:
        ev["ended"] = True
        if ended.get("outcome") == "failed":
            error = ended.get("error") if isinstance(ended.get("error"), dict) else {}
            text = " ".join(str(error.get(k) or "") for k in ("type", "message"))
            _apply_limit(ev, text)
            if not ev["limit"]:
                ev["failed"], ev["error"] = True, text.strip()[:400]
    else:
        ev["running"] = True
    if isinstance(session, dict) and ev["last_activity_ms"] is None:
        ev["last_activity_ms"] = _epoch_ms((session.get("time") or {}).get("updated"))
    return ev


# --- dialog, question, classifier ------------------------------------------

def detect_dialog(text):
    """{"text", "remedy"} when pane text shows a dialog that needs input."""
    tail = "\n".join([line for line in (text or "").splitlines() if line.strip()][-14:])
    if not tail:
        return None
    for pattern, remedy in DIALOGS:
        if pattern.search(tail):
            return {"text": tail[-800:], "remedy": remedy}
    return None


NOTHING_OPEN_RE = re.compile(r"\bnothing(?:\s+is|\s+remains)?(?:\s+still)?\s+open\b", re.I)


def nothing_open(answer):
    """The explicit statement that an explore turn ends with when it has no
    question left."""
    return bool(NOTHING_OPEN_RE.search(answer or ""))


def looks_like_question(answer):
    lines = [line.strip().strip("*_` ") for line in (answer or "").splitlines() if line.strip()]
    return any(line.endswith("?") for line in lines[-8:])


def classify(ev):
    """Order of checks: crashed, dialog, limit, still running, question,
    finished. A limit message is checked before finished, because Claude ends
    the turn normally in that case.

    Returns {"outcome": one of OUTCOMES or None, "derived", "reason"}; None
    means the turn is still running."""
    # A record that says nothing about this turn (no entry after the prompt)
    # is as good as no record: Herdr decides and the outcome is marked derived.
    has_record = bool(ev.get("readable") and (ev.get("ended") or ev.get("running")))
    derived = not has_record
    if ev.get("crashed"):
        return {"outcome": "crashed", "derived": derived, "reason": ev.get("crash_reason") or "worker gone"}
    if ev.get("dialog"):
        return {"outcome": "dialog_open", "derived": derived, "reason": "dialog"}
    if ev.get("limit"):
        return {"outcome": "limit_reached", "derived": derived, "reason": ev["limit"]}
    if ev.get("failed") and ev.get("ended"):
        return {"outcome": "crashed", "derived": derived, "reason": ev.get("error") or "turn failed"}
    ended = ev.get("ended") if has_record else bool(ev.get("herdr_terminal"))
    # Herdr says idle, but the record shows a running turn: not finished.
    if has_record and ev.get("running") and not ev.get("ended"):
        return {"outcome": None, "derived": False, "reason": "record shows the turn running"}
    if not ended:
        return {"outcome": None, "derived": derived, "reason": "not ended"}
    present = ev.get("result_present", True) or (
        ev.get("accept_nothing_open") and nothing_open(ev.get("last_answer", "")))
    missing = ev.get("expect_result") and not present
    if missing and not ev.get("asked") and looks_like_question(ev.get("last_answer", "")):
        return {"outcome": "question", "derived": derived, "reason": "question in last answer"}
    return {"outcome": "finished", "derived": derived,
            "reason": "result missing" if missing else "ended", "missing_result": bool(missing)}


# --- proof that a skill ran ---------------------------------------------------------
#
# What each harness writes when a skill is invoked (checked against real records
# of Claude Code 2.1, Codex 0.179 and OpenCode 2.6):
#   Claude Code: a user record whose content holds <command-name>/skill</command-name>
#     (typed slash command), a meta user record "Base directory for this skill: .../skill",
#     or an assistant tool_use named Skill with input.skill. The same words in an
#     attachment, in the system prompt or in a text the worker wrote prove nothing.
#   Codex: no skill event. The worker reads .../skills/<name>/SKILL.md in a tool
#     call (function_call / custom_tool_call); the skill list in the developer
#     message names every skill and proves nothing.
#   OpenCode: an assistant content block {"type": "tool", "name": "skill"} whose
#     state.input.id is the skill name.

SKILL_COMMAND_RE = re.compile(r"<command-name>\s*/?([A-Za-z0-9_:.-]+)\s*</command-name>")
SKILL_BASE_RE = re.compile(r"Base directory for this skill:\s*\S*?([A-Za-z0-9_.-]+)\s*(?:\n|$)")
SKILL_PATH_RE = re.compile(r"skills/([A-Za-z0-9_.-]+)/SKILL\.md")


def skills_claude(records, since_ms=0):
    found, seen = [], False
    for record in records:
        stamp = _epoch_ms(record.get("timestamp"))
        if stamp is not None and stamp < since_ms:
            continue
        kind = record.get("type")
        if kind not in ("user", "assistant"):
            continue
        seen = True
        message = record.get("message") if isinstance(record.get("message"), dict) else {}
        content = message.get("content")
        if kind == "user":
            text = _text_of(content) if not isinstance(content, str) else content
            if record.get("isMeta"):
                found += SKILL_BASE_RE.findall(text)
            else:
                found += [m.rsplit(":", 1)[-1] for m in SKILL_COMMAND_RE.findall(text)]
        else:
            for block in content if isinstance(content, list) else []:
                if isinstance(block, dict) and block.get("type") == "tool_use" and block.get("name") == "Skill":
                    tool_input = block.get("input") if isinstance(block.get("input"), dict) else {}
                    if isinstance(tool_input.get("skill"), str):
                        found.append(tool_input["skill"].rsplit(":", 1)[-1])
    return {"readable": seen, "invoked": sorted(set(found))}


def skills_codex(records, since_ms=0):
    found, seen = [], False
    for record in records:
        payload = record.get("payload") if isinstance(record.get("payload"), dict) else {}
        stamp = _epoch_ms(record.get("timestamp") or payload.get("timestamp"))
        if stamp is not None and stamp < since_ms:
            continue
        kind = str(payload.get("type") or "").lower()
        if kind in ("task_started", "turn_started", "task_complete", "agent_message") or \
                record.get("type") == "response_item":
            seen = True
        if kind in ("function_call", "custom_tool_call"):
            body = json.dumps(payload.get("input") if payload.get("input") is not None
                              else payload.get("arguments"))
            found += SKILL_PATH_RE.findall(body)
    return {"readable": seen, "invoked": sorted(set(found))}


def skills_opencode(messages, since_ms=0):
    if not isinstance(messages, list):
        return {"readable": False, "invoked": []}
    found, seen = [], False
    for message in messages:
        if not isinstance(message, dict):
            continue
        created = _epoch_ms((message.get("time") or {}).get("created")) or 0
        if created < since_ms:
            continue
        seen = True
        if message.get("type") != "assistant":
            continue
        for block in message.get("content") or []:
            if isinstance(block, dict) and block.get("type") == "tool" and block.get("name") == "skill":
                state = block.get("state") if isinstance(block.get("state"), dict) else {}
                tool_input = state.get("input") if isinstance(state.get("input"), dict) else {}
                if isinstance(tool_input.get("id"), str):
                    found.append(tool_input["id"])
    return {"readable": seen, "invoked": sorted(set(found))}


def skill_proof(result, name):
    """verified | not_run | unverifiable for one skill. Never verified without a
    readable record that shows the invocation."""
    if name in (result.get("invoked") or []):
        return "verified"
    return "not_run" if result.get("readable") else "unverifiable"


def read_skills(kind, session_id, since_ms, root=""):
    """Skills invoked since a prompt, from the record of a Claude Code or Codex
    session on disk."""
    ev = _find_record(kind, session_id, root)
    if ev is None:
        return {"readable": False, "invoked": []}
    records = parse_jsonl(ev)
    return (skills_claude if kind == "claude" else skills_codex)(records, since_ms)


# --- progress, retries --------------------------------------------------------

class Progress:
    """Standstill and long-turn notice from a signature of the signals.

    `observe(now_ms, signature)`: any change of the signature is progress. The
    clock is a parameter, so tests run with a fake clock."""

    def __init__(self, start_ms, standstill_ms, notice_ms):
        self.start_ms = start_ms
        self.last_progress_ms = start_ms
        self.standstill_ms = standstill_ms
        self.notice_ms = notice_ms
        self.signature = None
        self.notice_sent = False
        self.reported_standstill = False

    def observe(self, now_ms, signature):
        if signature != self.signature:
            if self.signature is not None:
                self.last_progress_ms = now_ms
            self.signature = signature
        return self.status(now_ms)

    def status(self, now_ms):
        stalled = now_ms - self.last_progress_ms >= self.standstill_ms
        if not stalled:
            self.reported_standstill = False
        return {
            "standstill": stalled,
            "resumed": False,
            "last_progress_ms": self.last_progress_ms,
            "idle_ms": now_ms - self.last_progress_ms,
            "notice_due": (not self.notice_sent and now_ms - self.start_ms >= self.notice_ms
                           and not stalled),
        }

    def mark_notice(self):
        self.notice_sent = True


class ReadRetry:
    """Failed reads are retried with growing intervals; only a source that
    keeps failing for `fail_ms` is a stop."""

    STEPS_MS = (1000, 2000, 4000, 8000, 15000, 30000)

    def __init__(self, fail_ms):
        self.fail_ms = fail_ms
        self.first_failure = {}
        self.count = {}
        self.error = {}

    def ok(self, source):
        self.first_failure.pop(source, None)
        self.count.pop(source, None)

    def fail(self, source, now_ms, error=""):
        self.first_failure.setdefault(source, now_ms)
        self.count[source] = self.count.get(source, 0) + 1
        self.error[source] = error
        step = self.STEPS_MS[min(self.count[source] - 1, len(self.STEPS_MS) - 1)]
        return {"retry_in_ms": step, "lasting": now_ms - self.first_failure[source] >= self.fail_ms,
                "source": source, "error": error}


# --- leftover processes, late files ------------------------------------------

def own_processes(rows, roots, recorded, project):
    """Split live processes into those that provably belong to the worker and
    the others. Own: descends from a root pid (the worker's pane process) or
    was recorded as its child during the turn, and its working directory is
    inside the project. rows: [{pid, ppid, cwd, command, etime_s}]."""
    by_pid = {int(r["pid"]): r for r in rows}
    roots = {int(r) for r in roots or []}
    recorded = {int(r) for r in recorded or []}

    def descends(pid):
        seen = set()
        while pid in by_pid and pid not in seen:
            if pid in roots:
                return True
            seen.add(pid)
            pid = int(by_pid[pid].get("ppid") or 0)
        return pid in roots

    root = os.path.realpath(project) if project else ""
    own, foreign = [], []
    for row in rows:
        pid = int(row["pid"])
        if pid in roots:
            continue
        cwd = os.path.realpath(row.get("cwd") or "") if row.get("cwd") else ""
        inside = bool(root and cwd and (cwd == root or cwd.startswith(root + os.sep)))
        if (descends(pid) or pid in recorded) and inside:
            own.append(row)
        else:
            foreign.append(row)
    return own, foreign


def attribute_late_files(files, turn):
    """Files that changed after a turn was recorded as ended.

    turn: {change, started_ms, next_start_ms|None, session_files: [...],
    operator_paths: [...]}. A path is the worker's when it lies in the change
    directory or is named in the session record, was written inside the time
    window (turn start up to the next worker start) and the operator has no
    change for it. Contradicting signals make it foreign."""
    owned, foreign = [], []
    change_dir = "openspec/changes/%s/" % turn.get("change", "")
    named = set(turn.get("session_files") or [])
    operator = set(turn.get("operator_paths") or [])
    start = turn.get("started_ms") or 0
    end = turn.get("next_start_ms")
    for entry in files:
        path, mtime = entry["path"], entry.get("mtime_ms") or 0
        in_window = mtime >= start and (end is None or mtime <= end)
        by_place = bool(turn.get("change")) and path.startswith(change_dir)
        by_record = path in named
        if path in operator or not in_window or not (by_place or by_record):
            foreign.append(entry)
        else:
            owned.append(entry)
    return owned, foreign


# --- process tree, records on disk ------------------------------------------

def parse_cputime(text):
    """[[dd-]hh:]mm:ss[.ff] as seconds."""
    text = (text or "").strip()
    days = 0
    if "-" in text:
        day, text = text.split("-", 1)
        days = _int(day) or 0
    seconds = 0.0
    for part in text.split(":"):
        try:
            seconds = seconds * 60 + float(part)
        except ValueError:
            return 0.0
    return days * 86400 + seconds


def parse_ps(text):
    """`ps -axo pid=,ppid=,cputime=,etime=,command=` rows."""
    rows = []
    for line in text.splitlines():
        parts = line.split(None, 4)
        if len(parts) < 4 or not parts[0].isdigit() or not parts[1].isdigit():
            continue
        rows.append({"pid": int(parts[0]), "ppid": int(parts[1]),
                     "cpu_s": parse_cputime(parts[2]), "etime_s": parse_cputime(parts[3]),
                     "command": parts[4] if len(parts) > 4 else ""})
    return rows


def descendants(rows, roots):
    """Rows below the roots (the roots themselves excluded)."""
    children = {}
    for row in rows:
        children.setdefault(row["ppid"], []).append(row)
    out, stack, seen = [], list(roots), set(roots)
    while stack:
        for row in children.get(stack.pop(), []):
            if row["pid"] not in seen:
                seen.add(row["pid"])
                out.append(row)
                stack.append(row["pid"])
    return out


def session_pids(rows, session):
    """Pids whose environment names the OpenCode session: /proc where it exists,
    else ps, which hides the environment of macOS system programs."""
    import subprocess
    marker = "OPENCODE_SESSION_ID=" + session
    if os.path.isdir("/proc/self"):
        found = set()
        for row in rows:
            try:
                with open("/proc/%d/environ" % row["pid"], "rb") as handle:
                    if marker.encode() in handle.read().split(b"\0"):
                        found.add(row["pid"])
            except OSError:
                pass
        return found
    try:
        out = subprocess.run(["ps", "-Eaxww", "-o", "pid=,command="],
                             capture_output=True, text=True, errors="replace", timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return set()
    parts = (line.split() for line in out.splitlines())
    return {int(p[0]) for p in parts if p and p[0].isdigit() and marker in p[1:]}


def process_cwds(pids):
    """Working directories by pid: /proc where it exists, else lsof."""
    import subprocess
    cwds = {}
    for pid in pids:
        try:
            cwds[pid] = os.readlink("/proc/%d/cwd" % pid)
        except OSError:
            pass
    missing = [pid for pid in pids if pid not in cwds]
    if missing:
        try:
            out = subprocess.run(["lsof", "-a", "-d", "cwd", "-Fpn", "-p", ",".join(map(str, missing))],
                                 capture_output=True, text=True, timeout=10).stdout
        except (OSError, subprocess.SubprocessError):
            out = ""
        current = None
        for line in out.splitlines():
            if line.startswith("p") and line[1:].isdigit():
                current = int(line[1:])
            elif line.startswith("n") and current is not None:
                cwds[current] = line[1:]
    return cwds


def _find_record(kind, session_id, root=""):
    """Text (tail) of the record of a worker session, or None."""
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import boss_model
    if kind == "claude":
        root = root or os.environ.get("BOSS_CLAUDE_PROJECTS_DIR") or os.path.join(
            os.path.expanduser("~"), ".claude", "projects")
        if not session_id or not os.path.isdir(root):
            return None
        found = boss_model.claude_candidates(root, None, session_id)
    else:
        root = root or os.environ.get("BOSS_CODEX_SESSIONS_DIR") or os.path.join(
            os.path.expanduser("~"), ".codex", "sessions")
        if not session_id or not os.path.isdir(root):
            return None
        found = boss_model.codex_candidates(root, None, session_id)
    if not found:
        return None
    try:
        size = os.path.getsize(found[0])
        with open(found[0], "rb") as handle:
            handle.seek(max(0, size - 4 * 1024 * 1024))
            return handle.read().decode("utf-8", "replace")
    except OSError:
        return None


def read_record(kind, session_id, since_ms, root=""):
    """Find the record of a worker session on disk and adapt its tail."""
    import glob
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import boss_model
    if kind == "claude":
        root = root or os.environ.get("BOSS_CLAUDE_PROJECTS_DIR") or os.path.join(
            os.path.expanduser("~"), ".claude", "projects")
        if not session_id or not os.path.isdir(root):
            return dict(_blank(), path=None)
        found = boss_model.claude_candidates(root, None, session_id)
    else:
        root = root or os.environ.get("BOSS_CODEX_SESSIONS_DIR") or os.path.join(
            os.path.expanduser("~"), ".codex", "sessions")
        if not session_id or not os.path.isdir(root):
            return dict(_blank(), path=None)
        found = boss_model.codex_candidates(root, None, session_id)
    del glob
    if not found:
        return dict(_blank(), path=None)
    path = found[0]
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as handle:
            handle.seek(max(0, size - 4 * 1024 * 1024))
            text = handle.read().decode("utf-8", "replace")
        mtime = int(os.path.getmtime(path) * 1000)
    except OSError:
        return dict(_blank(), path=path)
    records = parse_jsonl(text)
    ev = (adapt_claude if kind == "claude" else adapt_codex)(records, since_ms)
    ev["path"] = path
    ev["mtime_ms"] = mtime
    ev["size"] = size
    return ev


# --- command line ---------------------------------------------------------------

def _load_json(text, default=None):
    try:
        return json.loads(text)
    except ValueError:
        return default


def main(argv):
    if not argv:
        print(__doc__)
        return 2
    command, rest = argv[0], argv[1:]
    data = sys.stdin.read()
    if command == "adapt":
        since = 0
        if "--since-ms" in rest:
            since = _int(rest[rest.index("--since-ms") + 1]) or 0
        kind = rest[0] if rest else ""
        if kind == "claude":
            ev = adapt_claude(parse_jsonl(data), since)
        elif kind == "codex":
            ev = adapt_codex(parse_jsonl(data), since)
        elif kind == "opencode":
            parsed = _load_json(data, {})
            messages = parsed.get("messages") if isinstance(parsed, dict) else parsed
            session = parsed.get("session") if isinstance(parsed, dict) else None
            ev = adapt_opencode(messages, session, since)
        else:
            print(json.dumps({"error": "unknown kind"}))
            return 2
        print(json.dumps(ev))
        return 0
    if command == "read":
        # read <claude|codex> <session-id> [--since-ms N]; no stdin needed
        since = _int(rest[rest.index("--since-ms") + 1]) if "--since-ms" in rest else 0
        print(json.dumps(read_record(rest[0], rest[1] if len(rest) > 1 else "", since or 0)))
        return 0
    if command == "skills":
        # skills <claude|codex|opencode> [--since-ms N]: record on stdin (opencode: message list)
        since = _int(rest[rest.index("--since-ms") + 1]) if "--since-ms" in rest else 0
        kind = rest[0] if rest else ""
        if kind == "opencode":
            parsed = _load_json(data, [])
            messages = parsed.get("messages") if isinstance(parsed, dict) else parsed
            print(json.dumps(skills_opencode(messages, since or 0)))
        elif kind in ("claude", "codex"):
            print(json.dumps((skills_claude if kind == "claude" else skills_codex)(parse_jsonl(data), since or 0)))
        else:
            print(json.dumps({"error": "unknown kind"}))
            return 2
        return 0
    if command == "skills-read":
        since = _int(rest[rest.index("--since-ms") + 1]) if "--since-ms" in rest else 0
        print(json.dumps(read_skills(rest[0], rest[1] if len(rest) > 1 else "", since or 0)))
        return 0
    if command == "skill-proof":
        # skill-proof <name>: skills result on stdin
        print(skill_proof(_load_json(data, {}) or {}, rest[0] if rest else ""))
        return 0
    if command == "nothing-open":
        print("true" if nothing_open(data) else "false")
        return 0
    if command == "tree":
        # tree --roots 1,2 [--cwd] ; ps rows on stdin
        roots = [int(x) for x in rest[rest.index("--roots") + 1].split(",") if x.isdigit()] if "--roots" in rest else []
        table = parse_ps(data)
        rows = descendants(table, roots)
        if "--session" in rest:
            seeds = session_pids(table, rest[rest.index("--session") + 1])
            have = {r["pid"] for r in rows} | set(roots)
            for row in [r for r in table if r["pid"] in seeds] + descendants(table, list(seeds)):
                if row["pid"] not in have:
                    have.add(row["pid"])
                    rows.append(row)
        if "--also" in rest:
            also = {int(x) for x in rest[rest.index("--also") + 1].split(",") if x.isdigit()}
            have = {r["pid"] for r in rows}
            rows += [r for r in table if r["pid"] in also and r["pid"] not in have]
        if "--cwd" in rest:
            cwds = process_cwds([r["pid"] for r in rows])
            for row in rows:
                row["cwd"] = cwds.get(row["pid"], "")
        print(json.dumps({"pids": [r["pid"] for r in rows],
                          "cpu_s": sum(r["cpu_s"] for r in rows), "rows": rows}))
        return 0
    if command == "classify":
        print(json.dumps(classify(_load_json(data, {}) or {})))
        return 0
    if command == "dialog":
        print(json.dumps(detect_dialog(data)))
        return 0
    if command == "own-processes":
        req = _load_json(data, {}) or {}
        own, foreign = own_processes(req.get("rows", []), req.get("roots", []),
                                     req.get("recorded", []), req.get("project", ""))
        print(json.dumps({"own": own, "foreign": foreign}))
        return 0
    if command == "late-files":
        req = _load_json(data, {}) or {}
        turn = req.get("turn", {})
        root = os.path.realpath(req.get("project", "")) if req.get("project") else ""
        named = []
        for path in turn.get("session_files") or []:
            full = os.path.realpath(path) if os.path.isabs(path) else path
            named.append(os.path.relpath(full, root) if root and os.path.isabs(full) and full.startswith(root + os.sep) else path)
        turn = dict(turn, session_files=named)
        owned, foreign = attribute_late_files(req.get("files", []), turn)
        print(json.dumps({"owned": owned, "foreign": foreign}))
        return 0
    print(json.dumps({"error": "unknown command"}))
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
