"""Bridge to the ``diplomat-core`` Swift CLI — the single source of truth for prompt
assembly.

The Review/Issues/Conflicts/Audit prompts are built by ``DiplomatCore`` (the same code
the macOS app uses). The Linux applet shells out to the compiled ``diplomat-core``
binary instead of re-implementing that logic in Python, so the two front-ends can
never drift. Build the binary with ``packages/diplomat-platform/linux/install/build-core.sh``.
"""

from __future__ import annotations

import contextlib
import json
import os
import shutil
import signal
import subprocess
import threading
import time
from collections.abc import Callable
from pathlib import Path

from . import core


class CoreBinaryMissing(RuntimeError):
    """Raised when the diplomat-core binary can't be located."""


def installed_bin() -> Path:
    """Where ``build-core.sh`` installs diplomat-core."""
    data = Path(os.environ.get("XDG_DATA_HOME") or (Path.home() / ".local" / "share"))
    return data / "diplomat" / "diplomat-core"


def core_bin() -> str:
    """Locate the diplomat-core binary: ``$DIPLOMAT_CORE_BIN``, then ``PATH``, then
    :func:`installed_bin`."""
    override = os.environ.get("DIPLOMAT_CORE_BIN")
    if override and os.path.exists(override):
        return override
    found = shutil.which("diplomat-core")
    if found:
        return found
    candidate = installed_bin()
    if candidate.exists():
        return str(candidate)
    raise CoreBinaryMissing(
        "diplomat-core not found — run packages/diplomat-platform/linux/install/build-core.sh "
        "(or set DIPLOMAT_CORE_BIN)."
    )


def core_missing() -> bool:
    try:
        core_bin()
    except CoreBinaryMissing:
        return True
    return False


def cli(args: list[str], *, stdin: object = None, timeout: float = 30,
        started: Callable[[subprocess.Popen], None] | None = None,
        line: Callable[[str], None] | None = None) -> str:
    """``diplomat-core <args>``'s stdout, with ``stdin`` handed over as JSON; or
    :class:`RuntimeError` saying why not (:class:`CoreBinaryMissing` when there is no
    binary). ``started`` is handed the process, to :func:`stop` it sooner; only such a
    core leaves the caller's process group, which a terminal's Ctrl+C reaches. ``line`` is
    handed each line of stdout as it comes."""
    env = dict(os.environ)
    env.setdefault("DIPLOMAT_CORE", str(core.assets_dir()))
    try:
        proc = subprocess.Popen(  # noqa: S603 — argv is a literal list
            [core_bin(), *args],
            stdin=subprocess.DEVNULL if stdin is None else subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", env=env,
            start_new_session=started is not None,
        )
    except OSError as exc:
        raise RuntimeError(f"diplomat-core could not be run: {exc}") from exc
    if started is not None:
        started(proc)
    lines: list[str] = []
    reader = None
    if line is not None:
        # Out of communicate()'s reach, which would read it whole.
        pipe, proc.stdout = proc.stdout, None

        def read() -> None:
            with pipe:
                for text in pipe:
                    lines.append(text)
                    line(text)

        reader = threading.Thread(target=read, name=f"diplomat-core {args[0]}", daemon=True)
        reader.start()
    try:
        out, err = proc.communicate(None if stdin is None else json.dumps(stdin),
                                    timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        if started is None:
            proc.kill()
        else:
            stop(proc)
        proc.wait()
        raise RuntimeError(f"diplomat-core {args[0]} did not answer within "
                           f"{int(timeout)}s") from exc
    if reader is not None:
        reader.join()
        out = "".join(lines)
    if proc.returncode != 0:
        raise RuntimeError(f"diplomat-core {args[0]} failed: {err.strip()}")
    return out


def stop(proc: subprocess.Popen, *, child_sessions: bool = True) -> None:
    """SIGKILL to the session ``proc`` (:func:`cli`'s ``started``) leads, not just its group,
    and with ``child_sessions`` to each session a child of it leads: Foundation's ``Process``
    starts each of the core's children (``gh``, ``claude``) in a process group of its own,
    and a login-shell probe (``SessionChild``) in a session of its own."""
    sessions = {proc.pid}
    if child_sessions:
        with contextlib.suppress(OSError):
            # Stopped, it starts no child while they are listed.
            os.killpg(proc.pid, signal.SIGSTOP)
        # A child leads its session under its own pid, even before its setsid or after its exit.
        sessions.update(pid for pid, _state, ppid, _sid in _processes() if ppid == proc.pid)
    with contextlib.suppress(OSError):
        os.killpg(proc.pid, signal.SIGKILL)
    for _ in range(50):
        left = [pid for pid, state, _ppid, sid in _processes()
                if sid in sessions and state not in ("Z", "X")]
        if not left:
            return
        for pid in left:
            with contextlib.suppress(OSError):
                os.kill(pid, signal.SIGKILL)
        time.sleep(0.02)


def _processes() -> list[tuple[int, str, int, int]]:
    """``(pid, state, ppid, session)`` of each process; none without ``/proc``."""
    try:
        names = os.listdir("/proc")
    except OSError:
        return []
    out = []
    for name in filter(str.isdigit, names):
        try:
            # Bytes: the 15-byte name can cut a character in two.
            with open(f"/proc/{name}/stat", "rb") as fh:
                state, ppid, _pgrp, session = fh.read().rpartition(b")")[2].split()[:4]
            out.append((int(name), state.decode(), int(ppid), int(session)))
        except (OSError, ValueError):
            continue
    return out


def opencode_session_model() -> str:
    """The model an unpinned OpenCode 2.x spawn names in its session, or "" to leave
    the choice to the service (``AgentModel.openCodeSessionModel``). "" too when the
    core cannot answer: the run still starts, on the service's own pick."""
    try:
        proc = subprocess.run(  # noqa: S603 — argv is a literal list, not a shell string
            [core_bin(), "opencode-session-model"], stdin=subprocess.DEVNULL,
            capture_output=True, encoding="utf-8", timeout=10, check=True)
    except (CoreBinaryMissing, OSError, subprocess.SubprocessError):
        return ""
    return proc.stdout.strip()


def build_prompt(config: dict) -> str:
    """Assemble a prompt by shelling out to diplomat-core. ``config`` is the JSON
    payload whose ``kind`` is ``review`` | ``conflicts`` | ``ci`` | ``audit`` |
    ``issues`` | ``investigate`` | ``command`` | ``command-issue`` | ``slack`` |
    ``comms-classifier``."""
    binary = core_bin()
    env = dict(os.environ)
    env.setdefault("DIPLOMAT_CORE", str(core.assets_dir()))
    try:
        proc = subprocess.run(  # noqa: S603 — argv is a literal list, not a shell string
            [binary, "build-prompt"],
            input=json.dumps(config),
            capture_output=True,
            encoding="utf-8",
            env=env,
            # Prompt assembly is local string work (milliseconds). A bound is mandatory:
            # this runs synchronously on the Qt UI thread (wizard "Spawn") and inside the
            # auto-fix poll worker while `_poll_lock` is held — an unbounded hang (a wedged
            # or misbuilt core binary) would freeze the UI forever or silently no-op
            # every future poll. Every other subprocess in the app is likewise timed.
            timeout=30,
        )
    except subprocess.TimeoutExpired as exc:
        # Surface as RuntimeError, which callers already catch (releasing the poll lock),
        # rather than letting TimeoutExpired escape a Qt slot / wedge the worker.
        raise RuntimeError("diplomat-core timed out assembling the prompt") from exc
    except OSError as exc:
        raise RuntimeError(f"diplomat-core could not be run: {exc}") from exc
    if proc.returncode != 0:
        raise RuntimeError(f"diplomat-core failed: {proc.stderr.strip()}")
    return proc.stdout
