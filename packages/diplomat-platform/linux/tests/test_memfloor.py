"""The free-memory floors' arithmetic and wording, and the pick of the run to stop.

The Swift twin ``MemoryFloor`` reads the same two floors from ``assets/config.json`` and
says why work is held or stopped in the same sentence, so a drift on either side fails
here or there. What the floors do to dispatch is test_lowmemory.py; what the stop does
to real processes is test_memoryguard.py.
"""

from __future__ import annotations

import json

import pytest

from diplomat_runtime import appconfig, memfloor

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


def test_a_config_that_is_not_utf8_is_no_floor(monkeypatch, tmp_path):
    (tmp_path / "config.json").write_bytes(b'{"minFreeMemoryPct": 20, "x": "\xff"}')
    monkeypatch.setattr(memfloor.core, "assets_dir", lambda: tmp_path)
    monkeypatch.setattr(memfloor.core, "config",
                        lambda: memfloor.core._read_json("config.json"))
    assert memfloor.floor({}) is None


def test_no_assets_is_no_floor(monkeypatch):
    def missing():
        raise memfloor.core.CoreError("no assets")

    monkeypatch.setattr(memfloor.core, "config", missing)
    assert (memfloor.floor({}), memfloor.stop_floor({})) == (None, None)


# MARK: - The operator's floors


def _settings(**values) -> None:
    """Writes the test's own ``~/.diplomat/config.json``."""
    path = appconfig.path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(values), encoding="utf-8")


def test_the_keys_are_the_assets_and_the_swift_twins():
    assert (memfloor.FLOOR_KEY, memfloor.STOP_KEY) == ("minFreeMemoryPct", "memoryStopPct")
    assert (memfloor.FLOOR_SETTING_MAX, memfloor.STOP_SETTING_MAX) == (90, 50)


def test_the_operators_floors_replace_the_assets_and_the_overrides_replace_both():
    _settings(minFreeMemoryPct=30, memoryStopPct=12.5)
    assert (memfloor.floor({}), memfloor.stop_floor({})) == (30, 13)
    env = {memfloor.FLOOR_OVERRIDE: "35", memfloor.STOP_OVERRIDE: "0"}
    assert (memfloor.floor(env), memfloor.stop_floor(env)) == (35, 0)


@pytest.mark.parametrize("floor, stop", [(0, 0), (90, 50)])
def test_each_end_of_a_settings_range_is_a_setting(floor, stop):
    _settings(minFreeMemoryPct=floor, memoryStopPct=stop)
    assert (memfloor.floor({}), memfloor.stop_floor({})) == (floor, stop)


@pytest.mark.parametrize("junk", [-1, 90.5, 1e300, True, "30", None, [30]])
def test_a_dispatch_floor_setting_that_is_none_leaves_the_asset(junk):
    _settings(minFreeMemoryPct=junk, memoryStopPct=4)
    assert (memfloor.floor({}), memfloor.stop_floor({})) == (20, 4)


@pytest.mark.parametrize("junk", [-1, 50.5, False, "5"])
def test_a_stop_floor_setting_that_is_none_leaves_the_asset(junk):
    _settings(minFreeMemoryPct=30, memoryStopPct=junk)
    assert (memfloor.floor({}), memfloor.stop_floor({})) == (30, 5)


def test_a_stop_floor_above_the_dispatch_floor_stops_at_it(monkeypatch, tmp_path):
    _settings(minFreeMemoryPct=40, memoryStopPct=50)
    assert _reading_from(monkeypatch, tmp_path, _meminfo(1000, 450), {}) == (
        memfloor.Reading(45, None, 40, 40))
    alone = _reading_from(monkeypatch, tmp_path, _meminfo(1000, 450),
                          {memfloor.FLOOR_OVERRIDE: "0"})
    assert (alone, alone.critical) == (memfloor.Reading(45, None, 0, 50), True)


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
    r = _reading_from(monkeypatch, tmp_path, _meminfo(1000, 100),
                      {memfloor.STOP_OVERRIDE: "5"})
    assert r == memfloor.Reading(10, None, 0, 5)
    assert (r.low, r.critical) == (False, False)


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
    assert not memfloor.Reading(0, "critical", 0, 0).low
    assert not memfloor.Reading(0, "critical", 20, 0).critical
    assert memfloor.Reading(0, "critical", 20, 0).low


@pytest.mark.parametrize("reading", [
    memfloor.Reading(3, None, 0, 5), memfloor.Reading(3, None, 2, 5),
    memfloor.Reading(40, "critical", 0, 5)])
def test_under_the_stop_floor_work_waits_too(reading):
    assert reading.critical and reading.low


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

_OWN = 999  # the applet's own session


def test_the_heaviest_tree_is_picked_with_its_pids_ascending():
    table = {
        10: (1, 10, 100 << 20), 13: (10, 10, 50 << 20), 11: (10, 10, 400 << 20),
        12: (11, 10, 900 << 20),
        20: (1, 20, 200 << 20), 21: (20, 20, 1 << 30),
        30: (1, 30, 5 * _GIB),  # no run's: the biggest process on the box
    }
    assert memfloor.heaviest([("a", 10), ("b", 20)], table, _OWN) == (
        "a", (100 + 400 + 900 + 50) << 20, [10, 11, 12, 13])


def test_an_orphan_left_in_the_runs_session_is_counted_and_returned():
    """The agent's shell exited; the build it started was reparented to init."""
    table = {10: (1, 10, 1), 11: (10, 10, 1), 50: (1, 10, _GIB), 60: (1, 60, 9 * _GIB)}
    assert memfloor.heaviest([("a", 10)], table, _OWN) == ("a", _GIB + 2, [10, 11, 50])


def test_a_session_member_counts_once_however_it_is_reached():
    table = {10: (1, 10, _GIB), 11: (10, 10, _GIB)}
    assert memfloor.heaviest([("a", 10)], table, _OWN) == ("a", 2 * _GIB, [10, 11])


def test_the_applets_own_session_adds_nothing_even_when_the_root_is_in_it():
    table = {10: (1, _OWN, 1), 11: (10, _OWN, 1), 50: (1, _OWN, 9 * _GIB)}
    assert memfloor.heaviest([("a", 10)], table, _OWN, min_bytes=1) == ("a", 2, [10, 11])


@pytest.mark.parametrize("sid", [0, 1])
def test_a_session_of_one_or_less_adds_nothing(sid):
    table = {10: (1, sid, 1), 50: (1, sid, 9 * _GIB)}
    assert memfloor.heaviest([("a", 10)], table, _OWN, min_bytes=1) == ("a", 1, [10])


def test_a_tagged_process_is_counted_as_given_but_not_its_session():
    """An OpenCode 2.x run: its TUI holds next to nothing, and its calls, from
    :func:`memfloor.tool_calls`, run in a session of their own."""
    table = {10: (1, 10, 1), 20: (1, 20, _GIB),
             502: (501, 502, _GIB), 503: (502, 502, _GIB), 504: (1, 502, 4 * _GIB)}
    runs = [("b", 20), ("a", 10)]
    assert memfloor.heaviest(runs, table, _OWN) == ("b", _GIB, [20])
    assert memfloor.heaviest(runs, table, _OWN, tagged={"a": [502, 999]}) == (
        "a", _GIB + 1, [10, 502])
    assert memfloor.heaviest(runs, table, _OWN, tagged={"a": [502, 503]}) == (
        "a", 2 * _GIB + 1, [10, 502, 503])


def test_a_tree_under_the_minimum_is_not_picked():
    table = {10: (1, 10, _GIB - 1), 20: (1, 20, 1), 21: (20, 20, _GIB - 1)}
    assert memfloor.heaviest([("a", 10)], table, _OWN) is None
    assert memfloor.heaviest([("b", 20)], table, _OWN) == ("b", _GIB, [20, 21])
    assert memfloor.heaviest([("a", 10)], table, _OWN, min_bytes=1) == ("a", _GIB - 1, [10])


def test_the_first_run_listed_wins_a_tie():
    table = {10: (1, 10, _GIB), 20: (1, 20, _GIB)}
    assert memfloor.heaviest([("b", 20), ("a", 10)], table, _OWN)[0] == "b"
    assert memfloor.heaviest([("a", 10), ("b", 20)], table, _OWN)[0] == "a"


def test_a_run_whose_pid_is_gone_is_passed_over():
    table = {11: (10, 10, 2 * _GIB), 20: (1, 20, _GIB)}
    assert memfloor.heaviest([("a", 10), ("b", 20)], table, _OWN) == ("b", _GIB, [20])
    assert memfloor.heaviest([], table, _OWN) is None


def test_a_cycle_in_the_table_is_walked_once():
    table = {10: (12, 10, _GIB), 11: (10, 11, _GIB), 12: (11, 12, _GIB),
             13: (13, 13, _GIB)}
    assert memfloor.heaviest([("a", 10)], table, _OWN) == ("a", 3 * _GIB, [10, 11, 12])
    assert memfloor.heaviest([("b", 13)], table, _OWN) == ("b", _GIB, [13])


# MARK: - An OpenCode 2.x run's tool calls

# The shared service (500) and its pty daemon (501), both OpenCode's, under init.
_SERVICE = {1: (0, 1, 0), 500: (1, 500, 0), 501: (500, 500, 0)}
_OPENCODE = {500, 501}


def test_a_call_under_the_daemon_counts_with_what_it_started_short_of_opencode():
    """502 is run a's call and 503 its build, 504 a child whose environment is hidden.
    505 is an OpenCode client the call ran with the session cleared from its
    environment, and 506 what that started. 507 is a subagent's call, and 508 names a
    session no run has."""
    table = {**_SERVICE, 502: (501, 502, 0), 503: (502, 502, 0), 504: (503, 502, 0),
             505: (503, 502, 0), 506: (505, 502, 0), 507: (501, 507, 0), 508: (501, 508, 0)}
    named = {502: "ses_a", 503: "ses_a", 507: "ses_child", 508: "ses_other"}
    assert memfloor.tool_calls(table, {"ses_a": "a"}, named, {*_OPENCODE, 505}) == {
        "a": [502, 503, 504]}


def test_a_daemon_a_call_left_outside_opencode_is_not_counted_nor_what_it_runs():
    """A tmux server, adb server or Gradle daemon: it set up a session of its own and
    was reparented to init, keeping the call's session in its environment."""
    table = {**_SERVICE, 502: (501, 502, 0), 600: (1, 600, 0), 601: (600, 601, 0),
             602: (601, 601, 0)}
    named = {502: "ses_a", 600: "ses_a", 601: "ses_a"}
    assert memfloor.tool_calls(table, {"ses_a": "a"}, named, _OPENCODE) == {"a": [502]}


def test_a_service_a_call_started_counts_for_no_run_and_another_runs_call_under_it_does():
    """A call of run a ran an OpenCode client, which started the service (700) and its
    pty daemon (701): both inherited a's session, and so did the MCP server under the
    service (702). Run b's call (704) under that daemon is b's; a's own (706) is passed
    over."""
    table = {1: (0, 1, 0), 700: (1, 700, 0), 701: (700, 700, 0), 702: (700, 700, 0),
             703: (702, 700, 0), 704: (701, 704, 0), 705: (704, 704, 0),
             706: (701, 706, 0)}
    named = {700: "ses_a", 701: "ses_a", 702: "ses_a", 703: "ses_a", 704: "ses_b",
             705: "ses_b", 706: "ses_a"}
    assert memfloor.tool_calls(table, {"ses_a": "a", "ses_b": "b"}, named, {700, 701}) == {
        "b": [704, 705]}


def test_a_session_an_opencode_process_names_has_no_calls():
    """A call of run a ran another OpenCode version's TUI under tmux (810, 811), which
    replaced the service with its own (812) and took over the pty daemon (800), left
    under init naming no session. The new service names a's session and hands it down
    to what it starts for any session: the operator's command through the API (820,
    with 821) and a's own call (822). b's call (830, with 831) is b's."""
    table = {1: (0, 1, 0), 800: (1, 800, 0), 810: (1, 810, 0), 811: (810, 811, 0),
             812: (811, 811, 0), 820: (800, 820, 0), 821: (820, 820, 0),
             822: (800, 822, 0), 830: (800, 830, 0), 831: (830, 830, 0)}
    named = {810: "ses_a", 811: "ses_a", 812: "ses_a", 820: "ses_a", 821: "ses_a",
             822: "ses_a", 830: "ses_b"}
    assert memfloor.tool_calls(table, {"ses_a": "a", "ses_b": "b"}, named,
                               {800, 811, 812}) == {"b": [830, 831]}


def test_an_ancestor_whose_environment_is_hidden_is_passed_over():
    """On macOS OpenCode runs each call under /bin/zsh (510), whose environment is
    withheld."""
    table = {**_SERVICE, 510: (501, 510, 0), 511: (510, 510, 0), 512: (511, 510, 0)}
    named = {511: "ses_a", 512: "ses_a"}
    assert memfloor.tool_calls(table, {"ses_a": "a"}, named, _OPENCODE) == {
        "a": [511, 512]}


def test_a_cycle_or_pid_0_as_its_own_parent_ends_the_walk_up():
    """macOS ``ps`` lists pid 0 with ppid 0."""
    table = {0: (0, 0, 0), 1: (0, 1, 0), 20: (1, 20, 0), 30: (31, 30, 0),
             31: (30, 30, 0), 40: (41, 40, 0), 41: (40, 40, 0)}
    named = {20: "ses_a", 30: "ses_a", 40: "ses_b"}
    assert memfloor.tool_calls(table, {"ses_a": "a", "ses_b": "b"}, named, {41}) == {
        "b": [40]}
