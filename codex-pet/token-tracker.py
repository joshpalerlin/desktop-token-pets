#!/usr/bin/env python3
"""
Rick pet token tracker.

Reads Codex token usage from TWO sources:
  1. JSONL session files (archived + completed sessions)
  2. SQLite logs DB (active/recent sessions not yet flushed to JSONL)

Sums GPT-5.5 token usage over the current weekly rate-limit window,
calculates equivalent API cost, and writes the result to
~/.rick-pet-tokens.json for CodexPetLimitRings.app to display.

Run every 60 seconds via LaunchAgent.

GPT-5.5 API pricing (source: https://openai.com/api/pricing/, verified 2026-05-15):
  Input:           $5.00 / 1M tokens
  Cached input:    $0.50 / 1M tokens
  Output:         $30.00 / 1M tokens
"""

import json
import re
import sqlite3
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Optional, Tuple

# GPT-5.5 pricing in USD per million tokens
INPUT_PRICE  = 5.00   # non-cached input
CACHED_PRICE = 0.50   # cached input (90% discount)
OUTPUT_PRICE = 30.00  # output (includes reasoning tokens)

CODEX_HOME     = Path.home() / ".codex"
CODEX_DB       = CODEX_HOME / "logs_2.sqlite"
OUTPUT_FILE    = Path.home() / ".rick-pet-tokens.json"
RATE_CACHE     = Path.home() / ".rick-pet-rate-limits.json"


def parse_ts(s):
    # type: (str) -> datetime
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def cost_for_tokens(inp, cached, out, reasoning=0):
    # type: (int, int, int, int) -> float
    non_cached = max(0, inp - cached)
    # Reasoning tokens (GPT-5+ "thinking") bill at the same rate as output
    # but live in a separate field — easy to miss. They MUST be counted.
    return (non_cached * INPUT_PRICE
            + cached * CACHED_PRICE
            + (out + reasoning) * OUTPUT_PRICE) / 1_000_000


def cost_for(last):
    # type: (dict) -> float
    return cost_for_tokens(
        last.get("input_tokens", 0),
        last.get("cached_input_tokens", 0),
        last.get("output_tokens", 0),
        last.get("reasoning_output_tokens", 0),
    )


def get_weekly_window_start():
    # type: () -> Tuple[datetime, Optional[datetime]]
    """
    Derive start of the current weekly rate-limit window.
    Returns (window_start, resets_at_or_None).
    Sources: SQLite (freshest), then cached file, then rolling 7-day fallback.
    """
    # Try SQLite FIRST — it has the most recent rate_limits event
    if CODEX_DB.exists():
        try:
            conn = sqlite3.connect(str(CODEX_DB), timeout=5)
            row = conn.execute(
                "SELECT feedback_log_body FROM logs "
                "WHERE feedback_log_body LIKE '%\"type\":\"codex.rate_limits\"%' "
                "ORDER BY ts DESC, ts_nanos DESC, id DESC LIMIT 1"
            ).fetchone()
            conn.close()
            if row:
                idx = row[0].find('{"type":"codex.rate_limits"')
                if idx >= 0:
                    data = json.loads(row[0][idx:])
                    sec = data.get("rate_limits", {}).get("secondary", {})
                    resets_at_ts = sec.get("reset_at") or sec.get("resets_at")
                    if resets_at_ts:
                        dt = datetime.fromtimestamp(resets_at_ts, tz=timezone.utc)
                        # Auto-rollover: if the stored resets_at is already in
                        # the past (weekly window has reset), advance by 7-day
                        # increments until we land on the CURRENT window's end.
                        # Without this, window_start = last-week-start and the
                        # tracker scans all of last week's tokens indefinitely.
                        now = datetime.now(timezone.utc)
                        while dt < now:
                            dt += timedelta(days=7)
                        # Cache for next run
                        try:
                            RATE_CACHE.write_text(json.dumps({"resets_at": dt.timestamp()}))
                        except OSError:
                            pass
                        return dt - timedelta(minutes=10080), dt
        except (sqlite3.Error, json.JSONDecodeError, ValueError):
            pass

    # Fallback: try cached rate-limits file
    try:
        rl = json.loads(RATE_CACHE.read_text())
        resets_at = rl.get("resets_at", 0)
        if resets_at:
            dt = datetime.fromtimestamp(resets_at, tz=timezone.utc)
            now = datetime.now(timezone.utc)
            while dt < now:
                dt += timedelta(days=7)
            return dt - timedelta(minutes=10080), dt
    except (OSError, json.JSONDecodeError, ValueError):
        pass

    return datetime.now(timezone.utc) - timedelta(days=7), None


def scan_jsonl(window_start):
    # type: (datetime) -> Tuple[float, int, dict, Optional[datetime]]
    """
    Scan JSONL session files for token usage within window.
    Returns (cost, turns, {turn_id: True}, latest_resets_at).
    """
    paths = []  # type: list
    try:
        paths += list((CODEX_HOME / "archived_sessions").glob("*.jsonl"))
    except OSError:
        pass
    try:
        paths += list((CODEX_HOME / "sessions").rglob("*.jsonl"))
    except OSError:
        pass

    total_cost = 0.0
    total_turns = 0
    seen_turn_ids = {}  # type: dict
    latest_resets_at = None  # type: Optional[datetime]

    for p in paths:
        try:
            mtime = datetime.fromtimestamp(p.stat().st_mtime, tz=timezone.utc)
            if mtime < window_start:
                continue
        except OSError:
            continue

        try:
            with open(p) as f:
                for line in f:
                    try:
                        d = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if d.get("type") != "event_msg":
                        continue
                    payload = d.get("payload") or {}
                    if payload.get("type") != "token_count":
                        continue

                    # Extract resets_at if present
                    rl = payload.get("rate_limits") or {}
                    sec = rl.get("secondary") or {}
                    resets_at_ts = sec.get("resets_at")
                    if resets_at_ts:
                        try:
                            candidate = datetime.fromtimestamp(resets_at_ts, tz=timezone.utc)
                            if latest_resets_at is None or candidate > latest_resets_at:
                                latest_resets_at = candidate
                        except (ValueError, OverflowError):
                            pass

                    # Extract token usage — guard against None info
                    ts_str = d.get("timestamp", "")
                    if not ts_str:
                        continue
                    try:
                        ts = parse_ts(ts_str)
                    except ValueError:
                        continue
                    if ts < window_start:
                        continue

                    info = payload.get("info")
                    if not info or not isinstance(info, dict):
                        continue
                    last = info.get("last_token_usage")
                    if not last or not isinstance(last, dict):
                        continue

                    # Dedup: use turn timestamp as ID since JSONL doesn't have turn_id
                    turn_key = ts_str
                    if turn_key in seen_turn_ids:
                        continue
                    seen_turn_ids[turn_key] = True

                    total_cost += cost_for(last)
                    total_turns += 1
        except OSError:
            continue

    return total_cost, total_turns, seen_turn_ids, latest_resets_at


def scan_sqlite(window_start, seen_turn_ids):
    # type: (datetime, dict) -> Tuple[float, int]
    """
    Scan SQLite logs DB for token usage not already found in JSONL.
    The DB stores per-turn token data in tracing-format log lines.
    Returns (additional_cost, additional_turns).
    """
    if not CODEX_DB.exists():
        return 0.0, 0

    try:
        conn = sqlite3.connect(str(CODEX_DB), timeout=5)
    except sqlite3.Error:
        return 0.0, 0

    cutoff_epoch = int(window_start.timestamp())
    try:
        rows = conn.execute(
            "SELECT ts, feedback_log_body FROM logs "
            "WHERE ts > ? AND feedback_log_body LIKE '%codex.turn.token_usage.input_tokens=%' "
            "ORDER BY ts",
            (cutoff_epoch,)
        ).fetchall()
    except sqlite3.Error:
        conn.close()
        return 0.0, 0

    conn.close()

    total_cost = 0.0
    total_turns = 0
    seen_sqlite_turns = set()  # type: set

    re_turn  = re.compile(r'turn\.id=([a-f0-9-]+)')
    re_inp   = re.compile(r'codex\.turn\.token_usage\.input_tokens=(\d+)')
    re_cache = re.compile(r'codex\.turn\.token_usage\.cached_input_tokens=(\d+)')
    re_out   = re.compile(r'codex\.turn\.token_usage\.output_tokens=(\d+)')

    for ts, body in rows:
        # Dedup by turn_id within SQLite results
        m_turn = re_turn.search(body)
        turn_id = m_turn.group(1) if m_turn else str(ts)
        if turn_id in seen_sqlite_turns:
            continue
        seen_sqlite_turns.add(turn_id)

        # Extract token counts
        m_inp   = re_inp.search(body)
        m_cache = re_cache.search(body)
        m_out   = re_out.search(body)

        inp    = int(m_inp.group(1))   if m_inp   else 0
        cached = int(m_cache.group(1)) if m_cache else 0
        out    = int(m_out.group(1))   if m_out   else 0

        if inp == 0:
            continue

        total_cost += cost_for_tokens(inp, cached, out)
        total_turns += 1

    return total_cost, total_turns


def main():
    # type: () -> None
    now = datetime.now(timezone.utc)
    window_start, resets_at = get_weekly_window_start()

    # Scan both data sources
    jsonl_cost, jsonl_turns, seen_ids, jsonl_resets = scan_jsonl(window_start)
    sqlite_cost, sqlite_turns = scan_sqlite(window_start, seen_ids)

    # OLD LOGIC (disabled 2026-05-21): "if JSONL has newer resets_at, use it"
    # was triggered by stray test events that polluted active session JSONLs
    # and caused the weekly window to silently jump forward, dropping $ from
    # $411 to $0.65 because most tokens fell outside the new window.
    # New rule: SQLite is the authoritative source for the reset anchor;
    # JSONL is only used for token counts within the SQLite-anchored window.
    # If SQLite is missing, we fall back to whatever JSONL has as a last resort.
    if resets_at is None and jsonl_resets:
        resets_at = jsonl_resets
        window_start = resets_at - timedelta(minutes=10080)
        jsonl_cost, jsonl_turns, seen_ids, _ = scan_jsonl(window_start)
        sqlite_cost, sqlite_turns = scan_sqlite(window_start, seen_ids)
        try:
            RATE_CACHE.write_text(json.dumps({"resets_at": resets_at.timestamp()}))
        except OSError:
            pass

    # Use the larger of the two sources (they likely overlap,
    # so taking max avoids double-counting)
    total_cost = max(jsonl_cost, sqlite_cost)
    total_turns = max(jsonl_turns, sqlite_turns)

    out = {
        "ts": int(now.timestamp()),
        "cost_week_usd": round(total_cost, 2),
        "turns_week": total_turns,
        "window_start": window_start.isoformat(),
        "resets_at": resets_at.isoformat() if resets_at else None,
        "model": "gpt-5.5",
        "pricing": {
            "input_per_m": INPUT_PRICE,
            "cached_per_m": CACHED_PRICE,
            "output_per_m": OUTPUT_PRICE,
        },
        "sources": {
            "jsonl": {"cost": round(jsonl_cost, 2), "turns": jsonl_turns},
            "sqlite": {"cost": round(sqlite_cost, 2), "turns": sqlite_turns},
        },
    }
    OUTPUT_FILE.write_text(json.dumps(out, indent=2))

    if "--print" in sys.argv:
        print(json.dumps(out, indent=2))


if __name__ == "__main__":
    main()
