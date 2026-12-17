#!/usr/bin/env bash
# Remove the login LaunchAgent install-login-entry.sh writes, so the next login starts no
# Diplomat. The agent stays loaded until then: a bootout would end the instance it
# started at this login.
set -euo pipefail
rm -f "$HOME/Library/LaunchAgents/com.ignacy.diplomat.plist"
echo "Login agent removed."
