#!/bin/bash
# Connect your Claude account so Clawd can show EXACT limit numbers.
#
# What this does:
#   1. Opens a masked macOS dialog for you to paste your token into.
#   2. Stores it directly in your login Keychain.
#   3. Verifies the pet can read it, then refreshes the pet.
#
# What it never does: print the token, write it to a file, put it in your
# shell history, or send it anywhere except Anthropic's own API. The token
# stays on this Mac, in the Keychain, encrypted at rest.
#
# Where to get the token:
#   Run this in your own terminal:   claude setup-token
#   It prints a long-lived token starting with sk-ant-oat01-...
#   Copy it, then run this script and paste when prompted.
set -euo pipefail

SERVICE="Clawd Long-Lived Token"
ACCOUNT="${CLAWD_PET_KEYCHAIN_ACCOUNT:-$(whoami)}"
CLAUDE_HOME="${CLAUDE_HOME_DIR:-$HOME/.claude-pet}"

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }
die() { printf '  \033[31m✗\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || die "macOS only."

# Known macOS failure: the login keychain can drop out of the search list, so
# lookups return "not found" even though the item exists. Make sure it's there
# before we write anything.
if ! security list-keychains -d user | grep -q "login.keychain"; then
  security list-keychains -d user -s "$HOME/Library/Keychains/login.keychain-db" \
    /Library/Keychains/System.keychain >/dev/null 2>&1 || true
  ok "repaired keychain search list"
fi

say "Paste your Claude token in the dialog that just opened"
echo "  (Don't have one? Cancel, run 'claude setup-token' in a terminal, then re-run this.)"

# Masked dialog: input is hidden, never echoed, never touches shell history.
TOKEN="$(osascript \
  -e 'display dialog "Paste your Claude long-lived token (sk-ant-oat01-...)

It goes straight into your Keychain — it is never displayed or saved to a file." default answer "" with hidden answer with title "Connect Claude account" buttons {"Cancel","Save"} default button "Save"' \
  -e 'text returned of result' 2>/dev/null)" || die "Cancelled — nothing was saved."

[ -n "$TOKEN" ] || die "Nothing entered — nothing was saved."
case "$TOKEN" in
  sk-ant-*) : ;;
  *) die "That doesn't look like a Claude token (expected it to start with sk-ant-). Nothing saved." ;;
esac

security add-generic-password -U -s "$SERVICE" -a "$ACCOUNT" -w "$TOKEN" \
  || die "Could not write to Keychain."
unset TOKEN
ok "token stored in Keychain (account: $ACCOUNT)"

# Verify by existence only — never print the value.
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" -w >/dev/null 2>&1 \
  || die "Stored, but cannot be read back. Open Keychain Access and check for a 'login' keychain problem."
ok "verified readable"

say "Testing against Anthropic"
PY="$(command -v python3)"
if [ -f "$CLAUDE_HOME/rate-limit-probe.py" ]; then
  if OUT="$("$PY" "$CLAUDE_HOME/rate-limit-probe.py" --force --print 2>&1)"; then
    echo "$OUT" | grep -q used_pct \
      && { ok "live numbers received"; echo "$OUT" | sed 's/^/    /'; } \
      || die "Probe ran but returned no usage data: $OUT"
  else
    die "Probe failed: $OUT"
  fi
  launchctl kickstart -k "gui/$(id -u)/com.clawdpet.token-tracker" >/dev/null 2>&1 || true
else
  echo "  (Run ./install.sh first to test the live connection.)"
fi

say "Done — Clawd now shows your exact limits."
