"""The cadences ``DiplomatApp`` hands its QTimers, as int32 milliseconds: their overrides,
the poll period settings, and the timers that take a changed one while they wait."""

from __future__ import annotations

import functools
import time

import pytest
from PySide6.QtCore import QCoreApplication, QObject, QTimer, Signal
from PySide6.QtWidgets import QApplication

from diplomat_app import app
from diplomat_app.store import Store

#: (cadence, its override, default, floor)
CADENCES = [
    (app.auto_refresh_secs, "DIPLOMAT_REFRESH_SECS", 300.0, 5.0),
    (functools.partial(app.autofix_poll_secs, 3), "DIPLOMAT_AUTOFIX_SECS", 180.0, 60.0),
    (app.telemetry_poll_secs, "DIPLOMAT_TELEMETRY_SECS", 8.0, 2.0),
    (app.apiwatch_poll_secs, "DIPLOMAT_APIWATCH_SECS", 20.0, 5.0),
]


@pytest.mark.parametrize("cadence, env, default, floor", CADENCES)
@pytest.mark.parametrize("raw", ["86400.5", "2147483.648", "1e9"])
def test_an_override_past_a_day_is_held_to_one(monkeypatch, cadence, env, default, floor, raw):
    monkeypatch.setenv(env, raw)
    assert cadence() == 86400.0


@pytest.mark.parametrize("cadence, env, default, floor", CADENCES)
@pytest.mark.parametrize("raw", ["inf", "-inf", "nan", "", "soon"])
def test_an_override_that_is_no_finite_number_takes_the_default(
        monkeypatch, cadence, env, default, floor, raw):
    monkeypatch.setenv(env, raw)
    assert cadence() == default


@pytest.mark.parametrize("cadence, env, default, floor", CADENCES)
def test_an_override_in_range_is_taken_and_one_under_the_floor_floored(
        monkeypatch, cadence, env, default, floor):
    monkeypatch.setenv(env, "3600")
    assert cadence() == 3600.0
    monkeypatch.setenv(env, "0.5")
    assert cadence() == floor


def test_the_github_poll_is_its_setting_unless_the_override_is_set(monkeypatch):
    monkeypatch.delenv("DIPLOMAT_AUTOFIX_SECS", raising=False)
    assert [app.autofix_poll_secs(m) for m in (1, 10, 60)] == [60.0, 600.0, 3600.0]
    monkeypatch.setenv("DIPLOMAT_AUTOFIX_SECS", "90")
    assert app.autofix_poll_secs(10) == 90.0


# MARK: - the settings

#: (Store property, QSettings key, default, bounds)
SETTINGS = [
    ("github_poll_minutes", "githubPollMinutes", 3, (1, 60)),
    ("comms_poll_minutes", "commsPollMinutes", 5, (1, 60)),
    ("pipeline_sync_minutes", "pipelineSyncMinutes", 5, (1, 120)),
]


@pytest.mark.parametrize("prop, key, default, bounds", SETTINGS)
def test_a_period_setting_is_kept_held_to_its_bounds_and_announced(prop, key, default, bounds):
    store = Store()
    assert getattr(store, prop) == default
    changed = []
    store.cadences_changed.connect(lambda: changed.append(getattr(store, prop)))
    setattr(store, prop, 7)
    assert getattr(Store(), prop) == 7
    setattr(store, prop, 0)
    setattr(store, prop, 10**6)
    assert changed == [7, bounds[0], bounds[1]]
    assert store._settings.value(key) == bounds[1]


@pytest.mark.parametrize("prop, key, default, bounds", SETTINGS)
@pytest.mark.parametrize("raw", ["0", "-5", "2.5", "soon", "true", "", " 7", 2.5, True, 0])
def test_a_stored_period_that_is_no_whole_number_within_bounds_reads_as_the_default(
        prop, key, default, bounds, raw):
    store = Store()
    store._settings.setValue(key, raw)
    assert getattr(store, prop) == default


@pytest.mark.parametrize("prop, key, default, bounds", SETTINGS)
def test_a_stored_period_read_back_from_disk_is_taken(prop, key, default, bounds):
    """QSettings hands back the digits of a number it read from its file."""
    store = Store()
    store._settings.setValue(key, str(bounds[1]))
    assert getattr(store, prop) == bounds[1]
    store._settings.setValue(key, str(bounds[1] + 1))
    assert getattr(store, prop) == default


# MARK: - re-arming a timer

def _spin(until, within: float) -> None:
    deadline = time.monotonic() + within
    while not until() and time.monotonic() < deadline:
        QCoreApplication.processEvents()
        time.sleep(0.005)


@pytest.fixture
def qapp():
    return QApplication.instance() or QApplication([])


def test_a_shorter_period_ends_the_wait_under_way_a_period_after_it_began(qapp):
    timer = app.CadenceTimer(30)
    fired = []
    timer.timeout.connect(lambda: fired.append(time.monotonic()))
    timer.restart()
    began = time.monotonic()
    _spin(lambda: False, 0.4)
    timer.set_period(0.6)
    try:
        _spin(lambda: fired, 3)
        # Not a whole period after the change, which would be a second after it began.
        assert fired and 0.55 <= fired[0] - began < 0.85
        # Later waits are whole periods again.
        assert timer.isActive() and timer.interval() == 600
    finally:
        timer.stop()


def test_a_shorter_period_already_past_ends_the_wait_at_once(qapp):
    timer = app.CadenceTimer(30)
    fired = []
    timer.timeout.connect(lambda: fired.append(time.monotonic()))
    timer.restart()
    _spin(lambda: False, 0.5)
    changed = time.monotonic()
    timer.set_period(0.3)
    try:
        _spin(lambda: fired, 3)
        assert fired and fired[0] - changed < 0.15
    finally:
        timer.stop()


def test_a_longer_period_moves_the_wait_under_way_back(qapp):
    timer = app.CadenceTimer(1.5)
    fired = []
    timer.timeout.connect(lambda: fired.append(1))
    timer.restart()
    _spin(lambda: False, 1)
    timer.set_period(30)
    left = timer.remainingTime()
    try:
        # Counted from when the wait began, not from the change.
        assert 28_000 < left < 29_500
        _spin(lambda: fired, 0.8)
        assert not fired
    finally:
        timer.stop()


def test_a_single_shot_timer_restarted_after_a_change_waits_the_whole_new_period(qapp):
    timer = app.CadenceTimer(30)
    timer.setSingleShot(True)
    timer.set_period(2)
    assert not timer.isActive() and timer.interval() == 2000
    timer.restart()
    try:
        assert timer.isActive() and timer.interval() == 2000
    finally:
        timer.stop()


def test_the_app_re_arms_each_timer_when_a_period_setting_changes(monkeypatch, qapp):
    from diplomat_app import app as app_module

    class _Store(QObject):
        autofix_poll_started = Signal()
        cadences_changed = Signal()
        github_poll_minutes, comms_poll_minutes, pipeline_sync_minutes = 3, 5, 5

        def __getattr__(self, name):
            return lambda *args, **kwargs: None

    class _Timer(QTimer):
        @staticmethod
        def singleShot(*args, **kwargs):
            pass

    class _Anything:
        def __getattr__(self, name):
            return _Anything()

        def __call__(self, *args, **kwargs):
            return _Anything()

    monkeypatch.setattr(app_module, "Store", _Store)
    monkeypatch.setattr(app_module, "QTimer", _Timer)
    for name in ("QApplication", "Panel", "_app_icon"):
        monkeypatch.setattr(app_module, name, _Anything())
    monkeypatch.setattr(app_module.DiplomatApp, "_build_tray", lambda self: None)
    monkeypatch.setattr(app_module.DiplomatApp, "trigger_refresh", lambda self: None)
    for env in ("DIPLOMAT_PREFILL", "DIPLOMAT_AUTOFIX_SECS", "DIPLOMAT_COMMS_SECS",
                "DIPLOMAT_PIPELINE_SECS"):
        monkeypatch.delenv(env, raising=False)
    diplomat = app_module.DiplomatApp()
    try:
        timers = (diplomat.autofix_timer, diplomat.comms_timer, diplomat.pipeline_timer)
        assert [t.interval() for t in timers] == [180_000, 300_000, 300_000]
        st = diplomat.store
        st.github_poll_minutes, st.comms_poll_minutes, st.pipeline_sync_minutes = 10, 20, 30
        st.cadences_changed.emit()
        # The two running ones are part-way through their wait.
        wants = [600_000, 1_200_000, 1_800_000]
        assert all(0 <= want - t.interval() < 1000 for t, want in zip(timers, wants))
    finally:
        for t in vars(diplomat).values():
            if isinstance(t, QTimer):
                t.stop()
