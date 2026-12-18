"""The stop behind the free-memory floor: while memory is critically short, the
automatic run whose processes hold the most of it is stopped and killed, at most once
a minute, and nothing else is.

The reading, the process tables and the kill are injected except in the last tests,
which kill real processes: a run's tree and the orphan it left in its session, and an
OpenCode 2.x run's build under a stand-in service, sparing a daemon the call left.
"""

from __future__ import annotations

import contextlib
import fcntl
import os
import shlex
import shutil
import signal
import subprocess
import sys
import termios
import threading
import time

import pytest

from diplomat_app import memoryguard, probes, procscan
from diplomat_runtime import activity, agentregistry, memfloor
from diplomat_runtime.agentstate import Observation, ProcInfo, RunRecord

_CRITICAL = memfloor.Reading(3, None, 20, 5)

# pid → (ppid, sid, bytes), each run in a session of its own. The heavy auto run holds
# 4.31 GB over four levels, the light one 1.21 GB; the panel run outweighs both.
_TABLE = {
    100: (1, 100, 10_000_000), 101: (100, 100, 500_000_000),
    102: (101, 100, 1_500_000_000), 103: (102, 100, 2_000_000_000),
    104: (101, 100, 300_000_000),
    200: (1, 200, 10_000_000), 201: (200, 200, 1_200_000_000),
    300: (1, 300, 10_000_000), 301: (300, 300, 9_000_000_000),
    400: (1, 400, 8_000_000_000),
}
_HEAVY = [100, 101, 102, 103, 104]

#: What ``ps`` says: every run's pid is on the tty its run booked.
_PROCS = {pid: ProcInfo(tty=f"pts/{pid}", elapsed=1.0, is_agent=True)
          for pid in (100, 200, 300, 400)}


def _run(run_id: str, pid: int | None, tty: str | None = None, **kw) -> RunRecord:
    return RunRecord(run_id=run_id, dispatched_at=1.0, label=f"Auto · Review · #{run_id}",
                     pid=pid, tty=f"pts/{pid}" if tty is None else tty, **kw)


def _book() -> list[RunRecord]:
    runs = [_run("200", 200), _run("100", 100), _run("300", 300, source="panel")]
    agentregistry.save(runs)
    return runs


def _signals(pids: list[int]) -> list[tuple[int, int]]:
    return [(p, signal.SIGSTOP) for p in pids] + [(p, signal.SIGKILL) for p in pids]


class _Guard:
    def __init__(self, reading=_CRITICAL, table=lambda: _TABLE,
                 processes=lambda: Observation.present(_PROCS),
                 min_bytes=memfloor.MIN_STOP_BYTES, kill=None):
        self.reading = reading
        self.killed: list[tuple[int, int]] = []
        self.ended: list[tuple[str, int]] = []  # with how many signals preceded it
        self.refreshed = 0
        self.events: list[str] = []
        self.guard = memoryguard.MemoryGuard(self._end, self._refresh)
        self.guard.read = lambda: self.reading
        self.guard.table = table
        if processes is not None:  # None keeps the guard's own
            self.guard.processes = processes
        self.guard.kill = kill or (lambda pid, sig: self.killed.append((pid, sig)))
        self.guard.min_bytes = min_bytes

    def _end(self, r: RunRecord) -> None:
        self.ended.append((r.run_id, len(self.killed)))
        self.events.append("end")

    def _refresh(self) -> None:
        self.refreshed += 1
        self.events.append("refresh")


def _stops():
    return [(e.source, e.detail) for e in activity.read() if e.action == "low-memory-stop"]


def test_the_heaviest_automatic_run_is_stopped_then_killed_and_nothing_else():
    _book()
    g = _Guard()
    assert g.guard.check(1000.0) == "100"
    assert g.killed == _signals(_HEAVY), "every SIGSTOP before any SIGKILL, pids ascending"
    assert g.ended == [("100", 10)], "the window is closed after the kill, not before"
    assert g.events == ["refresh", "end"], "the feed shows the line before the window goes"
    assert _stops() == [("auto", "Stopped Auto · Review · #100: its processes held 4.3 GB "
                                 "while 3% of memory available, under the 5% floor")]
    assert g.refreshed == 1
    # The book is left to the retire path.
    assert [r.run_id for r in agentregistry.load()] == ["200", "100", "300"]


def test_a_minute_passes_between_stops():
    _book()
    g = _Guard()
    assert g.guard.check(1000.0) == "100"
    assert g.guard.check(1059.9) is None
    assert len(g.killed) == 10 and len(_stops()) == 1
    assert g.guard.check(1060.0) == "100"
    assert len(g.killed) == 20 and len(_stops()) == 2


@pytest.mark.parametrize("reading", [
    None, memfloor.Reading(10, None, 20, 5), memfloor.Reading(5, None, 20, 5),
    memfloor.Reading(40, "warning", 20, 5)])
def test_nothing_is_stopped_short_of_critical(reading):
    _book()
    g = _Guard(reading=reading)
    assert g.guard.check(1000.0) is None
    assert (g.killed, g.ended, _stops()) == ([], [], [])


def test_macos_critical_pressure_stops_whatever_the_share():
    _book()
    g = _Guard(reading=memfloor.Reading(40, "critical", 20, 5))
    assert g.guard.check(1000.0) == "100"
    assert _stops()[0][1].endswith(
        "while macOS reports critical memory pressure (40% of memory available)")


def test_a_released_automatic_run_whose_agent_kept_working_is_stopped():
    agentregistry.save([_run("200", 200),
                        _run("untracked:o/r#4:400", 400, untracked=True, released=True)])
    g = _Guard()
    assert g.guard.check(1000.0) == "untracked:o/r#4:400"
    assert g.killed == _signals([400])


@pytest.mark.parametrize("panel", [
    _run("300", 300, source="panel"),
    _run("untracked:o/r#3:300", 300, source="panel", untracked=True, released=True)])
def test_a_panel_run_is_never_stopped(panel):
    agentregistry.save([panel, _run("network", None, network="task-1")])
    g = _Guard()
    assert g.guard.check(1000.0) is None
    assert (g.killed, g.ended) == ([], [])


def test_a_recycled_pid_on_another_tty_is_never_killed():
    """Run 100's pid now belongs to a shell on another terminal; the lighter run 200 is
    the one stopped."""
    _book()
    procs = {**_PROCS, 100: ProcInfo(tty="pts/9", elapsed=1.0, is_agent=False)}
    g = _Guard(processes=lambda: Observation.present(procs))
    assert g.guard.check(1000.0) == "200"
    assert g.killed == _signals([200, 201])


def test_the_tty_is_checked_against_a_ps_run_now_not_the_cached_one(monkeypatch):
    """The cache can be seconds old, long enough for the pid to be someone else's."""
    _book()
    probes._ps_cache = (time.time(), "100 pts/100 5 claude\n200 pts/200 5 claude\n")
    monkeypatch.setattr(probes, "_ps", lambda: Observation.present(
        "100 pts/9 5 bash\n200 pts/200 5 claude\n"))
    g = _Guard(processes=None)
    try:
        assert g.guard.check(1000.0) == "200"
    finally:
        probes.reset_cache()


@pytest.mark.parametrize("procs", [
    {pid: p for pid, p in _PROCS.items() if pid != 100},  # gone from ps
    {**_PROCS, 100: ProcInfo(tty="", elapsed=1.0, is_agent=True)},  # no tty now
])
def test_a_pid_ps_does_not_place_on_its_tty_is_never_killed(procs):
    agentregistry.save([_run("100", 100)])
    g = _Guard(processes=lambda: Observation.present(procs))
    assert g.guard.check(1000.0) is None
    assert g.killed == []


def test_a_run_with_no_tty_booked_is_never_killed():
    """Not even when ``ps`` puts its pid on no tty either."""
    agentregistry.save([_run("100", 100, tty="")])
    procs = {100: ProcInfo(tty="", elapsed=1.0, is_agent=True)}
    g = _Guard(processes=lambda: Observation.present(procs))
    assert g.guard.check(1000.0) is None
    assert g.killed == []


def test_nothing_is_killed_while_ps_cannot_be_read():
    _book()
    g = _Guard(processes=lambda: Observation.unavailable("exited 1"))
    assert g.guard.check(1000.0) is None
    assert g.killed == []


def _opencode_2x(run_id: str, session: str) -> None:
    agentregistry.run_dir(run_id).mkdir(parents=True, exist_ok=True)
    agentregistry.runner_path(run_id).write_text("opencode")
    agentregistry.bind_session(run_id, session)


def test_an_opencode_2x_runs_tool_calls_under_the_shared_server_are_weighed_and_killed():
    """Run 100's TUI holds 10 MB. Its build runs under the OpenCode server (500) and
    its pty daemon (501): 502, tagged with the run's session, and 503, whose
    environment is withheld. 504 is another session's call, and 600 a daemon a call
    left running outside OpenCode, with 601 under it. Weighed by its tree alone, the
    lighter run 200 would be the one stopped."""
    agentregistry.save([_run("200", 200), _run("100", 100)])
    _opencode_2x("100", "ses_diplomat_a")
    table = {100: (1, 100, 10_000_000),
             200: (1, 200, 10_000_000), 201: (200, 200, 1_200_000_000),
             500: (1, 500, 1_300_000_000), 501: (500, 500, 50_000_000),
             502: (501, 502, 2_000_000_000), 503: (502, 502, 1_000_000_000),
             504: (501, 504, 9_000_000_000),
             600: (1, 600, 9_000_000_000), 601: (600, 600, 1_000_000_000)}
    tags = {502: "ses_diplomat_a", 504: "ses_operator", 600: "ses_diplomat_a",
            601: "ses_diplomat_a"}
    g = _Guard(table=lambda: table)
    g.guard.session_of = lambda pid: tags.get(pid, "")
    g.guard.is_opencode = lambda pid: pid in (500, 501)
    assert g.guard.check(1000.0) == "100"
    assert g.killed == _signals([100, 502, 503])
    assert _stops() == [("auto", "Stopped Auto · Review · #100: its processes held 3.0 GB "
                                 "while 3% of memory available, under the 5% floor")]


def test_this_applet_is_never_signalled_from_a_tree_it_sits_in():
    agentregistry.save([_run("100", 100)])
    table = {100: (1, 100, 10), os.getpid(): (100, 100, memfloor.MIN_STOP_BYTES)}
    g = _Guard(table=lambda: table)
    assert g.guard.check(1000.0) == "100"
    assert g.killed == _signals([100])


def test_the_applets_own_session_is_not_weighed_with_a_run_that_shares_it():
    own = os.getsid(0)
    agentregistry.save([_run("100", 100)])
    table = {100: (1, own, 10), 500: (1, own, 9 * memfloor.MIN_STOP_BYTES)}
    g = _Guard(table=lambda: table)
    assert g.guard.check(1000.0) is None
    assert g.killed == []


def test_finding_nothing_heavy_enough_leaves_the_next_look_free():
    _book()
    light = {100: (1, 100, memfloor.MIN_STOP_BYTES - 1), 200: (1, 200, 5)}
    g = _Guard(table=lambda: light)
    assert g.guard.check(1000.0) is None
    g.guard.table = lambda: _TABLE
    assert g.guard.check(1001.0) == "100"


def test_a_pid_the_book_has_not_adopted_yet_is_read_from_its_file():
    agentregistry.save([_run("200", 200), _run("100", None, tty="pts/100")])
    agentregistry.pid_path("100").parent.mkdir(parents=True)
    agentregistry.pid_path("100").write_text("100\n")
    g = _Guard()
    assert g.guard.check(1000.0) == "100"
    assert g.killed == _signals(_HEAVY)


def test_a_pid_already_gone_does_not_stop_the_rest():
    _book()
    sent = []

    def kill(pid, sig):
        sent.append((pid, sig))
        if pid == 102:
            raise ProcessLookupError(pid)

    g = _Guard(kill=kill)
    assert g.guard.check(1000.0) == "100"
    assert sent == _signals(_HEAVY)
    assert [run_id for run_id, _ in g.ended] == ["100"]


# MARK: - The loop


def _run_until(guard: memoryguard.MemoryGuard, done) -> None:
    stop = threading.Event()
    guard.interval = 0.01
    thread = threading.Thread(target=guard.run, args=(stop,))
    thread.start()
    deadline = time.monotonic() + 5
    while not done() and time.monotonic() < deadline:
        time.sleep(0.01)
    stop.set()
    thread.join(5)
    assert not thread.is_alive()


def test_a_look_that_raises_is_noted_once_a_spell_and_the_guard_keeps_looking():
    _book()
    g = _Guard()
    bad = UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid start byte")
    readings = [bad, bad, None, bad, bad, _CRITICAL]

    def read():
        r = readings.pop(0) if readings else None
        if isinstance(r, Exception):
            raise r
        return r

    g.guard.read = read
    _run_until(g.guard, lambda: g.ended)
    assert [run_id for run_id, _ in g.ended] == ["100"]
    assert [e.detail for e in activity.read() if e.action == "warn"] == [
        "Memory guard: UnicodeDecodeError: 'utf-8' codec can't decode byte 0xff in "
        "position 0: invalid start byte"] * 2


def test_the_store_runs_the_guard_on_a_worker_and_stops_it(monkeypatch):
    from diplomat_app.store import Store

    looked = []
    monkeypatch.setattr(memoryguard.MemoryGuard, "check", lambda self, now: looked.append(now))
    store = Store()
    store.memory_guard.interval = 0.01
    store.start_memory_guard()
    deadline = time.monotonic() + 5
    while len(looked) < 3 and time.monotonic() < deadline:
        time.sleep(0.01)
    store.stop_memory_guard()
    assert store.wait_for_background(2) == []
    assert len(looked) >= 3


def test_the_store_closes_a_stopped_runs_window_on_a_worker_the_guard_does_not_wait_on(
        monkeypatch):
    from diplomat_app.store import Store

    calls = []
    release = threading.Event()

    def end_window(record):
        calls.append(("close", record.run_id, threading.current_thread().name))
        release.wait(5)
        return True

    monkeypatch.setattr(Store, "_end_window", staticmethod(end_window))
    monkeypatch.setattr(Store, "refresh_activity", lambda self: calls.append("refresh"))
    store = Store()
    del calls[:]
    _book()
    guard = store.memory_guard
    guard.read, guard.table = (lambda: _CRITICAL), (lambda: _TABLE)
    guard.processes = lambda: Observation.present(_PROCS)
    guard.kill = lambda pid, sig: None
    began = time.monotonic()
    assert guard.check(1000.0) == "100"
    assert time.monotonic() - began < 1, "the look waited on the window"
    release.set()
    assert store.wait_for_background(5) == []
    assert calls == ["refresh", ("close", "100", "memory-guard-close")]


# MARK: - A real process tree


def _ps_table() -> dict[int, tuple[int, int, int]]:
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,rss="], capture_output=True, text=True,
                         check=True).stdout
    table = {}
    for pid, ppid, kib in (line.split() for line in out.splitlines()):
        try:
            table[int(pid)] = (int(ppid), os.getsid(int(pid)), int(kib) << 10)
        except OSError:
            continue
    return table


def _gone(pid: int) -> bool:
    """Exited, or a zombie no one has reaped yet, which holds no memory."""
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True,
                           text=True).stdout.strip()
    return state == "" or state.startswith("Z")


def _ps_ttys() -> Observation:
    """pid → tty off ``ps -axo pid=,tty=``, which macOS has where the applet's own
    ``ps`` line (``etimes``) is Linux's."""
    out = subprocess.run(["ps", "-axo", "pid=,tty="], capture_output=True, text=True,
                         check=True).stdout
    return Observation.present({int(pid): ProcInfo(tty=tty, elapsed=0.0, is_agent=False)
                                for pid, tty in (line.split() for line in out.splitlines())})


def _on_its_own_terminal() -> None:
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def test_a_real_run_and_the_orphan_it_left_in_its_session_are_killed(tmp_path):
    """A shell on a terminal and in a session of its own, as an agent's, waiting on a
    child; a shell it started, gone already, left a process holding 300 MB behind,
    reparented away from the tree but still in the session. ``/proc`` and the applet's
    ``ps`` are read on Linux; macOS has neither, and there ``ps`` lines of its own
    stand in for them."""
    linux = sys.platform.startswith("linux")
    table = procscan.memory_table if linux else _ps_table
    processes = probes.processes if linux else _ps_ttys
    script = tmp_path / "hold.py"
    script.write_text("import time\nb = b'x' * (300 << 20)\ntime.sleep(120)\n")
    left = shlex.quote(f"{shlex.quote(sys.executable)} {shlex.quote(str(script))} &")
    terminal, tty = os.openpty()
    root = subprocess.Popen(["/bin/sh", "-c", f"/bin/sh -c {left}; sleep 120"], stdin=tty,
                            stdout=tty, stderr=tty, preexec_fn=_on_its_own_terminal)
    pids: list[int] = []
    try:
        agentregistry.save([_run("real", root.pid,
                                 tty=os.ttyname(tty).removeprefix("/dev/"))])
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            picked = memfloor.heaviest([("real", root.pid)], table(), os.getsid(0),
                                       250 << 20)
            if picked is not None and len(picked[2]) == 3:
                pids = picked[2]
                break
            time.sleep(0.1)
        assert len(pids) == 3, "root, its sleep and the orphan never held 250 MB"
        rows = table()
        orphan = next(p for p in pids if p != root.pid and rows[p][0] != root.pid)
        assert rows[orphan][1] == root.pid, "the orphan is in the run's session"

        sent: list[tuple[int, int]] = []

        def kill(pid: int, sig: int) -> None:
            sent.append((pid, sig))
            os.kill(pid, sig)

        g = _Guard(table=table, processes=processes, min_bytes=250 << 20, kill=kill)
        assert g.guard.check(1000.0) == "real"
        assert sent == _signals(pids)
        assert root.wait(10) == -signal.SIGKILL
        deadline = time.monotonic() + 10
        while not all(map(_gone, pids)) and time.monotonic() < deadline:
            time.sleep(0.05)
        assert [p for p in pids if not _gone(p)] == []
    finally:
        for pid in [*pids, root.pid]:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        root.wait(10)
        os.close(terminal)
        os.close(tty)


def _opencode_service(tmp_path, call: str) -> subprocess.Popen:
    """A stand-in for the OpenCode service, in a session of its own: a shell, whose
    executable is named opencode, running ``call`` in the background."""
    exe = tmp_path / "opencode"
    shutil.copy("/bin/sh", exe)
    return subprocess.Popen([str(exe), "-c", f"{call} & sleep 120 & wait"],
                            start_new_session=True)


def _held_by(session: str, count: int) -> list[int]:
    """The pids naming ``session`` that hold 250 MB, once ``count`` do or 30 s pass."""
    deadline = time.monotonic() + 30
    while True:
        held = [p for p, row in procscan.memory_table().items()
                if row[2] > 250 << 20 and procscan.opencode_session(p) == session]
        if len(held) >= count or time.monotonic() > deadline:
            return held
        time.sleep(0.1)


def _end(server: subprocess.Popen, tui: subprocess.Popen, pids: list[int]) -> None:
    for pid in pids:
        with contextlib.suppress(OSError):
            os.kill(pid, signal.SIGKILL)
    with contextlib.suppress(OSError):
        os.killpg(server.pid, signal.SIGKILL)
    for p in [server, tui]:
        p.kill()
        p.wait(10)


@pytest.mark.skipif(not os.path.exists("/proc/self/environ"), reason="reads the real /proc")
def test_a_real_opencode_2x_runs_build_under_the_server_is_killed_with_it(tmp_path):
    """The run's TUI holds nothing; its build, 300 MB, is the child of the service and
    carries the run's session in its environment."""
    session = f"ses_diplomat_real_{os.getpid()}"
    script = tmp_path / "hold.py"
    script.write_text("import time\nb = b'x' * (300 << 20)\ntime.sleep(120)\n")
    server = _opencode_service(tmp_path, f"OPENCODE_SESSION_ID={session} "
                                         f"{shlex.quote(sys.executable)} {shlex.quote(str(script))}")
    terminal, tty = os.openpty()
    tui = subprocess.Popen(["sleep", "120"], stdin=tty, stdout=tty, stderr=tty,
                           preexec_fn=_on_its_own_terminal)
    builds: list[int] = []
    try:
        agentregistry.save([_run("real", tui.pid, tty=os.ttyname(tty).removeprefix("/dev/"))])
        _opencode_2x("real", session)
        builds = _held_by(session, 1)
        assert len(builds) == 1, "the build never held 250 MB"
        assert procscan.memory_table()[builds[0]][0] == server.pid

        sent: list[tuple[int, int]] = []

        def kill(pid: int, sig: int) -> None:
            sent.append((pid, sig))
            os.kill(pid, sig)

        g = _Guard(table=procscan.memory_table, processes=probes.processes,
                   min_bytes=250 << 20, kill=kill)
        assert g.guard.check(1000.0) == "real"
        assert sent == _signals(sorted([tui.pid, *builds]))
        assert server.poll() is None, "the server is not the run's"
        deadline = time.monotonic() + 10
        while not _gone(builds[0]) and time.monotonic() < deadline:
            time.sleep(0.05)
        assert _gone(builds[0])
    finally:
        _end(server, tui, builds)
        os.close(terminal)
        os.close(tty)


@pytest.mark.skipif(not os.path.exists("/proc/self/environ"), reason="reads the real /proc")
def test_a_real_daemon_a_tool_call_left_outside_opencode_is_spared(tmp_path):
    """The call holds 300 MB and leaves a daemon holding 300 MB more, in a session of
    its own and reparented away from OpenCode, still naming the run's session: a tmux
    or adb server, a Gradle daemon."""
    session = f"ses_diplomat_daemon_{os.getpid()}"
    script = tmp_path / "call.py"
    script.write_text(
        "import os, time\n"
        "pid = os.fork()\n"
        "if pid == 0:\n"
        "    os.setsid()\n"
        "    if os.fork() == 0:\n"
        "        b = b'x' * (300 << 20)\n"
        "        time.sleep(120)\n"
        "    os._exit(0)\n"
        "os.waitpid(pid, 0)\n"
        "b = b'x' * (300 << 20)\n"
        "time.sleep(120)\n")
    server = _opencode_service(tmp_path, f"OPENCODE_SESSION_ID={session} "
                                         f"{shlex.quote(sys.executable)} {shlex.quote(str(script))}")
    terminal, tty = os.openpty()
    tui = subprocess.Popen(["sleep", "120"], stdin=tty, stdout=tty, stderr=tty,
                           preexec_fn=_on_its_own_terminal)
    held: list[int] = []
    try:
        agentregistry.save([_run("real", tui.pid, tty=os.ttyname(tty).removeprefix("/dev/"))])
        _opencode_2x("real", session)
        held = _held_by(session, 2)
        assert len(held) == 2, "the call and its daemon never held 250 MB each"
        rows = procscan.memory_table()
        call = next(p for p in held if rows[p][0] == server.pid)
        daemon = next(p for p in held if p != call)
        assert rows[daemon][0] != call and rows[daemon][1] != rows[call][1]

        sent: list[tuple[int, int]] = []

        def kill(pid: int, sig: int) -> None:
            sent.append((pid, sig))
            os.kill(pid, sig)

        g = _Guard(table=procscan.memory_table, processes=probes.processes,
                   min_bytes=250 << 20, kill=kill)
        assert g.guard.check(1000.0) == "real"
        assert sent == _signals(sorted([tui.pid, call]))
        deadline = time.monotonic() + 10
        while not _gone(call) and time.monotonic() < deadline:
            time.sleep(0.05)
        assert _gone(call)
        assert not _gone(daemon), "the daemon is not the run's"
    finally:
        _end(server, tui, held)
        os.close(terminal)
        os.close(tty)
