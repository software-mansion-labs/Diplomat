#!/usr/bin/env bash
# Install Diplomat as an XDG autostart entry, so it starts in the background on
# every login (XFCE, KDE, GNOME, …), and as an application-menu entry that opens
# its window. The autostart .desktop file is the cross-desktop analogue of the
# macOS LaunchAgent.
set -euo pipefail

LINUX_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCHER="${LINUX_DIR}/diplomat"
AUTOSTART_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"
APPS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
MENU_ENTRY="${APPS_DIR}/diplomat.desktop"

chmod +x "$LAUNCHER"
mkdir -p "$APPS_DIR"

# Build the Swift core (diplomat-core) the app shells out to. Soft-fail: the UI
# still runs without it.
if ! "${LINUX_DIR}/install/build-core.sh"; then
    echo "warning: diplomat-core not built - Review, Fix issues, Conflicts, Audit, Comms," >&2
    echo "         the Pipeline and the Linear login need it; build it later with" >&2
    echo "         install/build-core.sh." >&2
fi

"${LINUX_DIR}/install/install-login-entry.sh"

cat > "$MENU_ENTRY" <<EOF
[Desktop Entry]
Type=Application
Name=Diplomat
Comment=software-mansion/argent triage tools
Exec=${LAUNCHER}
Icon=applications-development
Terminal=false
Categories=Development;Utility;
EOF

echo "Installed application-menu entry: ${MENU_ENTRY}"

# Retire the pre-rename (Argent Utils) autostart entry, if still present.
rm -f "${AUTOSTART_DIR}/argent-utils.desktop"

# Also schedule the daily self-update (soft-fail: the app and the manual
# Update button work without it; only the unattended schedule needs systemd).
if ! "${LINUX_DIR}/install/install-autoupdate.sh"; then
    echo "warning: daily auto-update timer not installed — update manually from" >&2
    echo "         the Settings ▸ UPDATE button, or install a systemd user timer." >&2
fi

echo "Starting Diplomat now…"
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/diplomat"
mkdir -p "$LOG_DIR"
nohup "$LAUNCHER" >"$LOG_DIR/diplomat.log" 2>&1 &
echo "Started (log: $LOG_DIR/diplomat.log). Closing its window keeps it running;"
echo "quit from File ▸ Quit or the ⏻ button."

# Bring the app back within 5 minutes if it dies (soft-fail, like the update timer).
# After the start above, so the display a revival launches onto is already recorded.
if ! "${LINUX_DIR}/install/install-watchdog.sh"; then
    echo "warning: watchdog timer not installed - an app that dies stays down until" >&2
    echo "         the next login." >&2
fi
