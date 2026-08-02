#!/usr/bin/env python3
"""
Clawd pet token tracker — SINGLE SOURCE OF TRUTH for pet's usage display.

Reads CC conversation JSONL files, sums token usage over the 5h and 7d windows,
writes BOTH output files for the pet:
  ~/.clawd-pet-tokens.json       — token counts + USD cost (for cost display)
  ~/.clawd-pet-rate-limits.json  — used_pct + resets_at (for fuel gauges)

No OAuth needed. No watchdog. No 8-hour refresh dance. Just reads local files.

Run every 60 seconds via launchd (com.clawdpet.token-tracker).

NOTE: Limits below are CALIBRATED from real Anthropic API readings on 2026-05-16:
  When API reported 5h=43%, local count = 120M → real cap ≈ 280M
  When API reported W=13%,  local count = 497M → real cap ≈ 4B
Adjust if Anthropic changes the Max plan limits.
"""
import json
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

# Anthropic API pricing in USD per million tokens.
# Source: https://www.anthropic.com/pricing (verified 2026-06-11)
# Keys are model IDs as they appear in CC's JSONL metadata.
PRICING = {
    # input, output, cache_creation, cache_read
    "claude-fable-5":    (10.00, 50.00, 12.50, 1.00),
    "claude-opus-4-8":   (5.00,  25.00, 6.25,  0.50),
    "claude-sonnet-4-6":  (3.00,  15.00, 3.75,  0.30),
    "claude-sonnet-4-7":  (3.00,  15.00, 3.75,  0.30),
    "claude-opus-4-6":    (15.00, 75.00, 18.75, 1.50),
    "claude-opus-4-7":    (15.00, 75.00, 18.75, 1.50),
    "claude-haiku-4-5":   (1.00,   5.00, 1.25,  0.10),
    "claude-haiku-4-5-20251001": (1.00, 5.00, 1.25, 0.10),
}
# Per-family tiers (input, output, cache_creation, cache_read) — USD per 1M.
# Used as a fallback when an exact model ID isn't in PRICING above, so a
# newly-released model version (e.g. opus-4-9) auto-prices at the right tier
# instead of silently falling back to the cheapest rate and under-counting.
OPUS_PRICING    = (15.00, 75.00, 18.75, 1.50)
SONNET_PRICING  = (3.00,  15.00, 3.75,  0.30)
HAIKU_PRICING   = (1.00,   5.00, 1.25,  0.10)
FABLE_PRICING   = (10.00, 50.00, 12.50, 1.00)
DEFAULT_PRICING = SONNET_PRICING  # last-resort fallback = Sonnet pricing


def _price_for(model: str):
    """Resolve pricing for a model ID. Exact match first, then family
    substring (opus/haiku/sonnet), then Sonnet default. This guarantees a
    new model release is never silently billed at the wrong tier."""
    if model in PRICING:
        return PRICING[model]
    m = (model or "").lower()
    if "fable" in m:
        return FABLE_PRICING
    if "opus" in m:
        return OPUS_PRICING
    if "haiku" in m:
        return HAIKU_PRICING
    if "sonnet" in m:
        return SONNET_PRICING
    return DEFAULT_PRICING

# Plan limits — CALIBRATED from real Claude panel readings (2026-05-16).
# IMPORTANT: cache_read tokens are EXCLUDED from the count (Anthropic
# doesn't count them toward plan limits). So these limits apply to
# input + output + cache_creation only.
# Re-recalibrated 2026-05-16 (final): The /usage API revealed Claude uses
# clock-aligned 5h blocks (resets_at always lands on XX:30:00), NOT
# inactivity-based bursts. Calibrated from one real 5h block's token
# count vs the /usage percentage it reported → 5h limit ≈ 20M.
# Default values used the FIRST TIME ever. Auto-recalibration silently
# updates these from real Anthropic data whenever the OAuth fetcher
# succeeds (stored in CALIBRATION_FILE). See _auto_recalibrate() below.
DEFAULT_LIMIT_5H_TOKENS   = 20_000_000    # 20M tokens / 5-hour block
DEFAULT_LIMIT_WEEK_TOKENS = 200_000_000   # 200M tokens / weekly window

PROJECTS_DIR      = Path.home() / ".claude" / "projects"
TOKENS_FILE       = Path.home() / ".clawd-pet-tokens.json"
RATE_LIMITS_FILE  = Path.home() / ".clawd-pet-rate-limits.json"
CALIBRATION_FILE  = Path.home() / ".clawd-pet-calibration.json"


def parse_ts(s: str) -> datetime:
    """Parse ISO timestamp from JSONL, returns aware UTC datetime."""
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def cost_for(model: str, usage: dict) -> float:
    """Calculate equivalent API cost in USD for a single message."""
    inp_p, out_p, cc_p, cr_p = _price_for(model)
    inp = usage.get("input_tokens", 0)
    out = usage.get("output_tokens", 0)
    cc  = usage.get("cache_creation_input_tokens", 0)
    cr  = usage.get("cache_read_input_tokens", 0)
    return (inp * inp_p + out * out_p + cc * cc_p + cr * cr_p) / 1_000_000


def collect_messages(window_start: datetime):
    """Walk all JSONL files, return list of (ts, tokens, cost) for each
    assistant message after window_start, sorted oldest-first."""
    msgs = []
    for jsonl in PROJECTS_DIR.rglob("*.jsonl"):
        try:
            mtime = datetime.fromtimestamp(jsonl.stat().st_mtime, tz=timezone.utc)
        except OSError:
            continue
        if mtime < window_start:
            continue
        try:
            with open(jsonl) as f:
                for line in f:
                    try:
                        d = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if d.get("type") != "assistant":
                        continue
                    ts_str = d.get("timestamp", "")
                    if not ts_str:
                        continue
                    try:
                        ts = parse_ts(ts_str)
                    except ValueError:
                        continue
                    if ts < window_start:
                        continue
                    msg = d.get("message", {})
                    usage = msg.get("usage", {})
                    if not usage:
                        continue
                    model = msg.get("model", "")
                    # IMPORTANT: cache_read tokens do NOT count toward
                    # Anthropic's 5h/weekly plan limits (only toward billing
                    # discount). Source: support.claude.com docs.
                    tokens = (
                        usage.get("input_tokens", 0)
                        + usage.get("output_tokens", 0)
                        + usage.get("cache_creation_input_tokens", 0)
                    )
                    msgs.append((ts, tokens, cost_for(model, usage)))
        except OSError:
            continue
    msgs.sort(key=lambda x: x[0])
    return msgs


# Claude uses CLOCK-ALIGNED 5h blocks — any anchor + N*5h is valid.
# Initial guess based on observation 2026-05-16 (resets_at = 22:30:00 UTC).
# This gets overwritten by auto-recalibration whenever the fetcher
# returns real data.
DEFAULT_BLOCK_ANCHOR_5H = datetime(2026, 5, 16, 22, 30, 0, tzinfo=timezone.utc)


def load_calibration():
    """Load saved calibration; fall back to defaults if missing/corrupt."""
    defaults = {
        "five_hour": {
            "anchor_iso":  DEFAULT_BLOCK_ANCHOR_5H.isoformat(),
            "limit_tokens": DEFAULT_LIMIT_5H_TOKENS,
            "last_recalibrated": None,
        },
        "weekly": {
            "limit_tokens": DEFAULT_LIMIT_WEEK_TOKENS,
            "last_recalibrated": None,
        },
    }
    try:
        loaded = json.loads(CALIBRATION_FILE.read_text())
        # Merge with defaults so new keys don't crash old calibration files
        defaults["five_hour"].update(loaded.get("five_hour", {}))
        defaults["weekly"].update(loaded.get("weekly", {}))
    except (OSError, json.JSONDecodeError):
        pass
    return defaults


def save_calibration(cal):
    """Atomically save calibration."""
    tmp = CALIBRATION_FILE.with_name(CALIBRATION_FILE.name + ".tmp")
    tmp.write_text(json.dumps(cal, indent=2))
    tmp.replace(CALIBRATION_FILE)


def get_current_5h_block(anchor: datetime):
    """Return (block_start, block_end) for the 5h clock-aligned block
    that contains the current time. Blocks are at anchor + N*5h."""
    now = datetime.now(timezone.utc)
    elapsed = (now - anchor).total_seconds()
    block_index = elapsed // (5 * 3600)
    block_end = anchor + timedelta(hours=5 * (block_index + 1))
    block_start = block_end - timedelta(hours=5)
    return block_start, block_end


def _auto_recalibrate(cal, tokens_5h, tokens_week):
    """If rate-limits.json was just written by the REAL fetcher (not us),
    use that real data to silently update our calibration constants.
    This is the self-healing mechanism that prevents drift over time."""
    try:
        existing = json.loads(RATE_LIMITS_FILE.read_text())
    except (OSError, json.JSONDecodeError):
        return cal

    if existing.get("_source") == "tracker_fallback":
        return cal  # That's our own write — nothing to learn from
    fh = existing.get("five_hour") or {}
    sd = existing.get("seven_day") or {}
    now_iso = datetime.now(timezone.utc).isoformat()

    # 5h: update anchor + limit
    if fh.get("resets_at") and fh.get("used_pct") is not None:
        try:
            real_reset = datetime.fromisoformat(
                fh["resets_at"].replace("Z", "+00:00"))
            cal["five_hour"]["anchor_iso"] = real_reset.isoformat()
            real_pct = float(fh["used_pct"])
            # Only re-derive limit when the signal is strong enough to be
            # informative (>=5%) — at 0-2% the math is too noisy.
            if real_pct >= 5.0 and tokens_5h > 0:
                new_limit = int(tokens_5h / (real_pct / 100.0))
                # Sanity bounds: never accept absurd values
                if 5_000_000 <= new_limit <= 100_000_000:
                    cal["five_hour"]["limit_tokens"] = new_limit
            cal["five_hour"]["last_recalibrated"] = now_iso
        except (ValueError, ZeroDivisionError):
            pass

    # Weekly: just update limit (anchor handled by _get_weekly_window_start)
    if sd.get("used_pct") is not None:
        try:
            real_pct = float(sd["used_pct"])
            if real_pct >= 5.0 and tokens_week > 0:
                new_limit = int(tokens_week / (real_pct / 100.0))
                if 50_000_000 <= new_limit <= 1_000_000_000:
                    cal["weekly"]["limit_tokens"] = new_limit
            cal["weekly"]["last_recalibrated"] = now_iso
        except (ValueError, ZeroDivisionError):
            pass

    save_calibration(cal)
    return cal


def collect_5h_block(msgs):
    """From the rolling-5h messages, find the start of the current usage
    block: the FIRST message after the most recent inactivity gap of
    BURST_GAP_MIN+ minutes. Returns (tokens, cost, block_start_ts).
    If there's been no gap inside the 5h window, the block start IS the
    oldest in-window message (i.e. behaves like rolling 5h)."""
    if not msgs:
        return 0, 0.0, None
    block_start_idx = 0
    for i in range(1, len(msgs)):
        gap_min = (msgs[i][0] - msgs[i-1][0]).total_seconds() / 60.0
        if gap_min >= BURST_GAP_MIN:
            block_start_idx = i
    block = msgs[block_start_idx:]
    tokens = sum(m[1] for m in block)
    cost = sum(m[2] for m in block)
    return tokens, cost, block[0][0]


def collect_usage(window_start: datetime):
    """Compatibility wrapper used for the weekly window: sum every message
    in the window (no burst-gap logic — weekly is a fixed 7-day window)."""
    msgs = collect_messages(window_start)
    if not msgs:
        return 0, 0.0, None
    total_tokens = sum(m[1] for m in msgs)
    total_cost = sum(m[2] for m in msgs)
    return total_tokens, total_cost, msgs[0][0]


def _get_weekly_window_start():
    """Get the start of the current weekly rate-limit window.

    Reads the resets_at from the rate-limits file (written by the usage
    fetcher) and uses it as the weekly anchor. The weekly window is 7
    days long, so:
        window_start = resets_at - 7 days

    AUTO-ROLLOVER: if the stored resets_at is in the past (we've crossed
    a 7-day boundary), advance the anchor by 7-day periods until it lands
    in the future. Without this, the window would freeze after the first
    reset and the pet would show "0h" forever.

    Falls back to rolling 7 days if the rate-limits file isn't available.
    """
    rl_file = Path.home() / ".clawd-pet-rate-limits.json"
    now = datetime.now(timezone.utc)
    try:
        rl = json.loads(rl_file.read_text())
        sd = rl.get("seven_day", {})
        resets_at_str = sd.get("resets_at", "") if sd else ""
        if resets_at_str:
            resets_at = datetime.fromisoformat(
                resets_at_str.replace("Z", "+00:00")
            )
            # Advance the anchor by 7-day periods until reset is in the future.
            # Defensive bound: stop after 520 weeks (~10 years) so a malformed
            # anchor can't lock us into an infinite loop.
            for _ in range(520):
                if resets_at > now:
                    break
                resets_at += timedelta(days=7)
            return resets_at - timedelta(days=7)
    except (OSError, json.JSONDecodeError, ValueError):
        pass
    # Fallback: rolling 7 days
    return now - timedelta(days=7)


def _atomic_write(path: Path, content: str) -> None:
    """Write content to path atomically: write a sibling .tmp file and
    rename. If the tracker is killed mid-write, the original file remains
    intact (no partial-JSON corruption for the pet to choke on)."""
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(content)
    tmp.replace(path)


def _simplify_iso(dt: datetime) -> str:
    """Format datetime like the original fetcher: '2026-05-16T17:20:00Z'."""
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def main():
    now = datetime.now(timezone.utc)
    w_week = _get_weekly_window_start()

    # Load calibration (anchor + limits). Self-updates from real Anthropic
    # data whenever the fetcher is working. Falls back to defaults if file
    # doesn't exist yet.
    cal = load_calibration()
    anchor = datetime.fromisoformat(cal["five_hour"]["anchor_iso"])
    limit_5h = cal["five_hour"]["limit_tokens"]
    limit_week = cal["weekly"]["limit_tokens"]

    # 5h uses CLOCK-ALIGNED blocks (not burst/inactivity). Find the current
    # block boundaries, then count tokens from block_start to now.
    block_start_5h, resets_at_5h = get_current_5h_block(anchor)
    msgs_5h = collect_messages(block_start_5h)
    tokens_5h = sum(m[1] for m in msgs_5h)
    cost_5h = sum(m[2] for m in msgs_5h)

    tokens_week, cost_week, oldest_week = collect_usage(w_week)

    # AUTO-RECALIBRATE: DISABLED 2026-05-20. The previous probe-based source
    # of truth was reading the wrong bucket and poisoned the calibration
    # (limit jumped to 884M from 200M). On a stable plan tier, the calibration
    # file is the source of truth — only manually edit ~/.clawd-pet-calibration.json
    # if the plan tier itself changes.
    # cal = _auto_recalibrate(cal, tokens_5h, tokens_week)

    # Clamp percentages to [0, 100] — defensive: protects pet UI from any
    # math accident producing negative or >100 values.
    pct_5h   = max(0.0, min(100.0, 100.0 * tokens_5h / limit_5h))
    pct_week = max(0.0, min(100.0, 100.0 * tokens_week / limit_week))
    # Weekly: end of the weekly window (we derived w_week as window start).
    # Because _get_weekly_window_start auto-rolls forward, resets_at_week
    # is guaranteed to be > now (or == now in the edge case of first run).
    resets_at_week = w_week + timedelta(days=7)

    # File 1: tokens.json (cost display + raw counts) — atomic write
    _atomic_write(TOKENS_FILE, json.dumps({
        "ts": int(now.timestamp()),
        "tokens_5h": tokens_5h,
        "tokens_week": tokens_week,
        "pct_5h": round(pct_5h, 1),
        "pct_week": round(pct_week, 1),
        "cost_5h_usd": round(cost_5h, 2),
        "cost_week_usd": round(cost_week, 2),
        "limit_5h": limit_5h,
        "limit_week": limit_week,
        "week_window_start": w_week.isoformat(),
    }, indent=2))

    # rate-limits.json is owned EXCLUSIVELY by the rate-limit PROBE
    # (rate-limit-probe.py), which reads Anthropic's REAL unified rate-limit
    # headers. This tracker NO LONGER writes a fallback estimate here.
    #
    # Why (root cause of the recurring "drift"): the old fallback estimated the
    # 5h/weekly % from LOCAL token counts ÷ a guessed limit. That estimate is
    # wildly unreliable — it showed weekly 0% (100% used) when the real value was
    # 87%. Whenever the probe had even a brief outage, this tracker stomped the
    # probe's real data with that wrong estimate, and the pet drifted.
    #
    # New rule: if the probe is temporarily down, its LAST REAL value simply
    # persists (stale but correct) and self-heals the moment the probe recovers —
    # far better than overwriting with a wrong estimate. Before the probe's first
    # success the pet shows "--", which is honest. This tracker now owns only
    # tokens.json (the $ cost + raw counts) above.
    #
    # (pct_5h/pct_week above are still used for the $ display logic; we just no
    #  longer publish them as the rate-limit gauges.)

    if "--print" in sys.argv:
        print("=== tokens.json (written by token-tracker) ===")
        print(TOKENS_FILE.read_text())
        print("=== rate-limits.json (written by oauth-usage-fetcher) ===")
        try:
            print(RATE_LIMITS_FILE.read_text())
        except OSError:
            print("(file not present — fetcher not running?)")


if __name__ == "__main__":
    main()
