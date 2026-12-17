#!/usr/bin/env bash
# Undo install-login-entry.sh. No bootout: it would end the instance the agent started
# at this login.
set -euo pipefail
rm -f "$HOME/Library/LaunchAgents/com.ignacy.diplomat.plist"
echo "Login agent removed."
