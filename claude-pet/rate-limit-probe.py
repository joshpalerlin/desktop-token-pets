#!/usr/bin/env python3
"""
Clawd pet — rate-limit probe (PERMANENT NO-OAUTH FIX).

Makes a tiny /v1/messages call using the 1-year long-lived token in
Keychain ('Clawd Long-Lived Token'). Anthropic returns the account's
unified rate-limit state in response headers:
    anthropic-ratelimit-unified-5h-utilization  (0.0 - 1.0)
    anthropic-ratelimit-unified-5h-reset        (unix timestamp)
    anthropic-ratelimit-unified-7d-utilization
    anthropic-ratelimit-unified-7d-reset

These reflect the SAME unified org quota that Claude Desktop's plan
usage panel shows. We just write them to ~/.clawd-pet-rate-limits.json.

Cost: 1 token-burn per probe (minimal Haiku call, ~8 input + 1 output).
At every 5min: 288 calls/day = ~3000 tokens/day. Negligible.

This replaces oauth-usage-fetcher.py — no more OAuth refresh dance.
The long-lived token doesn't expire until ~2027-05.

Runs every 60 seconds via launchd (com.clawdpet.rate-limit-probe).
Internal 5min TTL prevents excessive API calls.
"""
import getpass
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

OUTPUT_FILE   = Path.home() / ".clawd-pet-rate-limits.json"
BACKOFF_FILE  = Path.home() / ".clawd-pet-fetcher-backoff"
KEYCHAIN_SERVICE = "Clawd Long-Lived Token"
# Defaults to your macOS short username — the account name the setup step
# stores the token under. Override with CLAWD_PET_KEYCHAIN_ACCOUNT if you
# keep it under a different account name.
KEYCHAIN_ACCOUNT = os.environ.get("CLAWD_PET_KEYCHAIN_ACCOUNT") or getpass.getuser()
API_URL          = "https://api.anthropic.com/v1/messages"
# Don't re-probe more often than this. 60s = matches Claude panel within
# rounding. Cost trade-off: 60s = 90K tokens/week, 300s = 18K tokens/week.
# Both negligible vs the 200M weekly cap (<0.05%).
PROBE_TTL_SEC    = 60
# Default backoff on 429 if no Retry-After header
BACKOFF_ON_429   = 600   # 10 minutes


def _heal_keychain_search_list():
    """Self-heal: ensure the login keychain is in the user search list.

    Root cause of the 2026-07-27 outage: the login keychain silently dropped
    out of the search list (list showed only System.keychain), so
    find-generic-password returned exit 44 even though the token was present.
    add-generic-password still succeeded (writes to the default login keychain)
    which made it look deleted. This restores the normal default so the token
    becomes findable again. Idempotent + safe to run every probe.
    """
    login = os.path.expanduser("~/Library/Keychains/login.keychain-db")
    try:
        cur = subprocess.run(["security", "list-keychains", "-d", "user"],
                             capture_output=True, text=True, timeout=5)
        if "login.keychain" in cur.stdout:
            return False  # already present, nothing to heal
        subprocess.run(
            ["security", "list-keychains", "-d", "user",
             "-s", login, "/Library/Keychains/System.keychain"],
            capture_output=True, text=True, timeout=5,
        )
        return True  # healed
    except (subprocess.TimeoutExpired, OSError):
        return False


def _read_token():
    """Read the long-lived token from keychain. Returns string or None.

    Includes self-heal: if the first read fails, repair the keychain search
    list (see _heal_keychain_search_list) and retry once before giving up.
    """
    def _find():
        try:
            r = subprocess.run(
                ["security", "find-generic-password",
                 "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT, "-w"],
                capture_output=True, text=True, timeout=5,
            )
            if r.returncode != 0:
                return None
            return (r.stdout.strip() or None)
        except (subprocess.TimeoutExpired, OSError):
            return None

    token = _find()
    if token is None:
        # Repair the search list and retry once — the item may just be
        # unfindable because the login keychain fell out of the search list.
        _heal_keychain_search_list()
        token = _find()
    return token


def _in_backoff():
    """True if we hit a 429 recently and shouldn't try the API yet."""
    try:
        until = int(BACKOFF_FILE.read_text().strip())
        return time.time() < until
    except (OSError, ValueError):
        return False


def _atomic_write(path: Path, content: str) -> None:
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(content)
    tmp.replace(path)


def _simplify_iso(ts_unix: int) -> str:
    return datetime.fromtimestamp(ts_unix, tz=timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ")


def _probe(token: str):
    """Make minimal /v1/messages call. Returns dict of rate-limit data,
    or None on failure. Side effect: writes BACKOFF_FILE on 429."""
    body = json.dumps({
        "model": "claude-haiku-4-5",
        "max_tokens": 1,
        "messages": [{"role": "user", "content": "x"}],
    }).encode()
    req = urllib.request.Request(API_URL, data=body, method="POST")
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("anthropic-version", "2023-06-01")
    # claude-code-20250219 is the key flag — tells Anthropic this is a
    # subscription CLI call so it returns the SAME unified rate-limit bucket
    # that Claude Desktop's plan usage panel shows.
    req.add_header("anthropic-beta", "claude-code-20250219,oauth-2025-04-20")
    req.add_header("Content-Type", "application/json")
    req.add_header("User-Agent", "claude-cli/2.1.62")
    req.add_header("x-app", "cli")

    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            headers = dict(resp.headers)
            # Drain body so connection can be reused (good citizenship)
            resp.read()
            try: BACKOFF_FILE.unlink()
            except FileNotFoundError: pass
            return headers
    except urllib.error.HTTPError as e:
        if e.code == 429:
            try:
                wait_s = int(e.headers.get("Retry-After", BACKOFF_ON_429))
            except (TypeError, ValueError):
                wait_s = BACKOFF_ON_429
            BACKOFF_FILE.write_text(str(int(time.time() + wait_s)))
        return None
    except (urllib.error.URLError, TimeoutError):
        return None


def _normalize(headers: dict):
    """Extract the unified rate-limit fields into the pet's expected shape."""
    def pct(k):
        v = headers.get(k)
        if v is None: return None
        try: return round(float(v) * 100.0, 1)
        except ValueError: return None

    def reset(k):
        v = headers.get(k)
        if v is None: return None
        try: return _simplify_iso(int(v))
        except ValueError: return None

    return {
        "ts": int(time.time()),
        "five_hour": {
            "used_pct":  pct("anthropic-ratelimit-unified-5h-utilization"),
            "resets_at": reset("anthropic-ratelimit-unified-5h-reset"),
        },
        "seven_day": {
            "used_pct":  pct("anthropic-ratelimit-unified-7d-utilization"),
            "resets_at": reset("anthropic-ratelimit-unified-7d-reset"),
        },
    }


def main():
    force    = "--force" in sys.argv
    dry_run  = "--dry-run" in sys.argv
    verbose  = "--verbose" in sys.argv

    # TTL check: don't re-probe if last write was recent AND it was real data
    # (not the tracker's fallback)
    if OUTPUT_FILE.exists() and not force and not dry_run:
        age = time.time() - OUTPUT_FILE.stat().st_mtime
        if age < PROBE_TTL_SEC:
            try:
                existing = json.loads(OUTPUT_FILE.read_text())
                if existing.get("_source") != "tracker_fallback":
                    if "--print" in sys.argv:
                        print(OUTPUT_FILE.read_text())
                    return
            except (OSError, json.JSONDecodeError):
                pass

    if _in_backoff() and not force:
        return

    token = _read_token()
    if not token:
        print("ERROR: could not read token from Keychain", file=sys.stderr)
        return

    headers = _probe(token)
    if not headers:
        print("ERROR: API call failed (check token / network)", file=sys.stderr)
        return

    if verbose:
        # Print all rate-limit-related headers for debugging
        rl_headers = {k: v for k, v in headers.items() if "ratelimit" in k.lower()}
        print("RAW rate-limit headers:", json.dumps(rl_headers, indent=2), file=sys.stderr)

    data = _normalize(headers)
    if data["five_hour"]["used_pct"] is None and data["seven_day"]["used_pct"] is not None:
        # Plans with no 5-hour window (e.g. Ultra) send only 7d headers.
        # No 5h limit = nothing used of it: show the 5h gauge as full.
        data["five_hour"] = {"used_pct": 0.0, "resets_at": None, "no_limit": True}
    if data["five_hour"]["used_pct"] is None:
        # API succeeded but no rate-limit headers — likely API tier without
        # plan tracking. Print headers for debug, don't write.
        rl_headers = {k: v for k, v in headers.items() if "ratelimit" in k.lower()}
        print("WARNING: no unified rate-limit headers. Got:", json.dumps(rl_headers, indent=2), file=sys.stderr)
        return

    if not dry_run:
        _atomic_write(OUTPUT_FILE, json.dumps(data, indent=2))
    if "--print" in sys.argv or dry_run:
        print(json.dumps(data, indent=2))


if __name__ == "__main__":
    main()
