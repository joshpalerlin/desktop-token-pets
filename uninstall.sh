#!/bin/bash
# Remove the desktop pets: stops them, unschedules them, deletes the apps.
#
# Usage:
#   ./uninstall.sh                # remove apps, schedules, tracker scripts
#   ./uninstall.sh --with-token   # also delete the Keychain token
#
# Your usage history is never touched (it lives in Claude's and Codex's own
# log folders, which this project only ever reads).
set -uo pipefail

APP_DIR="${APP_DIR:-$HOME/Applications}"
LAUNCH_DIR="${LAUNCH_DIR:-$HOME/Library/LaunchAgents}"
CLAUDE_HOME="${CLAUDE_HOME_DIR:-$HOME/.claude-pet}"
CODEX_HOME="${CODEX_HOME_DIR:-$HOME/.codex-pet}"
WITH_TOKEN=0
[ "${1:-}" = "--with-token" ] && WITH_TOKEN=1

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }

say "Stopping and unscheduling"
for label in com.clawdpet.app com.clawdpet.token-tracker com.clawdpet.rate-limit-probe \
             com.codexpet.app com.codexpet.token-tracker com.codexpet.ratelimits; do
  launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1
  launchctl unload "$LAUNCH_DIR/$label.plist" >/dev/null 2>&1
  rm -f "$LAUNCH_DIR/$label.plist"
done
ok "schedules removed"

pkill -f "ClawdPet.app/Contents/MacOS/ClawdPet" >/dev/null 2>&1
pkill -f "CodexPetLimitRings.app/Contents/MacOS/CodexPetLimitRings" >/dev/null 2>&1
ok "pets stopped"

say "Removing apps and trackers"
rm -rf "$APP_DIR/ClawdPet.app" "$APP_DIR/CodexPetLimitRings.app"
rm -rf "$CLAUDE_HOME" "$CODEX_HOME"
ok "apps and tracker scripts removed"

# Small state files the pets kept in your home folder.
rm -f "$HOME"/.clawd-pet-*.json "$HOME"/.clawd-pet-fetcher-backoff \
      "$HOME"/.rick-pet-*.json "$HOME"/.desktop-pets-hidden 2>/dev/null
ok "state files removed"

if [ "$WITH_TOKEN" = "1" ]; then
  ACCOUNT="${CLAWD_PET_KEYCHAIN_ACCOUNT:-$(whoami)}"
  security delete-generic-password -s "Clawd Long-Lived Token" -a "$ACCOUNT" >/dev/null 2>&1 \
    && ok "Keychain token deleted" || ok "no Keychain token to delete"
else
  echo "  (Keychain token left in place — remove it with: ./uninstall.sh --with-token)"
fi

say "Done — everything removed."
