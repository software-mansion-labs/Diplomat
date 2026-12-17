#!/usr/bin/env bash
# Install a systemd *user* timer that self-updates the applet daily, at 06:00 unless
# --at says otherwise - the Linux analogue of a launchd StartCalendarInterval. The
# timer runs the launcher in its headless self-update mode (DIPLOMAT_SELF_UPDATE=1):
# fetch, merge upstream if behind, rebuild diplomat-core, relaunch a running app, and
# launch a dead one unless the operator quit it. Persistent=true so a run missed while
# the machine was off runs at the next boot. Idempotent; safe to re-run.
#
# --at=HH:MM (optional): the time of day it runs at. Defaults to the installed timer's,
# else 06:00.
set -euo pipefail

LINUX_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAUNCHER="${LINUX_DIR}/diplomat"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
SERVICE="${UNIT_DIR}/diplomat-update.service"
TIMER="${UNIT_DIR}/diplomat-update.timer"

AT=""
for arg in "$@"; do
    case "$arg" in
        --at=*) AT="${arg#--at=}" ;;
        *) echo "Unknown argument: $arg (expected --at=HH:MM)" >&2; exit 1 ;;
    esac
done

time_of_day() { [[ "$1" =~ ^([01]?[0-9]|2[0-3]):([0-5]?[0-9])$ ]]; }
if [[ -n "$AT" ]]; then
    time_of_day "$AT" || { echo "Not a time of day: $AT - give HH:MM, from 00:00 to 23:59." >&2; exit 1; }
else
    AT="$(sed -n 's/^OnCalendar=\*-\*-\* \([0-9]*:[0-9]*\):00$/\1/p' "$TIMER" 2>/dev/null || true)"
    time_of_day "$AT" || AT=6:00
fi
time_of_day "$AT"
AT="$(printf %02d:%02d "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))")"

if ! command -v systemctl >/dev/null 2>&1; then
    echo "systemctl not found — cannot install the auto-update timer." >&2
    echo "The Update button still works; only the daily schedule is unavailable." >&2
    exit 1
fi

chmod +x "$LAUNCHER"
mkdir -p "$UNIT_DIR"

cat > "$SERVICE" <<EOF
[Unit]
Description=Diplomat daily self-update (merge upstream, rebuild, relaunch)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
# run_scheduled starts the GUI (relaunch(): subprocess.Popen(..., start_new_session=True))
# to swap a running app onto the fresh build via acquire_newest_wins, or to bring a dead
# one back. It runs the app in a scope of its own (systemd-run --scope) where it can; where
# it cannot, setsid()/start_new_session creates a new session but does
# NOT move the child out of THIS unit's cgroup, so under the default KillMode=control-group
# systemd SIGTERM/SIGKILLs it the instant this oneshot deactivates — killing the relaunched
# app mid-startup and silently defeating the update swap. KillMode=process kills only the
# (already-exited) main ExecStart process, sparing the detached app. NOT RemainAfterExit=yes:
# that leaves the oneshot 'active (exited)', making the daily timer's \`start\` a no-op.
KillMode=process
Environment=DIPLOMAT_SELF_UPDATE=1
ExecStart=/bin/bash ${LAUNCHER}
EOF

cat > "$TIMER" <<EOF
[Unit]
Description=Run Diplomat self-update daily at ${AT}

[Timer]
OnCalendar=*-*-* ${AT}:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

# Retire the pre-rename (Argent Utils) units, if this machine still has them.
systemctl --user disable --now argent-utils-update.timer 2>/dev/null || true
rm -f "${UNIT_DIR}/argent-utils-update.service" "${UNIT_DIR}/argent-utils-update.timer"

systemctl --user daemon-reload
systemctl --user enable --now diplomat-update.timer

echo "Installed auto-update timer: ${TIMER}"
echo "Next run:"
systemctl --user list-timers diplomat-update.timer --no-pager 2>/dev/null || true
