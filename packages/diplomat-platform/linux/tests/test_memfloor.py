"""The free-memory floors' arithmetic and wording, and the pick of the run to stop.

The Swift twin ``MemoryFloor`` reads the same two floors from ``assets/config.json`` and
says why work is held or stopped in the same sentence, so a drift on either side fails
here or there. What the floors do to dispatch is test_lowmemory.py; what the stop does
to real processes is test_memoryguard.py.
"""

from __future__ import annotations

import pytest

from diplomat_runtime import memfloor

_GIB = 1 << 30


def _meminfo(total_kib: int, available_kib: int) -> str:
    """The head of a real ``/proc/meminfo``, which lists MemFree between the two."""
    return (f"MemTotal:       {total_kib} kB\n"
            f"MemFree:          123456 kB\n"
            f"MemAvailable:   {available_kib} kB\n"
            f"Buffers:          204800 kB\n")


# MARK: - The floors


def test_the_floors_are_the_shared_assets_twenty_and_five_percent():
    assert memfloor.floor({}) == 20
    assert memfloor.stop_floor({}) == 5


def test_the_overrides_are_whole_percents_and_zero_turns_them_off():
    env = {memfloor.FLOOR_OVERRIDE: "35", memfloor.STOP_OVERRIDE: "0"}
    assert (memfloor.floor(env), memfloor.stop_floor(env)) == (35, 0)


# "５" and "٥" are digits to Python's int() and not to Swift's ASCII check.
@pytest.mark.parametrize("junk", ["", "-1", "+20", " 20", "20%", "1.5", "５", "٥"])
def test_an_override_that_is_not_a_whole_percent_falls_back(junk):
    env = {memfloor.FLOOR_OVERRIDE: junk, memfloor.STOP_OVERRIDE: junk}
    assert (memfloor.floor(env), memfloor.stop_floor(env)) == (20, 5)


def test_an_override_past_what_int64_holds_is_int64_max_as_in_swift():
    env = {memfloor.FLOOR_OVERRIDE: "99999999999999999999999"}
    assert memfloor.floor(env) == (1 << 63) - 1


def test_the_overrides_are_read_from_the_environment(monkeypatch):
    monkeypatch.setenv(memfloor.FLOOR_OVERRIDE, "7")
    monkeypatch.setenv(memfloor.STOP_OVERRIDE, "3")
    assert (memfloor.floor(), memfloor.stop_floor()) == (7, 3)


@pytest.mark.parametrize("value, want", [
    (12.5, 13), (12.01, 13), (12.0, 12), (20, 20), (0, 0), (1e300, (1 << 63) - 1),
    (True, None), (-1, None), (-0.5, None), (float("inf"), None), (float("nan"), None),
    ("20", None), (None, None)])
def test_an_asset_value_is_rounded_up_to_a_whole_percent_or_is_no_floor(monkeypatch, value,
                                                                       want):
    monkeypatch.setattr(memfloor.core, "config", lambda: {"minFreeMemoryPct": value})
    assert memfloor.floor({}) == want


def test_no_assets_is_no_floor(monkeypatch):
    def missing():
        raise memfloor.core.CoreError("no assets")

    monkeypatch.setattr(memfloor.core, "config", missing)
    assert (memfloor.floor({}), memfloor.stop_floor({})) == (None, None)


# MARK: - Reading /proc/meminfo


def test_the_share_available_is_rounded_down():
    assert memfloor.available(_meminfo(1000, 199)) == 19
    assert memfloor.available(_meminfo(1000, 200)) == 20
    assert memfloor.available(_meminfo(3, 2)) == 66
    assert memfloor.available(_meminfo(49_153_024, 2_457_651)) == 4  # 4.9999...%


@pytest.mark.parametrize("text", [
    "", "MemTotal: 1000 kB\n", "MemAvailable: 10 kB\n", _meminfo(0, 0),
    "MemTotal: lots kB\nMemAvailable: 10 kB\n", "MemTotal:\nMemAvailable: 10 kB\n",
    "MemTotal: 1000 kB\nMemAvailable: -5 kB\n"])
def test_a_meminfo_without_both_lines_reads_as_nothing(text):
    assert memfloor.available(text) is None


def test_a_line_that_does_not_read_is_passed_over():
    text = "MemTotal: lots kB\nMemTotal: 1000 kB\nMemAvailable: 500 kB\nHugePages_Total:\n"
    assert memfloor.available(text) == 50


def _reading_from(monkeypatch, tmp_path, text: str, env: dict[str, str]):
    path = tmp_path / "meminfo"
    path.write_text(text)
    monkeypatch.setattr(memfloor, "MEMINFO", str(path))
    return memfloor.read(env)


def test_a_reading_carries_both_floors_and_no_pressure(monkeypatch, tmp_path):
    r = _reading_from(monkeypatch, tmp_path, _meminfo(1000, 190), {})
    assert r == memfloor.Reading(19, None, 20, 5)
    assert (r.low, r.critical) == (True, False)


def test_no_meminfo_is_no_reading(monkeypatch, tmp_path):
    assert _reading_from(monkeypatch, tmp_path, "", {}) is None
    monkeypatch.setattr(memfloor, "MEMINFO", str(tmp_path / "absent"))
    assert memfloor.read({}) is None


def test_no_floor_is_a_floor_of_zero_which_holds_nothing(monkeypatch, tmp_path):
    def missing():
        raise memfloor.core.CoreError("no assets")

    monkeypatch.setattr(memfloor.core, "config", missing)
    r = _reading_from(monkeypatch, tmp_path, _meminfo(1000, 0), {})
    assert r == memfloor.Reading(0, None, 0, 0)
    assert (r.low, r.critical) == (False, False)


def test_a_floor_only_one_side_names_reads_the_other_as_off(monkeypatch, tmp_path):
    monkeypatch.setattr(memfloor.core, "config", lambda: {})
    r = _reading_from(monkeypatch, tmp_path, _meminfo(1000, 10),
                      {memfloor.STOP_OVERRIDE: "5"})
    assert r == memfloor.Reading(1, None, 0, 5)
    assert (r.low, r.critical) == (False, True)


# MARK: - Low, critical and the reason line


def test_exactly_a_floor_is_enough_and_a_percent_under_is_not():
    assert not memfloor.Reading(20, None, 20, 5).low
    assert memfloor.Reading(19, None, 20, 5).low
    assert not memfloor.Reading(5, None, 20, 5).critical
    assert memfloor.Reading(4, None, 20, 5).critical


@pytest.mark.parametrize("pressure, low, critical", [
    ("warning", True, False), ("critical", True, True), ("normal", False, False)])
def test_macos_pressure_holds_and_stops_whatever_the_share(pressure, low, critical):
    r = memfloor.Reading(60, pressure, 20, 5)
    assert (r.low, r.critical) == (low, critical)


def test_a_floor_of_zero_holds_nothing_pressure_included():
    assert not memfloor.Reading(0, "critical", 0, 5).low
    assert not memfloor.Reading(0, "critical", 20, 0).critical
    assert memfloor.Reading(0, "critical", 20, 0).low


def test_the_reason_line():
    assert (memfloor.describe(memfloor.Reading(12, None, 20, 5))
            == "12% of memory available, under the 20% floor")
    assert (memfloor.describe(memfloor.Reading(3, None, 20, 5))
            == "3% of memory available, under the 5% floor")
    assert (memfloor.describe(memfloor.Reading(31, "warning", 20, 5))
            == "macOS reports warning memory pressure (31% of memory available)")
    assert (memfloor.describe(memfloor.Reading(2, "critical", 20, 5))
            == "macOS reports critical memory pressure (2% of memory available)")


# MARK: - The run to stop


def test_the_heaviest_tree_is_picked_with_its_pids_deepest_first():
    table = {
        10: (1, 100 << 20), 11: (10, 400 << 20), 12: (11, 900 << 20), 13: (10, 50 << 20),
        20: (1, 200 << 20), 21: (20, 1 << 30),
        30: (1, 5 * _GIB),  # no run's: the biggest process on the box
    }
    assert memfloor.heaviest([("a", 10), ("b", 20)], table) == (
        "a", (100 + 400 + 900 + 50) << 20, [12, 11, 13, 10])


def test_a_tree_under_the_minimum_is_not_picked():
    table = {10: (1, _GIB - 1), 20: (1, 1), 21: (20, _GIB - 1)}
    assert memfloor.heaviest([("a", 10)], table) is None
    assert memfloor.heaviest([("b", 20)], table) == ("b", _GIB, [21, 20])
    assert memfloor.heaviest([("a", 10)], table, min_bytes=1) == ("a", _GIB - 1, [10])


def test_the_first_run_listed_wins_a_tie():
    table = {10: (1, _GIB), 20: (1, _GIB)}
    assert memfloor.heaviest([("b", 20), ("a", 10)], table)[0] == "b"
    assert memfloor.heaviest([("a", 10), ("b", 20)], table)[0] == "a"


def test_a_run_whose_pid_is_gone_is_passed_over():
    table = {11: (10, 2 * _GIB), 20: (1, _GIB)}
    assert memfloor.heaviest([("a", 10), ("b", 20)], table) == ("b", _GIB, [20])
    assert memfloor.heaviest([], table) is None


def test_a_cycle_in_the_table_is_walked_once():
    table = {10: (12, _GIB), 11: (10, _GIB), 12: (11, _GIB), 13: (13, _GIB)}
    assert memfloor.heaviest([("a", 10)], table) == ("a", 3 * _GIB, [12, 11, 10])
    assert memfloor.heaviest([("b", 13)], table) == ("b", _GIB, [13])