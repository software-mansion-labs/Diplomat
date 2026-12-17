"""The login start, the watchdog and the daily update as Settings shows them: read off
what is installed, and changed through the scripts in ``install/``. Twin of
``Daemon.Startup`` in the macOS app.
"""

from __future__ import annotations

import re
import subprocess
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path

INSTALL_DIR = Path(__file__).resolve().parents[1] / "install"
_ON_CALENDAR = re.compile(r"^OnCalendar=\*-\*-\* (\d{2}):(\d{2}):00$", re.M)


@dataclass(frozen=True)
class Startup:
    #: The autostart entry is there and not switched off, so the next login starts the app.
    open_at_login: bool = False
    #: The watchdog timer's units are there and systemd has it enabled and active.
    reopen_after_crash: bool = False
    #: The update timer's, likewise.
    auto_update: bool = False
    #: When the update runs: the installed timer's time, else the one last chosen.
    update_hour: int = 6
    update_minute: int = 0

    @property
    def update_at(self) -> str:
        """The time as ``install-autoupdate.sh --at`` takes it."""
        return f"{self.update_hour:02d}:{self.update_minute:02d}"


def parse_at(text: object) -> tuple[int, int] | None:
    """``HH:MM`` as an hour and a minute, or None for anything else."""
    match = re.fullmatch(r"(\d{1,2}):(\d{1,2})", text) if isinstance(text, str) else None
    if not match:
        return None
    hour, minute = int(match[1]), int(match[2])
    return (hour, minute) if hour <= 23 and minute <= 59 else None


def _config_home(env: Mapping[str, str]) -> Path:
    return Path(env.get("XDG_CONFIG_HOME") or Path(env.get("HOME") or Path.home()) / ".config")


def _autostart_on(entry: Path) -> bool:
    """The XDG spec's ``Hidden=true`` and GNOME's ``X-GNOME-Autostart-enabled=false``
    switch an entry off where it stands."""
    try:
        lines = entry.read_text().splitlines()
    except (OSError, ValueError):
        return False
    return "Hidden=true" not in lines and "X-GNOME-Autostart-enabled=false" not in lines


def _timer_on(name: str, env: Mapping[str, str]) -> bool:
    units = _config_home(env) / "systemd" / "user"
    if not ((units / f"{name}.timer").is_file() and (units / f"{name}.service").is_file()):
        return False
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv
            ["systemctl", "--user", "show", "-p", "UnitFileState", "-p", "ActiveState",
             f"{name}.timer"], env=dict(env), capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return False
    shown = dict(line.partition("=")[::2] for line in proc.stdout.splitlines())
    return (proc.returncode == 0 and shown.get("UnitFileState") == "enabled"
            and shown.get("ActiveState") == "active")


def read(env: Mapping[str, str], time: Startup = Startup()) -> Startup:
    """What is installed for ``env``'s user, the update's time being ``time``'s where it
    is not."""
    hour, minute = time.update_hour, time.update_minute
    auto_update = _timer_on("diplomat-update", env)
    if auto_update:
        try:
            timer = (_config_home(env) / "systemd" / "user" / "diplomat-update.timer").read_text()
        except (OSError, ValueError):
            timer = ""
        match = _ON_CALENDAR.search(timer)
        hour, minute = parse_at(f"{match[1]}:{match[2]}" if match else None) or (hour, minute)
    return Startup(open_at_login=_autostart_on(_config_home(env) / "autostart" / "diplomat.desktop"),
                   reopen_after_crash=_timer_on("diplomat-watchdog", env),
                   auto_update=auto_update, update_hour=hour, update_minute=minute)


def apply(want: Startup, env: Mapping[str, str]) -> tuple[Startup, str]:
    """Install and remove through the scripts until what is installed is ``want``.
    Returns what is installed then, and what each script that failed said, a line each
    ("" when none did)."""
    have = read(env, want)
    runs: list[list[str]] = []
    if want.open_at_login != have.open_at_login:
        runs.append(["install-login-entry.sh" if want.open_at_login else "uninstall-login-entry.sh"])
    if want.reopen_after_crash != have.reopen_after_crash:
        runs.append(["install-watchdog.sh" if want.reopen_after_crash else "uninstall-watchdog.sh"])
    if want.auto_update and (not have.auto_update or have.update_at != want.update_at):
        runs.append(["install-autoupdate.sh", f"--at={want.update_at}"])
    elif not want.auto_update and have.auto_update:
        runs.append(["uninstall-autoupdate.sh"])
    failed = [said for name, *args in runs if (said := _run(name, args, env))]
    return read(env, want), "\n".join(failed)


def _run(name: str, args: list[str], env: Mapping[str, str], timeout: float = 120) -> str:
    """Run ``install/<name>``: "" once it exits 0, else its name and the last line it said."""
    try:
        proc = subprocess.run(["bash", str(INSTALL_DIR / name), *args],  # noqa: S603
                              env=dict(env), capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return f"{name}: no answer in {int(timeout)} s"
    except OSError as exc:
        return f"{name}: {exc}"
    if proc.returncode == 0:
        return ""
    lines = (proc.stderr.strip() or proc.stdout.strip()).splitlines()
    return f"{name}: {lines[-1] if lines else f'exit {proc.returncode}'}"
