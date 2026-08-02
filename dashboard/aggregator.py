#!/usr/bin/env python3
"""
Unified Usage Aggregator — Claude Code + Codex  (v4)
=====================================================
Reads local session logs (READ-ONLY) and produces rollup.json.

CALCULATION = EXACT MATCH with the pet trackers (single source of truth):
  - Claude side  → mirrors ~/clawd-pet/token-tracker.py (Clawbot/ClawdPet)
  - Codex side   → mirrors ~/.rick-pet/token-tracker.py (Rick/Ricklet)

Same pricing tables. Same scanning approach. Same cost formula.
Anything else = wrong by definition.

Claude Code: NO message-id dedup (Clawbot does NOT dedup).
Codex:       Dedup by turn timestamp within JSONL (Rick's approach),
             plus SQLite reader for active sessions not yet flushed to JSONL.

Sources (cited inline per metric):
  Claude Code: ~/.claude/projects/*/[session].jsonl
    - "assistant" records carry message.usage + message.model
    - cost = (in*in_p + out*out_p + cache_create*cw_p + cache_read*cr_p) / 1M

  Codex JSONL: ~/.codex/archived_sessions/rollout-*.jsonl
               ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl
    - event_msg.payload.type=token_count → info.last_token_usage per turn

  Codex SQLite: ~/.codex/logs_2.sqlite
    - logs table: feedback_log_body rows with codex.turn.token_usage fields
    - Covers active/recent sessions not yet written to JSONL

  All Codex turns priced as GPT-5.5 per Rick:
    $5/M input, $0.50/M cached, $30/M output (+ reasoning at output rate)
"""

import json
import os
import re
import sqlite3
import sys
from collections import defaultdict
from datetime import datetime, timezone, timedelta
from pathlib import Path

HOME = Path.home()
CLAUDE_PROJECTS = HOME / ".claude" / "projects"
CODEX_ARCHIVED  = HOME / ".codex" / "archived_sessions"
CODEX_SESSIONS  = HOME / ".codex" / "sessions"
CODEX_DB        = HOME / ".codex" / "logs_2.sqlite"
OUTPUT          = Path(__file__).parent / "rollup.json"

# Session boundary rule (Rule CC-50 timezone — local time inferred from system)
IDLE_GAP_MINUTES = 10  # gap > this ends a continuous-work session

# PRICING TABLES — copied verbatim from the pet trackers.
# Anthropic side (matches ~/clawd-pet/token-tracker.py PRICING dict).
# OpenAI side (matches ~/.rick-pet/token-tracker.py — Rick treats all
# Codex usage as GPT-5.5 regardless of which gpt-5* variant the session
# reports, because that's the user's actual product tier).
PRICING = {
    # Anthropic (in / cache_write / cache_read / out)
    "claude-fable-5":             {"in": 10.00, "cw": 12.50, "cr": 1.00, "out": 50.00},
    "claude-opus-4-8":            {"in":  5.00, "cw":  6.25, "cr": 0.50, "out": 25.00},
    "claude-opus-4-7":            {"in": 15.00, "cw": 18.75, "cr": 1.50, "out": 75.00},
    "claude-opus-4-6":            {"in": 15.00, "cw": 18.75, "cr": 1.50, "out": 75.00},
    "claude-opus-4-5":            {"in": 15.00, "cw": 18.75, "cr": 1.50, "out": 75.00},
    "claude-sonnet-4-7":          {"in":  3.00, "cw":  3.75, "cr": 0.30, "out": 15.00},
    "claude-sonnet-4-6":          {"in":  3.00, "cw":  3.75, "cr": 0.30, "out": 15.00},
    "claude-sonnet-4-5":          {"in":  3.00, "cw":  3.75, "cr": 0.30, "out": 15.00},
    "claude-haiku-4-5":           {"in":  1.00, "cw":  1.25, "cr": 0.10, "out":  5.00},
    "claude-haiku-4-5-20251001":  {"in":  1.00, "cw":  1.25, "cr": 0.10, "out":  5.00},
    # OpenAI / Codex — Rick prices everything at GPT-5.5 rates.
    "gpt-5":                      {"in":  5.00, "cw":  5.00, "cr": 0.50, "out": 30.00},
    "gpt-5.1":                    {"in":  5.00, "cw":  5.00, "cr": 0.50, "out": 30.00},
    "gpt-5.5":                    {"in":  5.00, "cw":  5.00, "cr": 0.50, "out": 30.00},
    "gpt-5.3-codex":              {"in":  5.00, "cw":  5.00, "cr": 0.50, "out": 30.00},
    "gpt-5-codex":                {"in":  5.00, "cw":  5.00, "cr": 0.50, "out": 30.00},
}
# Fallbacks per family — Claude default is Sonnet, Codex default is GPT-5.5.
DEFAULT_PRICE_CLAUDE = {"in": 3.00, "cw": 3.75, "cr": 0.30, "out": 15.00}
DEFAULT_PRICE_CODEX  = {"in": 5.00, "cw": 5.00, "cr": 0.50, "out": 30.00}


def price_for(model: str, engine: str = "cc") -> dict:
    key = (model or "").lower().strip()
    if key in PRICING:
        return PRICING[key]
    for candidate, price in PRICING.items():
        if candidate in key or key in candidate:
            return price
    return DEFAULT_PRICE_CODEX if engine == "codex" else DEFAULT_PRICE_CLAUDE


def cost_for(model: str, usage: dict, engine: str = "cc") -> float:
    p = price_for(model, engine)
    in_t  = usage.get("input_tokens", 0) or 0
    out_t = usage.get("output_tokens", 0) or 0
    cw_t  = usage.get("cache_creation_input_tokens", 0) or 0
    cr_t  = usage.get("cache_read_input_tokens", 0) or 0
    return (in_t * p["in"] + out_t * p["out"] + cw_t * p["cw"] + cr_t * p["cr"]) / 1_000_000


def _prettify_slug(slug):
    """Turn a Codex working-folder slug into a readable fallback label.
    'goal-audit-and-fix-vm-sandbox' -> 'goal audit and fix vm sandbox'."""
    if not slug:
        return None
    s = str(slug).replace("-", " ").replace("_", " ").strip()
    return s[:70] if s else None


def parse_iso(ts: str):
    try:
        if ts.endswith("Z"):
            ts = ts[:-1] + "+00:00"
        return datetime.fromisoformat(ts)
    except Exception:
        return None


# ─── Claude Code reader ─────────────────────────────────────────────────────
def _claude_first_user_text(d):
    """Extract plain text of a Claude 'user' record, or None if not human text."""
    m = d.get("message") or {}
    c = m.get("content") if isinstance(m, dict) else None
    if isinstance(c, str):
        txt = c
    elif isinstance(c, list):
        txt = None
        for part in c:
            if isinstance(part, dict) and part.get("type") == "text":
                txt = part.get("text")
                break
    else:
        txt = None
    if not txt:
        return None
    txt = txt.strip()
    # Skip tool-result / system-injected blocks (start with '<' or command tags)
    if txt.startswith("<") or txt.startswith("Caveat:") or not txt:
        return None
    return txt


def iter_claude_events():
    """Yield (ts, model, usage, session_id, topic) per assistant message.

    NO message-id dedup — Clawbot reads every assistant record.
    Topic = the name shown in the Claude app sidebar. Priority:
      1. 'custom-title' (customTitle)  — session he manually renamed
      2. 'ai-title'     (aiTitle)      — Claude's auto-generated title
      3. first user prompt, truncated short  — last-resort fallback
    """
    if not CLAUDE_PROJECTS.exists():
        return
    for project_dir in CLAUDE_PROJECTS.iterdir():
        if not project_dir.is_dir():
            continue
        for fp in project_dir.glob("*.jsonl"):
            custom_title = None
            ai_title = None
            first_user = None
            session_id = None
            events = []
            try:
                with fp.open("r", errors="replace") as fh:
                    for line in fh:
                        if not line.strip():
                            continue
                        try:
                            d = json.loads(line)
                        except Exception:
                            continue
                        t = d.get("type")
                        if t == "custom-title":
                            ct = d.get("customTitle")
                            if ct:
                                custom_title = ct
                            if not session_id:
                                session_id = d.get("sessionId")
                        elif t == "ai-title":
                            at = d.get("aiTitle")
                            if at:
                                ai_title = at
                            if not session_id:
                                session_id = d.get("sessionId")
                        elif t == "user" and first_user is None:
                            first_user = _claude_first_user_text(d)
                        elif t == "assistant":
                            if '"usage"' not in line:
                                continue
                            msg = d.get("message") or {}
                            if not isinstance(msg, dict):
                                continue
                            usage = msg.get("usage") or {}
                            if not usage:
                                continue
                            model = msg.get("model") or "claude-unknown"
                            if model in ("<synthetic>", "synthetic", ""):
                                continue
                            ts = parse_iso(d.get("timestamp") or "")
                            if not ts:
                                continue
                            sid = d.get("sessionId") or str(fp)
                            if not session_id:
                                session_id = sid
                            events.append((ts, model, usage, sid))
            except Exception:
                continue
            topic = (custom_title
                     or ai_title
                     or _short_fallback(first_user)
                     or "(untitled session)")
            for ts, model, usage, sid in events:
                yield ts, model, usage, sid, topic


# ─── Codex thread-title map ──────────────────────────────────────────────────
# session_index.jsonl holds the SAME clean short titles shown in the Codex
# app sidebar ("Build travel intelligence layer", "VM/MAC Full Migration").
# state_5.sqlite.title is the raw first prompt (a wall of text) for most threads,
# so it is only used as a last-resort truncated fallback for threads the index
# never named (PONG/heartbeat automation noise).
CODEX_STATE_DB = HOME / ".codex" / "state_5.sqlite"
CODEX_SESSION_INDEX = HOME / ".codex" / "session_index.jsonl"


def _short_fallback(raw, limit=48):
    """Collapse a raw first-prompt into a short one-line label."""
    if not raw:
        return None
    line = str(raw).strip().splitlines()[0].strip()
    if len(line) > limit:
        line = line[:limit].rstrip() + "…"
    return line or None


def load_codex_titles():
    """Return (titles, archived_ids) for Codex threads.

    titles       = {thread_id: title}  — clean app-sidebar names. Primary source
                   is session_index.jsonl (authoritative, matches the Codex app);
                   threads the index never named fall back to a short truncated
                   version of their raw prompt.
    archived_ids = {thread_id, ...}     — threads archived in the app. These
                   are hidden from the per-topic table so the dashboard matches
                   the sidebar (their spend still counts in the engine total).
    """
    titles, archived_ids = {}, set()

    # Primary: clean titles from the session index (last occurrence wins).
    if CODEX_SESSION_INDEX.exists():
        try:
            with CODEX_SESSION_INDEX.open("r", errors="replace") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        rec = json.loads(line)
                    except Exception:
                        continue
                    tid = rec.get("id")
                    name = rec.get("thread_name")
                    if tid and name and str(name).strip():
                        titles[str(tid)] = str(name).strip()
        except Exception:
            pass

    # archived flags + short fallback titles for threads missing from the index.
    if CODEX_STATE_DB.exists():
        try:
            conn = sqlite3.connect(str(CODEX_STATE_DB), timeout=5)
            for tid, title, archived in conn.execute(
                    "SELECT id, title, archived FROM threads"):
                if not tid:
                    continue
                tid = str(tid)
                if archived:
                    archived_ids.add(tid)
                if tid not in titles:
                    fb = _short_fallback(title)
                    if fb:
                        titles[tid] = fb
            conn.close()
        except Exception:
            pass

    return titles, archived_ids


# ─── Codex JSONL reader ──────────────────────────────────────────────────────
def iter_codex_jsonl_events(codex_titles: dict, archived_ids: set = frozenset()):
    """Yield (ts, model, usage, session_path, topic) per token_count event.

    Dedup by timestamp within JSONL files (matches Rick's approach).
    Topic resolved from session_meta.id → state_5.threads.title; falls back to
    the working-folder name, else untitled. Returns seen_ts epochs for dedup.
    """
    dirs = []
    if CODEX_ARCHIVED.exists():
        dirs.append(CODEX_ARCHIVED)
    if CODEX_SESSIONS.exists():
        dirs.append(CODEX_SESSIONS)

    seen_ts = set()   # ISO timestamp strings — dedup within JSONL
    events  = []

    for root in dirs:
        for fp in root.rglob("rollout-*.jsonl"):
            session_model = "gpt-5-codex"
            session_path = str(fp)
            thread_id = None
            cwd_tail = None
            file_events = []
            try:
                with fp.open("r", errors="replace") as fh:
                    for line in fh:
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            d = json.loads(line)
                        except Exception:
                            continue
                        t = d.get("type")
                        payload = d.get("payload") or {}
                        if t == "session_meta":
                            thread_id = payload.get("id") or thread_id
                            cwd = payload.get("cwd") or ""
                            if cwd:
                                cwd_tail = str(cwd).rstrip("/").split("/")[-1]
                            inst = payload.get("base_instructions") or {}
                            if isinstance(inst, dict):
                                text = inst.get("text", "") or ""
                                m = re.search(r"based on (GPT-?5[\w\-]*(?:\.\d+)?)", text, re.I)
                                if m:
                                    session_model = m.group(1).lower().replace(" ", "").rstrip(".")
                        elif t == "event_msg" and payload.get("type") == "token_count":
                            ts_str = d.get("timestamp") or ""
                            if not ts_str:
                                continue
                            # Dedup by timestamp (Rick's approach)
                            if ts_str in seen_ts:
                                continue
                            seen_ts.add(ts_str)

                            info = payload.get("info") or {}
                            last = info.get("last_token_usage") or {}
                            if not last:
                                continue
                            ts = parse_iso(ts_str)
                            if not ts:
                                continue

                            # Bill reasoning at output rate (Rick does this)
                            out_tokens = (last.get("output_tokens") or 0) + (last.get("reasoning_output_tokens") or 0)
                            cached = last.get("cached_input_tokens") or 0
                            raw_in = last.get("input_tokens") or 0
                            usage = {
                                "input_tokens":  max(0, raw_in - cached),
                                "cache_read_input_tokens": cached,
                                "cache_creation_input_tokens": 0,
                                "output_tokens": out_tokens,
                            }
                            file_events.append((ts, session_model, usage, session_path))
            except Exception:
                continue
            # Archived threads: topic=None → counted in engine total, hidden
            # from the per-topic table (matches the Codex app sidebar).
            if thread_id and str(thread_id) in archived_ids:
                topic = None
            else:
                topic = (codex_titles.get(thread_id or "")
                         or _prettify_slug(cwd_tail)
                         or "(untitled session)")
            for ev in file_events:
                events.append((*ev, topic))

    # Convert seen_ts to epoch-second integers for cross-source dedup
    seen_epochs = set()
    for ts_str in seen_ts:
        dt = parse_iso(ts_str)
        if dt:
            seen_epochs.add(int(dt.timestamp()))

    return events, seen_epochs


# ─── Codex SQLite reader ─────────────────────────────────────────────────────
def iter_codex_sqlite_events(seen_epochs: set, codex_titles: dict, archived_ids: set = frozenset()):
    """Yield (ts, model, usage, session_id, topic) from SQLite logs.

    Skips events whose epoch-second timestamp already appeared in JSONL.
    This covers active/recent sessions not yet flushed to JSONL files.
    Topic resolved from logs.thread_id → state_5.threads.title.
    Matches Rick's scan_sqlite() approach.
    """
    if not CODEX_DB.exists():
        return []

    re_turn  = re.compile(r'turn\.id=([a-f0-9\-]+)')
    re_inp   = re.compile(r'codex\.turn\.token_usage\.input_tokens=(\d+)')
    re_cache = re.compile(r'codex\.turn\.token_usage\.cached_input_tokens=(\d+)')
    re_out   = re.compile(r'codex\.turn\.token_usage\.output_tokens=(\d+)')

    events = []
    seen_sqlite_turns = set()

    try:
        conn = sqlite3.connect(str(CODEX_DB), timeout=5)
        rows = conn.execute(
            "SELECT ts, thread_id, feedback_log_body FROM logs "
            "WHERE feedback_log_body LIKE '%codex.turn.token_usage.input_tokens=%' "
            "ORDER BY ts"
        ).fetchall()
        conn.close()
    except Exception:
        return []

    for ts_epoch, thread_id, body in rows:
        # Dedup within SQLite by turn_id
        m_turn = re_turn.search(body)
        turn_id = m_turn.group(1) if m_turn else str(ts_epoch)
        if turn_id in seen_sqlite_turns:
            continue
        seen_sqlite_turns.add(turn_id)

        # Cross-source dedup: skip if this epoch already seen in JSONL
        if int(ts_epoch) in seen_epochs:
            continue

        m_inp   = re_inp.search(body)
        m_cache = re_cache.search(body)
        m_out   = re_out.search(body)

        inp    = int(m_inp.group(1))   if m_inp   else 0
        cached = int(m_cache.group(1)) if m_cache else 0
        out    = int(m_out.group(1))   if m_out   else 0

        if inp == 0:
            continue

        ts = datetime.fromtimestamp(ts_epoch, tz=timezone.utc)
        usage = {
            "input_tokens": max(0, inp - cached),
            "cache_read_input_tokens": cached,
            "cache_creation_input_tokens": 0,
            "output_tokens": out,  # SQLite format has no separate reasoning field
        }
        if thread_id and str(thread_id) in archived_ids:
            topic = None  # archived → engine total only, hidden from topic table
        else:
            topic = codex_titles.get(str(thread_id or "")) or "(active session)"
        events.append((ts, "gpt-5-codex", usage, f"sqlite:{turn_id}", topic))

    return events


# ─── Real focus time (macOS Screen Time) ─────────────────────────────────────
# The log-based "engine activity" counts AI work (both engines summed, incl.
# parallel + background runs) — NOT the human's real time. macOS Screen Time
# records actual per-app foreground focus, which IS the human's real time.
# We read it (read-only) and freeze it into the ledger so it survives Screen
# Time's ~30-day retention. Focus tracking only exists from the first day
# Screen Time has data (its history window), reported as focus_tracking_start.
KNOWLEDGE_DB = HOME / "Library" / "Application Support" / "Knowledge" / "knowledgeC.db"
SCREENTIME_APPS = {
    "com.anthropic.claudefordesktop": "cc",
    "com.openai.codex": "codex",
}


def load_screentime_focus():
    """Return ({(date, engine): focus_minutes}, earliest_date_str_or_None)."""
    focus, earliest = {}, None
    if not KNOWLEDGE_DB.exists():
        return focus, earliest
    try:
        conn = sqlite3.connect(f"file:{KNOWLEDGE_DB}?mode=ro", uri=True, timeout=5)
        rows = conn.execute(
            """SELECT date(ZSTARTDATE+978307200,'unixepoch','localtime') AS day,
                      ZVALUESTRING AS app,
                      SUM(ZENDDATE-ZSTARTDATE)/60.0 AS minutes
               FROM ZOBJECT
               WHERE ZSTREAMNAME='/app/usage'
                 AND ZVALUESTRING IN ('com.anthropic.claudefordesktop','com.openai.codex')
               GROUP BY day, app""")
        for day, app, minutes in rows:
            eng = SCREENTIME_APPS.get(app)
            if not eng or not day:
                continue
            focus[(day, eng)] = focus.get((day, eng), 0.0) + float(minutes or 0)
            if earliest is None or day < earliest:
                earliest = day
        conn.close()
    except Exception:
        pass  # Screen Time DB may need Full Disk Access; skip gracefully if blocked
    return focus, earliest


# ─── Permanent history ledger ────────────────────────────────────────────────
# The dashboard recomputes from LIVE logs, but Claude Code / Codex delete old
# session logs over time — so past days would silently shrink. This ledger is an
# append-only store of the computed per-day numbers: once a day is recorded it is
# NEVER lost, even after its raw logs are deleted. Merge rule = field-wise MAX per
# (day, engine, model/topic): a day's usage only ever DROPS when logs are pruned
# (usage is append-only in real time), so the largest value ever observed is the
# true value. Tiny on disk (~33 KB/day → ~120 MB per decade).
LEDGER_FILE = Path(__file__).parent / "history_ledger.json"

_DAILY_ENGINE_FIELDS = ("input", "output", "cache_read", "cache_create", "cost_usd", "events")
_ROW_NUM_FIELDS = ("input", "output", "cache_read", "cache_create",
                   "cost_usd", "events", "total_tokens", "duration_min")


def _merge_history_ledger(daily, daily_models, daily_topics, daily_focus=None):
    """Merge freshly-computed rows into the permanent ledger (field-wise max) and
    return the merged, never-shrinking lists. Writes the ledger back to disk."""
    store = {"daily": {}, "daily_models": {}, "daily_topics": {}, "daily_focus": {}}
    bak = LEDGER_FILE.with_name(LEDGER_FILE.name + ".bak")
    for src in (LEDGER_FILE, bak):  # primary first, fall back to .bak if corrupt/missing
        if not src.exists():
            continue
        try:
            raw = json.loads(src.read_text())
            if any(isinstance(raw.get(k), dict) and raw[k] for k in store):
                for k in store:
                    if isinstance(raw.get(k), dict):
                        store[k] = raw[k]
                break  # loaded a good copy
        except Exception:
            continue  # try the .bak next

    # daily: nested cc/codex dicts → per-engine field-wise max
    for r in daily:
        key = r["date"]
        cur = store["daily"].get(key)
        if cur is None:
            store["daily"][key] = r
        else:
            for eng in ("cc", "codex"):
                a, b = cur.get(eng, {}), r.get(eng, {})
                cur[eng] = {f: max(a.get(f, 0) or 0, b.get(f, 0) or 0) for f in _DAILY_ENGINE_FIELDS}
            cc, cx = cur["cc"], cur["codex"]
            cur["date"] = key
            cur["total_cost_usd"] = round(cc["cost_usd"] + cx["cost_usd"], 4)
            cur["total_tokens"] = (cc["input"] + cc["output"] + cc["cache_read"] + cc["cache_create"]
                                   + cx["input"] + cx["output"] + cx["cache_read"] + cx["cache_create"])
            store["daily"][key] = cur

    # daily_models / daily_topics: flat rows → field-wise max on numeric fields
    def merge_rows(rows, bucket, keyfields, extra_merge=None):
        for r in rows:
            key = "\t".join(str(r[f]) for f in keyfields)
            cur = bucket.get(key)
            if cur is None:
                bucket[key] = r
            else:
                for f in _ROW_NUM_FIELDS:
                    if f in r or f in cur:
                        cur[f] = max(cur.get(f, 0) or 0, r.get(f, 0) or 0)
                if extra_merge:
                    extra_merge(cur, r)
                bucket[key] = cur

    merge_rows(daily_models, store["daily_models"], ("date", "engine", "model"))
    merge_rows(daily_topics, store["daily_topics"], ("date", "engine", "topic"),
               extra_merge=lambda cur, r: cur.update(
                   models=sorted(set(cur.get("models", [])) | set(r.get("models", [])))))

    # daily_focus: real Screen Time focus minutes per (date, engine) → max-merge
    for r in (daily_focus or []):
        key = r["date"] + "\t" + r["engine"]
        cur = store["daily_focus"].get(key)
        if cur is None:
            store["daily_focus"][key] = r
        else:
            cur["focus_min"] = max(cur.get("focus_min", 0) or 0, r.get("focus_min", 0) or 0)
            store["daily_focus"][key] = cur

    try:
        payload = json.dumps(store, default=str)
        # keep the prior good copy as .bak, then write atomically via temp+rename
        if LEDGER_FILE.exists():
            try:
                bak.write_text(LEDGER_FILE.read_text())
            except Exception:
                pass
        tmp = LEDGER_FILE.with_name(LEDGER_FILE.name + ".tmp")
        tmp.write_text(payload)
        tmp.replace(LEDGER_FILE)  # atomic — never leaves a half-written primary
    except Exception:
        pass  # never let a ledger write failure break the live dashboard

    merged_daily = sorted(store["daily"].values(), key=lambda r: r["date"])
    merged_models = sorted(store["daily_models"].values(),
                           key=lambda r: (r["date"], r["engine"], r["model"]))
    merged_topics = sorted(store["daily_topics"].values(),
                           key=lambda r: (r["date"], r["engine"], -r.get("cost_usd", 0)))
    merged_focus = sorted(store["daily_focus"].values(),
                          key=lambda r: (r["date"], r["engine"]))
    return merged_daily, merged_models, merged_topics, merged_focus


# ─── Aggregation ────────────────────────────────────────────────────────────
def daily_key(ts: datetime) -> str:
    return ts.astimezone().strftime("%Y-%m-%d")


def hour_key(ts: datetime) -> int:
    return ts.astimezone().hour


def build_rollup():
    """Returns rollup dict with daily, per-model, hour-of-day, durations."""
    # Daily per-engine totals
    days = defaultdict(lambda: {
        "cc":    {"input": 0, "output": 0, "cache_read": 0, "cache_create": 0, "cost_usd": 0.0, "events": 0},
        "codex": {"input": 0, "output": 0, "cache_read": 0, "cache_create": 0, "cost_usd": 0.0, "events": 0},
    })
    # Per-model per-day breakdown (for date-range filtered model table)
    daily_models = defaultdict(lambda: {"engine": "", "input": 0, "output": 0, "cache_read": 0, "cache_create": 0, "cost_usd": 0.0, "events": 0})
    # Per-topic per-day breakdown (for the range-filtered "Cost by Topic" tables)
    daily_topics = defaultdict(lambda: {"engine": "", "input": 0, "output": 0, "cache_read": 0, "cache_create": 0, "cost_usd": 0.0, "events": 0, "models": set()})
    # Topic label per session key (so per-session durations can roll up to topics)
    topic_by_session = {}
    # Hour-of-day local time (for "when do I work" chart)
    hour_of_day = defaultdict(lambda: {"cc": 0, "codex": 0})
    # Day-of-week × hour-of-day (for richer "when" heatmap)
    weekday_hour = defaultdict(lambda: {"cc": 0, "codex": 0})
    # Per-session timeline (for duration calc)
    session_timeline = defaultdict(list)

    cc_count = 0
    cx_jsonl_count = 0
    cx_sqlite_count = 0

    def add(engine, ts, model, usage, session_id, topic="(untitled session)"):
        dk = daily_key(ts)
        bucket = days[dk][engine]
        in_t  = usage.get("input_tokens", 0) or 0
        out_t = usage.get("output_tokens", 0) or 0
        cw_t  = usage.get("cache_creation_input_tokens", 0) or 0
        cr_t  = usage.get("cache_read_input_tokens", 0) or 0
        c = cost_for(model, usage, engine)
        bucket["input"] += in_t
        bucket["output"] += out_t
        bucket["cache_read"] += cr_t
        bucket["cache_create"] += cw_t
        bucket["cost_usd"] += c
        bucket["events"] += 1

        mkey = f"{dk}|{engine}|{model}"
        mb = daily_models[mkey]
        mb["engine"] = engine
        mb["input"] += in_t
        mb["output"] += out_t
        mb["cache_read"] += cr_t
        mb["cache_create"] += cw_t
        mb["cost_usd"] += c
        mb["events"] += 1

        # Per-topic per-day bucket (topic is delimited from key by tab — titles
        # may contain '|' but never a tab). topic=None → archived thread: it
        # still counts in the engine/model totals above but is hidden from the
        # per-topic table (so the table matches the Codex app sidebar).
        skey = f"{engine}|{session_id}"
        if topic is not None:
            tkey = f"{dk}\t{engine}\t{topic}"
            tb = daily_topics[tkey]
            tb["engine"] = engine
            tb["input"] += in_t
            tb["output"] += out_t
            tb["cache_read"] += cr_t
            tb["cache_create"] += cw_t
            tb["cost_usd"] += c
            tb["events"] += 1
            tb["models"].add(model)
        topic_by_session[skey] = topic

        local = ts.astimezone()
        hr = local.hour
        wd = local.weekday()
        hour_of_day[hr][engine] += 1
        weekday_hour[(wd, hr)][engine] += 1

        session_timeline[skey].append((local, dk, engine, model))

    # ── Codex thread titles (curated names shown in the app) ─────────────
    codex_titles, codex_archived = load_codex_titles()

    # ── Claude Code (NO dedup — Clawbot reads every assistant record) ────────
    for ts, model, usage, session_id, topic in iter_claude_events():
        add("cc", ts, model, usage, session_id, topic)
        cc_count += 1

    # ── Codex JSONL (dedup by timestamp — matches Rick's JSONL scan) ─────────
    codex_jsonl, seen_epochs = iter_codex_jsonl_events(codex_titles, codex_archived)
    for ts, model, usage, session_id, topic in codex_jsonl:
        add("codex", ts, model, usage, session_id, topic)
        cx_jsonl_count += 1

    # ── Codex SQLite (active sessions not yet in JSONL) ───────────────────────
    for ts, model, usage, session_id, topic in iter_codex_sqlite_events(seen_epochs, codex_titles, codex_archived):
        add("codex", ts, model, usage, session_id, topic)
        cx_sqlite_count += 1

    # ─── Session duration per day per model (and rolled up per topic) ───────
    duration_minutes = defaultdict(float)        # (dk, engine, model) -> minutes
    duration_topic   = defaultdict(float)        # (dk, engine, topic) -> minutes
    for session_key, events in session_timeline.items():
        events.sort(key=lambda e: e[0])
        if not events:
            continue
        topic = topic_by_session.get(session_key)  # None for archived threads
        prev_ts = None
        for ts, dk, _engine, model in events:
            if prev_ts is None:
                gap = 1.0  # first turn = 1 minute active
            else:
                gap_min = (ts - prev_ts).total_seconds() / 60.0
                gap = gap_min if gap_min <= IDLE_GAP_MINUTES else 1.0
            duration_minutes[(dk, _engine, model)] += gap
            if topic is not None:  # archived threads excluded from topic table
                duration_topic[(dk, _engine, topic)] += gap
            prev_ts = ts

    # ─── Build serializable rollup ─────────────────────────────────────────
    daily_sorted = []
    for dk in sorted(days.keys()):
        cc = days[dk]["cc"]
        cx = days[dk]["codex"]
        daily_sorted.append({
            "date": dk,
            "cc":    {**cc, "cost_usd": round(cc["cost_usd"], 4)},
            "codex": {**cx, "cost_usd": round(cx["cost_usd"], 4)},
            "total_cost_usd": round(cc["cost_usd"] + cx["cost_usd"], 4),
            "total_tokens": (cc["input"] + cc["output"] + cc["cache_read"] + cc["cache_create"]
                             + cx["input"] + cx["output"] + cx["cache_read"] + cx["cache_create"]),
        })

    daily_models_list = []
    for k, v in daily_models.items():
        dk, engine, model = k.split("|", 2)
        daily_models_list.append({
            "date": dk, "engine": engine, "model": model,
            **v, "cost_usd": round(v["cost_usd"], 4),
            "total_tokens": v["input"] + v["output"] + v["cache_read"] + v["cache_create"],
            "duration_min": round(duration_minutes.get((dk, engine, model), 0), 1),
        })
    daily_models_list.sort(key=lambda r: (r["date"], r["engine"], r["model"]))

    daily_topics_list = []
    for k, v in daily_topics.items():
        dk, engine, topic = k.split("\t", 2)
        daily_topics_list.append({
            "date": dk, "engine": engine, "topic": topic,
            "models": sorted(v["models"]),
            "input": v["input"], "output": v["output"],
            "cache_read": v["cache_read"], "cache_create": v["cache_create"],
            "cost_usd": round(v["cost_usd"], 4),
            "events": v["events"],
            "total_tokens": v["input"] + v["output"] + v["cache_read"] + v["cache_create"],
            "duration_min": round(duration_topic.get((dk, engine, topic), 0), 1),
        })
    daily_topics_list.sort(key=lambda r: (r["date"], r["engine"], -r["cost_usd"]))

    # Real per-app focus minutes from macOS Screen Time (the human's actual time).
    focus_map, focus_start_live = load_screentime_focus()
    daily_focus_list = [
        {"date": dk, "engine": eng, "focus_min": round(mins, 1)}
        for (dk, eng), mins in focus_map.items()
    ]

    # Merge into the permanent ledger so deleted logs can never shrink history.
    daily_sorted, daily_models_list, daily_topics_list, daily_focus_list = _merge_history_ledger(
        daily_sorted, daily_models_list, daily_topics_list, daily_focus_list)

    # Freeze the header turn-counts from the (never-shrinking) merged daily rows,
    # so "CC turns" reflects all-time recorded activity, not just surviving logs.
    cc_count = sum(d["cc"]["events"] for d in daily_sorted)
    cx_total_events = sum(d["codex"]["events"] for d in daily_sorted)

    hod = [{"hour": h, "cc": hour_of_day[h]["cc"], "codex": hour_of_day[h]["codex"]} for h in range(24)]

    wdh = []
    for wd in range(7):
        for h in range(24):
            v = weekday_hour.get((wd, h), {"cc": 0, "codex": 0})
            wdh.append({"weekday": wd, "hour": h, "cc": v["cc"], "codex": v["codex"]})

    rollup = {
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "sources": {
            "claude_code": str(CLAUDE_PROJECTS),
            "codex_jsonl_archived": str(CODEX_ARCHIVED),
            "codex_jsonl_sessions": str(CODEX_SESSIONS),
            "codex_sqlite": str(CODEX_DB),
        },
        "calculation_notes": {
            "cc_dedup": "none — Clawbot reads every assistant record without dedup",
            "codex_dedup": "by timestamp within JSONL (Rick's approach); SQLite deduped by turn_id and cross-checked against JSONL epochs",
            "codex_reasoning_tokens": "billed at output rate (Rick: reasoning_output_tokens + output_tokens)",
            "idle_gap_minutes": IDLE_GAP_MINUTES,
        "pricing_basis": "Anthropic + OpenAI public API list prices (2026-06). Subscription users — these are API-equivalent estimates.",
        },
        "event_counts": {
            "cc": cc_count,
            "codex_jsonl": cx_jsonl_count,
            "codex_sqlite": cx_sqlite_count,
            "codex_total": cx_total_events,
        },
        "daily": daily_sorted,
        "daily_models": daily_models_list,
        "daily_topics": daily_topics_list,
        "daily_focus": daily_focus_list,
        "hour_of_day": hod,
        "weekday_hour": wdh,
        "tracking": {
            # When real data coverage begins for each metric (frozen in the ledger).
            "engine_start": (daily_sorted[0]["date"] if daily_sorted else None),
            "focus_start": (min((r["date"] for r in daily_focus_list), default=None)),
            "focus_note": "Real app-focus time from macOS Screen Time (kept ~30 days by macOS; frozen permanently here from focus_start onward).",
            "engine_note": "AI engine activity from session logs. Claude Code data before the ledger existed was partly deleted; Codex history is intact.",
        },
    }
    return rollup


# ─── Standalone HTML build ─────────────────────────────────────────────────
def write_standalone(rollup):
    template_path = Path(__file__).parent / "dashboard.html"
    standalone_path = Path(__file__).parent / "dashboard-standalone.html"
    if not template_path.exists():
        return
    html = template_path.read_text()
    pattern = re.compile(r"async function load\(\)\s*\{[\s\S]*?\n\}\s*\n", re.MULTILINE)
    # Embed the rollup as a JS string literal. Escape every "<" as the JS unicode
    # escape < so any captured "</script>" / "<!--" inside topic titles or
    # prompts can't prematurely close the <script> block in the browser's HTML
    # parser. < parses back to "<" in JS, so the data is identical at runtime.
    embedded = json.dumps(json.dumps(rollup, default=str)).replace("<", "\\u003c")
    replacement = (
        "async function load() {\n"
        f"  const data = JSON.parse({embedded});\n"
        "  render(data);\n"
        "}\n\n"
    )
    # Pass replacement as a function so re does NOT interpret backslash escapes
    # (\n, \u, \1, etc.) inside the embedded JSON string literal and corrupt it.
    new_html, n = pattern.subn(lambda _m: replacement, html, count=1)
    if n != 1:
        raise RuntimeError("standalone build failed: could not locate load() in template")
    standalone_path.write_text(new_html)


def main():
    print("Reading logs…")
    rollup = build_rollup()
    OUTPUT.write_text(json.dumps(rollup, indent=2, default=str))
    write_standalone(rollup)
    ec = rollup["event_counts"]
    print(f"Wrote {OUTPUT}")
    print(f"CC events:          {ec['cc']:,}")
    print(f"Codex JSONL events: {ec['codex_jsonl']:,}")
    print(f"Codex SQLite events:{ec['codex_sqlite']:,}")
    print(f"Codex total:        {ec['codex_total']:,}")
    print(f"Days covered:       {len(rollup['daily'])}")
    if rollup["daily"]:
        latest = rollup["daily"][-1]
        print(f"Latest day:         {latest['date']}  CC=${latest['cc']['cost_usd']}  Codex=${latest['codex']['cost_usd']}  Total=${latest['total_cost_usd']}")
    # 7-day summary
    from_date = (datetime.now().astimezone() - timedelta(days=6)).strftime("%Y-%m-%d")
    week_cc = sum(d["cc"]["cost_usd"] for d in rollup["daily"] if d["date"] >= from_date)
    week_cx = sum(d["codex"]["cost_usd"] for d in rollup["daily"] if d["date"] >= from_date)
    print(f"\n7-day totals (from {from_date}):")
    print(f"  CC:    ${week_cc:,.2f}")
    print(f"  Codex: ${week_cx:,.2f}")
    print(f"  Total: ${week_cc + week_cx:,.2f}")


if __name__ == "__main__":
    main()
