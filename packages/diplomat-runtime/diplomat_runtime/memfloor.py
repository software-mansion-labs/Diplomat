"""The memory below which this machine starts no automatic agent, and the lower
mark at which it stops one. Each agent builds and tests, and on 2026-12-08 four of
them at once took a 48 GB Mac to its out-of-memory dialog. The floors are
``minFreeMemoryPct`` and ``memoryStopPct`` in ``assets/config.json``, shared with the
Swift twin ``MemoryFloor``; ``DIPLOMAT_MIN_FREE_MEMORY_PCT`` and
``DIPLOMAT_MEMORY_STOP_PCT`` override them. A floor of 0, or none, is off, pressure
included. Work waits under the stop floor too.

What the stop weighs is a run's process tree and its terminal session, and an OpenCode
2.x run's tool calls, which run under the shared OpenCode server (:func:`heaviest`).

Available memory is ``MemAvailable`` as a share of ``MemTotal`` in ``/proc/meminfo``:
the kernel's estimate of what a new workload can have without swapping. Linux reports
no pressure level; macOS does, which is the only reason :attr:`Reading.pressure` exists.
"""

from __future__ import annotations

import math
import os
from dataclasses import dataclass

from . import core

FLOOR_OVERRIDE = "DIPLOMAT_MIN_FREE_MEMORY_PCT"
STOP_OVERRIDE = "DIPLOMAT_MEMORY_STOP_PCT"
MEMINFO = "/proc/meminfo"
_INT_MAX = (1 << 63) - 1  # Swift's Int.max, which an oversized floor is clamped to

#: The least a run's processes must hold for the stop to end it: under this, ending
#: it would not free enough to matter.
MIN_STOP_BYTES = 1 << 30


@dataclass(frozen=True)
class Reading:
    available_pct: int
    pressure: str | None  # "warning" or "critical" on macOS; None on Linux
    floor_pct: int
    stop_pct: int

    @property
    def low(self) -> bool:
        """Automatic work waits; always while :attr:`critical`."""
        return (self.floor_pct > 0 and (self.available_pct < self.floor_pct
                                        or self.pressure in ("warning", "critical"))
                or self.critical)

    @property
    def critical(self) -> bool:
        return self.stop_pct > 0 and (self.available_pct < self.stop_pct
                                      or self.pressure == "critical")


def _pct(override: str, key: str, env: dict[str, str] | None) -> int | None:
    raw = (os.environ if env is None else env).get(override)
    if raw is not None and raw.isascii() and raw.isdigit():
        return min(int(raw), _INT_MAX)
    try:
        pct = core.config().get(key)
    except core.CoreError:
        return None
    if isinstance(pct, bool) or not isinstance(pct, (int, float)) or not 0 <= pct < float("inf"):
        return None
    # Available is a whole percentage, so a fractional floor holds from the next one up.
    return min(math.ceil(pct), _INT_MAX)


def floor(env: dict[str, str] | None = None) -> int | None:
    """The dispatch floor in percent, or None when neither the override nor the asset
    names one."""
    return _pct(FLOOR_OVERRIDE, "minFreeMemoryPct", env)


def stop_floor(env: dict[str, str] | None = None) -> int | None:
    """The stop floor in percent, or None when neither the override nor the asset
    names one."""
    return _pct(STOP_OVERRIDE, "memoryStopPct", env)


def available(meminfo: str) -> int | None:
    """Whole percent of memory available, rounded down, from the text of
    ``/proc/meminfo``. None when either line is missing or unreadable, or the total
    is zero."""
    kib = {}
    for line in meminfo.splitlines():
        name, _, rest = line.partition(":")
        value = rest.split()[:1]
        if value and value[0].isascii() and value[0].isdigit():
            kib[name] = int(value[0])
    total, free = kib.get("MemTotal"), kib.get("MemAvailable")
    if not total or free is None:
        return None
    return free * 100 // total


def read(env: dict[str, str] | None = None) -> Reading | None:
    """This machine's memory against both floors, a floor none names as 0. None when
    :data:`MEMINFO` is unreadable, which leaves work ungated and every agent running."""
    try:
        with open(MEMINFO, encoding="utf-8") as f:
            pct = available(f.read())
    except OSError:
        return None
    if pct is None:
        return None
    return Reading(pct, None, floor(env) or 0, stop_floor(env) or 0)


def describe(r: Reading) -> str:
    """Why work is held or stopped: "3% of memory available, under the 5% floor"."""
    if r.pressure in ("warning", "critical"):
        return (f"macOS reports {r.pressure} memory pressure "
                f"({r.available_pct}% of memory available)")
    floor_pct = r.stop_pct if r.critical else r.floor_pct
    return f"{r.available_pct}% of memory available, under the {floor_pct}% floor"


def heaviest(runs: list[tuple[str, int]], table: dict[int, tuple[int, int, int]],
             own_sid: int, min_bytes: int = MIN_STOP_BYTES,
             tagged: dict[str, list[int]] | None = None
             ) -> tuple[str, int, list[int]] | None:
    """The run whose processes hold the most memory, as ``(run id, bytes, pids)`` with
    the pids ascending, or None when none holds ``min_bytes``. ``runs`` is
    ``(run id, pid)``; ``table`` is pid → ``(ppid, sid, bytes)``. A run's processes are
    its pid and every descendant of it by ppid, and every process in its pid's session
    when that session is above 1 and not ``own_sid``, the applet's: what an agent
    left behind once its parent shell exited. ``tagged`` adds, by run id, processes
    outside that tree and every descendant of each: an OpenCode 2.x run's tool calls.
    The first run listed wins a tie."""
    children: dict[int, list[int]] = {}
    for pid, (ppid, _, _) in table.items():
        children.setdefault(ppid, []).append(pid)
    best: tuple[str, int, list[int]] | None = None
    for run_id, root in runs:
        if root not in table:
            continue
        queue = [root, *(p for p in (tagged or {}).get(run_id, ()) if p in table)]
        found = set(queue)
        while queue:
            for child in children.get(queue.pop(), ()):
                if child not in found:
                    found.add(child)
                    queue.append(child)
        sid = table[root][1]
        if sid > 1 and sid != own_sid:
            found.update(pid for pid, row in table.items() if row[1] == sid)
        held = sum(table[p][2] for p in found)
        if held >= min_bytes and (best is None or held > best[1]):
            best = (run_id, held, sorted(found))
    return best