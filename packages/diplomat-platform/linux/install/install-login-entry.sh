#!/usr/bin/env bash
# Write the XDG autostart entry that starts Diplomat in the background at every login
# (XFCE, KDE, GNOME, …), the cross-desktop analogue of the macOS login LaunchAgent.
# install-autostart.sh runs it; the app runs it alone to turn the login start on.
# Re-runnable.
set -euo pipefail

LINUX_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCHER="${LINUX_DIR}/diplomat"
AUTOSTART_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"
DESKTOP="${AUTOSTART_DIR}/diplomat.desktop"

chmod +x "$LAUNCHER"
mkdir -p "$AUTOSTART_DIR"

# DIPLOMAT_BACKGROUND=1: a login start shows no window and takes no focus.
# diplomat_app/migrate.py brings an existing install to this entry and the menu one.
cat > "$DESKTOP" <<EOF
[Desktop Entry]
Type=Application
Name=Diplomat
Comment=software-mansion/argent triage tools
Exec=env DIPLOMAT_BACKGROUND=1 ${LAUNCHER}
Icon=applications-development
Terminal=false
Categories=Development;Utility;
X-GNOME-Autostart-enabled=true
EOF

echo "Installed autostart entry: ${DESKTOP}"
