#!/usr/bin/env bash
# Undo install-login-entry.sh; the application-menu entry and a running instance stay.
set -euo pipefail

DESKTOP="${XDG_CONFIG_HOME:-$HOME/.config}/autostart/diplomat.desktop"

if [[ -f "$DESKTOP" ]]; then
  rm -f "$DESKTOP"
  echo "Removed autostart entry: ${DESKTOP}"
else
  echo "No autostart entry at ${DESKTOP}"
fi
