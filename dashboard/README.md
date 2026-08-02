# Unified Usage Dashboard

Side-by-side view of Claude Code + Codex usage. Static HTML, no server daemon,
no external API calls.

## What's in this folder

| File | Purpose |
|---|---|
| `dashboard.html` | The visualization. Served locally, not opened via `file://`. |
| `aggregator.py` | Reads your local session logs, writes `rollup.json`. |
| `rollup.json` | Generated on first run — aggregated daily/per-model data. |

## How to view

`dashboard.html` `fetch()`es `rollup.json`, so it needs a tiny local web
server — opening the file directly with `file://` will not work.

From this `dashboard/` folder:

```bash
python3 aggregator.py && python3 -m http.server 18791
```

Then open <http://localhost:18791/dashboard.html>. Ctrl-C stops the server.
Nothing persists, nothing is uploaded.

## How to refresh the numbers

Re-run the aggregator, then reload the browser tab:

```bash
python3 aggregator.py
```

The aggregator is idempotent — it re-reads every log file each run, so running
it more often is safe, just wasteful (~10s per run).

## Optional: refresh it automatically

If you want fresh numbers without re-running by hand, schedule the aggregator
hourly with either `launchd` (Mac-native) or `cron @hourly`. Neither is wired
up by default — the dashboard is read-on-demand out of the box.

## What's displayed

1. **Today row** — total tokens, estimated API cost, assistant calls (Claude Code vs Codex).
2. **Donut** — share of total tokens between the two.
3. **7-day trend** — daily estimated cost.
4. **30-day bars** — stacked daily cost.
5. **90-day heatmap** — GitHub-style daily activity.
6. **Model breakdown** — every model seen, sorted by estimated cost.

## Sources read

All read-only, all local, no network calls:

- `~/.claude/projects/*/[session].jsonl` — Claude Code session logs
- `~/.codex/archived_sessions/rollout-*.jsonl` — Codex archived sessions
- `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` — Codex active sessions

Optional extra: macOS Screen Time focus data
(`~/Library/Application Support/Knowledge/knowledgeC.db`). That database is
protected by macOS and needs **Full Disk Access** for your terminal. If access
is denied the aggregator skips it silently — every other panel still works.

## Honest caveats

- Cost figures are **API-equivalent estimates**, not actual money paid. On a
  subscription plan, actual monthly spend is fixed regardless of volume.
  The numbers answer "if I paid retail per token, what would this volume cost?"
- "Today" means today in your local timezone (browser-side).
- Codex doesn't tag the model on each token_count event; the aggregator infers
  it from the session header. If you switch models mid-session, only the first
  is attributed. (Rare.)
- The `<synthetic>` model placeholder in some Claude Code records is filtered
  out (no real tokens).
