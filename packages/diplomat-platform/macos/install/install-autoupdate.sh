#!/usr/bin/env bash
# Install a launchd agent that self-updates Diplomat daily, at 06:00 unless --at says
# otherwise - the macOS analogue of the Linux systemd user timer. It launches the app
# binary in headless self-update mode (DIPLOMAT_SELF_UPDATE=1): merge upstream if
# behind, rebuild the bundle, relaunch the app if it is running, and launch it if it is
# not, unless the operator quit it. Re-runnable.
#
# Arg (optional): the Diplomat binary to run. Defaults to the bundle beside this script,
# where build-app.sh writes it and launchd starts it.
# --at=HH:MM (optional): the time of day it runs at. Defaults to the installed agent's,
# else 06:00.
set -euo pipefail
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

LABEL="com.ignacy.diplomat.autoupdate"
APP="Diplomat.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

BIN="$PKG_DIR/$APP/Contents/MacOS/Diplomat"
AT=""
for arg in "$@"; do
  case "$arg" in
    --at=*) AT="${arg#--at=}" ;;
    *) BIN="$arg" ;;
  esac
done

time_of_day() { [[ "$1" =~ ^([01]?[0-9]|2[0-3]):([0-5]?[0-9])$ ]]; }
if [ -n "$AT" ]; then
  time_of_day "$AT" || { echo "Not a time of day: $AT - give HH:MM, from 00:00 to 23:59." >&2; exit 1; }
else
  AT="$(plutil -extract StartCalendarInterval.Hour raw "$PLIST" 2>/dev/null || true)"
  AT="$AT:$(plutil -extract StartCalendarInterval.Minute raw "$PLIST" 2>/dev/null || true)"
  time_of_day "$AT" || AT=6:00
fi
time_of_day "$AT"
HOUR=$((10#${BASH_REMATCH[1]}))
MINUTE=$((10#${BASH_REMATCH[2]}))

if [ ! -x "$BIN" ]; then
  echo "Diplomat binary not found at $BIN - build the app first (install/build-app.sh)." >&2
  exit 1
fi

. "$PKG_DIR/install/agent-launcher.sh"
PROGRAM="$(agent_program "$BIN")"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>$PROGRAM</array>
  <key>EnvironmentVariables</key>
  <dict><key>DIPLOMAT_SELF_UPDATE</key><string>1</string></dict>
  <key>StartCalendarInterval</key>
  <dict><key>Hour</key><integer>$HOUR</integer><key>Minute</key><integer>$MINUTE</integer></dict>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/diplomat-autoupdate.err.log</string>
</dict>
</plist>
PL
echo "Wrote $PLIST"

# Retire the pre-rename (Argent Utils) auto-update agent, if still present.
launchctl bootout "gui/$(id -u)/com.ignacy.argent-utils.autoupdate" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.ignacy.argent-utils.autoupdate.plist"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
printf 'Loaded auto-update agent - runs daily at %02d:%02d.\n' "$HOUR" "$MINUTE"
