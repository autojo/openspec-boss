#!/usr/bin/env python3
"""boss-model -- read-only model and usage adapters for the boss runtime.

A native agent reports its model in the session record the harness writes
while it works (or through the OpenCode session API). This module reads that
record after the first answer and reports what it found, without ever starting
or prompting an agent itself.

Usage:
  boss_model.py native-confirm --runner <json> --state <state-file|-> \
      [--since <iso>] [--session-id <id>] [--claude-dir <dir>] \
      [--codex-dir <dir>] [--json]
  boss_model.py session-settle --session-id <id> [--since-ms <ms>] \
      [--codex-dir <dir>]

The Codex adapter reads read-only JSONL session rollouts from --codex-dir
(overridable with BOSS_CODEX_SESSIONS_DIR, default ~/.codex/sessions) and
otherwise the read-only ~/.codex/state*.sqlite threads table. It never writes
either store. session-settle reads a bounded tail of the bound rollout and
reports the last record timestamp/type and turn-completion markers for the
Codex settlement guard.

Output is one compact JSON object on stdout:
  {status, source, model, effort, seen, cost_usd, tokens, message}

status is one of:
  confirmed     a record named the declared model (and effort when declared)
  mismatch      a record named another model or effort
  unverifiable  no readable record, an unknown format or an unsupported kind

The adapters are read-only. They never send a prompt and never write the
agent's store.
"""

from __future__ import annotations

import argparse
import fnmatch
import glob
import json
import os
import re
import sqlite3
import subprocess
import sys
import time


def result(status: str, **fields) -> dict:
    base = {
        "status": status,
        "source": None,
        "model": None,
        "effort": None,
        "seen": [],
        "cost_usd": None,
        "tokens": None,
        "unpinned": False,
        "effort_status": None,
        "model_switched": [],
        "message": "",
    }
    base.update(fields)
    return base


def epoch_of_iso(value: str) -> float | None:
    if not value:
        return None
    try:
        return time.mktime(time.strptime(value[:19], "%Y-%m-%dT%H:%M:%S"))
    except (ValueError, OverflowError):
        return None


def read_runner(path: str, raw: str = "") -> dict:
    if raw:
        try:
            data = json.loads(raw)
            return data if isinstance(data, dict) else {}
        except json.JSONDecodeError:
            return {}
    if not path or path == "-":
        return {}
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, json.JSONDecodeError):
        return {}


def read_state(path: str) -> dict:
    return read_runner(path)


def model_name(value) -> str | None:
    if value is None:
        return None
    if isinstance(value, str):
        return value.strip() or None
    if isinstance(value, dict):
        for key in ("id", "modelID", "modelId", "model", "name"):
            if value.get(key):
                return str(value[key])
    return None


def is_synthetic(record: dict) -> bool:
    if record.get("isSynthetic") is True or record.get("synthetic") is True:
        return True
    kind = str(record.get("type") or "").lower()
    if kind in ("summary", "system"):
        return True
    message = record.get("message")
    if isinstance(message, dict):
        if message.get("model") == "<synthetic>":
            return True
        if message.get("isSynthetic") is True:
            return True
        content = message.get("content")
        if isinstance(content, str) and "<synthetic>" in content:
            return True
    text = json.dumps(record)
    return "<synthetic>" in text


def token_total(usage: dict) -> int | None:
    if not isinstance(usage, dict):
        return None
    total = 0
    found = False
    for key in (
        "input_tokens",
        "output_tokens",
        "cache_creation_input_tokens",
        "cache_read_input_tokens",
        "inputTokens",
        "outputTokens",
        "input",
        "output",
        "total",
    ):
        value = usage.get(key)
        if isinstance(value, (int, float)):
            total += int(value)
            found = True
    return total if found else None


def claude_candidates(root: str, since: float | None, session_id: str | None = None) -> list[str]:
    files: list[tuple[float, str]] = []
    for path in glob.iglob(os.path.join(root, "**", "*.jsonl"), recursive=True):
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            continue
        if session_id is None and since is not None and mtime + 1 < since:
            continue
        files.append((mtime, path))
    files.sort(reverse=True)
    candidates = [path for _, path in files]
    if not session_id:
        return candidates
    return [path for path in candidates if claude_transcript_matches(path, session_id)]


def claude_transcript_matches(path: str, session_id: str) -> bool:
    """True when the transcript belongs to the Herdr agent session id."""
    stem = os.path.splitext(os.path.basename(path))[0]
    if stem == session_id:
        return True
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(record, dict):
                    continue
                for key in ("sessionId", "session_id"):
                    if str(record.get(key) or "") == session_id:
                        return True
    except OSError:
        return False
    return False


def read_claude_record(root: str, since: float | None, session_id: str | None = None) -> dict:
    """Read the Claude transcript that names a model.

    With a known Herdr agent session id the transcript belonging to that
    session is used, even when unrelated newer transcripts exist. Without a
    session id the newest transcript since dispatch is the fallback.

    A transcript records the model per assistant message. A long session can
    contain a secondary model and `<synthetic>` entries; synthetic entries are
    ignored, the most frequent remaining model is the main model and every
    other model is reported as seen.
    """
    if not root or not os.path.isdir(root):
        return result("unverifiable", message=f"no Claude transcript directory at {root or '~/.claude/projects'}")
    candidates = claude_candidates(root, since, session_id)
    if session_id and not candidates:
        return result(
            "unverifiable",
            source="claude_transcript",
            message=f"no Claude transcript for session {session_id}",
        )
    for path in candidates:
        counts: dict[str, int] = {}
        order: list[str] = []
        tokens = 0
        has_tokens = False
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                for line in handle:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        record = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if not isinstance(record, dict) or is_synthetic(record):
                        continue
                    message = record.get("message")
                    name = None
                    if isinstance(message, dict):
                        name = model_name(message.get("model"))
                    if not name:
                        name = model_name(record.get("model"))
                    if not name:
                        continue
                    counts[name] = counts.get(name, 0) + 1
                    if name not in order:
                        order.append(name)
                    usage = {}
                    if isinstance(message, dict):
                        usage = message.get("usage") or {}
                    elif isinstance(record.get("usage"), dict):
                        usage = record["usage"]
                    total = token_total(usage)
                    if total is not None:
                        tokens += total
                        has_tokens = True
        except OSError as exc:
            return result("unverifiable", message=f"cannot read {path}: {exc}")
        if not counts:
            continue
        main = max(order, key=lambda name: counts.get(name, 0))
        return result(
            "confirmed",
            source="claude_transcript",
            model=main,
            seen=order,
            tokens=tokens if has_tokens else None,
            message=f"read {sum(counts.values())} model entries from {path}",
        )
    return result("unverifiable", source="claude_transcript", message="no Claude transcript with a model entry")


# --- Codex session records -------------------------------------------------
# Codex writes thread metadata either as JSONL session rollouts under
# ~/.codex/sessions/<date>/ or in a local state database with a threads table.
# Both readers below are bounded, read-only and version-tolerant: an unknown
# layout, an unreadable file or a missing field yields "unverifiable", never a
# fabricated confirmation.

CODEX_MAX_FILES = 2000
CODEX_MAX_FILE_BYTES = 4 * 1024 * 1024
CODEX_MAX_LINES = 20000
CODEX_META_LINES = 40
CODEX_SETTLE_TAIL_BYTES = 512 * 1024
CODEX_SETTLE_TAIL_LINES = 5000
CODEX_TURN_COMPLETE_TYPES = {
    "task_complete",
    "turn_complete",
    "turn_completed",
    "turn_aborted",
    "response_completed",
}


def codex_model_fields(container: dict) -> tuple[str | None, str | None]:
    model = model_name(container.get("model"))
    if not model:
        model = model_name(container.get("model_id"))
    effort = None
    for key in ("effort", "reasoning_effort", "model_reasoning_effort"):
        value = container.get(key)
        if isinstance(value, str) and value.strip():
            effort = value.strip()
            break
    return model, effort


def codex_tokens(record: dict, payload: dict) -> int | None:
    total = None
    for container in (payload, record):
        if not isinstance(container, dict):
            continue
        for key in ("total_token_usage", "token_usage", "usage"):
            usage = container.get(key)
            if isinstance(usage, dict):
                value = usage.get("total_tokens")
                if isinstance(value, (int, float)):
                    total = int(value)
                else:
                    value = token_total(usage)
                    if value is not None:
                        total = value
        info = container.get("info")
        if isinstance(info, dict) and isinstance(info.get("total_token_usage"), dict):
            usage = info["total_token_usage"]
            value = usage.get("total_tokens")
            if isinstance(value, (int, float)):
                total = int(value)
            else:
                value = token_total(usage)
                if value is not None:
                    total = value
    return total


def _codex_file_records(path: str, max_lines: int, max_bytes: int):
    read_bytes = 0
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            for lineno, line in enumerate(handle):
                if lineno >= max_lines or read_bytes >= max_bytes:
                    break
                read_bytes += len(line)
                line = line.strip()
                if not line:
                    continue
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(record, dict):
                    yield record
    except OSError:
        return


def codex_file_ids(path: str) -> set[str]:
    ids: set[str] = set()
    for record in _codex_file_records(path, CODEX_META_LINES, 256 * 1024):
        kind = str(record.get("type") or "").lower()
        payload = record.get("payload")
        if not isinstance(payload, dict):
            payload = {}
        for container in (record, payload):
            for key in ("session_id", "thread_id"):
                value = container.get(key)
                if value:
                    ids.add(str(value))
        if kind in ("session_meta", "thread_meta", "session"):
            for container in (record, payload):
                value = container.get("id")
                if value:
                    ids.add(str(value))
    return ids


def codex_path_matches_session(path: str, session_id: str) -> bool:
    stem = os.path.splitext(os.path.basename(path))[0]
    return stem == session_id or stem.endswith("-" + session_id)


def codex_candidates(root: str, since: float | None, session_id: str | None = None) -> list[str]:
    files: list[tuple[float, str]] = []
    considered = 0
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            if not name.endswith(".jsonl"):
                continue
            considered += 1
            if considered > CODEX_MAX_FILES:
                break
            path = os.path.join(dirpath, name)
            try:
                mtime = os.path.getmtime(path)
            except OSError:
                continue
            if session_id is None and since is not None and mtime + 1 < since:
                continue
            files.append((mtime, path))
        if considered > CODEX_MAX_FILES:
            break
    files.sort(reverse=True)
    candidates = [path for _, path in files]
    if not session_id:
        return candidates
    matched = []
    for path in candidates:
        if codex_path_matches_session(path, session_id) or session_id in codex_file_ids(path):
            matched.append(path)
    return matched


def read_codex_jsonl_record(root: str, since: float | None, session_id: str | None = None) -> dict:
    if not root or not os.path.isdir(root):
        return result("unverifiable", source="codex_session",
                      message=f"no Codex session directory at {root or '~/.codex/sessions'}")
    candidates = codex_candidates(root, since, session_id)
    if session_id and not candidates:
        return result(
            "unverifiable",
            source="codex_session",
            message=f"no Codex session record for session {session_id}",
        )
    for path in candidates:
        counts: dict[str, int] = {}
        order: list[str] = []
        effort: str | None = None
        tokens: int | None = None
        latest_setting_model: str | None = None
        latest_setting_effort: str | None = None
        for record in _codex_file_records(path, CODEX_MAX_LINES, CODEX_MAX_FILE_BYTES):
            payload = record.get("payload")
            if not isinstance(payload, dict):
                payload = {}
            model = None
            record_effort = None
            containers = [payload, record]
            thread_settings = payload.get("thread_settings")
            if isinstance(thread_settings, dict):
                containers.insert(0, thread_settings)
            for container in containers:
                found_model, found_effort = codex_model_fields(container)
                if found_model and not model:
                    model = found_model
                if found_effort and not record_effort:
                    record_effort = found_effort
            if model:
                counts[model] = counts.get(model, 0) + 1
                if model not in order:
                    order.append(model)
            if record_effort:
                effort = record_effort
            record_type = str(record.get("type") or "").lower()
            payload_type = str(payload.get("type") or "").lower()
            if model and (record_type == "turn_context" or payload_type == "thread_settings_applied"):
                latest_setting_model = model
                if record_effort:
                    latest_setting_effort = record_effort
            found_tokens = codex_tokens(record, payload)
            if found_tokens is not None:
                tokens = found_tokens
        if not counts:
            continue
        main = latest_setting_model or max(order, key=lambda name: counts.get(name, 0))
        if latest_setting_effort:
            effort = latest_setting_effort
        return result(
            "confirmed",
            source="codex_session",
            model=main,
            effort=effort,
            seen=order,
            tokens=tokens,
            message=f"read {sum(counts.values())} model entries from {path}",
        )
    return result("unverifiable", source="codex_session", message="no Codex session record with a model entry")


def _codex_settle_epoch_ms(value) -> int | None:
    """Parse a Codex JSONL timestamp as epoch milliseconds."""
    if value is None:
        return None
    if isinstance(value, (int, float)):
        number = float(value)
        if number > 1e17:
            number /= 1e6
        elif number > 1e14:
            number /= 1e3
        elif number > 1e11:
            pass
        else:
            number *= 1000.0
        return int(number)
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return None
        try:
            number = float(text)
        except ValueError:
            try:
                import datetime

                parsed = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
                if parsed.tzinfo is None:
                    parsed = parsed.replace(tzinfo=datetime.timezone.utc)
                return int(parsed.timestamp() * 1000)
            except (ValueError, OverflowError):
                return None
        if number > 1e17:
            number /= 1e6
        elif number > 1e14:
            number /= 1e3
        elif number > 1e11:
            pass
        else:
            number *= 1000.0
        return int(number)
    return None


def _codex_tail_records(path: str, max_bytes: int, max_lines: int):
    """Yield up to max_lines parsed records from the bounded tail of a file."""
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as handle:
            if size > max_bytes:
                handle.seek(size - max_bytes)
            data = handle.read(max_bytes)
    except OSError:
        return
    lines = data.decode("utf-8", errors="replace").splitlines()
    if size > max_bytes and lines:
        # The first line may be cut in the middle of a record.
        lines = lines[1:]
    for line in lines[-max_lines:]:
        line = line.strip()
        if not line:
            continue
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(record, dict):
            yield record


def read_codex_settle_evidence(root: str, session_id: str, since_ms: int = 0) -> dict:
    """Read bounded activity and turn-completion evidence from a Codex rollout.

    The reader is read-only and never fabricates evidence: an absent directory,
    an unbound session or an unreadable file is reported as readable=False so
    the runtime can fall back to its existing Herdr behaviour.
    """
    base = {
        "status": "unreadable",
        "source": "codex_session",
        "readable": False,
        "session_id": session_id or None,
        "path": None,
        "last_activity_ms": None,
        "last_record_type": None,
        "last_payload_type": None,
        "turn_complete": False,
        "turn_complete_ms": None,
        "records": 0,
        "message": "",
    }
    if not root or not os.path.isdir(root):
        base["message"] = f"no Codex session directory at {root or '~/.codex/sessions'}"
        return base
    since_s = (since_ms / 1000.0) if since_ms and since_ms > 0 else None
    if session_id:
        candidates = codex_candidates(root, None, session_id)
    else:
        candidates = codex_candidates(root, since_s, None)
    if session_id and not candidates:
        base["message"] = f"no Codex session record for session {session_id}"
        return base
    if not candidates:
        base["message"] = "no Codex session record updated for the turn"
        return base
    best = None
    for path in candidates[:5]:
        try:
            mtime_ms = int(os.path.getmtime(path) * 1000)
        except OSError:
            continue
        last_activity_ms = None
        last_record_type = None
        last_payload_type = None
        turn_complete_ms = None
        records = 0
        for record in _codex_tail_records(path, CODEX_SETTLE_TAIL_BYTES, CODEX_SETTLE_TAIL_LINES):
            records += 1
            payload = record.get("payload")
            if not isinstance(payload, dict):
                payload = {}
            stamp = None
            for container in (record, payload):
                for key in ("timestamp", "time", "created_at", "updated_at"):
                    if stamp is None and key in container:
                        stamp = _codex_settle_epoch_ms(container.get(key))
                if stamp is not None:
                    break
            record_type = str(record.get("type") or "").lower() or None
            payload_type = str(payload.get("type") or "").lower() or None
            last_record_type = record_type or last_record_type
            last_payload_type = payload_type or last_payload_type
            if stamp is not None and (last_activity_ms is None or stamp > last_activity_ms):
                last_activity_ms = stamp
            if (record_type in CODEX_TURN_COMPLETE_TYPES
                    or payload_type in CODEX_TURN_COMPLETE_TYPES):
                marker_ms = stamp if stamp is not None else mtime_ms
                if since_ms <= 0 or marker_ms >= since_ms:
                    if turn_complete_ms is None or marker_ms > turn_complete_ms:
                        turn_complete_ms = marker_ms
        if last_activity_ms is None or mtime_ms > last_activity_ms:
            last_activity_ms = mtime_ms
        candidate = {
            **base,
            "status": "readable",
            "readable": True,
            "path": path,
            "last_activity_ms": last_activity_ms,
            "last_record_type": last_record_type,
            "last_payload_type": last_payload_type,
            "turn_complete": turn_complete_ms is not None,
            "turn_complete_ms": turn_complete_ms,
            "records": records,
            "message": f"read {records} records from {path}",
        }
        if best is None or (candidate.get("last_activity_ms") or 0) > (best.get("last_activity_ms") or 0):
            best = candidate
    if best is None:
        base["message"] = "no readable Codex session record"
        return base
    return best


def _codex_epoch(value) -> float | None:
    if value is None:
        return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    if number > 1e12:
        number /= 1000.0
    return number


def read_codex_sqlite_record(base_dir: str, since: float | None, session_id: str | None = None) -> dict:
    if not base_dir or not os.path.isdir(base_dir):
        return result("unverifiable", source="codex_thread_record", message="no Codex state directory")
    paths = [p for p in glob.glob(os.path.join(base_dir, "state*.sqlite")) if os.path.isfile(p)]
    paths.sort(key=lambda p: os.path.getmtime(p), reverse=True)
    for path in paths:
        con = None
        try:
            con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=0.5)
            columns = {row[1] for row in con.execute("PRAGMA table_info(threads)")}
            if not {"id", "model"} <= columns:
                continue
            wanted = [c for c in ("id", "model", "reasoning_effort", "updated_at", "created_at", "tokens_used")
                      if c in columns]
            order_col = "updated_at" if "updated_at" in columns else (
                "created_at" if "created_at" in columns else "rowid"
            )
            statement = f"SELECT {', '.join(wanted)} FROM threads"
            params: tuple = ()
            if session_id:
                statement += " WHERE id = ?"
                params = (session_id,)
            statement += f" ORDER BY {order_col} DESC LIMIT 20"
            rows = con.execute(statement, params).fetchall()
            for row in rows:
                info = dict(zip(wanted, row))
                if not session_id and since is not None:
                    epoch = _codex_epoch(info.get("updated_at"))
                    if epoch is None:
                        epoch = _codex_epoch(info.get("created_at"))
                    # A missing or unparseable timestamp cannot prove the
                    # thread is recent enough for the dispatch bound.
                    if epoch is None or epoch + 1 < since:
                        continue
                model = model_name(info.get("model"))
                if not model:
                    continue
                effort = info.get("reasoning_effort")
                tokens = info.get("tokens_used")
                return result(
                    "confirmed",
                    source="codex_thread_record",
                    model=model,
                    effort=str(effort) if effort else None,
                    seen=[model],
                    tokens=int(tokens) if isinstance(tokens, (int, float)) else None,
                    message=f"read Codex thread record from {path}",
                )
        except (sqlite3.Error, OSError):
            continue
        finally:
            if con is not None:
                try:
                    con.close()
                except sqlite3.Error:
                    pass
    return result("unverifiable", source="codex_thread_record", message="no readable Codex thread record with a model")


def _opencode_unwrap(data):
    """Unwrap OpenCode v2 (.data), legacy (.result) and flat envelopes."""
    if isinstance(data, dict):
        if isinstance(data.get("data"), dict):
            return data["data"]
        if isinstance(data.get("result"), dict):
            return data["result"]
    return data


def _opencode_provider(value: dict) -> str | None:
    for key in ("providerID", "providerId", "provider"):
        found = value.get(key)
        if isinstance(found, str) and found.strip():
            return found.strip()
    return None


def canonical_model_name(value, provider_hint: str | None = None) -> str | None:
    """Canonicalize a model reference as providerID/id.

    Legacy strings such as ``deepseek/deepseek-flash`` are kept as-is; a
    model object with provider and id gains the provider prefix.
    """
    if value is None:
        return None
    if isinstance(value, str):
        text = value.strip()
        return text or None
    if isinstance(value, dict):
        provider = _opencode_provider(value) or provider_hint
        model_id = None
        for key in ("id", "modelID", "modelId", "model_id", "model", "name"):
            candidate = value.get(key)
            if isinstance(candidate, dict):
                return canonical_model_name(candidate, provider)
            if isinstance(candidate, str) and candidate.strip():
                model_id = candidate.strip()
                break
        if not model_id:
            return None
        if provider and not model_id.startswith(provider + "/"):
            return f"{provider}/{model_id}"
        return model_id
    return None


def _opencode_variant(value) -> str | None:
    if not isinstance(value, dict):
        return None
    variant = value.get("variant")
    if isinstance(variant, str) and variant.strip():
        return variant.strip()
    return None


def opencode_model_fields(container: dict, include_model_id: bool = False) -> tuple[str | None, str | None]:
    """Read (canonical model, variant) from an OpenCode session/message object."""
    if not isinstance(container, dict):
        return None, None
    model_obj = container.get("model")
    model = canonical_model_name(model_obj) if model_obj is not None else None
    variant = _opencode_variant(model_obj) if isinstance(model_obj, dict) else None
    if not model and include_model_id:
        provider = _opencode_provider(container)
        for key in ("modelID", "modelId", "model_id"):
            candidate = container.get(key)
            if isinstance(candidate, str) and candidate.strip():
                model = canonical_model_name(candidate, provider)
                break
    if variant is None:
        variant = _opencode_variant(container)
    if variant is None:
        usage = container.get("usage")
        if isinstance(usage, dict):
            variant = _opencode_variant(usage)
    return model, variant


def opencode_session(session_id: str, timeout: float = 20.0) -> dict | None:
    try:
        proc = subprocess.run(
            ["opencode", "api", "get", f"/api/session/{session_id}"],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0 or not proc.stdout.strip():
        return None
    try:
        data = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None
    data = _opencode_unwrap(data)
    return data if isinstance(data, dict) else None


def opencode_messages(session_id: str, timeout: float = 20.0) -> list | None:
    """Read the newest OpenCode message page, accepting v2 and legacy shapes."""
    path = f"/api/session/{session_id}/message?limit=200&order=desc"
    try:
        proc = subprocess.run(
            ["opencode", "api", "get", path],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0 or not proc.stdout.strip():
        return None
    try:
        data = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None
    if isinstance(data, list):
        return data
    if isinstance(data, dict):
        if isinstance(data.get("data"), list):
            return data["data"]
        if isinstance(data.get("result"), list):
            return data["result"]
        nested = data.get("result")
        if isinstance(nested, dict) and isinstance(nested.get("data"), list):
            return nested["data"]
    return None


def _opencode_message_kind(message: dict) -> str:
    if not isinstance(message, dict):
        return ""
    kind = message.get("type")
    if not isinstance(kind, str) or not kind.strip():
        kind = message.get("role")
    info = message.get("info")
    if isinstance(info, dict):
        if not isinstance(kind, str) or not kind.strip():
            kind = info.get("role") or info.get("type")
    return str(kind or "").strip().lower()


def _opencode_message_time(message: dict):
    for container in (message, message.get("info") if isinstance(message.get("info"), dict) else {}):
        if not isinstance(container, dict):
            continue
        time_obj = container.get("time")
        if isinstance(time_obj, dict):
            for key in ("created", "updated", "start"):
                value = time_obj.get(key)
                if isinstance(value, (int, float)):
                    return value
        for key in ("created", "timestamp", "updated"):
            value = container.get(key)
            if isinstance(value, (int, float)):
                return value
    return None


def _opencode_message_container(message: dict) -> dict:
    info = message.get("info")
    if isinstance(info, dict):
        return info
    return message


def opencode_message_evidence(messages: list | None) -> dict:
    """Extract latest assistant model/effort and model-switched evidence."""
    latest_model = None
    latest_variant = None
    latest_key = None
    switched: list[dict] = []
    if not isinstance(messages, list):
        return {"model": None, "variant": None, "model_switched": []}
    for index, message in enumerate(messages):
        if not isinstance(message, dict):
            continue
        kind = _opencode_message_kind(message)
        stamp = _opencode_message_time(message)
        container = _opencode_message_container(message)
        if kind in ("model-switched", "session.next.model.switched", "model_switched"):
            model_obj = message.get("model")
            if not isinstance(model_obj, dict) and isinstance(container.get("model"), dict):
                model_obj = container.get("model")
            data_obj = message.get("data")
            if not isinstance(model_obj, dict) and isinstance(data_obj, dict):
                model_obj = data_obj.get("model")
            model = canonical_model_name(model_obj) if model_obj is not None else None
            variant = _opencode_variant(model_obj) if isinstance(model_obj, dict) else None
            if variant is None:
                variant = _opencode_variant(container)
            if model is None:
                model, variant = opencode_model_fields(container, include_model_id=True)
            entry = {
                "id": message.get("id") or (container.get("id") if isinstance(container, dict) else None),
                "at": stamp,
                "model": model,
                "effort": variant,
            }
            switched.append(entry)
        elif kind == "assistant":
            model, variant = opencode_model_fields(container, include_model_id=True)
            # Legacy OpenCode messages keep model metadata next to role/modelID.
            if model is None and container is not message:
                model, variant = opencode_model_fields(message, include_model_id=True)
            if model is None and variant is None:
                continue
            key = (stamp if stamp is not None else float("-inf"), -index)
            if latest_key is None or key > latest_key:
                latest_key = key
                latest_model = model
                latest_variant = variant
    return {
        "model": latest_model,
        "variant": latest_variant,
        "model_switched": switched,
    }


def read_opencode_record(session_id: str) -> dict:
    if not session_id:
        return result("unverifiable", source="opencode_session", message="no OpenCode session id is known for the apply")
    data = opencode_session(session_id)
    if data is None:
        return result("unverifiable", source="opencode_session", message=f"opencode api returned no session {session_id}")
    info = data.get("session") if isinstance(data.get("session"), dict) else data
    if isinstance(info.get("info"), dict):
        info = info["info"]
    model, variant = opencode_model_fields(info, include_model_id=True)
    seen: list[str] = []
    for key in ("models", "seen", "children", "child_sessions"):
        value = info.get(key)
        if isinstance(value, list):
            for entry in value:
                name = canonical_model_name(entry)
                if name and name not in seen:
                    seen.append(name)
    if model and model not in seen:
        seen.insert(0, model)
    usage = info.get("usage") if isinstance(info.get("usage"), dict) else {}
    tokens = token_total(info.get("tokens") or usage)
    cost = None
    for key in ("cost", "cost_usd", "costUSD", "total_cost"):
        value = info.get(key)
        if isinstance(value, (int, float)):
            cost = float(value)
            break
    if cost is None:
        for key in ("cost", "cost_usd", "costUSD"):
            value = usage.get(key)
            if isinstance(value, (int, float)):
                cost = float(value)
                break
    model_switched: list[dict] = []
    # Read message records when the session detail is incomplete or already
    # names the default variant; this supplies the assistant fallback and the
    # model-switched evidence without an extra call for a healthy session.
    if model is None or variant is None or variant == "default":
        evidence = opencode_message_evidence(opencode_messages(session_id))
        if model is None:
            model = evidence["model"]
        if variant is None:
            variant = evidence["variant"]
        model_switched = evidence["model_switched"]
    if not model:
        return result(
            "unverifiable",
            source="opencode_session",
            message="the OpenCode session record names no model",
            model_switched=model_switched,
        )
    return result(
        "confirmed",
        source="opencode_session",
        model=model,
        effort=variant if variant is not None else None,
        seen=seen,
        cost_usd=cost,
        tokens=tokens,
        model_switched=model_switched,
        message=f"read OpenCode session {session_id}",
    )


def effort_status_for(effort_declared: str | None, effort: str | None) -> str:
    if not effort_declared:
        return "reported" if effort is not None else "not_declared"
    if effort is None:
        return "unverifiable"
    return "confirmed" if effort == effort_declared else "mismatch"


def confirm(
    declared: str | None,
    effort_declared: str | None,
    record: dict,
    expect: list[str] | None = None,
) -> dict:
    status = str(record.get("status") or "unverifiable")
    if not declared:
        record["status"] = "unverifiable"
        record["unpinned"] = True
        record["effort_status"] = "unverifiable"
        record["message"] = "runner declares no model; model verification is unpinned"
        return record
    if status != "confirmed":
        if record.get("effort_status") is None:
            record["effort_status"] = "unverifiable"
        return record
    model = record.get("model")
    effort = record.get("effort")
    record["effort_status"] = effort_status_for(effort_declared, effort)
    matched_alias = False
    if model != declared:
        patterns = expect if isinstance(expect, list) else []
        if model is not None and any(
            isinstance(pattern, str) and fnmatch.fnmatchcase(str(model), pattern)
            for pattern in patterns
        ):
            matched_alias = True
        else:
            record["status"] = "mismatch"
            record["message"] = f"declared model {declared!r}, the session record names {model!r}"
            return record
    if effort_declared and effort and effort != effort_declared:
        record["status"] = "mismatch"
        record["message"] = f"declared effort {effort_declared!r}, the session record names {effort!r}"
        return record
    record["status"] = "confirmed"
    if matched_alias:
        record["message"] = (
            f"declared model {declared!r} matched {model!r} via expect; "
            f"the session record names {model}"
        )
    else:
        record["message"] = f"the session record names {model}"
    if record.get("effort_status") == "unverifiable":
        record["message"] += "; the session record names no effort, so effort is unverifiable"
    return record


def cmd_session_settle(args) -> int:
    override = args.codex_dir or os.environ.get("BOSS_CODEX_SESSIONS_DIR") or ""
    codex_home = os.path.join(os.path.expanduser("~"), ".codex")
    root = override or os.path.join(codex_home, "sessions")
    out = read_codex_settle_evidence(
        root,
        str(args.session_id or ""),
        int(args.since_ms or 0),
    )
    json.dump(out, sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


def cmd_native_confirm(args) -> int:
    runner = read_runner(args.runner, args.runner_json)
    state = read_state(args.state)
    model_obj = state.get("model") if isinstance(state.get("model"), dict) else {}
    declared = model_obj.get("declared")
    effort_declared = model_obj.get("effort_declared")
    if not declared:
        declared = runner.get("model")
    if not effort_declared:
        effort_declared = runner.get("variant") or runner.get("effort")
    expect: list[str] = []
    for source in (model_obj.get("expect"), runner.get("expect")):
        if isinstance(source, list):
            for pattern in source:
                if isinstance(pattern, str) and pattern not in expect:
                    expect.append(pattern)
    since = epoch_of_iso(args.since) if args.since else None
    if since is None:
        since = epoch_of_iso(str(state.get("started_at") or ""))
    kind = runner.get("kind") or ""
    if not declared:
        out = result("unverifiable", unpinned=True, effort_status="unverifiable",
                     message="runner declares no model; model verification is unpinned")
    elif kind == "claude":
        root = args.claude_dir or os.environ.get("BOSS_CLAUDE_PROJECTS_DIR") or os.path.join(
            os.path.expanduser("~"), ".claude", "projects"
        )
        session_id = args.session_id or state.get("claude_session_id") or ""
        if not session_id:
            agent_session = state.get("agent_session")
            if isinstance(agent_session, dict):
                session_id = agent_session.get("value") or agent_session.get("id") or ""
        out = read_claude_record(root, since, str(session_id) if session_id else None)
        out = confirm(declared, effort_declared, out, expect)
    elif kind == "codex":
        session_id = (
            args.session_id
            or state.get("codex_session_id")
            or state.get("native_session_id")
            or state.get("session_id")
            or ""
        )
        if not session_id:
            agent_session = state.get("agent_session")
            if isinstance(agent_session, dict):
                session_id = agent_session.get("value") or agent_session.get("id") or ""
        if not session_id:
            for entry in state.get("ownership", {}).get("sessions", []) if isinstance(state.get("ownership"), dict) else []:
                if isinstance(entry, dict) and entry.get("role") == "apply" and entry.get("id"):
                    session_id = entry["id"]
        override = args.codex_dir or os.environ.get("BOSS_CODEX_SESSIONS_DIR") or ""
        codex_home = os.path.join(os.path.expanduser("~"), ".codex")
        if override:
            out = read_codex_jsonl_record(override, since, str(session_id) if session_id else None)
        else:
            out = read_codex_jsonl_record(os.path.join(codex_home, "sessions"), since,
                                          str(session_id) if session_id else None)
            if out.get("status") != "confirmed":
                db_out = read_codex_sqlite_record(codex_home, since,
                                                  str(session_id) if session_id else None)
                if db_out.get("status") == "confirmed":
                    out = db_out
        out = confirm(declared, effort_declared, out, expect)
    elif kind == "opencode":
        session_id = (
            args.session_id
            or state.get("session_id")
            or state.get("native_session_id")
            or state.get("opencode_session_id")
            or ""
        )
        out = read_opencode_record(str(session_id))
        out = confirm(declared, effort_declared, out, expect)
    else:
        out = result("unverifiable", message=f"no session-record adapter for kind {kind or 'unknown'}")
    json.dump(out, sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="boss model adapters")
    sub = parser.add_subparsers(dest="command", required=True)
    native = sub.add_parser("native-confirm", help="read the model from a native session record")
    native.add_argument("--runner", default="")
    native.add_argument("--runner-json", default="")
    native.add_argument("--state", default="")
    native.add_argument("--since", default="")
    native.add_argument("--session-id", default="")
    native.add_argument("--claude-dir", default="")
    native.add_argument("--codex-dir", default="")
    native.add_argument("--json", action="store_true")
    settle = sub.add_parser("session-settle", help="read bounded Codex turn activity evidence")
    settle.add_argument("--session-id", default="")
    settle.add_argument("--since-ms", type=int, default=0)
    settle.add_argument("--codex-dir", default="")
    args = parser.parse_args(argv)
    if args.command == "native-confirm":
        return cmd_native_confirm(args)
    if args.command == "session-settle":
        return cmd_session_settle(args)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
