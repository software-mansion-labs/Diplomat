#!/usr/bin/env bash
# Remove the XDG autostart entry install-login-entry.sh writes, so the next login starts
# no Diplomat. Leaves the application-menu entry and a running instance alone.
set -euo pipefail

DESKTOP="${XDG_CONFIG_HOME:-$HOME/.config}/autostart/diplomat.desktop"

if [[ -f "$DESKTOP" ]]; then
  rm -f "$DESKTOP"
  echo "Removed autostart entry: ${DESKTOP}"
else
  echo "No autostart entry at ${DESKTOP}"
fi
