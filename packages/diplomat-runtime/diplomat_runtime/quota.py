"""How much of the Claude 7-day rate-limit window is left — the other half of the
telemetry sample.

A GET against the OAuth usage endpoint (the same data Claude Code's ``/usage``
screen shows) using the OAuth access token Claude Code already holds, converted
to the fraction of the window still unspent. The endpoint's budget is per account
and every Claude Code session on the machine spends it, so a caller that can
afford to wait retries the throttled attempts (``insist``). That, paired with the token
counters from :mod:`usagescan`, is what lets the Telemetry screen say a task cost
a *share of the limit* rather than an unanchored token count: Anthropic publishes
a utilization percentage and never a token budget, and the budget is dynamic, so
the window has to be priced from what actually happened (:func:`telemetry.calibrate`).

Every Claude Code account (:func:`claudeaccounts.all_accounts`) is probed on its own,
with its own cache.

``DIPLOMAT_QUOTA_PROBE=0`` disables it (the tests run offline and deterministic);
``DIPLOMAT_CLAUDE_DIR`` moves where the default account's credentials are read from.
"""

from __future__ import annotations

import getpass
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path
from typing import NamedTuple

from . import claudeaccounts, promptcore
from .claudeaccounts import Account, Reading
from .comms import _LOGIN_SHELL_SECS

_USAGE_URL = "https://api.anthropic.com/api/oauth/usage"
_BETA = "oauth-2025-04-20"
_TIMEOUT_SECS = 4.0

#: How old a reading may be before a caller probes again rather than taking it. An
#: insisting caller's retries are inside the probe this gates, and pace themselves.
_TTL_SECS = 55.0
#: Faster retry while there is no good reading yet, so a transient failure at
#: startup doesn't leave the gate blind for a full TTL.
_RETRY_SECS = 10.0
#: The extra attempts an *insisting* caller makes once the first fails, and the
#: wait between them: six attempts over two and a half minutes.
#:
#: On a machine running several Claude Code sessions a single attempt is refused
#: (HTTP 429) more often than it succeeds, which is what leaves most of the telemetry
#: ledger's readings missing and the quota chart in fragments. The bucket was seen
#: refilling on a roughly two-minute cycle, so the waits are even rather than
#: doubling: what decides whether an attempt lands is how soon after a refill it
#: arrives.
_INSIST_ATTEMPTS = 5
_INSIST_WAIT_SECS = 30.0

#: Per account id: (last attempt, last good, week fraction, when that week resets).
#: Wall-clock times: the window is spent elsewhere while this machine is suspended,
#: which :func:`time.monotonic` does not count.
_caches: dict[str, dict] = {}
#: How many probe rounds have been made, and how many came back with a reading.
#: ``autofix.budget_decide`` SKIPS a ceiling with no reading and calls one with none
#: affordable, so a probe that stops answering does not gate less — it stops gating,
#: and nothing else on the machine looks wrong. Hence the ratio.
_probes: dict = {"rounds": 0, "readings": 0}
#: The accounts of one insisting call are probed on threads of their own.
_probes_lock = threading.Lock()
#: How long a last-good reading keeps answering through failures, for a caller that
#: does not insist, before the probe admits it doesn't know.
_KEEP_SECS = 1800.0
#: How often an insisting caller may have Claude Code refresh one account's expired
#: login (:func:`_refresh_if_expired`), and how long one refresh may take.
_LOGIN_REFRESH_SECS = 3600.0
_LOGIN_REFRESH_TIMEOUT_SECS = 60.0


def probe_enabled() -> bool:
    return os.environ.get("DIPLOMAT_QUOTA_PROBE", "1") != "0"


def _reset_cache() -> None:
    """Test hook: forget any cached reading, and any memory of having probed."""
    _caches.clear()
    _probes.update(rounds=0, readings=0)


def probe_stats() -> tuple[int, int]:
    """``(probe rounds made, rounds that came back with a reading)``, over every
    account."""
    return _probes["rounds"], _probes["readings"]


def _claude_dir():
    from .usagescan import claude_dir

    return claude_dir()


class Credential(NamedTuple):
    """One stored OAuth credential, and when Claude Code wrote that it expires (epoch
    seconds)."""

    token: str
    expires_at: float | None


def _credential_in(raw: object) -> Credential | None:
    """The ``claudeAiOauth`` access token and expiry (epoch milliseconds) inside a
    credentials blob."""
    if not isinstance(raw, dict):
        return None
    oauth = raw.get("claudeAiOauth") or {}
    token = oauth.get("accessToken")
    if not isinstance(token, str) or not token:
        return None
    expires = oauth.get("expiresAt")
    timed = isinstance(expires, (int, float)) and not isinstance(expires, bool)
    return Credential(token, expires / 1000 if timed else None)


def _oauth_tokens() -> list[str]:
    """The default account's tokens (:func:`_credentials_in`)."""
    return _tokens_in(_claude_dir(), "Claude Code-credentials")


def _account_tokens(account: Account) -> list[str]:
    if account.is_default:
        return _oauth_tokens()
    return _tokens_in(account.home, account.keychain_service)


def login_expired(account: Account, now: float | None = None) -> bool:
    """Whether every credential ``account`` holds is past its expiry."""
    held = _credentials_in(account.home, account.keychain_service)
    now = time.time() if now is None else now
    return bool(held) and all(c.expires_at is not None and c.expires_at <= now for c in held)


def signed_in(account: Account) -> bool:
    """Whether ``account`` holds any credentials. One without opens Claude Code's
    login screen instead of working; one whose token was refused still works, as Claude
    Code refreshes it."""
    return bool(_account_tokens(account))


def _tokens_in(home: Path, service: str) -> list[str]:
    return [c.token for c in _credentials_in(home, service)]


def _credentials_in(home: Path, service: str) -> list[Credential]:
    """Claude Code's OAuth credentials to try, in order: the credentials file it
    writes (Linux, and any explicit ``DIPLOMAT_CLAUDE_DIR`` sandbox), then the macOS
    login Keychain. Re-read per probe because Claude Code refreshes them as it runs.

    A LIST rather than the first one found, because the two sources drift apart and
    the file is the one that goes stale: on macOS Claude Code refreshes the Keychain
    item and never rewrites a ``.credentials.json`` an older login left behind. Asking
    only the file pins the probe to a dead credential for as long as that file exists,
    which is not a loud failure — ``autofix.budget_decide`` skips a ceiling it cannot
    read, so the dispatch budget just stops gating. Four days of it here, ending in a
    night of agents dispatched into an exhausted weekly window.

    The file stays FIRST, so pointing ``DIPLOMAT_CLAUDE_DIR`` at a fixture decides the
    probe's answer rather than being shadowed by the real login Keychain.
    """
    out: list[Credential] = []
    try:
        raw = json.loads((home / ".credentials.json").read_text(encoding="utf-8"))
        found = _credential_in(raw)
        if found:
            out.append(found)
    except (OSError, ValueError, AttributeError):
        pass
    if sys.platform == "darwin":
        # Under Claude Code's own account first: without ``-a``, ``security`` answers
        # with whichever same-named item it meets first, and an empty one under
        # account "unknown" blinded every probe here for a week.
        for scope in (["-a", getpass.getuser()], []):
            try:
                proc = subprocess.run(  # noqa: S603 — fixed argv, reads the user's own item
                    ["security", "find-generic-password", *scope,
                     "-s", service, "-w"],
                    capture_output=True, text=True, timeout=_TIMEOUT_SECS, check=False)
                found = _credential_in(json.loads(proc.stdout.strip() or "{}"))
                if found and all(c.token != found.token for c in out):
                    out.append(found)
            except (OSError, ValueError, AttributeError, subprocess.SubprocessError):
                pass
    return out


#: What :func:`_fetch` answers for a token the endpoint refused, which it will refuse
#: again: an expired one, which only a refresh renews (:func:`_refresh_if_expired`).
REFUSED = "refused"


def _fetch(token: str) -> dict | str | None:
    """One GET with one token: the payload, :data:`REFUSED` for a 4xx other than a
    throttle (429), and None for any other failure (a 429, a 5xx, no answer, a body
    that isn't an object): those may clear by the next attempt."""
    req = urllib.request.Request(_USAGE_URL, headers={
        "Authorization": f"Bearer {token}",
        "anthropic-beta": _BETA,
        "Content-Type": "application/json",
    })
    try:
        with urllib.request.urlopen(req, timeout=_TIMEOUT_SECS) as resp:  # noqa: S310
            raw = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        return REFUSED if 400 <= exc.code < 500 and exc.code != 429 else None
    except Exception:  # noqa: BLE001 — a probe failure must never take a poll down
        return None
    return raw if isinstance(raw, dict) else None


def _fraction_left(window: object) -> float | None:
    """The unspent fraction of one window from its ``utilization`` percent.
    Clamped to [0, 1]: utilization can exceed 100 during a burst, and a negative
    fraction would show up as a negative task cost."""
    if not isinstance(window, dict):
        return None
    util = window.get("utilization")
    if not isinstance(util, (int, float)) or isinstance(util, bool):
        return None
    return round(max(0.0, min(1.0, 1.0 - float(util) / 100.0)), 4)


def _week_fraction(payload: object) -> float | None:
    """The reading in one usage payload. Only ``seven_day``: the endpoint answers
    ``five_hour: null``, so a reading keyed on it is never taken."""
    return _fraction_left(payload.get("seven_day")) if isinstance(payload, dict) else None


#: An ISO 8601 instant with a zone, any fraction of a second dropped:
#: ``2026-12-08T07:00:00.323287+00:00``.
_INSTANT = re.compile(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?(Z|[+-]\d{2}:\d{2})")


def _resets_at(payload: object) -> float | None:
    """When the 7-day window of one usage payload resets, in whole epoch seconds."""
    window = payload.get("seven_day") if isinstance(payload, dict) else None
    raw = window.get("resets_at") if isinstance(window, dict) else None
    match = _INSTANT.fullmatch(raw.strip()) if isinstance(raw, str) else None
    if match is None:
        return None
    zone = "+00:00" if match.group(2) == "Z" else match.group(2)
    try:
        return datetime.fromisoformat(match.group(1) + zone).timestamp()
    except ValueError:
        return None


def _first() -> Account:
    return claudeaccounts.all_accounts()[0]


def _cache_of(account: Account) -> dict:
    # "final": the last attempt failed in a way no retry can fix.
    return _caches.setdefault(account.id, {"attempt": 0.0, "good": 0.0, "week": None,
                                           "resets": None, "final": False,
                                           "login_refresh": 0.0})


def _attempt(now: float, account: Account | None = None) -> bool:
    """One round of the probe, folded into the cache. True when it came back with a
    reading. ``account`` defaults to the first of :func:`claudeaccounts.all_accounts`.

    Every credential is tried until one answers: "the token was refused" and "the
    account has no reading" are the same silence to every caller above, and only this
    loop can tell them apart. It stops at the first that yields a window, so the extra
    request is spent only where the probe was already failing.
    """
    account = account or _first()
    cache = _cache_of(account)
    cache["attempt"] = now
    tokens = _account_tokens(account)
    if not tokens:
        cache["final"] = True
        return False   # nothing to ask with: not a round, and not a refusal
    with _probes_lock:
        _probes["rounds"] += 1
    # A refused token or an answer without the window will not change on a retry.
    settled = 0
    for token in tokens:
        payload = _fetch(token)
        week = _week_fraction(payload)
        if week is None:
            settled += payload == REFUSED or isinstance(payload, dict)
            continue
        cache.update(good=now, week=week, resets=_resets_at(payload), final=False)
        with _probes_lock:
            _probes["readings"] += 1
        return True
    cache["final"] = settled == len(tokens)
    return False


def _refresh_if_expired(cache: dict, account: Account, now: float) -> None:
    """An account no agent has run on for hours holds an expired token, which Claude
    Code renews only when it next runs there: have it refresh the login, at most once
    per :data:`_LOGIN_REFRESH_SECS`. Silent on failure; the attempt after it tells."""
    if now - cache["login_refresh"] < _LOGIN_REFRESH_SECS or not login_expired(account):
        return
    cache["login_refresh"] = now
    ask = {"dir": "" if account.is_default else account.dir,
           "timeoutSecs": _LOGIN_REFRESH_TIMEOUT_SECS}
    try:
        promptcore.cli(["claude-login-refresh"], stdin=ask,
                       timeout=_LOGIN_REFRESH_TIMEOUT_SECS + _LOGIN_SHELL_SECS + 5)
    except RuntimeError:
        pass


def _fresh(cache: dict, now: float) -> bool:
    return cache["week"] is not None and now - cache["good"] < _TTL_SECS


def week_left(*, insist: bool = False) -> float | None:
    """What :func:`reading` has left of the first account's window."""
    got = reading(_first(), insist=insist)
    return got.week_left if got is not None else None


def readings(*, insist: bool = False, probe: bool = True) -> dict[str, Reading]:
    """:func:`reading` for every account, by id; one with no reading is left out.

    An insisting call probes the accounts at once, so one account's refusals do not
    age another's reading past the TTL."""
    accounts = claudeaccounts.all_accounts()
    if insist and len(accounts) > 1:
        with ThreadPoolExecutor(max_workers=len(accounts)) as pool:
            got = list(pool.map(lambda a: reading(a, insist=True), accounts))
    else:
        got = [reading(a, insist=insist, probe=probe) for a in accounts]
    return {a.id: r for a, r in zip(accounts, got) if r is not None}


def reading(account: Account, *, insist: bool = False,
            probe: bool = True) -> Reading | None:
    """``account``'s 7-day window: the unspent fraction and when it resets, or None
    when unavailable (probe disabled, no credentials, or offline past the keep window,
    or past the TTL for a caller that insists). Never raises.

    ``insist`` keeps trying (:data:`_INSIST_ATTEMPTS`) after a throttled or failed
    attempt, so the call blocks for up to two and a half minutes of waits plus the
    attempts, each connect and read up to :data:`_TIMEOUT_SECS`, and before them a
    refresh of an expired login (:func:`_refresh_if_expired`); a refused token or
    an answer without the window ends it at once. It is for a
    caller with its own long cadence and nobody waiting on it — the telemetry sample,
    which gets one turn every 15 minutes and leaves a hole in the ledger if it comes
    back empty. A caller gating a dispatch takes the single attempt: a stale reading
    now beats a fresh one after the agent should have started.

    An insisting caller gets only a reading under :data:`_TTL_SECS` old: the sample
    is stamped when it is written, and the screen dates its reading by that stamp.

    ``probe=False`` answers from the cache alone, for a caller on the UI thread.
    """
    if not probe_enabled():
        return None
    cache = _cache_of(account)
    now = time.time()
    interval = _TTL_SECS if cache["week"] is not None else _RETRY_SECS
    if probe and ((insist and not _fresh(cache, now)) or cache["attempt"] == 0.0
                  or now - cache["attempt"] >= interval):
        if insist:
            _refresh_if_expired(cache, account, now)
            now = time.time()
        # No token, and every token refused or answered, are what retrying cannot fix.
        if not _attempt(now, account) and insist and not cache["final"]:
            for _ in range(_INSIST_ATTEMPTS):
                time.sleep(_INSIST_WAIT_SECS)
                t = time.time()
                # Another caller's probe may have answered meanwhile.
                if _fresh(cache, t) or _attempt(t, account) or cache["final"]:
                    break
        now = time.time()
    if cache["week"] is not None and now - cache["good"] > _KEEP_SECS:
        cache["week"] = None  # stale beyond trust
    if cache["week"] is None or (insist and not _fresh(cache, now)):
        return None
    return Reading(week_left=cache["week"], resets_at=cache["resets"])
