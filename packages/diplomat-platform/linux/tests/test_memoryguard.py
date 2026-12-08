"""The stop behind the free-memory floor: while memory is critically short, the
automatic agent whose processes hold the most of it is killed, at most once a minute,
and nothing else is.

The reading, the process tables and the kill are injected except in the last test,
which kills a real process tree.
"""

from __future__ import annotations

import fcntl
import os
import shlex
import signal
import subprocess
import sys
import termios
import time

import pytest

from diplomat_app import memoryguard, probes, procscan
from diplomat_runtime import activity, agentregistry, memfloor
from diplomat_runtime.agentstate import Observation, ProcInfo, RunRecord

_CRITICAL = memfloor.Reading(3, None, 20, 5)

# pid → (ppid, bytes). The heavy auto run's tree is 4.31 GB over four levels; the light
# one's 1.21 GB; the panel run and the released one each outweigh both.
_TABLE = {
    100: (1, 10_000_000), 101: (100, 500_000_000), 102: (101, 1_500_000_000),
    103: (102, 2_000_000_000), 104: (101, 300_000_000),
    200: (1, 10_000_000), 201: (200, 1_200_000_000),
    300: (1, 10_000_000), 301: (300, 9_000_000_000),
    400: (1, 8_000_000_000),
}


#: What ``ps`` says: every pid above is on the tty its run booked.
_PROCS = {pid: ProcInfo(tty=f"pts/{pid}", elapsed=1.0, is_agent=True)
          for pid in (100, 200, 300, 400)}


def _run(run_id: str, pid: int | None, tty: str | None = None, **kw) -> RunRecord:
    return RunRecord(run_id=run_id, dispatched_at=1.0, label=f"Auto · Review · #{run_id}",
                     pid=pid, tty=f"pts/{pid}" if tty is None else tty, **kw)


def _book() -> list[RunRecord]:
    runs = [_run("200", 200), _run("100", 100), _run("300", 300, source="panel"),
            _run("400", 400, released=True)]
    agentregistry.save(runs)
    return runs


class _Guard:
    def __init__(self, reading=_CRITICAL, table=lambda: _TABLE,
                 processes=lambda: Observation.present(_PROCS),
                 min_bytes=memfloor.MIN_STOP_BYTES, kill=None):
        self.reading = reading
        self.killed: list[tuple[int, int]] = []
        self.ended: list[tuple[str, int]] = []  # with how many kills preceded it
        self.refreshed = 0
        self.guard = memoryguard.MemoryGuard(
            lambda r: self.ended.append((r.run_id, len(self.killed))), self._refresh,
            read=lambda: self.reading, table=table, processes=processes,
            kill=kill or (lambda pid, sig: self.killed.append((pid, sig))),
            min_bytes=min_bytes)

    def _refresh(self) -> None:
        self.refreshed += 1


def _stops():
    return [(e.source, e.detail) for e in activity.read() if e.action == "low-memory-stop"]


def test_the_heaviest_automatic_run_is_killed_deepest_first_and_nothing_else():
    _book()
    g = _Guard()
    assert g.guard.check(1000.0) == "100"
    assert g.killed == [(103, signal.SIGKILL), (102, signal.SIGKILL), (104, signal.SIGKILL),
                        (101, signal.SIGKILL), (100, signal.SIGKILL)]
    assert g.ended == [("100", 5)], "the window is closed after the kill, not before"
    assert _stops() == [("auto", "Stopped Auto · Review · #100: its processes held 4.3 GB "
                                 "while 3% of memory available, under the 5% floor")]
    assert g.refreshed == 1
    # The book is left to the retire path.
    assert [r.run_id for r in agentregistry.load()] == ["200", "100", "300", "400"]


def test_a_minute_passes_between_stops():
    _book()
    g = _Guard()
    assert g.guard.check(1000.0) == "100"
    assert g.guard.check(1059.9) is None
    assert len(g.killed) == 5 and len(_stops()) == 1
    assert g.guard.check(1060.0) == "100"
    assert len(g.killed) == 10 and len(_stops()) == 2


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


def test_a_panel_run_and_a_released_one_are_never_stopped():
    agentregistry.save([_run("300", 300, source="panel"), _run("400", 400, released=True),
                        _run("network", None, network="task-1")])
    g = _Guard()
    assert g.guard.check(1000.0) is None
    assert (g.killed, g.ended) == ([], [])


def test_an_untracked_agent_is_never_stopped():
    agentregistry.save([_run("100", 100, untracked=True), _run("200", 200)])
    g = _Guard()
    assert g.guard.check(1000.0) == "200"
    assert [pid for pid, _ in g.killed] == [201, 200]


def test_a_recycled_pid_on_another_tty_is_never_killed():
    """Run 100's pid now belongs to a shell on another terminal; the lighter run 200 is
    the one stopped."""
    _book()
    procs = {**_PROCS, 100: ProcInfo(tty="pts/9", elapsed=1.0, is_agent=False)}
    g = _Guard(processes=lambda: Observation.present(procs))
    assert g.guard.check(1000.0) == "200"
    assert [pid for pid, _ in g.killed] == [201, 200]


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


def test_this_applet_is_never_killed_from_a_tree_it_sits_in():
    agentregistry.save([_run("100", 100)])
    table = {100: (1, 10), os.getpid(): (100, memfloor.MIN_STOP_BYTES)}
    g = _Guard(table=lambda: table)
    assert g.guard.check(1000.0) == "100"
    assert g.killed == [(100, signal.SIGKILL)]


def test_finding_nothing_heavy_enough_leaves_the_next_look_free():
    _book()
    light = {100: (1, memfloor.MIN_STOP_BYTES - 1), 200: (1, 5)}
    g = _Guard(table=lambda: light)
    assert g.guard.check(1000.0) is None
    g.guard._table = lambda: _TABLE
    assert g.guard.check(1001.0) == "100"


def test_a_pid_the_book_has_not_adopted_yet_is_read_from_its_file():
    agentregistry.save([_run("200", 200), _run("100", None, tty="pts/100")])
    agentregistry.pid_path("100").parent.mkdir(parents=True)
    agentregistry.pid_path("100").write_text("100\n")
    g = _Guard()
    assert g.guard.check(1000.0) == "100"
    assert [pid for pid, _ in g.killed] == [103, 102, 104, 101, 100]


def test_a_pid_already_gone_does_not_stop_the_rest():
    _book()
    killed = []

    def kill(pid, sig):
        killed.append(pid)
        if pid == 102:
            raise ProcessLookupError(pid)

    g = _Guard(kill=kill)
    assert g.guard.check(1000.0) == "100"
    assert killed == [103, 102, 104, 101, 100]
    assert [run_id for run_id, _ in g.ended] == ["100"]


def test_the_store_runs_the_guard_on_a_worker_and_stops_it(monkeypatch):
    from diplomat_app.store import Store

    looked = []
    monkeypatch.setattr(memoryguard, "INTERVAL_SECS", 0.01)
    monkeypatch.setattr(memoryguard.MemoryGuard, "check", lambda self, now: looked.append(now))
    store = Store()
    store.start_memory_guard()
    deadline = time.monotonic() + 5
    while len(looked) < 3 and time.monotonic() < deadline:
        time.sleep(0.01)
    store.stop_memory_guard()
    assert store.wait_for_background(2) == []
    assert len(looked) >= 3


# MARK: - A real process tree


def _ps_table() -> dict[int, tuple[int, int]]:
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,rss="], capture_output=True, text=True,
                         check=True).stdout
    return {int(p): (int(pp), int(kib) << 10)
            for p, pp, kib in (line.split() for line in out.splitlines())}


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


def test_a_real_tree_is_killed_whole(tmp_path):
    """A shell on a terminal of its own, a shell under it and a process under that
    holding 300 MB, as an agent's shell, the agent and one of its builds. ``/proc`` and
    the applet's ``ps`` are read on Linux; macOS has neither, and there ``ps`` lines
    of its own stand in for them."""
    linux = sys.platform.startswith("linux")
    table = procscan.memory_table if linux else _ps_table
    processes = (lambda: probes.processes(time.time())) if linux else _ps_ttys
    probes.reset_cache()
    script = tmp_path / "hold.py"
    script.write_text("import time\nb = b'x' * (300 << 20)\ntime.sleep(120)\n")
    inner = shlex.quote(f"{shlex.quote(sys.executable)} {shlex.quote(str(script))} & wait")
    terminal, tty = os.openpty()
    root = subprocess.Popen(["/bin/sh", "-c", f"/bin/sh -c {inner} & wait"], stdin=tty,
                            stdout=tty, stderr=tty, preexec_fn=_on_its_own_terminal)
    tree: list[int] = []
    try:
        agentregistry.save([_run("real", root.pid,
                                 tty=os.ttyname(tty).removeprefix("/dev/"))])
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            picked = memfloor.heaviest([("real", root.pid)], table(), 250 << 20)
            if picked is not None and len(picked[2]) == 3:
                tree = picked[2]
                break
            time.sleep(0.1)
        assert len(tree) == 3, "the tree never grew to three processes holding 250 MB"
        assert tree[-1] == root.pid

        sent: list[int] = []

        def kill(pid: int, sig: int) -> None:
            sent.append(pid)
            os.kill(pid, sig)

        g = _Guard(table=table, processes=processes, min_bytes=250 << 20, kill=kill)
        assert g.guard.check(1000.0) == "real"
        assert sent == tree
        assert root.wait(10) == -signal.SIGKILL
        deadline = time.monotonic() + 10
        while not all(map(_gone, tree)) and time.monotonic() < deadline:
            time.sleep(0.05)
        assert [p for p in tree if not _gone(p)] == []
    finally:
        for pid in [*tree, root.pid]:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        root.wait(10)
        os.close(terminal)
        os.close(tty)