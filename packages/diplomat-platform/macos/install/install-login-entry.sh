#!/usr/bin/env bash
# Write the per-user LaunchAgent that starts Diplomat at every login, unattended. It is
# not loaded here: launchd loads it at the next login, and a load now would start a
# second instance (RunAtLoad). install-autostart.sh loads it; the app runs this alone
# to turn the login start on. Re-runnable.
#
# Arg 1 (optional): the Diplomat binary to start. Defaults to the bundle beside this
# script, where build-app.sh writes it.
set -euo pipefail
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

LABEL="com.ignacy.diplomat"
APP="Diplomat.app"

BIN="${1:-$PKG_DIR/$APP/Contents/MacOS/Diplomat}"
if [ ! -x "$BIN" ]; then
  echo "Diplomat binary not found at $BIN - build the app first (install/build-app.sh)." >&2
  exit 1
fi

. "$PKG_DIR/install/agent-launcher.sh"
PROGRAM="$(agent_program "$BIN")"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>$PROGRAM</array>
  <!-- An unattended start: no window, and the frontmost app keeps focus. -->
  <key>EnvironmentVariables</key>
  <dict><key>DIPLOMAT_BACKGROUND</key><string>1</string></dict>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <!-- ~/Library/Logs, not /tmp: a predictable name in the shared, sticky /tmp can
       be pre-created by another user (breaking logging) and is purged periodically. -->
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/diplomat.err.log</string>
</dict>
</plist>
PL
echo "Wrote $PLIST"
