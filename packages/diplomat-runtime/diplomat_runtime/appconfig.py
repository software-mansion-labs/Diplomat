"""Cross-process app settings — ``~/.diplomat/config.json``.

Nearly every setting belongs to one front-end and lives in that front-end's own
store (``QSettings`` here, ``UserDefaults`` on macOS). A few can't: the repo roots
every spawn ``cd``s into, the cap on how many automatic agents may run here at
once, the four knobs of the spending budget those agents are started against,
which agent CLI a spawn runs (with the model it is pinned to, whether it opens a
window, and the Claude Code accounts it signs in as), and where that agent's GitHub
token is read from. They are what the spawner, the budget gate and the runner in this
package read, and this package imports no Qt, so it has no ``QSettings`` to ask; the
runner and its model are read by the ``diplomat-core`` binary as well, which is a
separate process.

Two more sit with them without needing to: how long a run may go on before the
resolver calls it over, and how long its screen may sit still before it does, which
belong beside the cap they hand bays back to and are read by the ``DIPLOMAT_AGENTS``
dump, a front-end-free path with no store of its own. The memory and disk floors are
read by :mod:`memfloor` and :mod:`diskfloor`, in every process that gates work.
The device-allocator daemon, a Node process, reads more: the terminal spawns
resolve to (published rather than set here), to open its repair agents in, the two
idle limits after which it takes a device back from its agent or shuts down one no
agent holds, how many devices it may have booted at once, and the module its remote
device pool is lent through. The
remote-machines daemon, also Node, reads the machines the operator took out of its
pool, for good or until a time.

So those knobs live in the shared ``~/.diplomat`` tree, the way the ban list and
the activity feed already cross process *and* front-end boundaries. Readers re-read
on use, so a change lands on the next spawn. ``DIPLOMAT_CONFIG`` relocates the file
(tests, self-checks).
"""

from __future__ import annotations

import errno
import json
import math
import os
import time
from pathlib import Path

# The gate's own default + range for the task cap, and the shared atomic writer.
from . import autofix, claudeaccounts
from .atomicjson import read_object, write_atomic

# Keys. Kept in sync with Swift's `AppConfig` (diplomat-platform/macos/Sources/Diplomat/AppConfig.swift).
#: The repo roots, primary first: a JSON array of paths, ``~`` expanded on use.
REPO_ROOTS = "repoRoots"
#: The single root single-repo builds wrote. Read when :data:`REPO_ROOTS` is empty,
#: and dropped by every write of it.
REPO_ROOT = "repoRoot"
AUTO_TASK_LIMIT = "autoTaskLimit"
AUTO_BUDGET_GATE = "autoBudgetGate"
AUTO_BUDGET_CONFIDENCE = "autoBudgetConfidence"
AUTO_BUDGET_FLOOR_PCT = "autoBudgetFloorPct"
#: The floor's twin for an account billed in money — see :func:`auto_budget_reserve_usd`.
AUTO_BUDGET_RESERVE_USD = "autoBudgetReserveUsd"
#: Whether a run that has gone on past the run deadline is called over regardless of
#: what its own evidence says - see :func:`run_deadline`.
RUN_DEADLINE = "runDeadline"
RUN_DEADLINE_HOURS = "runDeadlineHours"
AGENT_QUIET_MINUTES = "agentQuietMinutes"
#: Which agent CLI a spawn runs — see :mod:`runner`, which owns the values.
AGENT_RUNNER = "agentRunner"
#: The model OpenCode and Hermes are pinned to; "" lets that runner pick. A model id,
#: never a credential: those stay in the runner's own provider store.
AGENT_MODEL = "agentModel"
#: The same for Claude Code - see :func:`runner.claude_model`.
CLAUDE_MODEL = "claudeModel"
#: Whether a spawn runs its agent in a detached tmux session rather than a terminal
#: window - see :func:`agent_headless`.
AGENT_HEADLESS = "agentHeadless"
#: Where a spawned agent's ``GH_TOKEN`` is read from, by name only: the macOS Keychain
#: service of a generic password, and on Linux a file path. The token itself never
#: enters this file — see :func:`review.token_export`.
AGENT_TOKEN_KEYCHAIN_ITEM = "agentTokenKeychainItem"
AGENT_TOKEN_FILE = "agentTokenFile"
#: The terminal this front-end's spawns resolve to, published for the device-allocator
#: daemon to open its repair agents in (``device-allocator/src/terminal.js``). Written,
#: never read here: the choice itself stays in the front-end's own store.
SPAWN_TERMINAL = "spawnTerminal"
#: Minutes a booted device no agent holds may show no change on its screen before the
#: device-allocator daemon shuts it down; 0 never does. Read on each idle sweep.
DEVICE_IDLE_FREE_MINUTES = "deviceIdleFreeMinutes"
#: Minutes a device an agent holds may show no change on its screen before the daemon
#: takes it back, after which it counts as free; 0 never does.
DEVICE_IDLE_LEASED_MINUTES = "deviceIdleLeasedMinutes"
#: The most devices the daemon has booted at once, simulators and emulators together, leased
#: or not.
DEVICE_MAX_RUNNING = "deviceMaxRunning"
#: Whether the daemon also holds a boot back while this machine is busy
#: (``device-allocator/src/limits.js``).
DEVICE_LIMITS_FOLLOW_LOAD = "deviceLimitsFollowLoad"
#: Path to the module that lends the device-allocator daemon devices from a remote
#: device pool (``~`` allowed); absent = no remote pool. Re-read by the daemon on
#: every request.
DEVICE_REMOTE_PROVIDER = "deviceRemoteProvider"

#: Target or host names (case-insensitive) the remote-machines daemon never contacts.
REMOTE_MACHINE_EXCLUDE = "remoteMachineExclude"
#: ``{name: ISO-8601 instant}``: machines the remote-machines daemon still reads but
#: offers no agent until then.
REMOTE_MACHINE_EXCLUDE_UNTIL = "remoteMachineExcludeUntil"
#: ``{name: text}``: the operator's note on a machine, which agents read in ``list-machines``.
REMOTE_MACHINE_NOTES = "remoteMachineNotes"
#: ARM's share, in percent, of the remote-machines daemon's ranking weight: an ARM
#: machine's spare cores count this much, any other's the rest. Only reorders machines.
REMOTE_MACHINE_ARM_BIAS = "remoteMachineArmBias"

#: Beside the config: the Diplomacy Network switch as the config was last read.
SWITCH_RECORD = "network-switch.json"
#: Seconds a config that was there may be gone and still be one being saved: the
#: Diplomacy Network daemon's own tolerance, ``CONFIG_UNREADABLE_POLLS`` reads
#: ``CONFIG_POLL_MS`` apart. Twin of ``NetworkSettings.configGoneGrace``.
CONFIG_GONE_GRACE_S = 5.0

DEFAULT_DEVICE_IDLE_FREE_MINUTES = 5
MAX_DEVICE_IDLE_FREE_MINUTES = 60
DEFAULT_DEVICE_IDLE_LEASED_MINUTES = 30
MAX_DEVICE_IDLE_LEASED_MINUTES = 240
DEFAULT_DEVICE_MAX_RUNNING = 5
MIN_DEVICE_MAX_RUNNING = 1
MAX_DEVICE_MAX_RUNNING = 10
DEFAULT_REMOTE_MACHINE_ARM_BIAS = 70
MAX_REMOTE_MACHINE_ARM_BIAS = 100
MIN_RUN_DEADLINE_HOURS = 1
MAX_RUN_DEADLINE_HOURS = 72
MIN_AGENT_QUIET_MINUTES = 5
MAX_AGENT_QUIET_MINUTES = 240


def path() -> Path:
    env = os.environ.get("DIPLOMAT_CONFIG")
    if not env:
        return Path.home() / ".diplomat" / "config.json"
    try:
        return Path(env).expanduser()
    except RuntimeError:  # e.g. "~nosuchuser/..." — no home to expand; use it verbatim
        return Path(env)


def read() -> dict:
    """The whole file, or ``{}`` when it's absent, unreadable or not a JSON object —
    a truncated or hand-edited file must degrade to defaults, never break a spawn."""
    data = read_known()
    return {} if data is None else data


_unreadable_reads = 0
_read_paths: set[str] = set()
#: Path → when a config that was there was first found gone, on :data:`_clock`.
_gone_since: dict[str, float] = {}
_forgotten = 0
_clock = time.monotonic


def unreadable_reads() -> int:
    """How many reads in this process found the file unknown (:func:`read_known`). One
    that moved between two looks at it means a setting read in between was a default,
    the file being caught in a rewrite, however it reads at either look."""
    return _unreadable_reads


def _load() -> tuple[dict | None, bool]:
    """The file as a JSON object, else ``None``; and whether there is no file."""
    try:
        data = json.loads(path().read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None, True
    except (OSError, ValueError):
        return None, False
    return (data if isinstance(data, dict) else None), False


def _was_there(where: Path) -> bool:
    return (str(where) in _read_paths
            or (read_object(where.with_name(SWITCH_RECORD)) or {}).get("config") == str(where))


def forgotten_configs() -> int:
    return _forgotten


def _forget(where: Path) -> None:
    """From now on ``where`` reads as never there."""
    global _forgotten
    record = where.with_name(SWITCH_RECORD)
    if (read_object(record) or {}).get("config") == str(where):
        try:
            record.unlink()
        except FileNotFoundError:
            pass
        except OSError:
            return  # a record that stays keeps the config unknown: try again next read
    _read_paths.discard(str(where))
    _gone_since.pop(str(where), None)
    _forgotten += 1


def read_known() -> dict | None:
    """The whole file, ``{}`` when there is none and never was, or ``None``: one is
    there and cannot be read as a JSON object, or one was there and has been gone for
    less than :data:`CONFIG_GONE_GRACE_S` - an editor that saves by renaming a new file
    into place leaves none for a moment. Gone longer, it reads as never there. ``None``
    says nothing: a caller that must not take a default for an answer keeps what it
    last read."""
    global _unreadable_reads
    where = path()
    data, absent = _load()
    if data is not None:
        _read_paths.add(str(where))
        _gone_since.pop(str(where), None)
        return data
    if absent and _was_there(where):
        since = _gone_since.setdefault(str(where), _clock())
        if _clock() - since >= CONFIG_GONE_GRACE_S:
            _forget(where)
    if absent and not _was_there(where):
        return {}
    _unreadable_reads += 1
    return None


def unreadable_note() -> str:
    return (f"{path()} cannot be read as settings: nothing is saved over it, and the "
            "Diplomacy Network switch stays as it was last read")


def gone_note() -> str:
    return f"{path()} is gone: settings are the defaults"


def _editable() -> dict:
    """The file's keys, for a read-modify-write. Raises ``OSError`` for a file that is
    there and cannot be parsed: a write would drop every key it holds."""
    data, absent = _load()
    if data is None and not absent:
        raise OSError(errno.EINVAL,
                      "the settings file cannot be read, and is not written over",
                      str(path()))
    return data or {}


def get(key: str, default: str = "") -> str:
    value = read().get(key, default)
    return value if isinstance(value, str) else default


def get_int(key: str, default: int) -> int:
    """One integer key, or ``default`` when it's absent or isn't one.

    ``bool`` is excluded explicitly: it is a subclass of ``int`` in Python, so a
    hand-edited ``true`` would otherwise read back as the number 1 and quietly
    become a real cap of one agent."""
    value = read().get(key)
    if isinstance(value, bool) or not isinstance(value, int):
        return default
    return value


def set_value(key: str, value: str) -> None:
    """Read-modify-write one key (empty value removes it), atomically, so a process
    reading concurrently never sees a torn file. Keys the file already holds survive
    the write. A file that is there and cannot be parsed is not written over: this
    raises ``OSError``, as every setter here does (:func:`_editable`)."""
    data = _editable()
    if value:
        data[key] = value
    else:
        data.pop(key, None)
    write_atomic(path(), data)


def get_list(key: str) -> list:
    """One array key, or ``[]`` when it's absent or isn't one."""
    value = read().get(key)
    return value if isinstance(value, list) else []


def get_dict(key: str) -> dict:
    """One object key, or ``{}`` when it's absent or isn't one."""
    value = read().get(key)
    return value if isinstance(value, dict) else {}


def set_list(key: str, value: list) -> None:
    """:func:`set_value` for an array: empty removes the key."""
    data = _editable()
    if value:
        data[key] = list(value)
    else:
        data.pop(key, None)
    write_atomic(path(), data)


def set_dict(key: str, value: dict) -> None:
    """:func:`set_value` for an object: empty removes the key."""
    data = _editable()
    if value:
        data[key] = dict(value)
    else:
        data.pop(key, None)
    write_atomic(path(), data)


def repo_roots() -> list[str]:
    """The repo roots as stored, blank entries dropped: :data:`REPO_ROOTS`, else the
    legacy :data:`REPO_ROOT`, else none."""
    data = read()
    roots = data.get(REPO_ROOTS)
    if isinstance(roots, list):
        kept = [p.strip() for p in roots if isinstance(p, str) and p.strip()]
        if kept:
            return kept
    legacy = data.get(REPO_ROOT)
    return [legacy.strip()] if isinstance(legacy, str) and legacy.strip() else []


def set_repo_roots(paths: list[str]) -> None:
    """Store the repo roots (none removes the key), dropping the legacy
    :data:`REPO_ROOT` in the same write so it can never shadow a later clear."""
    data = _editable()
    kept = [p.strip() for p in paths if p.strip()]
    if kept:
        data[REPO_ROOTS] = kept
    else:
        data.pop(REPO_ROOTS, None)
    data.pop(REPO_ROOT, None)
    write_atomic(path(), data)


def claude_accounts() -> list[dict]:
    """The Claude Code accounts as stored (:data:`claudeaccounts.ACCOUNTS_KEY`): each
    ``{"name", "dir"}`` as typed, entries with no directory dropped."""
    out = []
    for entry in get_list(claudeaccounts.ACCOUNTS_KEY):
        where = entry.get("dir") if isinstance(entry, dict) else None
        if not isinstance(where, str) or not where.strip():
            continue
        name = entry.get("name")
        out.append({"name": name if isinstance(name, str) else "", "dir": where})
    return out


def set_claude_accounts(entries: list[dict]) -> None:
    """Store the Claude Code accounts (none removes the key)."""
    set_list(claudeaccounts.ACCOUNTS_KEY,
             [{"name": e["name"].strip(), "dir": e["dir"].strip()}
              for e in entries if e["dir"].strip()])


def get_bool(key: str, default: bool) -> bool:
    """One boolean key, or ``default`` when it's absent or isn't one. A number is
    NOT accepted: ``1`` in a hand-edited file is as likely to be a stray count as an
    intended "on", and every consumer here has a safe default to fall back to."""
    value = read().get(key)
    return value if isinstance(value, bool) else default


def set_int(key: str, value: int) -> None:
    """Read-modify-write one integer key, atomically — :func:`set_value` for a
    number, which has no "empty means remove" spelling of its own."""
    data = _editable()
    data[key] = int(value)
    write_atomic(path(), data)


def set_bool(key: str, value: bool) -> None:
    """:func:`set_int` for a flag."""
    data = _editable()
    data[key] = bool(value)
    write_atomic(path(), data)


def set_float(key: str, value: float) -> None:
    """:func:`set_int` for a fractional number (the budget floor is a percentage
    the UI offers in half-steps)."""
    data = _editable()
    data[key] = float(value)
    write_atomic(path(), data)


def get_float(key: str, default: float) -> float:
    """One numeric key as a float, or ``default`` when it's absent, isn't a number,
    or is one no arithmetic can use. ``bool`` is excluded for the reason
    :func:`get_int` excludes it; an int is accepted, since 20 and 20.0 are the same
    percentage and only one of them survives a hand edit."""
    value = read().get(key)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return default
    return float(value) if math.isfinite(value) else default


def auto_task_limit() -> int:
    """How many automatic agents this device will run at once, clamped to the range
    the Settings stepper offers.

    Resolved here rather than at each caller because there are two, in different
    processes: the applet's own dispatch gate and the ``DIPLOMAT_AGENTS`` dump. A cap
    the two disagree on is not a cap."""
    return autofix.clamp_auto_task_limit(
        get_int(AUTO_TASK_LIMIT, autofix.DEFAULT_AUTO_TASK_LIMIT)
    )


def _whole(key: str, default: int, least: int, most: int) -> int:
    """Read as a float so that ``2.0`` is 2 and ``2.5`` is no value. Twin of
    ``AppConfig.whole``."""
    value = get_float(key, math.nan)
    return int(value) if value.is_integer() and least <= value <= most else default


def run_deadline_hours() -> int:
    from . import agentstate

    return _whole(RUN_DEADLINE_HOURS, int(agentstate.RUN_DEADLINE // 3600),
                  MIN_RUN_DEADLINE_HOURS, MAX_RUN_DEADLINE_HOURS)


def run_deadline() -> float | None:
    """How long a run may go on before the resolver calls it over whatever else it sees,
    in seconds, or ``None`` when the operator has that backstop switched off (Settings →
    Give up on an automatic task).

    The knob is a switch and the duration is :func:`run_deadline_hours`; resolving the
    two into one answer here is what keeps every caller - both applets' ticks and the
    ``DIPLOMAT_AGENTS=1`` dump - from pairing them differently.
    """
    return run_deadline_hours() * 3600.0 if get_bool(RUN_DEADLINE, True) else None


def agent_quiet_minutes() -> int:
    """How long a run's screen may sit still before it is called over."""
    from . import agentstate

    return _whole(AGENT_QUIET_MINUTES, int(agentstate.QUIET_TIMEOUT // 60),
                  MIN_AGENT_QUIET_MINUTES, MAX_AGENT_QUIET_MINUTES)


def agent_quiet() -> float:
    return agent_quiet_minutes() * 60.0


def agent_headless() -> bool:
    """Whether spawns are asked to run headless (Settings → Where agents run);
    :func:`review.detaches` decides whether one can."""
    return get_bool(AGENT_HEADLESS, False)


def auto_budget_gate() -> bool:
    """Whether automatic work is held back when there is too little left to afford
    it — of the rate-limit window, or of the money an account billed in money has
    (Settings → PR AUTO-FIX). Lives here, not in a front-end's own store, because
    its reader is :mod:`autobudget`, which has no front-end store to ask."""
    return get_bool(AUTO_BUDGET_GATE, True)


def auto_budget_confidence() -> int:
    """The confidence level of the bound a task must fit under before the gate starts
    one, as a percentage, snapped to a level with a quantile behind it."""
    return autofix.clamp_budget_confidence(
        get_int(AUTO_BUDGET_CONFIDENCE, autofix.DEFAULT_BUDGET_CONFIDENCE)
    )


def auto_budget_floor_pct() -> float:
    """The share of the 7-day rate-limit window to keep in hand while the ledger is too
    thin to price a task."""
    return autofix.clamp_budget_floor_pct(
        get_float(AUTO_BUDGET_FLOOR_PCT, autofix.DEFAULT_BUDGET_FLOOR_PCT)
    )


def auto_budget_reserve_usd() -> float:
    """The same, in dollars, for a machine whose agents are billed in money: what to
    keep on the account while the ledger is too thin to price a task. Separate from
    the floor above because the two cannot be one knob — a percentage of a credit
    balance is a percentage of whatever was last topped up, and a percentage is the
    only form a rate limit is ever published in."""
    return autofix.clamp_budget_reserve_usd(
        get_float(AUTO_BUDGET_RESERVE_USD, autofix.DEFAULT_BUDGET_RESERVE_USD)
    )


def clamp_device_idle_minutes(value: int, maximum: int) -> int:
    """An idle limit held inside the range its Settings slider offers. The daemon
    honours any non-negative number a hand edit leaves, so this bounds only what the
    UI shows and writes."""
    return max(0, min(maximum, value))


def _device_idle_minutes(key: str, default: int, maximum: int) -> int:
    value = get_int(key, default)
    return default if value < 0 else clamp_device_idle_minutes(value, maximum)


def device_idle_free_minutes() -> int:
    """:data:`DEVICE_IDLE_FREE_MINUTES` for Settings to show: anything but a
    non-negative integer reads as the default."""
    return _device_idle_minutes(DEVICE_IDLE_FREE_MINUTES,
                                DEFAULT_DEVICE_IDLE_FREE_MINUTES,
                                MAX_DEVICE_IDLE_FREE_MINUTES)


def device_idle_leased_minutes() -> int:
    """:func:`device_idle_free_minutes` for :data:`DEVICE_IDLE_LEASED_MINUTES`."""
    return _device_idle_minutes(DEVICE_IDLE_LEASED_MINUTES,
                                DEFAULT_DEVICE_IDLE_LEASED_MINUTES,
                                MAX_DEVICE_IDLE_LEASED_MINUTES)


def device_max_running() -> int:
    return _whole(DEVICE_MAX_RUNNING, DEFAULT_DEVICE_MAX_RUNNING, MIN_DEVICE_MAX_RUNNING,
                  MAX_DEVICE_MAX_RUNNING)


def device_limits_follow_load() -> bool:
    return get_bool(DEVICE_LIMITS_FOLLOW_LOAD, False)


def clamp_remote_machine_arm_bias(value: float) -> int:
    """The bias held to 0-100, as the daemon clamps it, in the whole percent the
    slider shows."""
    return round(max(0.0, min(MAX_REMOTE_MACHINE_ARM_BIAS, value)))


def remote_machine_arm_bias() -> int:
    """:data:`REMOTE_MACHINE_ARM_BIAS` as the daemon reads it: anything but a finite
    number is the default."""
    return clamp_remote_machine_arm_bias(
        get_float(REMOTE_MACHINE_ARM_BIAS, DEFAULT_REMOTE_MACHINE_ARM_BIAS))
