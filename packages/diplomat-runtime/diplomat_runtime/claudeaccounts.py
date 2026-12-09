"""The configured Claude Code accounts and the pure half of choosing between them.

Swift twin: ``DiplomatCore/ClaudeAccounts.swift``. An account is a Claude Code config
directory (``CLAUDE_CONFIG_DIR``) the operator has logged in under.
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import math
import os
import uuid
from dataclasses import dataclass
from pathlib import Path

#: ``~/.diplomat/config.json``: ``[{"name": …, "dir": …}]``. Absent or empty = the
#: default directory alone, and nothing about a spawn changes.
ACCOUNTS_KEY = "claudeAccounts"
STRATEGY_KEY = "claudeAccountStrategy"
CONFIG_DIR_ENV = "CLAUDE_CONFIG_DIR"

#: The one whose 7-day window resets soonest, so what it has left is used before the
#: reset wipes it.
RESET = "reset"
#: The first in the list with room; the rest are fallbacks.
ORDERED = "ordered"
STRATEGIES = (RESET, ORDERED)


@dataclass(frozen=True)
class Account:
    #: "" for Claude Code's default directory, else :attr:`dir` — the key the ledger and
    #: run records name it by. Empty for the default so samples written before accounts
    #: existed continue its line.
    id: str
    name: str
    #: Absolute, ``~`` expanded.
    dir: str

    @property
    def is_default(self) -> bool:
        return not self.id

    @property
    def home(self) -> Path:
        """Where its credentials file and ``projects/`` transcripts live; the default
        account's honours ``DIPLOMAT_CLAUDE_DIR``."""
        if self.is_default:
            from .usagescan import claude_dir
            return claude_dir()
        return Path(self.dir)

    @property
    def state_file(self) -> Path:
        """Claude Code's state file, holding ``hasCompletedOnboarding`` and each folder's
        ``projects[<dir>].hasTrustDialogAccepted``. The default account's sits beside
        its home."""
        return (self.home.parent if self.is_default else self.home) / ".claude.json"

    @property
    def keychain_service(self) -> str:
        """The macOS Keychain item Claude Code keeps this account's token in."""
        if self.is_default:
            return "Claude Code-credentials"
        return "Claude Code-credentials-" + hashlib.sha256(self.dir.encode()).hexdigest()[:8]


@dataclass(frozen=True)
class Reading:
    #: Fraction of the 7-day window unspent, 0..1.
    week_left: float
    #: Epoch seconds the window resets at, when the endpoint said.
    resets_at: float | None


def _default_dir() -> str:
    return os.path.normpath(str(Path.home() / ".claude"))


def _normalized(path: str) -> str:
    return os.path.normpath(path if os.path.isabs(path) else os.path.join(os.getcwd(), path))


def parse(raw: object) -> list[Account]:
    """The ``claudeAccounts`` value parsed: entries without a ``dir`` and repeats of one
    are dropped, a blank ``name`` falls back to the directory's own name."""
    if not isinstance(raw, list):
        return []
    home = _default_dir()
    out: list[Account] = []
    for entry in raw:
        if not isinstance(entry, dict):
            continue
        raw_dir = entry.get("dir")
        if not isinstance(raw_dir, str) or not raw_dir.strip():
            continue
        d = raw_dir.strip()
        if d == "~" or d.startswith("~/"):
            d = str(Path.home()) + d[1:]
        d = _normalized(d)
        acc_id = "" if d == home else d
        if any(a.id == acc_id for a in out):
            continue
        name = entry.get("name")
        name = name.strip() if isinstance(name, str) else ""
        out.append(Account(id=acc_id, name=name or os.path.basename(d) or d, dir=d))
    return out


def _config() -> dict:
    from . import appconfig
    return appconfig.read()


def configured() -> list[Account]:
    """The accounts the operator listed, in their order; empty when none are."""
    return parse(_config().get(ACCOUNTS_KEY))


def all_accounts() -> list[Account]:
    """The accounts in use: the configured ones, else the default directory alone."""
    return configured() or [Account(id="", name="Claude Code", dir=_default_dir())]


def strategy() -> str:
    raw = _config().get(STRATEGY_KEY)
    raw = raw.strip() if isinstance(raw, str) else ""
    return raw if raw in STRATEGIES else RESET


def order(accounts: list[Account], readings: dict[str, Reading],
          strat: str) -> list[Account]:
    """``accounts`` in the order the next task should try them.

    ``ordered`` keeps the list's order. ``reset`` puts the accounts with a reading
    first, soonest reset first (one with no reset time after those with one), then the
    unread ones in list order: an account the probe cannot read is still usable, as the
    budget gate treats it, but it is no evidence of an earlier reset.
    """
    if strat != RESET:
        return list(accounts)
    indexed = list(enumerate(accounts))
    read = sorted((p for p in indexed if p[1].id in readings),
                  key=lambda p: (readings[p[1].id].resets_at
                                 if readings[p[1].id].resets_at is not None else math.inf,
                                 p[0]))
    unread = [p for p in indexed if p[1].id not in readings]
    return [a for _i, a in read + unread]


def shell_prefix(account: Account | None) -> str:
    """What a spawn's inner shell runs ahead of the agent, so it signs in as
    ``account``: ``None`` (no accounts configured) leaves the environment as it was."""
    if account is None:
        return ""
    if account.is_default:
        return f"unset {CONFIG_DIR_ENV}; "
    quoted = "'" + account.dir.replace("'", "'\\''") + "'"
    return f"export {CONFIG_DIR_ENV}={quoted}; "


def apply(account: Account | None, env: dict[str, str]) -> dict[str, str]:
    """``env`` with ``account``'s ``CLAUDE_CONFIG_DIR``, for a ``claude -p`` child."""
    if account is None:
        return env
    out = dict(env)
    if account.is_default:
        out.pop(CONFIG_DIR_ENV, None)
    else:
        out[CONFIG_DIR_ENV] = account.dir
    return out


def current_path() -> Path:
    """Where the front-ends publish the account their last pick chose, for the
    ``claude -p`` calls the core makes (Comms triage, Pipeline rating). Beside the
    activity feed, so a redirect of that for tests covers this too."""
    from . import activity
    return activity._dir() / "claude-account.json"


def publish(account: Account) -> None:
    """Record ``account`` as the one in use. Best-effort; rewritten only on a change."""
    p = current_path()
    try:
        if json.loads(p.read_text()).get("id") == account.id:
            return
    except (OSError, ValueError, AttributeError):
        pass
    try:
        from .atomicjson import write_atomic
        p.parent.mkdir(parents=True, exist_ok=True)
        write_atomic(p, {"id": account.id})
    except OSError:
        pass


def current() -> Account | None:
    """The configured account last published, else the first configured; ``None`` when
    none are configured."""
    listed = configured()
    if not listed:
        return None
    try:
        wanted = json.loads(current_path().read_text()).get("id")
    except (OSError, ValueError, AttributeError):
        return listed[0]
    return next((a for a in listed if a.id == wanted), listed[0])


def _state(account: Account) -> dict | None:
    from .atomicjson import read_object
    return read_object(account.state_file)


def is_set_up(account: Account) -> bool:
    """Whether ``account`` has a state file :func:`trust` can record first-run setup
    done in. One without stops every agent at its theme picker."""
    return _state(account) is not None


def trusts(account: Account, directory: str) -> bool:
    """Whether ``account`` trusts ``directory`` or a folder above it. Claude Code keys
    folders by their physical path, so ``directory`` is read through its symlinks when
    it exists."""
    projects = (_state(account) or {}).get("projects")
    if not isinstance(projects, dict):
        return False
    trusted = {_normalized(key) for key, value in projects.items()
               if isinstance(value, dict) and value.get("hasTrustDialogAccepted") is True}
    path = _normalized(directory)
    try:
        path = os.path.realpath(path, strict=True)
    except OSError:
        pass
    while path not in trusted:
        parent = os.path.dirname(path)
        if parent == path:
            return False
        path = parent
    return True


def trust(directory: str, account: Account | None) -> None:
    """Records ``directory`` trusted and Claude Code's first-run setup done in
    ``account``'s state file (``None``: the default account's), so an agent started in
    ``directory`` stops at neither the trust prompt nor the theme picker. Inside a git
    repo Claude Code ignores trust in any folder above the repo's root, so each folder
    is trusted itself, by its physical path as Claude Code keys it. A missing or
    unreadable file is left alone rather than replaced. Twin of ``ClaudeAccounts.trust``."""
    from .atomicjson import read_object
    acc = account or Account(id="", name="Claude Code", dir=_default_dir())
    path = Path(os.path.realpath(acc.state_file))
    state = read_object(path)
    if state is None:
        return
    key = os.path.realpath(os.path.expanduser(directory))
    projects = state.get("projects")
    projects = projects if isinstance(projects, dict) else {}
    entry = projects.get(key)
    entry = entry if isinstance(entry, dict) else {}
    if entry.get("hasTrustDialogAccepted") is True and state.get("hasCompletedOnboarding") is True:
        return
    entry["hasTrustDialogAccepted"] = True
    projects[key] = entry
    state["projects"] = projects
    state["hasCompletedOnboarding"] = True
    tmp = path.with_name(f"{path.name}.tmp-{os.getpid()}-{uuid.uuid4().hex}")
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(state, fh, indent=2, ensure_ascii=False)
        os.replace(tmp, path)
    except OSError:
        with contextlib.suppress(OSError):
            tmp.unlink()