"""The device-allocator daemon's ceiling on booted devices and its load switch, as the
app reads and writes them in the shared config: as ``limits.js`` reads them.
"""

from __future__ import annotations

import json

import pytest

from diplomat_runtime import appconfig


def _hand_edit(key: str, value) -> None:
    appconfig.path().parent.mkdir(parents=True, exist_ok=True)
    appconfig.path().write_text(json.dumps({key: value}), encoding="utf-8")


def test_the_ceiling_is_a_whole_number_from_1_to_10_else_the_default():
    assert appconfig.device_max_running() == 5
    for junk in (0, 11, -1, 2.5, "3", True, None, [2]):
        _hand_edit("deviceMaxRunning", junk)
        assert appconfig.device_max_running() == 5, junk
    for kept in (1, 3, 10):
        _hand_edit("deviceMaxRunning", kept)
        assert appconfig.device_max_running() == kept


def test_only_true_turns_the_load_switch_on():
    assert appconfig.device_limits_follow_load() is False
    for junk in (1, "true", None):
        _hand_edit("deviceLimitsFollowLoad", junk)
        assert appconfig.device_limits_follow_load() is False, junk
    _hand_edit("deviceLimitsFollowLoad", True)
    assert appconfig.device_limits_follow_load() is True


def test_the_store_writes_the_ceiling_clamped():
    pytest.importorskip("PySide6")
    from diplomat_app.store import Store

    store = Store()
    for value, stored in ((3, 3), (0, 1), (99, 10)):
        store.device_max_running = value
        assert appconfig.read() == {"deviceMaxRunning": stored}
        assert store.device_max_running == stored


def test_the_store_writes_the_load_switch():
    pytest.importorskip("PySide6")
    from diplomat_app.store import Store

    store = Store()
    store.device_limits_follow_load = True
    assert appconfig.read() == {"deviceLimitsFollowLoad": True}
    assert store.device_limits_follow_load is True