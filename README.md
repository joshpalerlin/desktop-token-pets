# 🦑 AI Token Usage Desktop Pets

Cute macOS desktop pets that live on your screen and show your **AI token usage** in real time.

| Pet | Tracks | Look |
|-----|--------|------|
| **Clawd** 🦑 | Claude / Claude Code usage | pixel squid with headphones + usage bars |
| **Rick** 🌀 | Codex / ChatGPT usage | character inside a glowing green portal ring |
| **Dashboard** 📊 | Full usage history | local web dashboard |

Each pet floats on your desktop and shows your **5-hour** and **weekly** limit remaining, plus the equivalent pay-per-token **API cost** of what you've used.

---

## Install

```bash
git clone https://github.com/joshpalerlin/desktop-token-pets.git
cd desktop-token-pets
chmod +x install.sh setup-token.sh uninstall.sh
./install.sh
```

That builds both pets, packages them, and schedules them to run at login.
Then, for exact Claude numbers, run `./setup-token.sh` once.

**Using an AI coding agent?** Just tell it:

```
Read INSTALL.md in this repo and install the desktop pets for me.
```

Full walkthrough, requirements, and troubleshooting: **[INSTALL.md](INSTALL.md)**.

## What you need
- **macOS** (Apple Silicon or Intel)
- **Xcode command-line tools** (`xcode-select --install`) — provides `clang`
- **Python 3.8+**

## How the usage numbers work
The pets show your **real** usage two ways:

1. **Exact (recommended):** a tiny background check reads your account's *real* rate-limit numbers straight from the provider — the same numbers your official plan-usage panel shows. This requires **your own** login token stored in the **macOS Keychain** on **your** machine. `./setup-token.sh` stores it through a masked dialog, so it never appears on screen, in a file, or in your shell history.
2. **Estimate (zero-setup):** if no token is configured, the pet falls back to a rough estimate from local usage logs. Less accurate, but works out of the box.

The Codex pet needs no token at all — it reads Codex's own local logs.

> ⚠️ **Your token is never stored in this project.** It lives only in your local macOS Keychain. This repo contains code and artwork only — no personal data, no secrets. Never paste a token into a chat with an AI agent, including one helping you install this.

---

## Repo layout
```
install.sh        build + install both pets, schedule them at login
setup-token.sh    connect your Claude account (masked Keychain entry)
uninstall.sh      remove everything
INSTALL.md        full install guide (agent-friendly)

claude-pet/       Clawd 🦑 — source, trackers, sprite art
codex-pet/        Rick 🌀 — source, trackers, portal art
dashboard/        local usage dashboard (Python + HTML)
```

## License
MIT — free to use, modify, and share. See [LICENSE](LICENSE).

---
*Made by [Josh Paler Lin](https://github.com/joshpalerlin). If this is useful, a ⭐ is appreciated.*
