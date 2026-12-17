"""GUI entry point: the main window (``Panel``), the app lifecycle, and a tray icon.

Closing the window hides it and the app keeps working in the background; quitting
is explicit. The tray icon (Qt6's StatusNotifierItem/XEmbed, wherever the desktop
hosts one) reopens the window and carries the notifications. The heavy fetch runs
on a worker thread; an idle timer auto-refreshes so counts are fresh whenever the
window is opened.
"""

from __future__ import annotations

import math
import os
import signal
import sys
import threading
import time

from PySide6.QtCore import QTimer
from PySide6.QtGui import QAction, QIcon
from PySide6.QtWidgets import (
    QApplication,
    QMenu,
    QMessageBox,
    QSystemTrayIcon,
)

from diplomat_runtime import comms, pipeline

from . import glyphs, selfupdate
from .panel import Panel
from .store import Store
from .singleton import SingleInstance
from .widgets import glyph_icon


def _app_icon() -> QIcon:
    """The window and tray icon: a monochrome wrench glyph, ink-centred and tinted
    to match the header (matching the macOS SF-Symbol look, never a colour-emoji)."""
    return glyph_icon(glyphs.G_APP, 64, "#0A84FF")


#: A day, as comms and the Pipeline cap theirs: ``QTimer.setInterval`` takes int32
#: milliseconds, which end at ~24.8 days.
MAX_CADENCE_SECS = 86400.0


def _cadence_secs(env: str, default: float, floor: float) -> float:
    """``$env`` when it is a finite number, else ``default``; held between ``floor`` and
    :data:`MAX_CADENCE_SECS`."""
    try:
        secs = float(os.environ.get(env) or default)
    except ValueError:
        secs = default
    if not math.isfinite(secs):
        secs = default
    return min(MAX_CADENCE_SECS, max(floor, secs))


def auto_refresh_secs() -> float:
    return _cadence_secs("DIPLOMAT_REFRESH_SECS", 5 * 60, 5.0)


def autofix_poll_secs(minutes: int) -> float:
    """Cadence of the PR auto-fix monitor poll: ``minutes``, the GitHub poll setting.
    Overridable with DIPLOMAT_AUTOFIX_SECS; floored at a minute to protect the shared
    GitHub rate-limit budget. Twin of ``Store.autofixPollInterval``."""
    return _cadence_secs("DIPLOMAT_AUTOFIX_SECS", minutes * 60, 60.0)


def telemetry_poll_secs() -> float:
    """Cadence at which the telemetry sampler is *offered* a turn (matches the macOS
    8s process poll). Each sample lands up to a turn plus its probe past the ledger's
    own interval (assets/telemetry.json). Overridable with DIPLOMAT_TELEMETRY_SECS;
    floored at 2s."""
    return _cadence_secs("DIPLOMAT_TELEMETRY_SECS", 8.0, 2.0)


def apiwatch_poll_secs() -> float:
    """Cadence of the Claude-API-error watcher scan (matches the macOS 20s default).
    Overridable with DIPLOMAT_APIWATCH_SECS; floored at 5s."""
    return _cadence_secs("DIPLOMAT_APIWATCH_SECS", 20.0, 5.0)


class CadenceTimer(QTimer):
    """A ``QTimer`` whose period can change while it waits: the wait under way then ends
    a whole new period after it began, at once if that has passed. A period begins at
    each :meth:`restart` and each timeout."""

    def __init__(self, secs: float) -> None:
        super().__init__()
        self._period = int(secs * 1000)
        self._began = time.monotonic()
        self.setInterval(self._period)
        self.timeout.connect(self._fired)

    def restart(self) -> None:
        self._began = time.monotonic()
        self.start(self._period)

    def set_period(self, secs: float) -> None:
        period = int(secs * 1000)
        if period == self._period:
            return
        self._period = period
        if not self.isActive():
            self.setInterval(period)
            return
        # This wait only: the timeout gives the timer its whole period back.
        left = self._began + period / 1000 - time.monotonic()
        self.start(max(0, int(left * 1000)))

    def _fired(self) -> None:
        self._began = time.monotonic()
        if self.interval() != self._period:
            self.setInterval(self._period)


#: Under two minutes: the daemon takes no task once its last admit is that old.
NETWORK_CYCLE_SECS = 30


class DiplomatApp:
    #: Set by :meth:`quit`, which a second Ctrl-C can otherwise re-enter.
    _quitting = False

    def __init__(self) -> None:
        self.app = QApplication.instance() or QApplication(sys.argv)
        self.app.setQuitOnLastWindowClosed(False)
        self.app.setApplicationName("Diplomat")
        self.app.setOrganizationName("diplomat")
        self.app.setWindowIcon(_app_icon())

        self.store = Store()
        self.panel = Panel(self.store)
        self.panel.refresh_requested.connect(self.trigger_refresh)
        self.panel.quit_requested.connect(self.confirm_quit)

        self._fetch_thread: threading.Thread | None = None

        self._build_tray()

        # Auto-refresh, independent of whether the window is open.
        self.timer = QTimer()
        self.timer.setInterval(int(auto_refresh_secs() * 1000))
        self.timer.timeout.connect(self.trigger_refresh)
        self.timer.start()

        # PR auto-fix monitor: poll on a background cadence, independent of the window
        # (matches the macOS monitor). It polls with the monitors switched off too —
        # what they find is then queued rather than started.
        self.autofix_timer = CadenceTimer(autofix_poll_secs(self.store.github_poll_minutes))
        self.autofix_timer.timeout.connect(self.store.run_autofix_poll_async)
        # Restarted by every poll, so the next periodic one is due an interval after
        # the last, including one a freed bay brought forward.
        self.store.autofix_poll_started.connect(self.autofix_timer.restart)
        self.autofix_timer.restart()
        self.store.polls_early = True
        # First poll shortly after launch, once identity has had a moment to resolve.
        QTimer.singleShot(3000, self.store.run_autofix_poll_async)

        # Telemetry sampler: read the account's remaining quota and this machine's
        # cumulative token counters into the ledger. Independent of the monitor
        # toggles — what share of this machine's tokens goes on the monitored
        # repo is worth knowing either way, and pricing the rate-limit window needs
        # an unbroken series. The sampler paces itself; this timer only offers it
        # a turn.
        self.telemetry_timer = QTimer()
        self.telemetry_timer.setInterval(int(telemetry_poll_secs() * 1000))
        self.telemetry_timer.timeout.connect(self.store.run_telemetry_sample_async)
        self.telemetry_timer.start()

        # Claude-API-error watcher: scan tmux panes on a fast cadence (matches the
        # macOS 20s watcher). The scan no-ops when the toggle is off or tmux is absent.
        self.apiwatch_timer = QTimer()
        self.apiwatch_timer.setInterval(int(apiwatch_poll_secs() * 1000))
        self.apiwatch_timer.timeout.connect(self.store.run_apiwatch_poll_async)
        self.apiwatch_timer.start()
        # First scan shortly after launch.
        QTimer.singleShot(5000, self.store.run_apiwatch_poll_async)

        # Comms: the tick no-ops while it is off. The rows load up front so the ✉ count
        # is right before the first tick lands.
        self.comms_timer = CadenceTimer(comms.poll_secs(self.store.comms_poll_minutes))
        self.comms_timer.timeout.connect(self.store.run_comms_poll_async)
        self.comms_timer.restart()
        self.store.start_background(self._load_comms, name="comms-feed")
        QTimer.singleShot(10000, self.store.run_comms_poll_async)

        # The Pipeline: a sync no-ops while it is off; the period runs from the end of one,
        # as on macOS.
        self.pipeline_timer = CadenceTimer(pipeline.sync_secs(self.store.pipeline_sync_minutes))
        self.pipeline_timer.setSingleShot(True)
        self.pipeline_timer.timeout.connect(self._pipeline_tick)
        self.store.cadences_changed.connect(self._rearm)
        self.store.start_background(self.store.refresh_pipeline_last, name="pipeline-last")
        QTimer.singleShot(15000, self._pipeline_tick)

        # Resolve identity + first fetch eagerly.
        self.store.start_background(self.store.fetch_me)
        self.trigger_refresh()

        # First-run: auto-install the device-allocator MCP so every local agent is
        # forced to reserve simulators/emulators. One-shot and respects an explicit
        # uninstall (see Store.ensure_allocator_installed_async).
        self.store.ensure_allocator_installed_async()
        self.store.publish_spawn_terminal()
        self.store.refresh_startup_async()

        # The network cycle always runs; it no-ops while the switch is off.
        self.store.retire_legacy_node_async()
        if self.store.network_enabled:
            self.store.start_network_async()
        self.network_timer = QTimer()
        self.network_timer.setInterval(NETWORK_CYCLE_SECS * 1000)
        self.network_timer.timeout.connect(self.store.run_network_cycle_async)
        self.network_timer.start()

        self.store.start_memory_guard()

        # Optional prefill (also used for manual UI checks).
        prefill = os.environ.get("DIPLOMAT_PREFILL")
        if prefill:
            self.panel.search.setText(prefill)

    # MARK: tray

    def _build_tray(self) -> None:
        self.tray = QSystemTrayIcon(_app_icon())
        self.tray.setToolTip("Diplomat")
        menu = QMenu()
        act_open = QAction("Open", menu)
        act_open.triggered.connect(self.show_window)
        act_refresh = QAction("Refresh", menu)
        act_refresh.triggered.connect(self.panel.refresh_by_hand)
        act_quit = QAction("Quit", menu)
        act_quit.triggered.connect(self.confirm_quit)
        menu.addAction(act_open)
        menu.addAction(act_refresh)
        menu.addSeparator()
        menu.addAction(act_quit)
        self.tray.setContextMenu(menu)
        self.tray.activated.connect(self._on_tray_activated)
        self.store.comms_pinged.connect(self._notify_comms)
        self.store.ban_noticed.connect(self._notify_ban)
        self.tray.show()

    def _on_tray_activated(self, reason: QSystemTrayIcon.ActivationReason) -> None:
        if reason in (
            QSystemTrayIcon.ActivationReason.Trigger,
            QSystemTrayIcon.ActivationReason.MiddleClick,
        ):
            self.show_window()

    def _notify_comms(self, title: str, body: str) -> None:
        self.tray.showMessage(title, body, QSystemTrayIcon.MessageIcon.Information, 8000)

    def _notify_ban(self, title: str, body: str) -> None:
        self.tray.showMessage(title, body, QSystemTrayIcon.MessageIcon.Warning, 15000)

    def _load_comms(self) -> None:
        self.store.refresh_comms_feed()
        self.store.comms_changed.emit()

    # MARK: window

    def show_window(self) -> None:
        if self.panel.isMinimized():
            self.panel.showNormal()
        self.panel.show()
        self.panel.raise_()
        self.panel.activateWindow()

    # MARK: data

    def trigger_refresh(self) -> None:
        if self._fetch_thread and self._fetch_thread.is_alive():
            return
        self._fetch_thread = self.store.start_background(self.store.refresh)

    # MARK: quit

    def confirm_quit(self) -> None:
        box = QMessageBox(self.panel if self.panel.isVisible() else None)
        box.setWindowTitle("Quit Diplomat?")
        box.setText("Quit Diplomat?")
        box.setInformativeText(
            "Polling, the monitors and automatic agent dispatch stop until Diplomat is "
            "launched again, by you or at your next login. Agents already running keep "
            "going. Closing the window instead keeps Diplomat working in the background.")
        box.setIcon(QMessageBox.Icon.Warning)
        box.setStandardButtons(QMessageBox.StandardButton.Cancel | QMessageBox.StandardButton.Yes)
        box.setDefaultButton(QMessageBox.StandardButton.Cancel)
        box.button(QMessageBox.StandardButton.Yes).setText("Quit")
        if box.exec() == QMessageBox.StandardButton.Yes:
            self.quit()

    def quit(self) -> None:
        # Ctrl-C runs its handler on this thread even while the join below has it
        # blocked, so a second press lands inside the wait. Re-entering would give
        # that call a fresh budget: pressing Ctrl-C again would slow the exit.
        if self._quitting:
            return
        self._quitting = True
        # Only the operator gets here (Quit, Ctrl-C): a newer instance hands over
        # with SIGTERM, which never runs this.
        selfupdate.mark_operator_quit()
        SingleInstance.release()
        self.tray.hide()
        self.panel.hide()
        # Before the widgets a worker is about to signal go away. The window and the
        # tray icon are already hidden, so the pause this can cost goes unseen.
        self.store.stop_pipeline_sync()
        self.store.stop_memory_guard()
        self.store.wait_for_background()
        self.app.quit()

    def _pipeline_tick(self) -> None:
        self.store.run_pipeline_sync_async(then=self.pipeline_timer.restart)

    def _rearm(self) -> None:
        """Each source's timer, to the period its setting now gives."""
        st = self.store
        self.autofix_timer.set_period(autofix_poll_secs(st.github_poll_minutes))
        self.comms_timer.set_period(comms.poll_secs(st.comms_poll_minutes))
        self.pipeline_timer.set_period(pipeline.sync_secs(st.pipeline_sync_minutes))

    def _end(self, signum: int, _frame) -> None:
        """A newer instance's SIGTERM or a closed terminal's SIGHUP: the sync's core, in a
        session of its own, is stopped, then the signal ends the app at once."""
        self.store.stop_pipeline_sync()
        signal.signal(signum, signal.SIG_DFL)
        signal.raise_signal(signum)

    def exec(self) -> int:
        # Let Ctrl+C in a terminal kill the app cleanly.
        signal.signal(signal.SIGINT, lambda *_: self.quit())
        # A SIGHUP nohup ignores stays ignored.
        for signum in (signal.SIGTERM, signal.SIGHUP):
            if signal.getsignal(signum) is signal.SIG_DFL:
                signal.signal(signum, self._end)
        # A periodic no-op timer lets the Python signal handler run.
        nudge = QTimer()
        nudge.start(250)
        nudge.timeout.connect(lambda: None)
        return self.app.exec()


def run_app() -> int:
    # Taken out of the environment so nothing this instance starts inherits it.
    background = os.environ.pop(selfupdate.BACKGROUND_ENV, None) == "1"
    SingleInstance.acquire_newest_wins()
    selfupdate.clear_operator_quit()
    selfupdate.record_display_env()
    selfupdate.note_started()
    app = DiplomatApp()
    if not background:
        app.show_window()
    return app.exec()
