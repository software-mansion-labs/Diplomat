"""The login start, the watchdog and the daily update as the Store reads and sets them
(:mod:`diplomat_app.startup`), through the real scripts in ``install/`` on a scratch
HOME, with a stand-in ``systemctl`` that enables a unit by making a file named for it.
The macOS twin is the "startup agents" section of ``DIPLOMAT_WINDOW_TEST``.
"""

from __future__ import annotations

import os
import subprocess
import threading
from pathlib import Path

import pytest

from diplomat_app import startup
from diplomat_app.store import AUTO_UPDATE_AT, Store, app_settings

INSTALL = Path(__file__).resolve().parents[1] / "install"

_SYSTEMCTL = """#!/bin/sh
echo "systemctl $*" >> "{record}"
for unit; do :; done
case "$2" in
  enable)
    if [ -e "{units}/refuse" ]; then echo "Failed to enable unit: $unit is masked." >&2; exit 1; fi
    touch "{units}/$unit" ;;
  disable) rm -f "{units}/$unit" ;;
  show)
    if [ -e "{units}/$unit" ]; then printf 'ActiveState=active\nUnitFileState=enabled\n'
    else printf 'ActiveState=inactive\nUnitFileState=disabled\n'; fi ;;
esac
"""


class Scratch:
    def __init__(self, tmp_path: Path) -> None:
        self.home = tmp_path / "home"
        self.config = self.home / ".config"
        self.units = tmp_path / "enabled"
        self.record = tmp_path / "calls"
        bin_dir = tmp_path / "bin"
        for d in (self.home, self.units, bin_dir):
            d.mkdir(parents=True)
        for name, body in (("systemctl", _SYSTEMCTL.format(record=self.record, units=self.units)),
                           ("pkill", f'#!/bin/sh\necho "pkill $*" >> "{self.record}"\n')):
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        self.env = {**os.environ, "HOME": str(self.home), "XDG_CONFIG_HOME": str(self.config),
                    "XDG_DATA_HOME": str(self.home / ".local" / "share"),
                    "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}", "LC_ALL": "C"}
        self.login = self.config / "autostart" / "diplomat.desktop"
        self.menu = self.home / ".local" / "share" / "applications" / "diplomat.desktop"
        self.unit_dir = self.config / "systemd" / "user"

    def calls(self) -> list[str]:
        return self.record.read_text().splitlines() if self.record.exists() else []

    def run(self, script: str, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(INSTALL / script), *args], env=self.env,
                              capture_output=True, text=True)


@pytest.fixture
def scratch(tmp_path: Path) -> Scratch:
    return Scratch(tmp_path)


def _store(scratch: Scratch) -> Store:
    store = Store()
    store.startup_env = scratch.env
    return store


def _settled(store: Store) -> Store:
    assert store.wait_for_background(60) == []
    return store


def test_none_installed_reads_all_three_off_the_update_at_six(scratch):
    assert startup.read(scratch.env) == startup.Startup()
    store = _store(scratch)
    store.refresh_startup_async()
    assert _settled(store).startup == startup.Startup()


def test_the_watchdog_switch_installs_the_installers_timer(scratch):
    store = _store(scratch)
    store.reopen_after_crash = True
    assert store.reopen_after_crash, "shown at once"
    _settled(store)
    assert "OnCalendar=*:0/5" in (scratch.unit_dir / "diplomat-watchdog.timer").read_text()
    assert "systemctl --user enable --now diplomat-watchdog.timer" in scratch.calls()
    assert store.reopen_after_crash and store.startup_error == ""

    store.reopen_after_crash = False
    _settled(store)
    assert not list(scratch.unit_dir.glob("diplomat-watchdog.*"))
    assert "systemctl --user disable --now diplomat-watchdog.timer" in scratch.calls()
    assert not store.reopen_after_crash


def _on_calendar(scratch: Scratch) -> str:
    timer = (scratch.unit_dir / "diplomat-update.timer").read_text()
    return next(ln for ln in timer.splitlines() if ln.startswith("OnCalendar="))


def test_the_update_switch_and_its_time(scratch):
    store = _store(scratch)
    store.auto_update = True
    _settled(store)
    assert _on_calendar(scratch) == "OnCalendar=*-*-* 06:00:00"
    assert store.auto_update and "systemctl --user enable --now diplomat-update.timer" in scratch.calls()

    # Two quick changes end where the last left them.
    store.auto_update_hour = 7
    store.auto_update_minute = 30
    _settled(store)
    assert _on_calendar(scratch) == "OnCalendar=*-*-* 07:30:00"
    assert (store.auto_update_hour, store.auto_update_minute) == (7, 30)

    store.auto_update_hour = 99
    store.auto_update_minute = -5
    assert (store.auto_update_hour, store.auto_update_minute) == (23, 0)
    _settled(store)
    assert _on_calendar(scratch) == "OnCalendar=*-*-* 23:00:00"
    store.auto_update_hour = 7
    store.auto_update_minute = 30
    _settled(store)

    # What a Store that set nothing reads is what is installed.
    fresh = _store(scratch)
    fresh.refresh_startup_async()
    assert _settled(fresh).startup == startup.Startup(auto_update=True, update_hour=7, update_minute=30)

    store.auto_update = False
    _settled(store)
    assert not list(scratch.unit_dir.glob("diplomat-update.*"))
    assert "systemctl --user disable --now diplomat-update.timer" in scratch.calls()
    # The time is kept, here and for the next launch, for when it is turned on again.
    assert (store.auto_update_hour, store.auto_update_minute) == (7, 30)
    assert app_settings().value(AUTO_UPDATE_AT) == "07:30"
    assert Store().startup == startup.Startup(update_hour=7, update_minute=30)
    store.auto_update = True
    _settled(store)
    assert _on_calendar(scratch) == "OnCalendar=*-*-* 07:30:00"


def test_a_change_asked_for_while_one_installs_is_not_undone_by_it(scratch, monkeypatch):
    """The first pass ends after the second change is asked for: what it installed is
    not shown over that change, which the next pass installs."""
    started, release = threading.Event(), threading.Event()
    real = startup.apply

    def held(want, env):
        started.set()
        assert release.wait(10)
        return real(want, env)
    monkeypatch.setattr(startup, "apply", held)
    store = _store(scratch)
    shown: list[bool] = []
    settle = store._settle_startup
    store._settle_startup = lambda s, error=None: (shown.append(s.reopen_after_crash),
                                                   settle(s, error))
    store.reopen_after_crash = True
    assert started.wait(10)
    store.reopen_after_crash = False
    release.set()
    _settled(store)
    assert shown == [True, False, False]
    assert not list(scratch.unit_dir.glob("diplomat-watchdog.*"))


@pytest.mark.parametrize("stored", ["25:00", "7", "", "07:60"])
def test_a_stored_time_that_is_not_one_is_six(stored):
    app_settings().setValue(AUTO_UPDATE_AT, stored)
    assert Store().startup == startup.Startup()


def test_the_login_switch_writes_the_installers_entry_and_nothing_else(scratch):
    store = _store(scratch)
    store.open_at_login = True
    _settled(store)
    assert store.open_at_login and store.startup_error == ""
    entry = scratch.login.read_text().splitlines()
    assert f"Exec=env DIPLOMAT_BACKGROUND=1 {INSTALL.parent / 'diplomat'}" in entry
    assert not scratch.menu.exists() and scratch.calls() == []

    store.open_at_login = False
    _settled(store)
    assert not scratch.login.exists() and not store.open_at_login


@pytest.mark.parametrize("off", ["Hidden=true", "X-GNOME-Autostart-enabled=false"])
def test_a_login_entry_a_desktop_switched_off_reads_off(scratch, off):
    assert scratch.run("install-login-entry.sh").returncode == 0
    assert startup.read(scratch.env).open_at_login
    scratch.login.write_text(scratch.login.read_text().replace("X-GNOME-Autostart-enabled=true", off))
    assert not startup.read(scratch.env).open_at_login
    store = _store(scratch)
    store.open_at_login = True
    _settled(store)
    assert off not in scratch.login.read_text() and store.open_at_login


def test_a_timer_systemd_has_not_enabled_reads_off(scratch):
    assert scratch.run("install-watchdog.sh").returncode == 0
    assert startup.read(scratch.env).reopen_after_crash
    (scratch.units / "diplomat-watchdog.timer").unlink()
    assert not startup.read(scratch.env).reopen_after_crash


def test_a_change_its_script_refuses_reads_back_saying_why(scratch):
    (scratch.units / "refuse").touch()
    store = _store(scratch)
    store.reopen_after_crash = True
    _settled(store)
    assert not store.reopen_after_crash
    assert store.startup_error == ("install-watchdog.sh: Failed to enable unit: "
                                   "diplomat-watchdog.timer is masked.")
    (scratch.units / "refuse").unlink()
    store.reopen_after_crash = True
    _settled(store)
    assert store.reopen_after_crash and store.startup_error == ""


def test_a_headless_run_reads_and_installs_none(scratch, monkeypatch):
    monkeypatch.setenv("DIPLOMAT_DUMP", "1")
    store = Store()
    assert store.startup_env is None
    store.reopen_after_crash = True
    store.auto_update_hour = 9
    assert store.wait_for_background(5) == []
    assert store.reopen_after_crash and store.auto_update_hour == 9
    assert app_settings().value(AUTO_UPDATE_AT) is None


# ---- the scripts the switches run, and the installers that run them ----------------


def test_the_login_entry_scripts_touch_the_login_entry_alone(scratch):
    scratch.menu.parent.mkdir(parents=True)
    scratch.menu.write_text("[Desktop Entry]\nExec=/somewhere/else\n")
    assert scratch.run("install-login-entry.sh").returncode == 0
    assert scratch.login.exists()
    assert scratch.run("uninstall-login-entry.sh").returncode == 0
    assert not scratch.login.exists()
    assert scratch.menu.read_text() == "[Desktop Entry]\nExec=/somewhere/else\n"


def test_uninstall_autostart_removes_both_entries(scratch):
    assert scratch.run("install-login-entry.sh").returncode == 0
    scratch.menu.parent.mkdir(parents=True)
    scratch.menu.write_text("[Desktop Entry]\n")
    proc = scratch.run("uninstall-autostart.sh")
    assert proc.returncode == 0, proc.stderr
    assert not scratch.login.exists() and not scratch.menu.exists()
    assert any(c.startswith("pkill -f") for c in scratch.calls())
