#!/usr/bin/env python3
"""
Rick pet — rate limit fetcher (passthrough).
Reads the latest Codex rate-limit event from SQLite and writes
to ~/.rick-pet-rate-limits.json. The pet primarily reads SQLite
directly; this file is a backup/inspection source.
"""
import json, sqlite3, sys, time
from datetime import datetime, timezone
from pathlib import Path

CODEX_DB = Path.home() / ".codex" / "logs_2.sqlite"
OUTPUT_FILE = Path.home() / ".rick-pet-rate-limits.json"

def _ts(s):
    if not s: return None
    return datetime.fromtimestamp(float(s), tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

def main():
    if not CODEX_DB.exists(): sys.exit(0)
    try:
        conn = sqlite3.connect(str(CODEX_DB), timeout=5)
        row = conn.execute(
            "SELECT feedback_log_body FROM logs WHERE feedback_log_body LIKE '%\"type\":\"codex.rate_limits\"%' ORDER BY ts DESC LIMIT 1"
        ).fetchone()
        conn.close()
    except sqlite3.Error: sys.exit(0)
    if not row: sys.exit(0)
    body = row[0]
    idx = body.find('{"type":"codex.rate_limits"')
    if idx < 0: sys.exit(0)
    data = json.loads(body[idx:])
    rl = data.get("rate_limits") or {}
    primary = rl.get("primary") or {}
    secondary = rl.get("secondary") or {}
    out = {
        "ts": int(time.time()),
        "five_hour": {"used_pct": primary.get("used_percent", 0), "resets_at": _ts(primary.get("reset_at"))} if primary else None,
        "seven_day": {"used_pct": secondary.get("used_percent", 0), "resets_at": _ts(secondary.get("reset_at"))} if secondary else None,
    }
    tmp = OUTPUT_FILE.with_name(OUTPUT_FILE.name + ".tmp")
    tmp.write_text(json.dumps(out, indent=2))
    tmp.replace(OUTPUT_FILE)
    if "--print" in sys.argv: print(json.dumps(out, indent=2))

if __name__ == "__main__":
    main()
