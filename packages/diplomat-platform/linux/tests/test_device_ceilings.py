"""The device-allocator daemon's ceilings on booted devices and its load switch, as the
app reads and writes them in the shared config: as ``limits.js`` reads them.
"""

from __future__ import annotations

import json

import pytest

from diplomat_runtime import appconfig

CEILINGS = [("deviceMaxSimulators", appconfig.device_max_simulators, "device_max_simulators"),
            ("deviceMaxEmulators", appconfig.device_max_emulators, "device_max_emulators")]


def _hand_edit(key: str, value) -> None:
    appconfig.path().parent.mkdir(parents=True, exist_ok=True)
    appconfig.path().write_text(json.dumps({key: value}), encoding="utf-8")


@pytest.mark.parametrize("key,getter,_attr", CEILINGS)
def test_a_ceiling_is_a_whole_number_from_1_to_10_else_the_default(key, getter, _attr):
    assert getter() == 5
    for junk in (0, 11, -1, 2.5, "3", True, None, [2]):
        _hand_edit(key, junk)
        assert getter() == 5, junk
    for kept in (1, 3, 10):
        _hand_edit(key, kept)
        assert getter() == kept


def test_only_true_turns_the_load_switch_on():
    assert appconfig.device_limits_follow_load() is False
    for junk in (1, "true", None):
        _hand_edit("deviceLimitsFollowLoad", junk)
        assert appconfig.device_limits_follow_load() is False, junk
    _hand_edit("deviceLimitsFollowLoad", True)
    assert appconfig.device_limits_follow_load() is True


@pytest.mark.parametrize("key,_getter,attr", CEILINGS)
def test_the_store_writes_a_ceiling_clamped(key, _getter, attr):
    pytest.importorskip("PySide6")
    from diplomat_app.store import Store

    store = Store()
    for value, stored in ((3, 3), (0, 1), (99, 10)):
        setattr(store, attr, value)
        assert appconfig.read()[key] == stored
        assert getattr(store, attr) == stored


def test_the_store_writes_the_load_switch():
    pytest.importorskip("PySide6")
    from diplomat_app.store import Store

    store = Store()
    store.device_limits_follow_load = True
    assert appconfig.read() == {"deviceLimitsFollowLoad": True}
    assert store.device_limits_follow_load is True