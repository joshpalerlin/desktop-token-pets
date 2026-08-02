#!/bin/bash
# AI Token Usage Desktop Pets — installer
#
# Builds both pets from source, packages them as macOS apps, installs the
# background trackers, and wires everything to launchd so it runs at login.
#
# Usage:
#   ./install.sh            # install both pets + dashboard deps
#   ./install.sh claude     # only the Claude Code pet (Clawd)
#   ./install.sh codex      # only the Codex pet (Rick)
#
# Everything is per-user. Nothing is installed system-wide, nothing needs
# sudo, and no secrets are read or written by this script. (The Claude pet's
# API token is set up separately by ./setup-token.sh — see INSTALL.md.)
#
# Overridable for testing:
#   APP_DIR     where .app bundles go     (default ~/Applications)
#   LAUNCH_DIR  where launchd plists go   (default ~/Library/LaunchAgents)
#   SKIP_LOAD=1 build + install but don't start anything
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="${APP_DIR:-$HOME/Applications}"
LAUNCH_DIR="${LAUNCH_DIR:-$HOME/Library/LaunchAgents}"
CLAUDE_HOME="${CLAUDE_HOME_DIR:-$HOME/.claude-pet}"
CODEX_HOME="${CODEX_HOME_DIR:-$HOME/.codex-pet}"
SKIP_LOAD="${SKIP_LOAD:-0}"

WHICH="${1:-both}"
DO_CLAUDE=0; DO_CODEX=0
case "$WHICH" in
  both)   DO_CLAUDE=1; DO_CODEX=1 ;;
  claude) DO_CLAUDE=1 ;;
  codex)  DO_CODEX=1 ;;
  *) echo "usage: $0 [both|claude|codex]" >&2; exit 2 ;;
esac

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m✗\033[0m %s\n' "$*" >&2; exit 1; }

# ─────────────────────────── preflight ───────────────────────────
say "Preflight"
[ "$(uname -s)" = "Darwin" ] || die "macOS only (this builds native Cocoa apps)."
command -v clang >/dev/null 2>&1 || die "clang not found. Install with: xcode-select --install"
ok "clang found"

PY="$(command -v python3 || true)"
[ -n "$PY" ] || die "python3 not found. Install Xcode command line tools or Homebrew python."
"$PY" -c 'import sys; sys.exit(0 if sys.version_info >= (3,8) else 1)' \
  || die "python3 is too old (need 3.8+). Found: $($PY --version 2>&1)"
ok "python3 found: $PY ($($PY --version 2>&1))"

mkdir -p "$APP_DIR" "$LAUNCH_DIR"

# ─────────────────────── app bundle builder ──────────────────────
# build_app <src_main.m> <assets_dir|-> <AppName> <bundle-id> <extra clang args...>
build_app() {
  local src="$1" assets="$2" name="$3" bundle_id="$4"; shift 4
  local app="$APP_DIR/$name.app"
  local macos="$app/Contents/MacOS" res="$app/Contents/Resources"

  rm -rf "$app"
  mkdir -p "$macos" "$res"

  # Use clang's exit status, not log scraping — deprecation warnings can
  # legitimately contain the word "error:" inside a method signature.
  local build_log
  if ! build_log="$(clang -fobjc-arc -o "$macos/$name" "$src" "$@" 2>&1)"; then
    printf '%s\n' "$build_log" | grep -E 'error:' >&2 || printf '%s\n' "$build_log" >&2
    die "$name failed to compile"
  fi
  [ -x "$macos/$name" ] || die "$name binary was not produced"

  if [ "$assets" != "-" ] && [ -d "$assets" ]; then
    cp "$assets"/*.png "$res"/ 2>/dev/null || true
  fi

  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>$name</string>
    <key>CFBundleIdentifier</key><string>$bundle_id</string>
    <key>CFBundleName</key><string>$name</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

  # Ad-hoc signature. Without this macOS kills the app on launch after any
  # binary change ("Code Signature Invalid").
  codesign --force --deep -s - "$app" >/dev/null 2>&1 \
    || die "codesign failed for $name"
  ok "built $name.app"
}

# ───────────────────────── launchd helper ────────────────────────
# make_agent <label> <plist-name> <interval|0> <program args...>
make_agent() {
  local label="$1" file="$2" interval="$3"; shift 3
  local plist="$LAUNCH_DIR/$file"
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0"><dict>'
    echo "  <key>Label</key><string>$label</string>"
    echo '  <key>ProgramArguments</key><array>'
    for a in "$@"; do echo "    <string>$a</string>"; done
    echo '  </array>'
    echo '  <key>RunAtLoad</key><true/>'
    [ "$interval" != "0" ] && echo "  <key>StartInterval</key><integer>$interval</integer>"
    echo "  <key>StandardOutPath</key><string>/tmp/$label.log</string>"
    echo "  <key>StandardErrorPath</key><string>/tmp/$label.err.log</string>"
    echo '</dict></plist>'
  } > "$plist"

  if [ "$SKIP_LOAD" != "1" ]; then
    launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$plist" >/dev/null 2>&1 \
      || launchctl load "$plist" >/dev/null 2>&1 || true
  fi
  ok "scheduled $label"
}

# ──────────────────────────── Clawd ──────────────────────────────
if [ "$DO_CLAUDE" = "1" ]; then
  say "Claude Code pet (Clawd)"
  mkdir -p "$CLAUDE_HOME"
  cp "$REPO_DIR/claude-pet/rate-limit-probe.py" "$REPO_DIR/claude-pet/token-tracker.py" "$CLAUDE_HOME/"
  ok "trackers installed to $CLAUDE_HOME"

  build_app "$REPO_DIR/claude-pet/main.m" "$REPO_DIR/claude-pet/assets" \
            "ClawdPet" "local.desktoppets.clawd" \
            -framework Cocoa -framework Carbon

  make_agent "com.clawdpet.token-tracker"    "com.clawdpet.token-tracker.plist"    60 \
             "$PY" "$CLAUDE_HOME/token-tracker.py"
  make_agent "com.clawdpet.rate-limit-probe" "com.clawdpet.rate-limit-probe.plist" 60 \
             "$PY" "$CLAUDE_HOME/rate-limit-probe.py"
  make_agent "com.clawdpet.app"              "com.clawdpet.app.plist"               0 \
             "$APP_DIR/ClawdPet.app/Contents/MacOS/ClawdPet"
fi

# ───────────────────────────── Rick ──────────────────────────────
if [ "$DO_CODEX" = "1" ]; then
  say "Codex pet (Rick)"
  mkdir -p "$CODEX_HOME"
  cp "$REPO_DIR/codex-pet/rate-limit-fetcher.py" "$REPO_DIR/codex-pet/token-tracker.py" "$CODEX_HOME/"
  ok "trackers installed to $CODEX_HOME"

  build_app "$REPO_DIR/codex-pet/main.m" "$REPO_DIR/codex-pet/assets" \
            "CodexPetLimitRings" "local.desktoppets.codex" \
            -framework AppKit -framework ApplicationServices -framework Foundation -lsqlite3

  make_agent "com.codexpet.token-tracker" "com.codexpet.token-tracker.plist" 60 \
             "$PY" "$CODEX_HOME/token-tracker.py"
  make_agent "com.codexpet.ratelimits"    "com.codexpet.ratelimits.plist"    30 \
             "$PY" "$CODEX_HOME/rate-limit-fetcher.py"
  make_agent "com.codexpet.app"           "com.codexpet.app.plist"            0 \
             "$APP_DIR/CodexPetLimitRings.app/Contents/MacOS/CodexPetLimitRings"
fi

# ──────────────────────────── wrap up ────────────────────────────
say "Done"
if [ "$DO_CLAUDE" = "1" ]; then
  cat <<'NEXT'

  Clawd shows exact 5-hour / weekly limits only once you connect your own
  Claude token. Run this next (it never prints or stores the token in plain
  text — it goes straight into your macOS Keychain):

      ./setup-token.sh

  Without it, Clawd still runs and falls back to a local estimate.
NEXT
fi
echo
echo "  Pets run at login from now on. To remove everything: ./uninstall.sh"
