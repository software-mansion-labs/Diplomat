"""The stop behind the free-memory floor (:mod:`memfloor`): the floor holds new work,
and this ends work already running. While memory is critically short
(:attr:`memfloor.Reading.critical`) it kills the automatic run whose processes hold
the most of it, then gives the memory a minute to come back before it would kill
another.

What it weighs is each run's process tree and its terminal session
(:func:`memfloor.heaviest`), and for an OpenCode 2.x run its tool calls, which run
under the shared OpenCode server: a process not OpenCode's own, under one of
OpenCode's, whose environment names the run's session, with what it started short of
OpenCode's processes, unless an OpenCode process names that session too
(:func:`memfloor.tool_calls`).

Only Diplomat's own automatic runs, a released one whose agent kept working included,
and only while a run's pid is still on its tty: a panel run is the operator's session,
and a pid on another tty has been recycled. The run stays on the book; the next tick
finds its pid gone and retires it as it would any run that ended.

On a thread of its own rather than a Qt timer: a machine this short of memory stalls
its GUI thread, on 2026-12-08 for 65 s at a stretch.
"""

from __future__ import annotations

import contextlib
import os
import signal
import threading
import time
from collections.abc import Callable

from diplomat_runtime import activity, agentregistry, memfloor
from diplomat_runtime.agentstate import SOURCE_AUTO, Observation, RunRecord

from . import probes, procscan

INTERVAL_SECS = 2.0
COOLDOWN_SECS = 60.0


class MemoryGuard:
    """``end_window`` closes a stopped run's window and must return at once; ``logged``
    re-reads the feed after a line. The rest reach the machine, and are attributes
    so a test can stand in for them."""

    def __init__(self, end_window: Callable[[RunRecord], object],
                 logged: Callable[[], object]) -> None:
        self.end_window = end_window
        self.logged = logged
        self.read: Callable[[], memfloor.Reading | None] = memfloor.read
        self.table: Callable[[], dict[int, tuple[int, int, int]]] = procscan.memory_table
        self.processes: Callable[[], Observation] = probes.processes
        self.session_of: Callable[[int], str] = procscan.opencode_session
        self.is_opencode: Callable[[int], bool] = procscan.is_opencode
        self.kill: Callable[[int, int], None] = os.kill
        self.min_bytes = memfloor.MIN_STOP_BYTES
        self.interval = INTERVAL_SECS
        self._stopped_at: float | None = None
        self._failure = ""

    def run(self, stop: threading.Event) -> None:
        """Look every :attr:`interval` until ``stop`` is set. A look that raises is
        noted in the feed, once while it keeps failing the same way, and the next one
        goes ahead."""
        while not stop.wait(self.interval):
            try:
                self.check(time.monotonic())
            except Exception as exc:  # noqa: BLE001 — one failed look must not end the guard
                failure = f"{type(exc).__name__}: {exc}"
                if failure != self._failure:
                    self._failure = failure
                    activity.log(SOURCE_AUTO, "warn", f"Memory guard: {failure}")
                    self.logged()
            else:
                self._failure = ""

    def check(self, now: float) -> str | None:
        """One look. Returns the id of the run it stopped, if it stopped one.

        Every process of the run is stopped before any is killed, so none can fork or
        start another while the rest go."""
        if self._stopped_at is not None and now - self._stopped_at < COOLDOWN_SECS:
            return None
        reading = self.read()
        if reading is None or not reading.critical:
            return None
        runs = {r.run_id: r for r in agentregistry.adopt_pids(agentregistry.load())
                if r.source == SOURCE_AUTO and r.pid is not None and r.tty}
        if not runs:
            return None
        procs = self.processes()
        if not procs.ok:
            return None
        candidates = [r for r in runs.values()
                      if (p := procs.value.get(r.pid)) is not None and p.tty == r.tty]
        table = self.table()
        sessions = {s: r.run_id for r in candidates if (s := probes.service_session(r))}
        tagged: dict[str, list[int]] = {}
        if sessions:
            named = {pid: s for pid in table if (s := self.session_of(pid))}
            opencode = {pid for pid in table if self.is_opencode(pid)}
            tagged = memfloor.tool_calls(table, sessions, named, opencode)
        picked = memfloor.heaviest([(r.run_id, r.pid) for r in candidates], table,
                                   os.getsid(0), self.min_bytes, tagged)
        if picked is None:
            return None
        run_id, held, pids = picked
        # Not this applet, should an agent's terminal have started it.
        pids = [pid for pid in pids if pid != os.getpid()]
        for sig in (signal.SIGSTOP, signal.SIGKILL):
            for pid in pids:
                with contextlib.suppress(OSError):
                    self.kill(pid, sig)
        self._stopped_at = now
        record = runs[run_id]
        activity.log(SOURCE_AUTO, "low-memory-stop",
                     f"Stopped {record.label or run_id}: its processes held "
                     f"{held / 1e9:.1f} GB while {memfloor.describe(reading)}")
        self.logged()
        self.end_window(record)
        return run_id