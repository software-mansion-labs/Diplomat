"""The machine guards and the agent timeouts as the shared config holds them: the
memory and disk floors (read by :mod:`memfloor` and :mod:`diskfloor`, see
test_memfloor.py and test_diskfloor.py), the run deadline's length and the stillness
timeout. The Store reads and writes each one clamped to the range it offers; a hand
edit outside that range is no setting.
"""

from __future__ import annotations

import json

import pytest

from diplomat_runtime import agentstate, appconfig


def _hand_edit(**values) -> None:
    appconfig.path().parent.mkdir(parents=True, exist_ok=True)
    appconfig.path().write_text(json.dumps(values), encoding="utf-8")


def test_the_keys_match_the_macos_twin():
    assert appconfig.RUN_DEADLINE_HOURS == "runDeadlineHours"
    assert appconfig.AGENT_QUIET_MINUTES == "agentQuietMinutes"


def test_absent_keys_read_as_the_resolvers_own_constants():
    assert (appconfig.run_deadline_hours(), appconfig.run_deadline()) == (
        4, agentstate.RUN_DEADLINE)
    assert (appconfig.agent_quiet_minutes(), appconfig.agent_quiet()) == (
        20, agentstate.QUIET_TIMEOUT)


@pytest.mark.parametrize("hours", [1, 8, 72, 8.0])
def test_a_deadline_length_in_range_is_read_in_hours(hours):
    _hand_edit(runDeadlineHours=hours)
    assert (appconfig.run_deadline_hours(), appconfig.run_deadline()) == (hours, hours * 3600)


@pytest.mark.parametrize("junk", [0, 73, -1, 2.5, True, "8", None, [8]])
def test_a_deadline_length_that_is_no_whole_hour_in_range_is_the_default(junk):
    _hand_edit(runDeadlineHours=junk)
    assert (appconfig.run_deadline_hours(), appconfig.run_deadline()) == (
        4, agentstate.RUN_DEADLINE)


def test_the_switch_off_is_no_deadline_whatever_its_length():
    _hand_edit(runDeadline=False, runDeadlineHours=8)
    assert (appconfig.run_deadline(), appconfig.run_deadline_hours()) == (None, 8)


@pytest.mark.parametrize("minutes", [5, 45, 240])
def test_a_stillness_timeout_in_range_is_read_in_minutes(minutes):
    _hand_edit(agentQuietMinutes=minutes)
    assert (appconfig.agent_quiet_minutes(), appconfig.agent_quiet()) == (minutes, minutes * 60)


@pytest.mark.parametrize("junk", [4, 241, 7.5, True, "30", None])
def test_a_stillness_timeout_that_is_no_whole_minute_in_range_is_the_default(junk):
    _hand_edit(agentQuietMinutes=junk)
    assert (appconfig.agent_quiet_minutes(), appconfig.agent_quiet()) == (
        20, agentstate.QUIET_TIMEOUT)


def test_the_store_reads_and_writes_each_knob_clamped():
    pytest.importorskip("PySide6")
    from diplomat_app.store import Store

    store = Store()

    def knobs():
        return (store.min_free_memory_pct, store.memory_stop_pct, store.min_free_disk_gib,
                store.run_deadline_enabled, store.run_deadline_hours,
                store.agent_quiet_minutes)

    assert knobs() == (20, 5, 5.0, True, 4, 20)
    store.min_free_memory_pct = 95
    store.memory_stop_pct = 70
    store.min_free_disk_gib = 600
    store.run_deadline_enabled = False
    store.run_deadline_hours = 100
    store.agent_quiet_minutes = 1
    assert appconfig.read() == {"minFreeMemoryPct": 90, "memoryStopPct": 50,
                                "minFreeDiskGiB": 500.0, "runDeadline": False,
                                "runDeadlineHours": 72, "agentQuietMinutes": 5}
    assert knobs() == (90, 50, 500.0, False, 72, 5)
    store.min_free_memory_pct = -1
    store.memory_stop_pct = -1
    store.min_free_disk_gib = 2.5
    store.run_deadline_hours = 0
    store.agent_quiet_minutes = 1000
    assert knobs() == (0, 0, 2.5, False, 1, 240)
