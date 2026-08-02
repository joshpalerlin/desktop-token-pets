# Install guide

> **Using an AI coding agent?** Point it at this file — Claude Code, Codex, or
> Cursor can do the whole install for you:
>
> ```
> Read INSTALL.md in this repo and install the desktop pets for me.
> ```
>
> The instructions below are written to be followed by a person *or* an agent.

---

## What you're installing

| Piece | What it does |
|---|---|
| **Clawd** 🦑 | Floating pet showing your **Claude / Claude Code** 5-hour + weekly limit usage |
| **Rick** 🌀 | Floating pet showing your **Codex / ChatGPT** usage |
| **Dashboard** 📊 | Local web page with your full usage history |

You can install either pet on its own. They're independent.

## Requirements

- **macOS** (Apple Silicon or Intel) — these are native Cocoa apps
- **Xcode command line tools** — `xcode-select --install` (provides `clang`)
- **Python 3.8+**
- For Clawd's exact numbers: a **Claude subscription** (Pro/Max) and the
  `claude` CLI installed
- For Rick: the **Codex CLI**, already used at least once (it reads Codex's
  own local logs)

## Install

```bash
git clone https://github.com/joshpalerlin/desktop-token-pets.git
cd desktop-token-pets
chmod +x install.sh setup-token.sh uninstall.sh
./install.sh
```

`./install.sh claude` or `./install.sh codex` installs just one pet.

That script builds both apps from source, packages them with their artwork,
installs the background trackers to `~/.claude-pet/` and `~/.codex-pet/`, and
schedules everything with `launchd` so the pets start at login and refresh
every 60 seconds.

## Connect your Claude account (Clawd only)

Rick needs no setup — it reads Codex's local logs directly.

Clawd works immediately with a rough local estimate, but for **exact** numbers
matching Claude's own usage panel it needs a token from your account:

**Step 1** — mint a token in your own terminal:

```bash
claude setup-token
```

That prints a long-lived token starting with `sk-ant-oat01-...`. Copy it.

**Step 2** — store it safely:

```bash
./setup-token.sh
```

A masked macOS dialog opens. Paste the token there and it goes **straight into
your login Keychain**.

### Security notes (worth reading)

- The token is **never** printed, written to a file, or added to your shell
  history — the dialog masks it and the script writes it directly to the
  Keychain.
- **Never paste your token into a chat with an AI agent**, including whichever
  agent is helping you install this. Agents keep conversation history. If an
  agent is running this install for you, have it run `./setup-token.sh` and
  *you* type the token into the dialog yourself.
- Nothing in this repository contains or collects credentials. The token stays
  on your Mac and is sent only to Anthropic's own API.
- To remove it later: `./uninstall.sh --with-token`

## Verify it worked

```bash
# Are the pets running?
pgrep -lf "ClawdPet|CodexPetLimitRings"

# Is fresh data arriving? (should be seconds old, not hours)
ls -l ~/.clawd-pet-rate-limits.json

# What does the probe see right now?
python3 ~/.claude-pet/rate-limit-probe.py --force --print
```

The last command should print your real `used_pct` for the 5-hour and 7-day
windows. Compare it against Claude's own usage panel — they should match.

## Using the pets

- **Drag** either pet to reposition it. Position is remembered.
- **Drag the bottom-right corner** of Clawd to resize it.
- **⌥⌘P** hides/shows both pets at once.
- **Right-click** Clawd for its menu.

## Dashboard

```bash
cd dashboard
python3 aggregator.py && python3 -m http.server 18791
```

Then open <http://localhost:18791/dashboard.html>. See
[dashboard/README.md](dashboard/README.md) for details.

## Troubleshooting

| Problem | Fix |
|---|---|
| Pet doesn't appear | `pgrep -lf ClawdPet` — if empty, check `/tmp/com.clawdpet.app.err.log` |
| Numbers frozen / stale | `python3 ~/.claude-pet/rate-limit-probe.py --force --print` and read the error it prints |
| "could not read token from Keychain" | Re-run `./setup-token.sh`. The probe also self-repairs the most common macOS keychain fault automatically. |
| Pet quits instantly after a rebuild | It needs re-signing: `codesign --force --deep -s - ~/Applications/ClawdPet.app` |
| Rick shows nothing | Use Codex at least once so it writes local logs, then wait 60s |
| Dashboard is blank | Run `python3 aggregator.py` first — it generates `rollup.json` |

## Uninstall

```bash
./uninstall.sh              # remove pets, schedules, and app bundles
./uninstall.sh --with-token # also delete the Keychain token
```

Your Claude/Codex usage logs are never modified — this project only reads them.
