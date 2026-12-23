#!/usr/bin/env python3
"""boss_quota -- read-only subscription quota observation for the boss runtime.

Reads Codex session rollouts and the Claude Code statusline rate-limit state
without ever modifying provider files, normalizes both harnesses into one
shape and evaluates the configured stop thresholds.

Environment overrides (used by tests and operators):
  BOSS_CODEX_SESSIONS_DIR      Codex sessions root (default ~/.codex/sessions)
  BOSS_CLAUDE_RATE_LIMITS_FILE Claude rate-limits state file
                               (default ~/.claude/state/rate-limits.json)
  BOSS_QUOTA_NOW               epoch seconds to use as the current time
  BOSS_QUOTA_STALE_S           source freshness bound in seconds (default 21600)
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import os
import sys
import time
from pathlib import Path


DEFAULT_FIVE_HOUR_STOP = 90
DEFAULT_WEEK_STOP = 97
DEFAULT_POLL_S = 60
WINDOW_MINUTES = {"five_hour": 300, "week": 10080}

MAX_CODEX_FILES = 20
MAX_CODEX_FILE_BYTES = 1024 * 1024
MAX_CODEX_LINES = 5000
MAX_CLAUDE_BYTES = 1024 * 1024


def env_int(name: str, default: int) -> int:
    raw = os.environ.get(name, "")
    try:
        value = int(raw)
    except (TypeError, ValueError):
        return default
    return value if value > 0 else default


def now_epoch(cli_value: str | None = None) -> float:
    if cli_value is not None and str(cli_value).strip() != "":
        try:
            return float(cli_value)
        except ValueError:
            pass
    raw = os.environ.get("BOSS_QUOTA_NOW", "")
    if raw.strip() != "":
        try:
            return float(raw)
        except ValueError:
            pass
    return time.time()


def iso_utc(epoch: float | None) -> str | None:
    if epoch is None:
        return None
    try:
        return dt.datetime.fromtimestamp(epoch, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    except (OverflowError, OSError, ValueError):
        return None


def number(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        f = float(value)
        if not math.isfinite(f):
            return None
        return int(f) if f.is_integer() else f
    if isinstance(value, str):
        try:
            f = float(value.strip())
        except ValueError:
            return None
        if not math.isfinite(f):
            return None
        return int(f) if f.is_integer() else f
    return None


def first_number(mapping: dict, keys: tuple[str, ...]):
    if not isinstance(mapping, dict):
        return None
    for key in keys:
        if key in mapping:
            value = number(mapping.get(key))
            if value is not None:
                return value
    return None


def parse_epoch(value):
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, (int, float)):
        f = float(value)
        if not math.isfinite(f):
            return None
        if f > 1_000_000_000_000:  # milliseconds
            f /= 1000.0
        return int(f) if f.is_integer() else f
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return None
        try:
            f = float(text)
            if f > 1_000_000_000_000:
                f /= 1000.0
            return int(f) if f.is_integer() else f
        except ValueError:
            pass
        try:
            parsed = dt.datetime.fromisoformat(text.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=dt.timezone.utc)
            return int(parsed.timestamp())
        except ValueError:
            return None
    return None


def parse_iso_epoch(value) -> float | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return parse_epoch(value)
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed.timestamp()
    except ValueError:
        return None


def config_defaults(raw: dict | None = None) -> dict:
    raw = raw if isinstance(raw, dict) else {}
    # Accept either a raw boss.toml JSON (with a [quota] table) or an already
    # resolved quota config object.
    quota = raw.get("quota") if isinstance(raw.get("quota"), dict) else raw
    enabled = quota.get("enabled", True)
    if not isinstance(enabled, bool):
        enabled = True
    five = number(quota.get("five_hour_stop_percent"))
    week = number(quota.get("week_stop_percent"))
    poll = number(quota.get("poll_s"))
    if five is None:
        five = DEFAULT_FIVE_HOUR_STOP
    if week is None:
        week = DEFAULT_WEEK_STOP
    if poll is None or poll <= 0:
        poll = DEFAULT_POLL_S
    result = {
        "enabled": enabled,
        "five_hour_stop_percent": five,
        "week_stop_percent": week,
        "poll_s": poll,
        "claude": {
            "five_hour_stop_percent": five,
            "week_stop_percent": week,
        },
        "codex": {
            "five_hour_stop_percent": five,
            "week_stop_percent": week,
        },
    }
    for kind in ("claude", "codex"):
        override = quota.get(kind)
        if isinstance(override, dict):
            ofive = number(override.get("five_hour_stop_percent"))
            oweek = number(override.get("week_stop_percent"))
            if ofive is not None:
                result[kind]["five_hour_stop_percent"] = ofive
            if oweek is not None:
                result[kind]["week_stop_percent"] = oweek
    return result


def threshold_for(config: dict, kind: str, window: str) -> float | int:
    kind_cfg = config.get(kind, {}) if isinstance(config.get(kind), dict) else {}
    key = "five_hour_stop_percent" if window == "five_hour" else "week_stop_percent"
    value = number(kind_cfg.get(key))
    if value is None:
        value = number(config.get(key))
    if value is None:
        value = DEFAULT_FIVE_HOUR_STOP if window == "five_hour" else DEFAULT_WEEK_STOP
    return value


def bool_flag(mapping: dict, keys: tuple[str, ...]) -> bool:
    if not isinstance(mapping, dict):
        return False
    for key in keys:
        value = mapping.get(key)
        if isinstance(value, bool) and value:
            return True
        if isinstance(value, str) and value.strip() and value.strip().lower() not in ("none", "null", "false", "0"):
            return True
        if isinstance(value, (int, float)) and not isinstance(value, bool) and value:
            return True
    return False


def reached_type_of(mapping: dict) -> str | None:
    if not isinstance(mapping, dict):
        return None
    for key in ("rate_limit_reached_type", "reached_type", "limit_reached_type"):
        value = mapping.get(key)
        if isinstance(value, str):
            text = value.strip()
            if text.lower() in ("", "none", "null", "false", "0"):
                continue
            return text
        if value not in (None, False, 0):
            return str(value)
    return None


def build_window(
    provider: str,
    window: str,
    raw: dict | None,
    threshold,
    now: float,
    observed_epoch: float | None,
    stale_s: int,
    enabled: bool,
    default_minutes: int,
    reached: bool = False,
) -> dict:
    out = {
        "status": "unknown",
        "used_percent": None,
        "remaining_percent": None,
        "window_minutes": default_minutes,
        "resets_at": None,
        "threshold_percent": threshold,
        "reset_passed": False,
        "reached": bool(reached),
    }
    if not isinstance(raw, dict):
        return out
    minutes = first_number(raw, ("window_minutes", "window_length_minutes", "minutes"))
    if minutes is not None and minutes > 0:
        out["window_minutes"] = minutes
    resets = parse_epoch(
        raw.get("resets_at", raw.get("resetsAt", raw.get("reset_at", raw.get("resetAt"))))
    )
    out["resets_at"] = resets
    used = first_number(
        raw,
        (
            "used_percentage",
            "used_percent",
            "utilization",
            "usage_percent",
            "percentage",
            "used",
        ),
    )
    window_reached = reached or bool_flag(
        raw,
        (
            "reached",
            "limit_reached",
            "rate_limit_reached",
            "exceeded",
            "blocked",
            "rate_limit_reached_type",
        ),
    )
    if used is not None:
        out["recorded_used_percent"] = used

    # A past reset time makes the recorded window fresh, never a stale block.
    reset_passed = resets is not None and resets <= now
    out["reset_passed"] = reset_passed
    if reset_passed:
        # A past reset time is fresh: old usage and window-local reached flags
        # from that window no longer describe the current quota window.
        used = 0
        window_reached = False
    out["reached"] = bool(window_reached)

    # Without a reset time, an old or absent observation cannot be trusted.
    if (
        resets is None
        and not window_reached
        and (observed_epoch is None or (now - observed_epoch) > stale_s)
    ):
        out["status"] = "unknown"
        out["used_percent"] = None
        out["remaining_percent"] = None
        return out

    if used is None:
        if window_reached:
            out["status"] = "blocked"
        return out
    out["used_percent"] = used
    out["remaining_percent"] = max(0, 100 - used)
    if window_reached or (enabled and used >= threshold):
        out["status"] = "blocked"
    else:
        out["status"] = "ok"
    return out


def provider_resume_at(blocking: list[dict]):
    if not blocking:
        return None
    resets = []
    for item in blocking:
        reset = item.get("resets_at")
        if reset is None:
            return None
        resets.append(reset)
    return max(resets) if resets else None


def build_provider(
    provider: str,
    source: str | None,
    observed_at: str | None,
    observed_epoch: float | None,
    raw_windows: dict,
    reached: bool,
    reached_type: str | None,
    config: dict,
    now: float,
    stale_s: int,
    warnings: list[str],
) -> dict:
    enabled = bool(config.get("enabled", True))
    windows = {}
    unknown_windows = []
    blocking = []
    for window in ("five_hour", "week"):
        raw = raw_windows.get(window) if isinstance(raw_windows, dict) else None
        threshold = threshold_for(config, provider, window)
        reached_window = bool(reached) and (
            reached_type is None
            or not any(tok in reached_type.lower() for tok in ("primary", "secondary", "five", "seven", "week"))
            or (window == "five_hour" and "primary" in reached_type.lower())
            or (window == "five_hour" and "five" in reached_type.lower())
            or (window == "week" and "secondary" in reached_type.lower())
            or (window == "week" and "seven" in reached_type.lower())
            or (window == "week" and "week" in reached_type.lower())
        )
        win = build_window(
            provider,
            window,
            raw,
            threshold,
            now,
            observed_epoch,
            stale_s,
            enabled,
            WINDOW_MINUTES[window],
            reached_window,
        )
        windows[window] = win
        if win.get("status") == "unknown":
            unknown_windows.append(window)
        if win.get("status") == "blocked":
            blocking.append(
                {
                    "provider": provider,
                    "window": window,
                    "used_percent": win.get("used_percent"),
                    "threshold_percent": win.get("threshold_percent"),
                    "resets_at": win.get("resets_at"),
                    "source": source,
                    "observed_at": observed_at,
                    "reached": bool(win.get("reached")),
                }
            )
    fresh_reset = any(bool(win.get("reset_passed")) for win in windows.values())
    if reached and not blocking and not fresh_reset:
        # Explicit limit-reached flag without percentages or window entries.
        reset = None
        reached_lower = (reached_type or "").lower()
        if "primary" in reached_lower or "five" in reached_lower:
            reset = windows["five_hour"].get("resets_at")
        elif "secondary" in reached_lower or "week" in reached_lower or "seven" in reached_lower:
            reset = windows["week"].get("resets_at")
        if reset is None:
            for win in windows.values():
                if win.get("resets_at") is not None:
                    reset = win.get("resets_at") if reset is None else max(reset, win.get("resets_at"))
        blocking.append(
            {
                "provider": provider,
                "window": "limit_reached",
                "used_percent": None,
                "threshold_percent": None,
                "resets_at": reset,
                "source": source,
                "observed_at": observed_at,
                "reached": True,
                "reached_type": reached_type,
            }
        )
    if not enabled:
        blocking = []
        for win in windows.values():
            if win.get("status") == "blocked":
                win["status"] = "ok"
    if blocking:
        status = "blocked"
    elif len(unknown_windows) < len(windows):
        status = "ok"
    else:
        status = "unknown"
    if status == "unknown" and not warnings:
        warnings = [f"{provider} quota source is missing or unreadable: {source or 'unknown path'}"]
    if unknown_windows:
        warnings = list(warnings) + [
            f"{provider} quota window(s) unknown: {', '.join(unknown_windows)}"
        ]
    stale = bool(observed_epoch is not None and (now - observed_epoch) > stale_s)
    if stale:
        warnings = list(warnings) + [
            f"{provider} quota source is stale (observed {observed_at or iso_utc(observed_epoch)})"
        ]
    provider_cfg = config.get(provider, {}) if isinstance(config.get(provider), dict) else {}
    return {
        "provider": provider,
        "status": status,
        "source": source,
        "observed_at": observed_at,
        "observed_epoch": observed_epoch,
        "stale": stale,
        "windows": windows,
        "unknown_windows": unknown_windows,
        "blocking_windows": blocking,
        "resume_at": provider_resume_at(blocking),
        "reached": bool(reached),
        "reached_type": reached_type,
        "thresholds": {
            "five_hour_stop_percent": provider_cfg.get("five_hour_stop_percent", threshold_for(config, provider, "five_hour")),
            "week_stop_percent": provider_cfg.get("week_stop_percent", threshold_for(config, provider, "week")),
        },
        "warnings": warnings,
    }


def codex_sessions_root() -> Path:
    raw = os.environ.get("BOSS_CODEX_SESSIONS_DIR", "")
    if raw:
        return Path(os.path.expanduser(raw))
    return Path.home() / ".codex" / "sessions"


def claude_state_path() -> Path:
    raw = os.environ.get("BOSS_CLAUDE_RATE_LIMITS_FILE", "")
    if raw:
        return Path(os.path.expanduser(raw))
    return Path.home() / ".claude" / "state" / "rate-limits.json"


def extract_codex_rate_limits(obj) -> tuple[dict | None, str | None]:
    if not isinstance(obj, dict):
        return None, None
    payload = obj.get("payload") if isinstance(obj.get("payload"), dict) else {}
    info = payload.get("info") if isinstance(payload.get("info"), dict) else {}
    rl = None
    for candidate in (
        info.get("rate_limits") if isinstance(info, dict) else None,
        payload.get("rate_limits"),
        obj.get("rate_limits"),
    ):
        if isinstance(candidate, dict):
            rl = dict(candidate)
            break
    enclosing_reached = None
    for context in (info, payload, obj):
        reached = reached_type_of(context)
        if reached:
            enclosing_reached = reached
            break
    if rl is None:
        # A record may carry only an enclosing limit-reached marker without a
        # rate_limits object or percentages; keep it so the provider blocks.
        if not enclosing_reached:
            return None, None
        rl = {}
    # The limit-reached marker can sit next to rate_limits on the enclosing
    # info/payload record rather than inside the rate_limits object itself.
    if "rate_limit_reached_type" not in rl and enclosing_reached:
        rl["rate_limit_reached_type"] = enclosing_reached
    timestamp = obj.get("timestamp") or payload.get("timestamp")
    return rl, timestamp if isinstance(timestamp, str) else None


def codex_windows_from_rate_limits(rl: dict) -> tuple[dict, bool, str | None]:
    reached_type = reached_type_of(rl)
    top_reached = bool(reached_type) or bool_flag(
        rl, ("reached", "limit_reached", "rate_limit_reached")
    )
    if isinstance(rl.get("credits"), dict) and rl["credits"].get("unlimited") is True:
        # Unlimited credits do not mean an exhausted quota window.
        if not reached_type:
            top_reached = False
    raw_windows = {}
    primary = rl.get("primary")
    secondary = rl.get("secondary")
    if isinstance(primary, dict):
        raw_windows["five_hour"] = primary
    elif isinstance(rl.get("five_hour"), dict):
        raw_windows["five_hour"] = rl["five_hour"]
    if isinstance(secondary, dict):
        raw_windows["week"] = secondary
    elif isinstance(rl.get("seven_day"), dict):
        raw_windows["week"] = rl["seven_day"]
    elif isinstance(rl.get("week"), dict):
        raw_windows["week"] = rl["week"]
    # Window-local reached flags are carried by build_window via raw flags.
    for win_raw in raw_windows.values():
        if bool_flag(win_raw, ("reached", "limit_reached", "rate_limit_reached", "exceeded", "blocked")):
            top_reached = True
    return raw_windows, top_reached, reached_type


def observe_codex(config: dict, now: float, stale_s: int) -> dict:
    root = codex_sessions_root()
    source = None
    warnings: list[str] = []
    try:
        files = []
        if root.is_dir():
            for path in root.rglob("*.jsonl"):
                try:
                    st = path.stat()
                except OSError:
                    continue
                if path.is_file():
                    files.append((st.st_mtime, path))
        files.sort(key=lambda item: (item[0], str(item[1])), reverse=True)
        files = files[:MAX_CODEX_FILES]
    except OSError as exc:
        files = []
        warnings.append(f"codex sessions root is unreadable: {exc}")
    if not files:
        return build_provider(
            "codex",
            str(root),
            None,
            None,
            {},
            False,
            None,
            config,
            now,
            stale_s,
            warnings or [f"codex quota source is missing: {root}"],
        )

    # A newly touched session file may not have written a fresh rate_limits
    # snapshot yet. Select the newest rate_limits record by its own timestamp
    # across all candidate files, not the first file by mtime.
    best_global = None  # (observed_epoch, mtime, path, rl, observed_at)
    for mtime, path in files:
        source = str(path)
        best = None  # (line_record, timestamp)
        try:
            with open(path, "rb") as handle:
                handle.seek(0, os.SEEK_END)
                size = handle.tell()
                offset = max(0, size - MAX_CODEX_FILE_BYTES)
                handle.seek(offset)
                data = handle.read(MAX_CODEX_FILE_BYTES)
            text = data.decode("utf-8", "replace")
            lines = text.splitlines()
            if offset > 0 and lines:
                lines = lines[1:]  # drop possibly truncated first line
            if len(lines) > MAX_CODEX_LINES:
                lines = lines[-MAX_CODEX_LINES:]
            for line in lines:
                if not line.strip():
                    continue
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError:
                    continue
                rl, timestamp = extract_codex_rate_limits(obj)
                if rl is not None:
                    best = (rl, timestamp)
        except OSError:
            continue
        if best is None:
            continue
        rl, timestamp = best
        observed_epoch = parse_iso_epoch(timestamp) if timestamp else None
        if observed_epoch is None:
            observed_epoch = mtime
        observed_at = timestamp if timestamp else iso_utc(observed_epoch)
        candidate = (observed_epoch, mtime, str(path), rl, observed_at)
        if best_global is None or candidate[:3] > best_global[:3]:
            best_global = candidate
    if best_global is not None:
        observed_epoch, _mtime, source, rl, observed_at = best_global
        raw_windows, reached, reached_type = codex_windows_from_rate_limits(rl)
        return build_provider(
            "codex",
            source,
            observed_at,
            observed_epoch,
            raw_windows,
            reached,
            reached_type,
            config,
            now,
            stale_s,
            warnings,
        )
    return build_provider(
        "codex",
        source or str(root),
        None,
        None,
        {},
        False,
        None,
        config,
        now,
        stale_s,
        warnings or [f"codex quota source has no rate_limits record: {source or root}"],
    )


def observe_claude(config: dict, now: float, stale_s: int) -> dict:
    path = claude_state_path()
    source = str(path)
    warnings: list[str] = []
    try:
        st = path.stat()
    except OSError:
        return build_provider(
            "claude",
            source,
            None,
            None,
            {},
            False,
            None,
            config,
            now,
            stale_s,
            [f"claude quota source is missing: {source}"],
        )
    if not path.is_file():
        return build_provider(
            "claude",
            source,
            None,
            None,
            {},
            False,
            None,
            config,
            now,
            stale_s,
            [f"claude quota source is not a file: {source}"],
        )
    if st.st_size > MAX_CLAUDE_BYTES:
        return build_provider(
            "claude",
            source,
            None,
            None,
            {},
            False,
            None,
            config,
            now,
            stale_s,
            [f"claude quota source exceeds the {MAX_CLAUDE_BYTES}-byte bound: {source}"],
        )
    try:
        with open(path, "rb") as handle:
            raw = handle.read(MAX_CLAUDE_BYTES + 1)
        data = json.loads(raw.decode("utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        return build_provider(
            "claude",
            source,
            None,
            None,
            {},
            False,
            None,
            config,
            now,
            stale_s,
            [f"claude quota source is malformed: {exc}"],
        )
    if not isinstance(data, dict):
        return build_provider(
            "claude",
            source,
            None,
            None,
            {},
            False,
            None,
            config,
            now,
            stale_s,
            [f"claude quota source is not a JSON object: {source}"],
        )
    root = data.get("rate_limits") if isinstance(data.get("rate_limits"), dict) else data
    raw_at = data.get("at") or data.get("observed_at") or data.get("timestamp")
    observed_epoch = parse_iso_epoch(raw_at)
    if observed_epoch is None:
        observed_epoch = st.st_mtime
    observed_at = raw_at if isinstance(raw_at, str) and raw_at.strip() else iso_utc(observed_epoch)
    raw_windows = {}
    five = root.get("five_hour")
    if not isinstance(five, dict):
        five = root.get("fiveHour")
    week = root.get("seven_day")
    if not isinstance(week, dict):
        week = root.get("weekly")
    if not isinstance(week, dict):
        week = root.get("week")
    if isinstance(five, dict):
        raw_windows["five_hour"] = five
    if isinstance(week, dict):
        raw_windows["week"] = week
    reached_type = reached_type_of(data) or reached_type_of(root)
    reached = bool(reached_type) or bool_flag(
        data, ("reached", "limit_reached", "rate_limit_reached")
    ) or bool_flag(root, ("reached", "limit_reached", "rate_limit_reached"))
    for win_raw in raw_windows.values():
        if bool_flag(win_raw, ("reached", "limit_reached", "rate_limit_reached", "exceeded", "blocked")):
            reached = True
    return build_provider(
        "claude",
        source,
        observed_at,
        observed_epoch,
        raw_windows,
        reached,
        reached_type,
        config,
        now,
        stale_s,
        warnings,
    )


def observation(config: dict, now: float, stale_s: int) -> dict:
    providers = {
        "codex": observe_codex(config, now, stale_s),
        "claude": observe_claude(config, now, stale_s),
    }
    warnings = []
    for name, provider in providers.items():
        for warning in provider.get("warnings", []):
            warnings.append(warning)
    return {
        "checked_at": iso_utc(now),
        "checked_epoch": int(now) if float(now).is_integer() else now,
        "enabled": bool(config.get("enabled", True)),
        "thresholds": config,
        "providers": providers,
        "warnings": warnings,
    }


def aggregate_blocking(providers: dict, kinds: list[str]):
    blocking = []
    for kind in kinds:
        prov = providers.get(kind) if isinstance(providers, dict) else None
        if isinstance(prov, dict):
            for item in prov.get("blocking_windows", []) or []:
                if isinstance(item, dict):
                    entry = dict(item)
                    entry.setdefault("provider", kind)
                    blocking.append(entry)
    resume_at = provider_resume_at(blocking)
    return blocking, resume_at


def result_for_kind(result: dict, kind: str, now: float) -> dict:
    enabled = bool(result.get("enabled", True))
    providers = result.get("providers", {})
    if kind not in ("claude", "codex"):
        return {
            **result,
            "kind": kind,
            "kinds": [kind],
            "provider": None,
            "monitored": False,
            "eligibility": "eligible",
            "status": "ok",
            "blocked": False,
            "unknown": False,
            "windows": {},
            "blocking_windows": [],
            "providers_blocked": [],
            "providers_unknown": [],
            "resume_at": None,
            "source": None,
            "observed_at": None,
            "providers": {},
            "warnings": [],
        }
    prov = providers.get(kind, {})
    blocking = list(prov.get("blocking_windows", []) or [])
    if not enabled:
        blocking = []
    status = prov.get("status", "unknown")
    if not enabled:
        status = "ok" if status != "unknown" else "unknown"
        eligibility = "eligible"
    elif status == "blocked":
        eligibility = "blocked"
    elif status == "unknown":
        eligibility = "unknown"
    else:
        eligibility = "eligible"
    resume_at = provider_resume_at(blocking) if eligibility == "blocked" else None
    cfg = result.get("thresholds", {})
    kind_cfg = cfg.get(kind, {}) if isinstance(cfg.get(kind), dict) else {}
    thresholds = {
        "enabled": enabled,
        "poll_s": cfg.get("poll_s", DEFAULT_POLL_S),
        "five_hour_stop_percent": kind_cfg.get(
            "five_hour_stop_percent", cfg.get("five_hour_stop_percent", DEFAULT_FIVE_HOUR_STOP)
        ),
        "week_stop_percent": kind_cfg.get(
            "week_stop_percent", cfg.get("week_stop_percent", DEFAULT_WEEK_STOP)
        ),
        "default": {
            "five_hour_stop_percent": cfg.get("five_hour_stop_percent", DEFAULT_FIVE_HOUR_STOP),
            "week_stop_percent": cfg.get("week_stop_percent", DEFAULT_WEEK_STOP),
        },
        "claude": cfg.get("claude", {}),
        "codex": cfg.get("codex", {}),
    }
    warnings = list(prov.get("warnings", []))
    if eligibility == "unknown":
        unknown_warning = f"{kind} quota is unknown; allowing work with a warning"
        if unknown_warning not in warnings:
            warnings.append(unknown_warning)
    return {
        **result,
        "kind": kind,
        "kinds": [kind],
        "provider": kind,
        "monitored": True,
        "eligibility": eligibility,
        "status": status,
        "blocked": eligibility == "blocked",
        "unknown": eligibility == "unknown",
        "windows": prov.get("windows", {}),
        "blocking_windows": blocking,
        "providers_blocked": [kind] if eligibility == "blocked" else [],
        "providers_unknown": [kind] if eligibility == "unknown" else [],
        "resume_at": resume_at,
        "resume_at_iso": iso_utc(resume_at) if resume_at is not None else None,
        "source": prov.get("source"),
        "observed_at": prov.get("observed_at"),
        "observed_epoch": prov.get("observed_epoch"),
        "stale": bool(prov.get("stale", False)),
        "thresholds": thresholds,
        "providers": {kind: prov},
        "warnings": warnings,
    }


def parse_config_arg(raw: str | None) -> dict:
    if not raw:
        return config_defaults({})
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        return config_defaults({})
    return config_defaults(data if isinstance(data, dict) else {})


def output_result(result: dict) -> None:
    sys.stdout.write(json.dumps(result, separators=(",", ":")) + "\n")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="read-only boss quota adapter")
    parser.add_argument(
        "command",
        nargs="?",
        default="check",
        choices=("check", "observe", "evaluate"),
    )
    parser.add_argument("--config-json", default="")
    parser.add_argument("--kind", default="")
    parser.add_argument("--now", default="")
    args = parser.parse_args(argv[1:])
    config = parse_config_arg(args.config_json or os.environ.get("BOSS_QUOTA_CONFIG_JSON", ""))
    now = now_epoch(args.now if args.now != "" else None)
    stale_s = env_int("BOSS_QUOTA_STALE_S", 21600)
    result = observation(config, now, stale_s)
    if args.command in ("evaluate", "check") and args.kind:
        result = result_for_kind(result, args.kind.strip().lower(), now)
    elif args.command in ("evaluate", "check") and not args.kind:
        # Default aggregate for all monitored providers: blocked if any block.
        blocking, resume_at = aggregate_blocking(
            {k: v for k, v in result["providers"].items() if v.get("status") == "blocked"},
            ["codex", "claude"],
        )
        blocked = bool(blocking)
        unknown = any(
            p.get("status") == "unknown" for p in result["providers"].values()
        )
        if blocked:
            status = "blocked"
            eligibility = "blocked"
        elif unknown and bool(result.get("enabled", True)):
            status = "unknown"
            eligibility = "unknown"
        else:
            status = "ok"
            eligibility = "eligible"
        result.update(
            {
                "status": status,
                "eligibility": eligibility,
                "blocked": blocked,
                "unknown": unknown,
                "blocking_windows": blocking,
                "resume_at": resume_at,
                "resume_at_iso": iso_utc(resume_at) if resume_at is not None else None,
            }
        )
    output_result(result)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
