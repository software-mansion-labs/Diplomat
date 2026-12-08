"""The stop behind the free-memory floor (:mod:`memfloor`): the floor holds new work,
and this ends work already running. While memory is critically short
(:attr:`memfloor.Reading.critical`) it kills the automatic agent whose processes hold
the most of it, then gives the memory a minute to come back before it would kill
another.

Only automatic runs: an agent the operator started from the panel, and every process
no run of this applet started, is never touched. The run stays on the book; the next
tick finds its pid gone and retires it as it would any run that ended.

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
from diplomat_runtime.agentstate import SOURCE_AUTO, RunRecord

from . import procscan

INTERVAL_SECS = 2.0
COOLDOWN_SECS = 60.0


class MemoryGuard:
    def __init__(self, end_window: Callable[[RunRecord], object],
                 logged: Callable[[], object],
                 read: Callable[[], memfloor.Reading | None] = memfloor.read,
                 table: Callable[[], dict[int, tuple[int, int]]] = procscan.memory_table,
                 kill: Callable[[int, int], None] = os.kill,
                 min_bytes: int = memfloor.MIN_STOP_BYTES) -> None:
        self._end_window = end_window
        self._logged = logged
        self._read = read
        self._table = table
        self._kill = kill
        self._min_bytes = min_bytes
        self._stopped_at: float | None = None

    def run(self, stop: threading.Event) -> None:
        while not stop.wait(INTERVAL_SECS):
            self.check(time.monotonic())

    def check(self, now: float) -> str | None:
        """One look. Returns the id of the run it stopped, if it stopped one.

        Every pid of the run's tree is killed, deepest first, before its window is
        closed: closing it first would hang up on the agent, whose children can
        outlive that and keep what they hold."""
        if self._stopped_at is not None and now - self._stopped_at < COOLDOWN_SECS:
            return None
        reading = self._read()
        if reading is None or not reading.critical:
            return None
        # The pid files too: a run the stalled GUI has not adopted yet is still a run.
        runs = {r.run_id: r for r in agentregistry.adopt_pids(agentregistry.load())
                if r.source == SOURCE_AUTO and not r.released and r.pid is not None}
        picked = memfloor.heaviest([(r.run_id, r.pid) for r in runs.values()],
                                   self._table(), self._min_bytes)
        if picked is None:
            return None
        run_id, held, pids = picked
        for pid in pids:
            with contextlib.suppress(OSError):
                self._kill(pid, signal.SIGKILL)
        self._stopped_at = now
        record = runs[run_id]
        self._end_window(record)
        activity.log(SOURCE_AUTO, "low-memory-stop",
                     f"Stopped {record.label or run_id}: its processes held "
                     f"{held / 1e9:.1f} GB while {memfloor.describe(reading)}")
        self._logged()
        return run_id