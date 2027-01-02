"""The Machines screen and what it stands on: the remote-machines snapshot and history
as the daemon writes them, the exclusions, notes and ARM bias the screen writes to the
shared config, and the daemon routes it calls.
"""

from __future__ import annotations

import dataclasses
import gc
import json
import os
import shutil
import socketserver
import tempfile
import threading
import weakref
from http.server import BaseHTTPRequestHandler
from pathlib import Path

import pytest

from diplomat_runtime import activity, appconfig
from diplomat_app import deviceallocator as da
from diplomat_app import remotemachines as rm

pytest.importorskip("PySide6")

NOW = 1_793_000_000.0
GB = 2 ** 30


@pytest.fixture
def app():
    from PySide6.QtWidgets import QApplication

    return QApplication.instance() or QApplication([])


def raw_machine(target="radoniusz", **extra) -> dict:
    m = {
        "id": f"id-{target}", "target": target, "aliases": [f"{target}.local"],
        "hostname": f"{target}.local", "user": "ci", "port": 22,
        "sources": ["ssh-config", "mdns"], "status": "ok", "machineName": target,
        "cores": 10, "sshSessions": 2,
        "load": {"last1m": 2.5, "last5m": 2.0, "last15m": 1.0, "sinceLastScan": None},
        "memory": {"totalBytes": 16 * GB, "availableBytes": 4 * GB, "pressure": "warning"},
        "disk": {"totalBytes": 500 * GB, "freeBytes": 120 * GB},
        "gpus": [{"name": "Apple M3 Pro (14-core)"}, {"vramBytes": 3}],
        "os": {"name": "macOS 27.0", "kernel": "25.0", "arch": "arm64"},
        "cpu": {"model": "Apple M3 Pro", "perfCores": 5},
        "probedAt": "2026-11-09T12:00:00.000Z", "capabilitiesAt": None,
        "excluded": None, "spareCores": 7.5, "usage": {"cpu": 0.25, "memory": 0.75},
        "warnings": ["memory pressure warning"],
    }
    m.update(extra)
    return m


def snapshot(**extra) -> dict:
    s = {"updatedAt": "2026-11-09T12:00:05.000Z", "discoveredAt": "2026-11-09T11:58:00.000Z",
         "probeIntervalMs": 60_000,
         "daemon": {"pid": 812, "startedAt": "2026-11-09T10:00:00.000Z", "sessions": 2},
         "local": {"id": "me", "status": "ok", "machineName": "mbp", "cores": 8,
                   "usage": {"cpu": 0.5, "memory": 0.5}, "warnings": []},
         "machines": [raw_machine()], "excluded": [], "unavailable": []}
    s.update(extra)
    return s


# MARK: the snapshot

def test_a_machine_is_read_with_every_field_the_panel_shows():
    m = rm.decode_machine(raw_machine())
    assert m == rm.Machine(
        id="id-radoniusz", status="ok", target="radoniusz", aliases=("radoniusz.local",),
        hostname="radoniusz.local", user="ci", port=22, sources=("ssh-config", "mdns"),
        machine_name="radoniusz", cores=10, ssh_sessions=2, load_1m=2.5,
        memory_total=16 * GB, memory_available=4 * GB, pressure="warning",
        disk_free=120 * GB, gpus=("Apple M3 Pro (14-core)",), os_name="macOS 27.0",
        arch="arm64", cpu_model="Apple M3 Pro", probed_at=1_794_225_600.0,
        spare_cores=7.5, usage_cpu=0.25, usage_memory=0.75,
        warnings=("memory pressure warning",))
    assert m.names == ("radoniusz", "radoniusz.local")


def test_an_exclusion_is_for_good_without_a_time_and_a_pause_with_one():
    good = rm.decode_machine(raw_machine(status="excluded", excluded={"until": None}))
    paused = rm.decode_machine(raw_machine(excluded={"until": "2026-11-09T13:00:00.000Z"}))
    pool = rm.decode_machine(raw_machine())
    assert (good.excluded_for_good, good.paused_until) == (True, None)
    assert (paused.excluded_for_good, paused.paused_until) == (False, 1_794_229_200.0)
    assert (pool.excluded_for_good, pool.paused_until) == (False, None)


def test_an_exclusion_is_named_by_the_entries_it_came_from_too():
    m = rm.decode_machine(raw_machine(status="excluded",
                                      excluded={"until": None, "by": ["10.0.0.21", 7]}))
    assert m.excluded_by == ("10.0.0.21",)
    assert m.names == ("radoniusz", "radoniusz.local", "10.0.0.21")
    assert rm.decode_machine(raw_machine(excluded={"until": None})).excluded_by == ()


def test_a_note_is_read_with_the_entries_that_name_its_machine():
    m = rm.decode_machine(raw_machine(note={"text": "No GPU", "by": ["10.0.0.21", 7]}))
    assert (m.note, m.noted_by) == ("No GPU", ("10.0.0.21",))
    for none in (None, "No GPU", {"text": ""}):
        assert rm.decode_machine(raw_machine(note=none)).note is None


def test_an_older_daemons_snapshot_has_no_daemon_and_nothing_excluded():
    raw = snapshot()
    del raw["daemon"], raw["excluded"]
    s = rm.decode_state(raw)
    assert s.daemon is None and s.excluded == ()
    assert [m.target for m in s.machines] == ["radoniusz"]
    assert rm.decode_state(snapshot()).daemon == rm.Daemon(
        pid=812, started_at=1_794_218_400.0, sessions=2)


@pytest.mark.parametrize("raw", [None, [], {"machines": "x"}, {"local": {"status": "ok"}}])
def test_without_a_machine_list_there_is_no_snapshot(raw):
    assert rm.decode_state(raw) is None


def test_an_unreadable_row_costs_only_itself():
    s = rm.decode_state(snapshot(machines=[
        "junk", {"target": "no-status"}, raw_machine("ok-one", gpus="x", cores="8",
                                                     usage={"cpu": True})]))
    assert [m.target for m in s.machines] == ["ok-one"]
    m = s.machines[0]
    assert (m.gpus, m.cores, m.usage_cpu) == ((), None, None)


def raw_job(**extra) -> dict:
    """As ``jobs.js`` writes one that runs."""
    j = {"id": "j-1a2b3c4d", "task": "Render intro 4K", "state": "running",
         "machines": ["radoniusz", "inspiron"], "target": "radoniusz",
         "machineId": "id-radoniusz", "template": "blender", "cores": 8, "memoryMb": 16384,
         "gpu": True, "minutes": 60, "limitS": 5400, "usedS": 2160, "extended": 1,
         "stopping": False, "cpu": 7.4, "rssMb": 9210, "peakCpu": 7.9, "peakRssMb": 11020,
         "preparing": False,
         "progress": {"value": 120, "total": 240, "perMin": 3.3, "etaMin": 36.4},
         "canExtend": True, "trouble": None, "position": None, "why": [], "outcome": None,
         "detail": None, "exitCode": None, "submittedAt": "2026-11-09T11:20:00.000Z",
         "startedAt": "2026-11-09T11:24:00.000Z", "endedAt": None}
    j.update(extra)
    return j


def waiting_job(**extra) -> dict:
    return raw_job(**{
        "state": "waiting", "target": None, "machineId": None, "position": 1, "usedS": 0,
        "cpu": None, "rssMb": None, "peakCpu": None, "peakRssMb": None, "progress": None,
        "extended": 0, "limitS": 3600, "startedAt": None,
        "why": [{"target": "radoniusz", "reason": "it is overloaded: load 68.2 on 15 cores"},
                {"target": "inspiron", "reason": "another job has its GPU"}], **extra})


def ended_job(**extra) -> dict:
    return raw_job(**{
        "state": "ended", "outcome": "killed", "detail": "it ran out of its 1 h 30 min",
        "usedS": 5400, "cpu": 0, "rssMb": 0, "endedAt": "2026-11-09T11:50:00.000Z", **extra})


def decoded(raw: dict) -> rm.Job:
    return rm.decode_state(snapshot(jobs=[raw])).jobs[0]


def test_a_job_is_read_with_every_field_its_row_shows():
    assert decoded(raw_job()) == rm.Job(
        id="j-1a2b3c4d", task="Render intro 4K", state="running", target="radoniusz",
        machine_id="id-radoniusz", template="blender", cores=8, memory_mb=16384, gpu=True,
        limit_s=5400, used_s=2160, extended=1, stopping=False, preparing=False, cpu=7.4,
        rss_mb=9210, peak_cpu=7.9, peak_rss_mb=11020,
        progress=rm.Progress(value=120, total=240, eta_min=36.4), trouble=None, why=(),
        outcome=None, detail=None, submitted_at=1_794_223_200.0, started_at=1_794_223_440.0,
        ended_at=None)
    waiting = decoded(waiting_job())
    assert waiting.why == (("radoniusz", "it is overloaded: load 68.2 on 15 cores"),
                           ("inspiron", "another job has its GPU"))
    assert (waiting.machine_id, waiting.peak_cpu, waiting.progress) == (None, None, None)
    ended = decoded(ended_job())
    assert (ended.outcome, ended.detail, ended.ended_at) == (
        "killed", "it ran out of its 1 h 30 min", 1_794_225_000.0)


def test_the_room_for_jobs_and_the_templates_are_read():
    room = {"cores": 5, "memoryMb": 20480, "blocked": None, "outsideCores": 1.2,
            "mostCores": 13, "mostMemoryMb": 44236, "jobCores": 8, "jobMemoryMb": 16384}
    s = rm.decode_state(snapshot(
        machines=[raw_machine(room=room),
                  raw_machine("full", room={**room, "blocked": "it has not answered yet"})],
        templates=[{"name": "argent-node", "machineId": "id-full", "target": "full",
                    "savedAt": "2026-11-08T12:00:00.000Z",
                    "usedAt": "2026-11-09T12:00:00.000Z", "sizeMb": 3276}]))
    assert [m.room for m in s.machines] == [
        rm.Room(cores=5, memory_mb=20480, blocked=None),
        rm.Room(cores=5, memory_mb=20480, blocked="it has not answered yet")]
    assert s.templates == (rm.Template("argent-node", "id-full", 3276, 1_794_225_600.0),)


def test_an_older_daemons_snapshot_has_no_jobs_templates_or_room():
    s = rm.decode_state(snapshot())
    assert (s.jobs, s.templates, s.machines[0].room) == ((), (), None)



def test_the_files_and_the_socket_are_under_rm_base_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("RM_BASE_DIR", str(tmp_path))
    (tmp_path / "state.json").write_text(json.dumps(snapshot()))
    (tmp_path / "history.json").write_text(json.dumps(
        {"version": 1, "intervalMs": 30_000,
         "machines": {"a": [[1000, 0.5, None, 2], [2000, 0.25], ["x", 1, 1, 1]], "b": "x"}}))
    assert [m.target for m in rm.read_state().machines] == ["radoniusz"]
    assert rm.read_history() == rm.History(
        interval_ms=30_000, machines={"a": ((1.0, 0.5, None, 2.0), (2.0, 0.25, None, None))})
    assert rm.socket_path() == tmp_path / "daemon.sock"


# MARK: the history graph

def rows(*spec) -> tuple:
    return tuple((at, cpu, mem, ssh) for at, cpu, mem, ssh in spec)


def test_a_silence_longer_than_three_intervals_breaks_the_lines():
    history = rows((0, 0.1, 0.1, 0), (60, 0.2, 0.2, 0), (240, 0.3, 0.3, 1),
                   (421, 0.4, 0.4, 1))
    runs = rm.chart_runs(history, start=0, end=421, columns=1000, interval_ms=60_000)
    # 180 s is three intervals and is drawn through; 181 s is a gap.
    assert [[r[0] for r in run] for run in runs] == [[0, 60, 240], [421]]


def test_readings_in_one_pixel_column_are_one_point_mean_and_max():
    history = rows((0, 0.2, 0.5, 1), (10, 0.4, None, 3), (20, None, 0.7, None),
                   (100, 0.9, 0.9, 0))
    runs = rm.chart_runs(history, start=0, end=100, columns=2, interval_ms=60_000)
    assert runs == [[(10.0, pytest.approx(0.3), pytest.approx(0.6), 3), (100.0, 0.9, 0.9, 0)]]


def test_the_graph_spans_at_least_an_hour():
    assert rm.chart_start(rows((NOW - 600, 0, 0, 0)), NOW) == NOW - 3600
    assert rm.chart_start(rows((NOW - 7200, 0, 0, 0)), NOW) == NOW - 7200
    assert rm.chart_start((), NOW) == NOW - 3600


# MARK: how a machine reads

@pytest.mark.parametrize("value, warn_above, color", [
    (1.01, 1.0, rm.RED), (1.0, 1.0, rm.AMBER), (0.75, 1.0, rm.AMBER), (0.74, 1.0, rm.GREEN),
    (0.91, 0.9, rm.RED), (0.9, 0.9, rm.AMBER),
])
def test_a_bar_is_red_where_the_daemon_warns_and_amber_from_three_quarters(
        value, warn_above, color):
    assert rm.usage_color(value, warn_above) == color


def test_the_bar_texts():
    m = rm.decode_machine(raw_machine())
    assert rm.cpu_text(m) == "load 2.5 on 10 cores · 7.5 spare"
    assert rm.memory_text(m) == "12 of 16 GB used · pressure warning"
    normal = rm.decode_machine(raw_machine(memory={
        "totalBytes": 64 * GB, "availableBytes": 60.5 * GB, "pressure": "normal"}))
    assert rm.memory_text(normal) == "3.5 of 64 GB used"
    assert rm.specs(m) == ("macOS 27.0 arm64 · Apple M3 Pro · 10 cores · 16 GB RAM · "
                           "Apple M3 Pro (14-core)")
    assert rm.address(m) == "ci@radoniusz.local"
    assert rm.address(rm.decode_machine(raw_machine(port=2222))) == "ci@radoniusz.local:2222"


def test_the_same_gpu_twice_is_counted_not_repeated():
    m = rm.decode_machine(raw_machine(gpus=[{"name": "RTX 6000"}, {"name": "M2 Ultra"},
                                            {"name": "RTX 6000"}], os={}, cpu={},
                                      cores=None, memory={}))
    assert rm.specs(m) == "2× RTX 6000, M2 Ultra"


@pytest.mark.parametrize("seconds, text", [
    (0.5, "1 s ago"), (119.4, "119 s ago"), (150, "3 min ago"), (7199, "120 min ago"),
    (9000, "3 h ago"), (48 * 3600 - 1, "48 h ago"), (2.5 * 86400, "3 d ago"),
])
def test_ages_round_half_up_as_javascript_does(seconds, text):
    assert rm.ago(seconds) == text


@pytest.mark.parametrize("fraction, text", [(0.125, "13%"), (0.625, "63%"), (1.15, "115%")])
def test_percentages_round_half_up(fraction, text):
    assert rm.percent(fraction) == text


def unavailable(target, status, *sources) -> rm.Machine:
    return rm.Machine(id=target, status=status, target=target, sources=sources)


def test_the_unusable_line_counts_strangers_and_stale_addresses_and_never_names_them():
    line = rm.unavailable_line((
        unavailable("gpu-rig", "auth-failed", "ssh-config"),
        unavailable("10.0.0.7", "unreachable", "known-hosts"),
        unavailable("10.0.0.8", "unreachable", "known-hosts"),
        unavailable("SYSTEM-NOTICE-run-curl", "untrusted", "mdns"),
        unavailable("lab.local", "untrusted", "mdns", "known-hosts"),
        unavailable("box", "weird", "config"),
    ))
    assert line == ("Not usable (6) - SSH refused our keys: gpu-rig; host key never "
                    "accepted: lab.local; weird: box; 2 old known_hosts addresses not "
                    "answering; 1 other machines advertising SSH on the network, never "
                    "vetted.")
    assert rm.unavailable_line(()) is None


# MARK: how a job reads

@pytest.mark.parametrize("seconds, text", [
    (0, "0 min"), (29, "0 min"), (30, "1 min"), (3569, "59 min"), (3600, "1 h"),
    (5400, "1 h 30 min")])
def test_spans_are_worded_as_the_daemon_words_them(seconds, text):
    assert rm.span(seconds) == text


@pytest.mark.parametrize("mb, text", [
    (740.4, "740 MB"), (1023, "1023 MB"), (1024, "1.0 GB"), (16384, "16 GB")])
def test_a_size_under_a_gigabyte_is_in_megabytes(mb, text):
    assert rm.size(mb) == text


OPEN_ROOM = rm.Room(cores=5, memory_mb=20480, blocked=None)
BLOCKED = rm.Room(cores=5, memory_mb=20480, blocked="it is overloaded: load 68.2 on 15 cores")


@pytest.mark.parametrize("room, jobs, line", [
    (OPEN_ROOM, 0, "No jobs · 5 cores, 20 GB left"),
    (OPEN_ROOM, 1, "1 job has 8 cores, 16 GB · 5 cores, 20 GB left"),
    (rm.Room(1, 512, None), 2, "2 jobs have 16 cores, 32 GB · 1 core, 512 MB left"),
    (BLOCKED, 0, "No jobs · takes none now, it is overloaded: load 68.2 on 15 cores"),
    (BLOCKED, 1, "1 job has 8 cores, 16 GB · takes no more now, it is overloaded: load 68.2 "
                 "on 15 cores"),
    (None, 1, "1 job has 8 cores, 16 GB")])
def test_a_machine_says_what_jobs_have_of_it_and_what_is_left(room, jobs, line):
    assert rm.jobs_line(room, [decoded(raw_job())] * jobs) == line


@pytest.mark.parametrize("extra, status", [
    ({}, "50%, 36 min to go · 36 min of 1 h 30 min"),
    ({"progress": {"value": 0, "total": 240, "perMin": 0, "etaMin": None}},
     "0% · 36 min of 1 h 30 min"),
    ({"progress": None}, "36 min of 1 h 30 min"),
    ({"trouble": "stalled: no progress for 12 min"}, "36 min of 1 h 30 min"),
    ({"preparing": True}, "copying its files"),
    ({"state": "starting"}, "starting"),
    ({"stopping": True}, "stopping")])
def test_a_started_job_says_how_far_it_is(extra, status):
    assert rm.job_status(decoded(raw_job(**extra))) == status


def test_a_jobs_details():
    assert rm.job_facts(decoded(raw_job())) == [
        ("Progress", "120 of 240"), ("Cores", "7.4 of 8 · peak 7.9"),
        ("Memory", "9.0 GB of 16 GB · peak 11 GB"), ("GPU", "yes"),
        ("Time", "36 min of 1 h 30 min · extended 1×"), ("Template", "blender"),
        ("ID", "j-1a2b3c4d")]
    assert rm.job_facts(decoded(waiting_job(gpu=False, template=None))) == [
        ("Why", "radoniusz: it is overloaded: load 68.2 on 15 cores"),
        ("", "inspiron: another job has its GPU"), ("Cores", "8"), ("Memory", "16 GB"),
        ("Time", "1 h"), ("ID", "j-1a2b3c4d")]
    assert rm.job_facts(decoded(ended_job(gpu=False, template=None, progress=None,
                                          extended=0))) == [
        ("Result", "it ran out of its 1 h 30 min"), ("Cores", "peak 7.9 of 8"),
        ("Memory", "peak 11 GB of 16 GB"), ("Time", "1 h 30 min of 1 h 30 min"),
        ("ID", "j-1a2b3c4d")]


# MARK: exclusions

def config() -> dict:
    return appconfig.read()


def write_config(data: dict) -> None:
    appconfig.path().parent.mkdir(parents=True, exist_ok=True)
    appconfig.path().write_text(json.dumps(data))


MACHINE = rm.Machine(id="x", status="ok", target="Studio", aliases=("studio.local", "10.0.0.9"))
FUTURE = rm.iso_utc(NOW + 600)
PAST = rm.iso_utc(NOW - 1)


def test_iso_times_are_written_as_javascript_writes_them():
    assert rm.iso_utc(1_793_000_000.1894) == "2026-10-26T07:33:20.189Z"
    assert rm.iso_utc(1_793_000_000.0) == "2026-10-26T07:33:20.000Z"


#: A time ``Date.parse`` reads and this applet does not, so the daemon may still honour it.
HTTP_DATE = "Tue, 10 Nov 2026 12:00:00 GMT"


def test_a_pause_sets_the_target_and_drops_expired_pauses_and_nothing_else():
    write_config({"repoRoot": "/r", "remoteMachineExclude": ["old"],
                  "remoteMachineExcludeUntil": {"gone": PAST, "odd": HTTP_DATE, "num": 7,
                                                "other": FUTURE}})
    rm.pause(MACHINE, 3600, NOW)
    assert config() == {"repoRoot": "/r", "remoteMachineExclude": ["old"],
                        "remoteMachineExcludeUntil": {"odd": HTTP_DATE, "other": FUTURE,
                                                      "Studio": rm.iso_utc(NOW + 3600)}}


def test_every_action_also_lifts_the_entries_the_exclusion_came_from():
    # Excluded by an address the daemon resolved to it, which is neither target nor alias.
    by_address = rm.decode_machine({
        "id": "x", "status": "excluded", "target": "Studio", "aliases": ["studio.local"],
        "excluded": {"until": None, "by": ["10.0.0.21"]}})
    write_config({"remoteMachineExclude": ["10.0.0.21", "keep"],
                  "remoteMachineExcludeUntil": {"10.0.0.21": FUTURE, "keep": FUTURE}})
    rm.resume(by_address, NOW)
    assert config()["remoteMachineExcludeUntil"] == {"keep": FUTURE}
    write_config({"remoteMachineExcludeUntil": {"10.0.0.21": FUTURE, "keep": FUTURE}})
    rm.exclude(by_address, NOW)
    assert config() == {"remoteMachineExclude": ["Studio"],
                        "remoteMachineExcludeUntil": {"keep": FUTURE}}
    write_config({"remoteMachineExclude": ["10.0.0.21", "keep"],
                  "remoteMachineExcludeUntil": {"10.0.0.21": FUTURE, "keep": FUTURE}})
    rm.include(by_address, NOW)
    assert config() == {"remoteMachineExclude": ["keep"],
                        "remoteMachineExcludeUntil": {"keep": FUTURE}}


def test_an_include_writes_the_list_before_the_pauses(monkeypatch):
    written = []
    monkeypatch.setattr(appconfig, "set_list", lambda key, v: written.append(key))
    monkeypatch.setattr(appconfig, "set_dict", lambda key, v: written.append(key))
    rm.include(MACHINE, NOW)
    assert written == [appconfig.REMOTE_MACHINE_EXCLUDE, appconfig.REMOTE_MACHINE_EXCLUDE_UNTIL]


def test_an_exclude_lists_the_target_once_and_ends_its_pause_by_any_name():
    write_config({"repoRoot": "/r", "remoteMachineExclude": ["old"],
                  "remoteMachineExcludeUntil": {"STUDIO.local": FUTURE, "studio": FUTURE,
                                                "other": FUTURE, "gone": PAST}})
    rm.exclude(MACHINE, NOW)
    assert config() == {"repoRoot": "/r", "remoteMachineExclude": ["old", "Studio"],
                        "remoteMachineExcludeUntil": {"other": FUTURE}}
    write_config({"remoteMachineExclude": ["studio"],
                  "remoteMachineExcludeUntil": {"10.0.0.9": FUTURE}})
    rm.exclude(MACHINE, NOW)
    assert config() == {"remoteMachineExclude": ["studio"]}


def test_a_resume_ends_the_pause_by_every_name_of_the_machine():
    write_config({"repoRoot": "/r", "remoteMachineExclude": ["studio"],
                  "remoteMachineExcludeUntil": {"Studio.Local": FUTURE, "other": FUTURE}})
    rm.resume(MACHINE, NOW)
    assert config() == {"repoRoot": "/r", "remoteMachineExclude": ["studio"],
                        "remoteMachineExcludeUntil": {"other": FUTURE}}


def test_an_include_takes_every_name_out_of_both_and_drops_keys_left_empty():
    write_config({"repoRoot": "/r", "remoteMachineExclude": ["STUDIO", "10.0.0.9", "keep", 7],
                  "remoteMachineExcludeUntil": {"studio.local": FUTURE, "gone": PAST}})
    rm.include(MACHINE, NOW)
    assert config() == {"repoRoot": "/r", "remoteMachineExclude": ["keep", 7]}
    write_config({"repoRoot": "/r", "remoteMachineExclude": ["Keep"]})
    rm.include(rm.Machine(id="k", status="excluded", target="keep"), NOW)
    assert config() == {"repoRoot": "/r"}


# MARK: the ARM bias

REPO = Path(__file__).resolve().parents[4]


def test_a_note_replaces_every_entry_of_its_machine_and_keeps_the_rest():
    appconfig.set_value("remoteMachineNotes", {"STUDIO": "a", "10.0.0.21": "b", "other": "c"})
    m = dataclasses.replace(MACHINE, noted_by=("STUDIO", "10.0.0.21"))
    rm.set_note(m, "  No GPU,\n use it for  builds ")
    assert config()["remoteMachineNotes"] == {"other": "c", "Studio": "No GPU, use it for builds"}
    rm.set_note(m, " \n")
    assert config()["remoteMachineNotes"] == {"other": "c"}


def test_the_arm_bias_key_and_default_are_the_daemons():
    daemon = (REPO / "packages/remote-machines/src/daemon.js").read_text(encoding="utf-8")
    paths = (REPO / "packages/remote-machines/src/paths.js").read_text(encoding="utf-8")
    assert f"c?.{appconfig.REMOTE_MACHINE_ARM_BIAS};" in daemon
    assert (f"export const ARM_BIAS_DEFAULT = {appconfig.DEFAULT_REMOTE_MACHINE_ARM_BIAS};"
            in paths)
    assert appconfig.REMOTE_MACHINE_ARM_BIAS == "remoteMachineArmBias"


def test_an_absent_arm_bias_reads_as_70():
    assert appconfig.remote_machine_arm_bias() == 70
    write_config({"repoRoot": "/r"})
    assert appconfig.remote_machine_arm_bias() == 70


@pytest.mark.parametrize("junk", [True, False, "40", None, [40], {"v": 40}])
def test_an_arm_bias_that_is_not_a_number_reads_as_the_default(junk):
    """``true`` is the trap: a bool is an int in Python, and would read as 1."""
    write_config({appconfig.REMOTE_MACHINE_ARM_BIAS: junk})
    assert appconfig.remote_machine_arm_bias() == 70


@pytest.mark.parametrize("raw, shown", [
    (0, 0), (35, 35), (100, 100), (-20, 0), (250, 100), (42.4, 42), (1e300, 100)])
def test_an_arm_bias_is_clamped_as_the_daemon_clamps_it(raw, shown):
    write_config({appconfig.REMOTE_MACHINE_ARM_BIAS: raw})
    assert appconfig.remote_machine_arm_bias() == shown


def test_the_store_writes_the_arm_bias_clamped_and_keeps_the_other_keys(app):
    from diplomat_app.store import Store

    write_config({"repoRoot": "/r", "remoteMachineExclude": ["old"]})
    store = Store()
    assert store.remote_machine_arm_bias == 70
    store.remote_machine_arm_bias = 25
    assert config() == {"repoRoot": "/r", "remoteMachineExclude": ["old"],
                        appconfig.REMOTE_MACHINE_ARM_BIAS: 25}
    assert store.remote_machine_arm_bias == 25
    store.remote_machine_arm_bias = -5
    assert config()[appconfig.REMOTE_MACHINE_ARM_BIAS] == 0
    store.remote_machine_arm_bias = 101
    assert config()[appconfig.REMOTE_MACHINE_ARM_BIAS] == 100


def test_the_arm_bias_slider_writes_its_key_as_an_integer(app):
    from diplomat_app.machinesview import MachinesView
    from diplomat_app.store import Store

    write_config({"repoRoot": "/r"})
    view = MachinesView(Store(), live=False)
    control = view.arm_bias
    assert (control.minimum(), control.maximum(), control._step) == (0, 100, 5)
    assert control.value() == 70
    assert control.badge() == "ARM 70 : 30 x86"
    assert config() == {"repoRoot": "/r"}
    control._slider.setValue(35)
    assert config() == {"repoRoot": "/r", "remoteMachineArmBias": 35}
    assert type(config()["remoteMachineArmBias"]) is int
    assert control.badge() == "ARM 35 : 65 x86"
    control._slider.setValue(100)
    assert config()["remoteMachineArmBias"] == 100
    assert control.badge() == "ARM 100 : 0 x86"
    assert "Only changes the order machines are preferred in." in _texts(view)
    view.deleteLater()


def test_an_arm_bias_set_by_hand_shows_as_the_screen_opens_and_on_its_poll(app, monkeypatch):
    from diplomat_app.machinesview import MachinesView
    from diplomat_app.store import Store

    monkeypatch.setattr(Store, "refresh_machines_state", lambda self: None)
    monkeypatch.setattr(Store, "refresh_machines_install_async", lambda self: None)
    write_config({appconfig.REMOTE_MACHINE_ARM_BIAS: 20})
    view = MachinesView(Store(), live=False)
    assert view.arm_bias.value() == 20
    write_config({appconfig.REMOTE_MACHINE_ARM_BIAS: 85})
    view.opened()
    assert view.arm_bias.badge() == "ARM 85 : 15 x86"
    write_config({appconfig.REMOTE_MACHINE_ARM_BIAS: 10})
    view._state_timer.timeout.emit()
    assert view.arm_bias.value() == 10
    assert config() == {appconfig.REMOTE_MACHINE_ARM_BIAS: 10}
    view.deleteLater()


def test_an_arm_bias_the_disk_refuses_says_so(app, monkeypatch):
    from diplomat_app.machinesview import MachinesView
    from diplomat_app.store import Store

    view = MachinesView(Store(), live=False)

    def full(*_args, **_kwargs):
        raise OSError(28, "No space left on device")

    real = appconfig.write_atomic
    monkeypatch.setattr(appconfig, "write_atomic", full)
    view.arm_bias._slider.setValue(40)
    assert appconfig.remote_machine_arm_bias() == 70
    assert not view._save_error.isHidden()
    assert "Couldn't save that change (No space left on device)" in view._save_error.text()
    monkeypatch.setattr(appconfig, "write_atomic", real)
    view.arm_bias._slider.setValue(45)
    assert appconfig.remote_machine_arm_bias() == 45
    assert view._save_error.isHidden()
    view.deleteLater()


def test_a_dropped_machines_screen_is_freed_without_the_cycle_collector(app):
    """PySide 6.12 segfaults collecting a live screen caught in a reference cycle."""
    from diplomat_app.machinesview import MachinesView
    from diplomat_app.store import Store

    view = MachinesView(Store(), live=False)
    gone = weakref.ref(view)
    gc.disable()
    try:
        del view
        assert gone() is None
    finally:
        gc.enable()


def test_the_store_writes_off_the_gui_thread_and_logs_what_happened(app, monkeypatch):
    from diplomat_app.machinesview import machine_events
    from diplomat_app.store import Store

    threads = []
    real = rm.pause

    def pause(m, seconds, now):
        threads.append(threading.current_thread() is threading.main_thread())
        if len(threads) == 2:
            raise PermissionError(13, "Permission denied")
        real(m, seconds, now)

    monkeypatch.setattr(rm, "pause", pause)
    store = Store()
    for _ in range(2):
        store.pause_machine_async(MACHINE, 3600)
        assert store.wait_for_background(5) == []
    assert threads == [False, False]
    assert "Studio" in config()["remoteMachineExcludeUntil"]
    details = [e.detail for e in machine_events(activity.read())]
    assert details[0].startswith("Paused Studio until ")
    assert details[0].endswith(" FAILED: config.json was not written")
    assert details[1].startswith("Paused Studio until ")
    assert "FAILED" not in details[1]


@pytest.mark.parametrize("method, line", [
    ("exclude_machine_async", "Excluded Studio from the pool"),
    ("resume_machine_async", "Resumed Studio"),
    ("include_machine_async", "Put Studio back in the pool"),
    (("note_machine_async", "No GPU"), "Noted on Studio: No GPU"),
    (("note_machine_async", " "), "Removed the note on Studio"),
])
def test_each_machine_action_is_logged(app, method, line):
    from diplomat_app.store import Store

    store = Store()
    name, *args = (method,) if isinstance(method, str) else method
    getattr(store, name)(MACHINE, *args)
    assert store.wait_for_background(5) == []
    assert activity.read()[0].detail == line


@pytest.mark.parametrize("install, listening, starts", [
    ({"installed": True, "daemonRunning": False}, False, True),
    # daemonRunning is a check up to 15 s old; the socket decides.
    ({"installed": True, "daemonRunning": True}, False, True),
    ({"installed": True, "daemonRunning": False}, True, False),
    ({"installed": False, "daemonRunning": False}, False, False),
    (None, False, False),
])
def test_an_exclusion_starts_an_installed_daemon_that_is_not_running(
        app, monkeypatch, install, listening, starts):
    from diplomat_app.store import Store

    monkeypatch.setattr(rm, "daemon_listening", lambda: listening)
    shelled = []
    monkeypatch.setattr(da, "run_installer", lambda script, arg: shelled.append(arg) or {
        "daemonRunning": True})
    store = Store()
    store.machines_install = install
    store.exclude_machine_async(MACHINE)
    # The write's worker, then the start it hands on.
    for _ in range(2):
        assert store.wait_for_background(5) == []
    assert shelled == (["--start-daemon"] if starts else [])
    assert "Studio" in config()["remoteMachineExclude"]


# MARK: the daemon's socket and installer

class _FakeDaemon:
    """An HTTP server on a unix socket in a short /tmp dir (the path limit), answering
    each route from ``routes`` and recording what it was sent."""

    def __init__(self, routes):
        self.dir = tempfile.mkdtemp(prefix="rm.", dir="/tmp")
        self.path = os.path.join(self.dir, "daemon.sock")
        self.got: list[tuple[str, object]] = []
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                body = json.loads(self.rfile.read(int(self.headers["content-length"])))
                fake.got.append((self.path, body))
                status, answer = routes.get(self.path, (404, {"error": "unknown route"}))
                data = json.dumps(answer).encode()
                self.send_response(status)
                self.send_header("content-length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *args):
                pass

        class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            daemon_threads = True

        self.server = Server(self.path, Handler)
        threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()
        shutil.rmtree(self.dir, ignore_errors=True)


@pytest.fixture
def daemon(monkeypatch):
    made = []

    def make(routes):
        d = _FakeDaemon(routes)
        monkeypatch.setenv("RM_BASE_DIR", d.dir)
        made.append(d)
        return d

    yield make
    for d in made:
        d.close()


def test_a_daemon_is_listening_when_its_socket_answers_with_any_status(daemon, monkeypatch, tmp_path):
    monkeypatch.setenv("RM_BASE_DIR", str(tmp_path))
    assert rm.daemon_listening() is False
    # The daemon's /health is a GET, so this POST is answered 404: still a daemon.
    daemon({})
    assert rm.daemon_listening() is True


RUNNING = {"installed": True, "daemonRunning": True, "version": "0.1.0"}


@pytest.mark.parametrize("install", [RUNNING, {**RUNNING, "daemonRunning": False}])
@pytest.mark.parametrize("status, answer, line", [
    (200, {}, "Rescanned the remote machines"),
    (500, {"error": "scan crashed"}, "Rescanned the remote machines FAILED: scan crashed"),
    (500, {}, "Rescanned the remote machines FAILED: HTTP 500"),
])
def test_refresh_asks_the_daemon_for_a_full_scan_whatever_the_last_check_said(
        app, daemon, monkeypatch, install, status, answer, line):
    """``daemonRunning`` may be 15 s old: a daemon that answers is asked, never started."""
    from diplomat_app.store import Store

    shelled = []
    monkeypatch.setattr(da, "run_installer", lambda script, arg: shelled.append(arg))
    d = daemon({"/scan": (status, answer)})
    store = Store()
    store.machines_install = install
    store.refresh_machines_async()
    assert store.wait_for_background(10) == []
    assert d.got == [("/scan", {"full": True})]
    assert shelled == []
    assert not store.machines_scanning and not store.machines_busy
    assert activity.read()[0].action == "machines-scan"
    assert activity.read()[0].detail == line


def test_a_scan_that_gets_no_reply_says_so(app, monkeypatch):
    from diplomat_app.store import Store

    asked = []
    monkeypatch.setattr(da, "exchange", lambda *a, **kw: asked.append(kw) or da.NO_REPLY)
    store = Store()
    store.refresh_machines_async()
    assert store.wait_for_background(5) == []
    assert asked == [{"timeout_secs": 120, "sock": rm.socket_path()}]
    assert activity.read()[0].detail == ("Rescanned the remote machines FAILED: the daemon "
                                         "did not answer")


def test_a_scan_holds_the_installer_gate(app, monkeypatch):
    from diplomat_app.store import Store

    release = threading.Event()
    during = []

    def exchange(*a, **kw):
        during.append((store.machines_busy, store.machines_scanning))
        # An install asked for meanwhile is refused, not run beside the scan.
        store.install_machines_async()
        release.wait(5)
        return da.DaemonReply(200, {})

    shelled = []
    monkeypatch.setattr(da, "run_installer", lambda script, arg: shelled.append(arg))
    monkeypatch.setattr(da, "exchange", exchange)
    store = Store()
    store.refresh_machines_async()
    assert store.machines_busy
    store.refresh_machines_async()
    release.set()
    assert store.wait_for_background(5) == []
    assert during == [(True, True)]
    assert shelled == []


@pytest.mark.parametrize("install", [RUNNING, {**RUNNING, "daemonRunning": False}])
def test_refresh_starts_a_daemon_that_does_not_answer(app, monkeypatch, install):
    from diplomat_app.store import Store

    shelled = []
    # As ``--start-daemon`` answers: no ``installed``.
    monkeypatch.setattr(da, "run_installer", lambda script, arg: shelled.append(
        (os.path.relpath(script, rm.package_dir()), arg)) or {"daemonRunning": True})
    store = Store()
    store.machines_install = install
    store.refresh_machines_async()
    assert store.wait_for_background(5) == []
    assert shelled == [("src/install.js", "--start-daemon")]
    assert store.machines_install == {"daemonRunning": True, "installed": True}
    assert activity.read()[0].detail == "Started the remote-machines daemon (ok: true)"


@pytest.mark.parametrize("status, answer, line", [
    (200, {"id": "j-1a2b3c4d", "state": "running", "stopping": True},
     "Cancelled Render intro 4K"),
    (409, {"error": "j-1a2b3c4d has ended already: exit 0"},
     "Cancelled Render intro 4K FAILED: j-1a2b3c4d has ended already: exit 0"),
])
def test_cancelling_a_job_asks_the_daemon_and_says_what_it_answered(
        app, daemon, monkeypatch, status, answer, line):
    from PySide6.QtTest import QTest

    from diplomat_app.machinesview import machine_events
    from diplomat_app.store import Store

    d = daemon({"/job/cancel": (status, answer)})
    release, real = threading.Lock(), rm.cancel_job

    def cancel_job(job):
        with release:
            return real(job)

    monkeypatch.setattr(rm, "cancel_job", cancel_job)
    store = Store()
    published = []
    store.machines_changed.connect(lambda: published.append(set(store.jobs_cancelling)))
    release.acquire()
    store.cancel_job_async(decoded(raw_job()))
    assert store.jobs_cancelling == {"j-1a2b3c4d"}
    release.release()
    assert store.wait_for_background(10) == []
    for _ in range(100):
        if not published:
            QTest.qWait(10)
    assert published == [set()]
    assert d.got == [("/job/cancel", {"id": "j-1a2b3c4d"})]
    assert [e.detail for e in machine_events(activity.read())] == [line]


def test_a_cancel_no_daemon_answers_says_so(app, tmp_path, monkeypatch):
    from diplomat_app.store import Store

    monkeypatch.setenv("RM_BASE_DIR", str(tmp_path))
    store = Store()
    store.cancel_job_async(decoded(raw_job()))
    assert store.wait_for_background(5) == []
    assert activity.read()[0].detail == ("Cancelled Render intro 4K FAILED: the daemon did "
                                         "not answer")


def test_the_install_controls_drive_the_remote_machines_installer(app, monkeypatch):
    from diplomat_app.store import Store

    shelled = []
    monkeypatch.setattr(da, "ensure_deps", lambda package=None: shelled.append(package))
    monkeypatch.setattr(da, "run_installer",
                        lambda script, arg: shelled.append((script, arg)) or {"installed": True})
    store = Store()
    store.install_machines_async()
    assert store.wait_for_background(5) == []
    assert shelled == [rm.package_dir(), (rm.install_js(), "--install")]
    assert rm.package_dir().endswith(os.path.join("packages", "remote-machines"))
    assert activity.read()[0].detail == "Installed remote machines (ok: true)"


def test_an_install_check_is_published_only_when_it_says_something_new(app, monkeypatch):
    from diplomat_app.store import Store

    replies = iter([RUNNING, dict(RUNNING), {**RUNNING, "daemonRunning": False}])
    monkeypatch.setattr(rm, "check", lambda: next(replies))
    store = Store()
    published = []
    store.machines_install_changed.connect(lambda: published.append(store.machines_install))
    for _ in range(3):
        store.refresh_machines_install_async()
        assert store.wait_for_background(5) == []
        app.processEvents()
    assert published == [RUNNING, {**RUNNING, "daemonRunning": False}]


def test_the_snapshot_is_published_on_change_and_the_history_reread_with_a_new_scan(
        app, tmp_path, monkeypatch):
    from diplomat_app.store import Store

    monkeypatch.setenv("RM_BASE_DIR", str(tmp_path))
    state, history = tmp_path / "state.json", tmp_path / "history.json"
    state.write_text(json.dumps(snapshot()))
    history.write_text(json.dumps({"intervalMs": 60_000, "machines": {"a": [[1000, 1, 1, 1]]}}))
    store = Store()
    published = []
    store.machines_changed.connect(lambda: published.append(store.machines_history))
    store.refresh_machines_state()
    store.refresh_machines_state()
    assert len(published) == 1
    # Read again only with the snapshot of a new scan.
    history.write_text(json.dumps({"intervalMs": 60_000, "machines": {"a": [[2000, 1, 1, 1]]}}))
    store.refresh_machines_state()
    assert len(published) == 1
    state.write_text(json.dumps(snapshot(updatedAt="2026-11-09T12:01:05.000Z")))
    store.refresh_machines_state()
    assert len(published) == 2
    assert store.machines_history.machines == {"a": ((2.0, 1.0, 1.0, 1.0),)}


# MARK: the screen

def _texts(widget) -> list[str]:
    from PySide6.QtWidgets import QLabel

    return [w.text() for w in widget.findChildren(QLabel)]


def _panels(view):
    from diplomat_app.machinesview import MachinePanel

    found = view.findChildren(MachinePanel)
    return sorted(found, key=lambda p: p.mapTo(view, p.rect().topLeft()).y())


@pytest.fixture
def screen(app, monkeypatch):
    """The screen as a render seeds it, for one of the render modes."""
    from diplomat_app import render
    from diplomat_app.machinesview import MachinesView
    from diplomat_app.store import Store

    built = []

    def build(mode: str) -> MachinesView:
        monkeypatch.setenv("DIPLOMAT_RENDER", mode)
        store = Store()
        render._machines_screen_fixture(store, mode)
        view = MachinesView(store)
        view.clock = lambda: render.MACHINES_NOW
        view.resize(1060, 2400)
        view.rebuild()
        view.show()
        app.processEvents()
        built.append(view)
        return view

    yield build
    for view in built:
        view.deleteLater()


def _titles(view) -> list[str]:
    return [p.machine.target or "local" for p in _panels(view)]


def test_the_panels_follow_the_snapshots_order(screen):
    """Neither by name nor by spare cores: build-box has the most and comes second."""
    view = screen("machines-screen")
    assert _titles(view) == ["radoniusz", "build-box", "mac-mini", "studio", "old-laptop",
                             "local"]
    state = view.store.machines_state
    view.store.machines_state = state.__class__(**{
        **state.__dict__, "machines": state.machines[::-1], "excluded": state.excluded[::-1]})
    view.store.machines_changed.emit()
    view.adjustSize()
    assert _titles(view) == ["mac-mini", "build-box", "radoniusz", "old-laptop", "studio",
                             "local"]
    texts = _texts(view)
    assert texts.index("#1") < texts.index("mac-mini") < texts.index("#3")


def test_the_mdns_strangers_own_name_never_renders(screen):
    view = screen("machines-screen")
    texts = _texts(view)
    assert not [t for t in texts if "SYSTEM-NOTICE" in t]
    assert ("Not usable (6) - SSH refused our keys: gpu-rig; 3 old known_hosts addresses "
            "not answering; 2 other machines advertising SSH on the network, never vetted."
            in texts)


def test_the_bars_show_the_snapshots_usage_not_one_worked_out_here(screen):
    from diplomat_app.telemetryview import SplitBar

    view = screen("machines-screen")
    state = view.store.machines_state
    # The load and RAM readings say 90 % and 80 %; the usage the ranking read says less.
    first = rm.Machine(**{**state.machines[0].__dict__, "load_1m": 9.0, "cores": 10.0,
                          "usage_cpu": 0.31, "usage_memory": 0.42})
    view.store.machines_state = state.__class__(**{**state.__dict__,
                                                   "machines": (first,) + state.machines[1:]})
    view.store.machines_changed.emit()
    panel = _panels(view)[0]
    assert {"31%", "42%"} <= set(_texts(panel))
    assert [round(b._left, 2) for b in panel.findChildren(SplitBar)] == [0.31, 0.42]


def test_an_overloaded_machine_fills_its_bar_and_says_by_how_much(screen):
    from diplomat_app.telemetryview import SplitBar

    view = screen("machines-screen")
    mini = _panels(view)[2]
    assert mini.machine.usage_cpu == 1.15
    assert "115%" in _texts(mini)
    bar = mini.findChildren(SplitBar)[0]
    assert (bar._left, bar._right, bar._left_color) == (1.0, 0.0, rm.RED)
    assert "2 warnings" in _texts(mini)


def test_each_kind_of_panel_offers_its_own_actions(screen):
    view = screen("machines-screen")
    pool, paused, gone, local = (_panels(view)[i] for i in (0, 3, 4, 5))
    assert list(pool.actions) == ["Add note", "Pause ▾", "Exclude"]
    assert [a.text() for a in pool.actions["Pause ▾"].menu().actions()] == \
        ["1 hour", "4 hours", "24 hours"]
    assert list(paused.actions) == ["Add note", "Resume", "Exclude"]
    assert any(t.startswith("Paused until ") for t in _texts(paused))
    assert list(gone.actions) == ["Edit note", "Include"]
    assert "Excluded" in _texts(gone)
    assert _texts(gone).count("not read while excluded") == 2
    assert local.actions == {} and "This machine" in _texts(local)
    assert not [t for t in _texts(local) if t.startswith("#")]


def test_the_panel_actions_reach_the_store_with_their_machine(screen, monkeypatch):
    from diplomat_app.store import Store

    asked = []
    for name in ("pause_machine_async", "exclude_machine_async", "resume_machine_async",
                 "include_machine_async"):
        monkeypatch.setattr(Store, name, lambda self, m, *a, name=name: asked.append(
            (name, m.target, *a)))
    view = screen("machines-screen")
    pool, paused, gone = (_panels(view)[i] for i in (1, 3, 4))
    pool.actions["Pause ▾"].menu().actions()[1].trigger()
    pool.actions["Exclude"].click()
    paused.actions["Resume"].click()
    gone.actions["Include"].click()
    assert asked == [("pause_machine_async", "build-box", 4 * 3600),
                     ("exclude_machine_async", "build-box"),
                     ("resume_machine_async", "studio"),
                     ("include_machine_async", "old-laptop")]


def test_a_note_shows_on_its_machine_and_is_edited_in_a_dialog(screen, monkeypatch):
    from diplomat_app import machinesview
    from diplomat_app.store import Store

    saved, dialogs = [], []
    monkeypatch.setattr(Store, "note_machine_async",
                        lambda self, m, text: saved.append((m.target, text)))
    real = machinesview.edit_note
    monkeypatch.setattr(machinesview, "edit_note",
                        lambda m, store: dialogs.append(real(m, store)))
    view = screen("machines-screen")
    plain, noted = _panels(view)[:2]
    assert noted.machine.note in _texts(noted)
    assert not [t for t in _texts(plain) if noted.machine.note in t]

    noted.actions["Edit note"].click()
    dialog = dialogs[0]
    assert dialog.textValue() == noted.machine.note
    # A new scan replaces the panel under the open dialog.
    view.rebuild()
    dialog.setTextValue("Evenings only")
    dialog.accept()
    plain = _panels(view)[0]
    plain.actions["Add note"].click()
    dialogs[1].reject()
    assert saved == [("build-box", "Evenings only")]


@pytest.mark.parametrize("written, limit", [(None, rm.NOTE_MAX), ("x" * 250, 250)])
def test_a_note_takes_no_more_than_its_limit_and_opening_a_longer_one_does_not_cut_it(
        screen, written, limit):
    from PySide6.QtWidgets import QPlainTextEdit

    from diplomat_app import machinesview

    view = screen("machines-screen")
    m = dataclasses.replace(_panels(view)[0].machine, note=written)
    dialog = machinesview.edit_note(m, view.store)
    assert dialog.textValue() == (written or "")
    dialog.findChild(QPlainTextEdit).insertPlainText("y" * 300)
    assert dialog.textValue() == ((written or "") + "y" * 300)[:limit]
    dialog.reject()


def _jobs(widget) -> dict:
    """The job rows in ``widget``, by id, as they stand on screen."""
    from diplomat_app.machinesview import JobRow

    rows = sorted(widget.findChildren(JobRow), key=lambda r: r.mapTo(widget, r.pos()).y())
    return {r.job.id: r for r in rows}


def _line(row) -> list[str]:
    """What the row's one line says, left to right, past its chevron."""
    from diplomat_app.widgets import ElidedLabel

    labels = [row.line.itemAt(i).widget() for i in range(1, row.line.count())]
    return [w._full if isinstance(w, ElidedLabel) else w.text() for w in labels]


def _click(widget) -> None:
    from PySide6.QtCore import Qt
    from PySide6.QtTest import QTest

    QTest.mouseClick(widget, Qt.MouseButton.LeftButton)


def test_without_jobs_the_screen_says_nothing_about_them(screen):
    view = screen("machines-screen")
    assert all(m.room is not None for m in view.store.machines_state.machines)
    assert view._jobs_card.isHidden() and _jobs(view) == {}
    assert not [t for p in _panels(view) for t in _texts(p) if "job" in t or "template" in t]


def test_a_machine_lists_the_jobs_it_runs_even_while_it_is_paused(screen):
    view = screen("machines-screen-jobs")
    radoniusz, build_box, mini, studio, gone, local = _panels(view)
    assert "2 jobs have 8 cores, 11 GB · 1 core, 5.2 GB left" in _texts(radoniusz)
    assert [_line(r) for r in _jobs(radoniusz).values()] == [
        ["Render intro 4K", "50%, 36 min to go · 36 min of 1 h 30 min"],
        ["Retrain the caption model on the September recordings and compare it with the "
         "August checkpoint", "⚠ may hang: no CPU use and no output for 7 min",
         "48 min of 2 h"]]
    assert "No jobs · 22.4 cores, 37 GB left" in _texts(build_box)
    assert ("No jobs · takes none now, it is overloaded: load 9.2 on 8 cores"
            in _texts(mini))
    assert "1 job has 8 cores, 16 GB" in _texts(studio)
    assert list(_jobs(studio)) == ["j-0d1e2f3a"]
    assert not [t for p in (gone, local) for t in _texts(p) if "job" in t]


def test_the_queue_and_the_ended_jobs_have_a_card_of_their_own(screen):
    from diplomat_app.machinesview import _clock

    view = screen("machines-screen-jobs")
    card = view._jobs_card
    asked = [_clock(j.submitted_at) for j in view.store.machines_state.jobs[3:6]]
    assert [t for t in _texts(card) if t.startswith(("RUN", "WAIT", "END"))] == [
        "WAITING · 3", "ENDED · 2"]
    assert [_line(r) for r in _jobs(card).values()] == [
        ["Render outro 4K", f"since {asked[0]}"],
        ["Build the argent app bundle", f"since {asked[1]}"],
        ["Run the full end-to-end suite of the argent toolkit against every simulator",
         f"since {asked[2]}"],
        ["Lint and type-check argent", "done", "24 min ago"],
        ["Bundle the landing page", "killed", "98 min ago"]]


@pytest.mark.parametrize("outcome, tint", [
    ("done", rm.GREEN), ("cancelled", rm.GREY), ("failed", rm.RED), ("killed", rm.RED),
    ("lost", rm.RED)])
def test_an_outcome_is_tinted_by_whether_the_job_did_its_work(app, outcome, tint):
    from diplomat_app.machinesview import JobRow
    from diplomat_app.store import Store

    row = JobRow(decoded(ended_job(outcome=outcome)), store=Store(), ui={}, ages=[])
    label = row.line.itemAt(2).widget()
    assert label.text() == outcome and f"color: {tint};" in label.styleSheet()
    row.deleteLater()


def test_a_job_on_a_machine_with_no_panel_shows_in_the_jobs_card(screen):
    view = screen("machines-screen-jobs")
    state = view.store.machines_state
    view.store.machines_state = dataclasses.replace(state, machines=state.machines[1:])
    view.store.machines_changed.emit()
    texts = _texts(view._jobs_card)
    assert "RUNNING · 2" in texts
    assert list(_jobs(view._jobs_card))[:2] == ["j-1a2b3c4d", "j-5e6f7a8b"]
    assert texts[texts.index("Machine") + 1] == "radoniusz"


def test_a_job_opens_on_its_line_and_stays_open_across_a_redraw(screen):
    view = screen("machines-screen-jobs")
    row = _jobs(view)["j-9c8d7e6f"]
    assert row.details.isHidden() and "▸" in _texts(row)
    _click(row.head)
    assert not row.details.isHidden() and "▾" in _texts(row)
    view.store.machines_changed.emit()
    again = _jobs(view)["j-9c8d7e6f"]
    assert again is not row and not again.details.isHidden()
    texts = _texts(again)
    why = texts.index("Why")
    assert texts[why + 1:why + 4] == [
        "radoniusz: needs 8 cores, 1 free: jobs have 8, other work uses 1 of 11", "",
        "mac-mini: it is overloaded: load 9.2 on 8 cores"]
    assert texts[texts.index("Submitted") + 1] == "22 min ago"
    _click(again.head)
    view.store.machines_changed.emit()
    assert _jobs(view)["j-9c8d7e6f"].details.isHidden()


def test_a_job_is_cancelled_only_once_confirmed(screen, monkeypatch):
    from diplomat_app.store import Store

    asked = []
    monkeypatch.setattr(Store, "cancel_job_async", lambda self, j: asked.append(j.id))
    view = screen("machines-screen-jobs")
    for jid, question in (
            ("j-1a2b3c4d", "Cancel this job? It is stopped where it is."),
            ("j-9c8d7e6f", "Cancel this job? It leaves the queue.")):
        row = _jobs(view)[jid]
        assert row._question.isHidden()
        row.cancel.click()
        assert asked == [] and row._actions.isHidden() and question in _texts(row._question)
        row.keep.click()
        assert asked == [] and row._question.isHidden() and not row._actions.isHidden()
        row.cancel.click()
        # A new snapshot replaces the row under the open question.
        view.store.machines_changed.emit()
        row = _jobs(view)[jid]
        assert not row._question.isHidden()
        row.confirm.click()
        assert asked == [jid] and row._question.isHidden() and not row.cancel.isEnabled()
        asked.clear()
    assert not hasattr(_jobs(view)["j-5f607182"], "cancel")


def test_a_job_being_stopped_cannot_be_cancelled(screen):
    view = screen("machines-screen-jobs")
    store = view.store
    state = store.machines_state
    first, second = state.jobs[:2]
    _jobs(view)[first.id].cancel.click()
    store.machines_state = dataclasses.replace(
        state, jobs=(dataclasses.replace(first, stopping=True), *state.jobs[1:]))
    store.jobs_cancelling.add(second.id)
    store.machines_changed.emit()
    rows = _jobs(view)
    assert _line(rows[first.id])[1] == "stopping"
    for jid in (first.id, second.id):
        assert not rows[jid].cancel.isEnabled() and rows[jid]._question.isHidden()
    assert rows["j-9c8d7e6f"].cancel.isEnabled()


def test_a_machines_templates_open_to_their_size_and_last_use(screen):
    from diplomat_app.machinesview import _Fold

    view = screen("machines-screen-jobs")
    folds = [f for f in view.findChildren(_Fold) if "2 templates" in _texts(f)]
    assert len(folds) == 1 and folds[0].details.isHidden()
    _click(folds[0].head)
    view.store.machines_changed.emit()
    fold = next(f for f in _panels(view)[0].findChildren(_Fold) if "2 templates" in _texts(f))
    assert not fold.details.isHidden()
    assert _texts(fold.details) == ["blender", "3.2 GB · used 36 min ago",
                                    "argent-node", "740 MB · used 5 h ago"]


def test_the_poll_leaves_an_open_pause_menu_open(screen, monkeypatch):
    from PySide6.QtWidgets import QApplication

    from diplomat_app.store import Store

    reads = []
    monkeypatch.setattr(Store, "refresh_machines_state", lambda self: reads.append(1))
    view = screen("machines-screen-jobs")
    menu = _panels(view)[0].actions["Pause ▾"].menu()
    menu.popup(view.mapToGlobal(view.rect().center()))
    assert QApplication.activePopupWidget() is menu
    view._tick()
    assert reads == []
    menu.close()
    view._tick()
    assert reads == [1]


def test_an_idle_daemons_snapshot_is_shown_with_its_age(screen):
    view = screen("machines-screen-idle")
    texts = _texts(view)
    assert "The daemon is idle, so this is its last snapshot, as of 47 min ago." in texts
    assert view._light.text() == "daemon idle"
    assert view.refresh.isEnabled() is (rm.package_available() and
                                        da.resolve_node() is not None)
    assert view._facts["Agent sessions"].text() == "—"


def test_a_daemon_going_idle_marks_the_snapshot_it_left(screen):
    view = screen("machines-screen")
    view.store.machines_install = {**view.store.machines_install, "daemonRunning": False}
    view.store.machines_install_changed.emit()
    assert "The daemon is idle, so this is its last snapshot, as of 12 s ago." in _texts(view)


def test_a_running_daemon_reports_its_sessions_and_ages(screen):
    view = screen("machines-screen")
    texts = _texts(view)
    assert view._facts["Agent sessions"].text() == "3"
    assert view._facts["Last scan"].text() == "12 s ago"
    assert any(t.startswith("pid 48213 · started 2 h ago") for t in texts)
    assert not any("as of" in t for t in texts)
    view.clock = lambda: view.store.machines_state.updated_at + 300
    view._refresh_ages()
    assert view._facts["Last scan"].text() == "5 min ago"


def test_not_installed_and_no_snapshot(screen):
    view = screen("machines-screen-off")
    texts = _texts(view)
    assert "No snapshot yet: the remote-machines daemon has not run on this machine." in texts
    assert _panels(view) == []
    assert not view.refresh.isEnabled()
    assert view._light.text() == "not installed"


def test_refresh_is_offered_while_a_daemon_runs_even_when_not_installed(screen, monkeypatch):
    from diplomat_app import machinesview

    monkeypatch.setattr(machinesview, "machines_ready", lambda: True)
    view = screen("machines-screen-off")
    store = view.store
    for install, enabled in (({"installed": False, "daemonRunning": True}, True),
                             ({"installed": True, "daemonRunning": False}, True),
                             ({"installed": False, "daemonRunning": False}, False),
                             (None, False)):
        store.machines_install = install
        store.machines_install_changed.emit()
        assert view.refresh.isEnabled() is enabled, install


def test_the_header_counts_the_pool_the_paused_and_the_excluded(screen):
    view = screen("machines-screen")
    assert view._counts.text() == "3 in pool · 1 paused · 1 excluded"
    state = view.store.machines_state
    view.store.machines_state = state.__class__(**{**state.__dict__, "excluded": ()})
    view.store.machines_changed.emit()
    assert view._counts.text() == "3 in pool"
    view.store.machines_state = state.__class__(**{
        **state.__dict__, "machines": (), "excluded": state.excluded[1:]})
    view.store.machines_changed.emit()
    assert view._counts.text() == "0 in pool · 1 excluded"


def test_an_older_daemons_snapshot_says_so_in_the_status_card(screen):
    view = screen("machines-screen")
    assert view._old_daemon.isHidden()
    state = view.store.machines_state
    view.store.machines_state = state.__class__(**{**state.__dict__, "daemon": None})
    view.store.machines_changed.emit()
    assert not view._old_daemon.isHidden()
    assert view._old_daemon.text() == ("The daemon predates this screen; restart it to read "
                                       "usage and apply exclusions.")
    # Its snapshot is on screen, so the daemon row does not say one is on the way.
    assert view._daemon_row._summary.text() == "Running."
    view.store.machines_state = None
    view.store.machines_changed.emit()
    assert view._old_daemon.isHidden()


def test_a_panel_counts_a_gpu_listed_twice(screen):
    view = screen("machines-screen")
    assert any(t.endswith("· 2× NVIDIA GeForce RTX 4090") for t in _texts(_panels(view)[1]))


def test_text_from_the_daemon_is_never_read_as_html(screen):
    from PySide6.QtCore import Qt
    from PySide6.QtWidgets import QLabel

    view = screen("machines-screen")
    tag = "<b>x</b>"
    state = view.store.machines_state
    first = rm.Machine(**{**state.machines[0].__dict__, "target": f"t{tag}",
                          "aliases": (f"a{tag}",), "hostname": f"h{tag}",
                          "warnings": (f"w{tag}",), "os_name": f"o{tag}"})
    local = rm.Machine(**{**state.local.__dict__, "status": "error", "error": f"e{tag}",
                          "machine_name": f"m{tag}"})
    view.store.machines_state = state.__class__(**{
        **state.__dict__, "machines": (first,), "local": local,
        "unavailable": (unavailable(f"u{tag}", "auth-failed", "config"),)})
    view.store.machines_changed.emit()
    labels = [lb for lb in view.findChildren(QLabel) if tag in lb.text()]
    assert len(labels) >= 8
    assert all(lb.textFormat() == Qt.TextFormat.PlainText for lb in labels)


def test_the_header_button_opens_the_screen_and_its_polls_run_only_while_it_is_open(
        app, monkeypatch):
    from diplomat_app.panel import Panel
    from diplomat_app.store import Store

    checks = []
    monkeypatch.setattr(Store, "refresh_update_status_async", lambda self: None)
    monkeypatch.setattr(Store, "refresh_machines_install_async",
                        lambda self: checks.append(self))
    panel = Panel(Store())
    view = panel.machines_view
    assert view.live
    panel.machines_btn.click()
    assert panel.body.currentIndex() == panel._screens["machines"]
    assert view._state_timer.isActive() and view._install_timer.isActive()
    assert len(checks) == 1
    panel.machines_btn.click()
    assert panel.body.currentIndex() == panel._screens["main"]
    assert not view._state_timer.isActive() and not view._install_timer.isActive()
    panel.deleteLater()


def test_hiding_the_window_stops_the_machines_polls_and_showing_it_restarts_them(
        app, monkeypatch):
    from diplomat_app.panel import Panel
    from diplomat_app.store import Store

    monkeypatch.setattr(Store, "refresh_update_status_async", lambda self: None)
    monkeypatch.setattr(Store, "refresh_machines_install_async", lambda self: None)
    panel = Panel(Store())
    view = panel.machines_view
    panel.show()
    panel.machines_btn.click()
    assert view._state_timer.isActive() and view._install_timer.isActive()
    panel.hide()
    app.processEvents()
    assert not view._state_timer.isActive() and not view._install_timer.isActive()
    panel.show()
    app.processEvents()
    assert view._state_timer.isActive() and view._install_timer.isActive()
    panel.hide()
    panel.deleteLater()


def test_opening_the_screen_on_a_new_snapshot_opens_no_window_of_its_own(app, monkeypatch):
    """Opening reads the snapshot, whose ``machines_changed`` rebuilds the screen, then
    rebuilds it itself, in one turn."""
    from PySide6.QtTest import QTest
    from PySide6.QtWidgets import QApplication
    from diplomat_app.machinesview import MachinesView
    from diplomat_app.store import Store

    monkeypatch.setattr(Store, "refresh_machines_install_async", lambda self: None)
    view = MachinesView(Store(), live=True)
    try:
        view.show()
        view.activateWindow()
        assert QTest.qWaitForWindowActive(view)
        rm.state_path().parent.mkdir(parents=True, exist_ok=True)
        rm.state_path().write_text(json.dumps(snapshot()))
        view.opened()
        QApplication.processEvents()
        assert [w for w in QApplication.topLevelWidgets()
                if w.isVisible() and w is not view] == []
        assert QApplication.activeWindow() is view
    finally:
        view.closed()
        view.close()


@pytest.mark.parametrize("mode", ["machines-screen", "machines-screen-jobs",
                                  "machines-screen-idle", "machines-screen-off"])
def test_each_mode_renders_through_the_real_entry_and_touches_no_real_state(
        app, monkeypatch, tmp_path, mode):
    from diplomat_app import render

    read = []
    monkeypatch.setattr(rm, "read_state", lambda: read.append("state"))
    monkeypatch.setattr(rm, "read_history", lambda: read.append("history"))
    monkeypatch.setenv("DIPLOMAT_RENDER", mode)
    monkeypatch.setattr(render, "_agents_scratch_dir", None)
    out = tmp_path / f"{mode}.png"
    assert render.run(mode, str(out)) == 0
    assert out.stat().st_size > 10_000
    assert read == []
    assert not appconfig.path().exists()
