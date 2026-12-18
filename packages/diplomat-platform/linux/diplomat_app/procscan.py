"""Process identification and newest-wins reaping, for the GUI.

:mod:`diplomat_app.singleton` enforces "newest wins" over the applet: on startup,
find every *other* live GUI instance of this uid and terminate it. Reading a pid's argv,
walking ``/proc`` restricted to this uid, and the SIGTERM/grace/SIGKILL escalation
are that guarantee's machinery, and the half that decides which process receives a
signal. It also reads the memory each process holds (:func:`memory_table`), the
OpenCode session it works for (:func:`opencode_session`) and whether it is OpenCode's
own (:func:`is_opencode`), which the memory guard picks the agent to stop by.

Linux-only, by way of ``/proc``: on a host without it the scan finds nobody and
the caller starts without reaping, which is the intended best-effort degradation.
"""

from __future__ import annotations

import os
import re
import signal
import time
from collections.abc import Callable
from pathlib import Path

# The reap escalation: poll liveness this many times, sleeping between polls, and
# force down whatever is still up. ~2s of grace for a clean shutdown (a Qt event
# loop, an asyncio ``stop()``) before the guarantee is enforced the hard way.
_GRACE_POLLS = 20
_GRACE_POLL_SECS = 0.1


def alive(pid: int) -> bool:
    """Whether a pid exists (signal 0 probes without delivering)."""
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def cmdline_tokens(pid: int) -> list[str]:
    """A pid's argv as text tokens; empty when ``/proc`` can't be read for it.

    An unreadable entry (the process exited mid-scan, or belongs to a namespace
    we can't see into) yields no tokens, so every identity test built on this
    answers "not mine" — the safe direction, since the answer gates a SIGKILL.
    """
    try:
        parts = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
    except OSError:
        return []
    return [p.decode("utf-8", "replace") for p in parts if p]


def environ_bytes(pid: int) -> bytes:
    """A pid's raw NUL-separated environment; empty when it can't be read."""
    try:
        return Path(f"/proc/{pid}/environ").read_bytes()
    except OSError:
        return b""


def opencode_session(pid: int) -> str:
    """The OpenCode 2.x session a pid runs a tool call for: ``OPENCODE_SESSION_ID`` in
    its environment, which OpenCode (2.0.19 on) sets on each tool call and the call's
    children inherit. "" for none, or an environment that cannot be read."""
    for entry in environ_bytes(pid).split(b"\0"):
        name, _, value = entry.partition(b"=")
        if name == b"OPENCODE_SESSION_ID":
            return value.decode("utf-8", "replace")
    return ""


def is_opencode(pid: int) -> bool:
    """Whether a pid is one of OpenCode's own processes, its service or pty daemon
    included: "opencode" in its executable's file name, any case. False when that
    cannot be read."""
    try:
        return "opencode" in os.path.basename(os.readlink(f"/proc/{pid}/exe")).lower()
    except OSError:
        return False


def start_time(pid: int) -> int:
    """When a pid started, in clock ticks since boot; 0 when it can't be read.

    ``comm`` (field 2) may hold spaces and parentheses, so the fields are counted
    from the last ``)``. Unreadable reads as oldest: the caller has just matched
    this pid's ``/proc`` entry, so an unreadable ``stat`` means it already exited.
    """
    try:
        raw = Path(f"/proc/{pid}/stat").read_bytes()
        return int(raw[raw.rindex(b")") + 1:].split()[19])  # field 22
    except (OSError, ValueError, IndexError):
        return 0


def memory_entry(stat: bytes, status: str) -> tuple[int, int, int]:
    """``(ppid, sid, bytes)`` from a pid's ``stat`` and ``status``: its parent, its
    session, and the anonymous memory it holds in RAM and swap (``RssAnon`` +
    ``VmSwap``, 0 for a kernel thread, which has neither). Not ``VmRSS``, which counts
    file pages shared with every other process mapping them, the same node binary once
    per worker; it stands in only where a kernel before 4.5 has no ``RssAnon``. Fields
    of ``stat`` are counted from the last ``)``, as in :func:`start_time`."""
    fields = stat[stat.rindex(b")") + 1:].split()  # from field 3: ppid is 4, sid 6
    kib = {}
    for line in status.splitlines():
        name, _, rest = line.partition(":")
        if name in ("RssAnon", "VmRSS", "VmSwap"):
            kib[name] = int(rest.split()[0])
    resident = kib["RssAnon"] if "RssAnon" in kib else kib.get("VmRSS", 0)
    return int(fields[1]), int(fields[3]), (resident + kib.get("VmSwap", 0)) << 10


def memory_table() -> dict[int, tuple[int, int, int]]:
    """pid → :func:`memory_entry` for every process ``/proc`` lists, any uid's;
    empty without ``/proc``. A process that exits mid-scan is left out."""
    table: dict[int, tuple[int, int, int]] = {}
    try:
        names = os.listdir("/proc")
    except OSError:
        return table
    for name in filter(str.isdigit, names):
        try:
            table[int(name)] = memory_entry(
                Path(f"/proc/{name}/stat").read_bytes(),
                Path(f"/proc/{name}/status").read_text(encoding="utf-8", errors="replace"))
        except (OSError, ValueError, IndexError):
            continue
    return table


# A container's cgroup as docker, containerd and podman name it, under either cgroup
# driver: ``/docker/<id>``, or a ``docker-<id>.scope`` unit. ``docker.service``, the
# engine itself, is neither.
_CONTAINER_CGROUP = re.compile(
    rb"/docker/[0-9a-f]{12,}|(?:docker|cri-containerd|libpod)-[0-9a-f]{12,}\.scope")


def in_container(pid: int) -> bool:
    """Whether a pid runs inside a container, by the cgroup it is in. The host's
    process table lists a container's processes beside its own. False when the cgroup
    can't be read, which is every pid on a host without ``/proc``."""
    try:
        raw = Path(f"/proc/{pid}/cgroup").read_bytes()
    except OSError:
        return False
    return _CONTAINER_CGROUP.search(raw) is not None


def module_arg(tokens: list[str]) -> str | None:
    """The module name in a ``python -m <module>`` argv, or ``None``.

    Callers match the result *exactly* against their own module set, so neither a
    look-alike top-level (``diplomat_apple``) nor a deeper submodule
    (``diplomat_app.store``) can pass as the module it resembles.
    """
    try:
        i = tokens.index("-m")
    except ValueError:
        return None
    return tokens[i + 1] if i + 1 < len(tokens) else None


def scan_own_pids(match: Callable[[int], bool]) -> set[int]:
    """PIDs of every *other* live process of this uid for which ``match`` holds.

    Excludes this process, and skips any ``/proc`` entry owned by another uid or
    unreadable. Best-effort throughout: a scan failure returns nothing rather
    than raising, so a caller degrades to "reaped nobody".
    """
    me = os.getpid()
    uid = os.getuid()
    found: set[int] = set()
    try:
        entries = os.listdir("/proc")
    except OSError:
        return found
    for name in entries:
        if not name.isdigit():
            continue
        pid = int(name)
        if pid == me:
            continue
        try:
            if os.stat(f"/proc/{pid}").st_uid != uid:
                continue
        except OSError:
            continue
        if match(pid):
            found.add(pid)
    return found


def terminate(pids: set[int]) -> None:
    """SIGTERM every pid, allow ~2s to exit, then SIGKILL whatever survives.

    The escalation is the point: without it a wedged instance that ignores
    SIGTERM would leave the caller's "there is only ever one of me" guarantee
    silently degraded to two. ``pids`` is not mutated — callers that report what
    they targeted keep their set intact.
    """
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)  # ask it to quit
        except OSError:
            pass
    remaining = set(pids)
    for _ in range(_GRACE_POLLS):
        remaining = {p for p in remaining if alive(p)}
        if not remaining:
            break
        time.sleep(_GRACE_POLL_SECS)
    for pid in remaining:
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
