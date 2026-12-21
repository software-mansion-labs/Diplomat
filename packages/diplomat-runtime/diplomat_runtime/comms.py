"""Comms, the Slack watcher, as the Linux front-end reaches it.

Everything Comms decides is ``DiplomatCore``, reached through the ``diplomat-core`` CLI
(``comms-tick``, ``comms-auth``, ``comms-feed``, ``comms-effect``), which reaches Slack
under Claude Code's own Slack login. What lives here is what the CLI cannot do for this
process: appending the front-end's own lines (``action``, ``started``, ``finished``) to
the log the CLI folds.

Stdlib-only, like the rest of the runtime.
"""

from __future__ import annotations

import fcntl
import json
import math
import os
from datetime import datetime, timezone
from pathlib import Path

from . import core, promptcore

#: A Slack token that overrides Claude Code's login in the core (``SlackToken``). Every
#: agent spawn unsets it (:func:`review.spawn_env`), and the core strips it from the
#: processes it starts.
TOKEN_ENV = "DIPLOMAT_SLACK_TOKEN"

#: A ping's outcome when its run never started (``Store.commsNeverStartedOutcome`` on
#: macOS).
NEVER_STARTED = "its agent never started, so nothing ran"


def never_started(item: dict) -> bool:
    return str(item.get("outcome") or "").startswith(NEVER_STARTED)


#: A ping's outcome when the Diplomacy Network gave its run up with its attempts used
#: (``Store.commsNetworkFailedOutcome``).
NETWORK_FAILED = "its run on the Diplomacy Network failed"


#: A ping's outcome once a retry of a run that never started (or of work that left the
#: queue) starts (``Store.commsRetriedOutcome``).
RETRIED = "started on a later attempt"

#: A ping's outcome when the monitor find it took left the queue unrun and nothing here
#: can put it back (``Store.commsLeftQueueOutcome``).
LEFT_QUEUE = "its queued task left the queue before it ran"


def left_queue(item: dict) -> bool:
    return str(item.get("outcome") or "").startswith(LEFT_QUEUE)


#: Starts the reason of the ``none`` a banned sender's message gets in place of a triage
#: (``CommsWatch.bannedPrefix``).
BANNED_PREFIX = "sender banned: "
#: Ends that reason when the sender was caught in the same tick, not on the list
#: (``CommsWatch.caughtSuffix``).
CAUGHT_SUFFIX = " was caught injecting in this poll, so this was not triaged"


def from_banned_sender(decision: dict | None) -> bool:
    return str((decision or {}).get("reason") or "").startswith(BANNED_PREFIX)


def unstarted(item: dict) -> bool:
    """Twin of ``Store.commsUnstarted``: a ping whose last run never started is waiting
    for one again."""
    return not item.get("finishedAt") and (not item.get("startedAt") or never_started(item))


def comms_dir() -> Path:
    """Must match ``CommsLog.dir``: the lines written here land in the file the CLI
    folds."""
    env = os.environ.get("DIPLOMAT_COMMS_DIR")
    return Path(os.path.expanduser(env)) if env else Path.home() / ".diplomat" / "comms"


def events_path() -> Path:
    return comms_dir() / "events.jsonl"


def reports_dir() -> Path:
    return comms_dir() / "reports"


# MARK: - tunables (assets/comms.json)


def tunables() -> dict:
    try:
        return core.comms()
    except core.CoreError:
        return {}


#: A day: well inside a ``QTimer`` interval's int32 milliseconds.
MAX_POLL_SECS = 86400.0


#: The Comms poll setting's bounds, in minutes. Twin of ``Store.commsPollRange``.
POLL_MINUTES = (1, 60)


def default_poll_minutes() -> int:
    """The Comms poll setting until it is set: ``pollSecs`` in whole minutes. Twin of
    ``Store.commsPollDefault``."""
    secs = float(tunables().get("pollSecs", 60))
    low, high = POLL_MINUTES
    return min(high, max(low, int(secs if math.isfinite(secs) else 60) // 60))


def poll_secs(minutes: int) -> float:
    """``DIPLOMAT_COMMS_SECS``, else ``minutes`` (the Comms poll setting); held between
    ``minPollSecs`` and a day. Twin of ``Store.commsPollInterval``."""
    t = tunables()
    default = float(minutes * 60)
    floor = float(t.get("minPollSecs", 20))
    try:
        secs = float(os.environ.get("DIPLOMAT_COMMS_SECS") or default)
    except ValueError:
        secs = default
    if not math.isfinite(secs):
        secs = default
    return min(MAX_POLL_SECS, max(floor, secs))


#: Core bounds comms.json does not hold: ``SlackAPI``'s grace past a request's timeout
#: and ``LoginShell.timeout`` for finding ``claude``; plus a margin for the rest.
_HTTP_GRACE_SECS = 5
_LOGIN_SHELL_SECS = 10
_MARGIN_SECS = 30


def _sign_in_secs(t: dict) -> float:
    """``SlackAPI.signIn``: two tries, each opening a session (``initialize``,
    ``notifications/initialized``) and reading the operator's profile, around one login
    refresh (finding ``claude``, then ``claude mcp list``)."""
    call = float(t.get("httpTimeoutSecs", 15)) + _HTTP_GRACE_SECS
    return (2 * 3 * call + _LOGIN_SHELL_SECS
            + float(t.get("loginRefreshTimeoutSecs", 60)))


def tick_timeout() -> float:
    """The sum of the bounds the ``comms-tick`` child holds itself to, so it is never
    killed inside them: signing in, the deadline every later Slack call shares, and the
    triage: no conversation, nor a later part of one, starts past ``triageBudgetSecs``,
    and the last part started makes at most ``2 + injectionSuspects`` calls, each of
    which may find ``claude`` again (``CommsClassifier.binary`` keeps a find 60 s)."""
    t = tunables()
    slack = float(t.get("slackBudgetSecs", 120)) + _HTTP_GRACE_SECS
    calls = 2 + int(t.get("injectionSuspects", 3))
    triage = (float(t.get("triageBudgetSecs", 180))
              + calls * (_LOGIN_SHELL_SECS + float(t.get("classifierTimeoutSecs", 90))))
    return _sign_in_secs(t) + slack + triage + _MARGIN_SECS


def default_model() -> str:
    """``model``, the triage model a blank Settings field leaves the tick on."""
    return str(tunables().get("model", "haiku"))


def is_extra_target(message: dict) -> bool:
    """Twin of ``CommsMessage.isExtraTarget``."""
    return "#" in str(message.get("id", ""))


def message_id(row_id: str) -> str:
    """Twin of ``CommsMessage.messageID(of:)``: the Slack message's own id, whichever of
    its targets' rows ``row_id`` is."""
    return str(row_id).split("#", 1)[0]


def conversation(message: dict) -> str:
    """Twin of ``CommsMessage.conversation``."""
    channel, thread = str(message.get("channelID") or ""), str(message.get("threadTS") or "")
    return f"{channel}/{thread}" if thread else channel


def ts_number(ts: str) -> int:
    """``CommsTS.number``: a Slack ts in microseconds, 0 for one it cannot read."""
    secs, _, frac = str(ts or "").partition(".")
    try:
        return int(secs) * 1_000_000 + int(frac[:6].ljust(6, "0"))
    except ValueError:
        return 0


def conversations(messages: list[dict]) -> list[list[dict]]:
    """Twin of ``CommsWatch.conversations``: ``messages`` grouped as the triage groups
    them, each oldest first, the conversations by their oldest message. A thread's first
    message joins its replies."""
    threads = {conversation(m) for m in messages if m.get("threadTS")}

    def key(m: dict) -> str:
        opened = f"{m.get('channelID') or ''}/{m.get('ts') or ''}"
        return opened if not m.get("threadTS") and opened in threads else conversation(m)

    by: dict[str, list[dict]] = {}
    for m in sorted(messages, key=lambda m: (ts_number(m.get("ts")), str(m.get("id", "")))):
        by.setdefault(key(m), []).append(m)
    return list(by.values())


# MARK: - the CLI


def tick(settings: dict) -> dict:
    """``{"me", "pings": [message], "asks": [SlackAsk], "items": [{"message", "decision",
    "group"}], "error", "notices"}``: ``asks`` the operator's own Slack asks to queue,
    ``pings`` the messages this tick took, oldest first, ``items`` triage
    answers, each for a conversation's pings of this tick or an earlier one: ``message``
    the newest of them, ``group`` the others, oldest first. An injection's ``message`` is
    the one that bore it out alone, and its ``group`` the sender's other messages its
    triage call read (one part of a long conversation), newer ones too. Never raises: a
    CLI failure is the tick's ``error``."""
    try:
        out = promptcore.cli(["comms-tick"], stdin=settings, timeout=tick_timeout())
        result = json.loads(out)
    except (RuntimeError, promptcore.CoreBinaryMissing, ValueError) as exc:
        return {"me": None, "pings": [], "asks": [], "items": [], "error": str(exc),
                "notices": []}
    if not isinstance(result, dict) or not isinstance(result.get("items"), list):
        return {"me": None, "pings": [], "asks": [], "items": [], "notices": [],
                "error": "diplomat-core comms-tick answered something that is not a tick"}
    pings, notices, asks = result.get("pings"), result.get("notices"), result.get("asks")
    result["asks"] = [a for a in asks if isinstance(a, dict)] if isinstance(asks, list) else []
    result["pings"] = ([p for p in pings if isinstance(p, dict)]
                       if isinstance(pings, list) else [])
    result["notices"] = ([n for n in notices if isinstance(n, str)]
                         if isinstance(notices, list) else [])
    return result


def react(ask: dict) -> list[str]:
    """Mark a started Slack ask's messages taken (``SlackAsks.markTaken``): one line per
    message that could not be, the CLI's own failure included. Never raises."""
    try:
        out = json.loads(promptcore.cli(["comms-react"], stdin=ask, timeout=react_timeout()))
    except (RuntimeError, promptcore.CoreBinaryMissing, ValueError) as exc:
        return [str(exc)]
    failed = out.get("failed") if isinstance(out, dict) else None
    return [str(f) for f in failed] if isinstance(failed, list) else [
        "diplomat-core comms-react answered something that is not a list of failures"]


def react_timeout() -> float:
    """Signing in, then every reaction within ``slackBudgetSecs``."""
    t = tunables()
    return _sign_in_secs(t) + float(t.get("slackBudgetSecs", 120)) + _HTTP_GRACE_SECS + _MARGIN_SECS


def join_asks(held: dict, ask: dict, keep: int) -> dict:
    """Twin of ``SlackAsk.adding``: ``held`` with ``ask``'s messages it lacks after its
    own, and the context of both less those messages, the newest ``keep`` kept."""
    messages = list(held.get("messages") or [])
    have = {m.get("ts") for m in messages}
    messages += [m for m in ask.get("messages") or [] if m.get("ts") not in have]
    mine = {m.get("ts") for m in messages}
    parts = {p.get("ts"): p for p in (held.get("context") or []) + (ask.get("context") or [])
             if p.get("ts") not in mine}
    context = sorted(parts.values(), key=lambda p: (ts_number(p.get("ts")), str(p.get("ts"))))
    return {**held, "messages": messages, "context": context[-keep:] if keep > 0 else []}


def feed(limit: int = 200) -> list[dict]:
    """The Comms screen's rows, newest ping first (``CommsLog.fold``)."""
    rows = json.loads(promptcore.cli(["comms-feed", "--limit", str(limit)]))
    return rows if isinstance(rows, list) else []


def effect(decision: dict, message: dict, toggles: dict, settings: dict,
           group: list[dict] | None = None) -> dict:
    """What a triaged ping makes the front-end do (``CommsPlan.effect``): ``{"kind":
    "none"}``, ``{"kind": "review" | "fix_issue" | "bump", "number": N}``,
    ``{"kind": "investigate", "config": InvestigateConfig}``, or ``{"kind": "ban",
    "ban": CommsBan}``. ``group`` is the item's: an investigation quotes it too."""
    out = json.loads(promptcore.cli(["comms-effect"], stdin={
        "decision": decision, "message": message, "group": group or [],
        "toggles": toggles, "settings": settings}))
    return out if isinstance(out, dict) else {"kind": "none"}


# MARK: - the front-end's lines of the log


def iso(when: datetime | None = None) -> str:
    """``CommsLog.isoString``: whole seconds, UTC, ``Z``."""
    when = (when or datetime.now(timezone.utc)).astimezone(timezone.utc)
    return when.strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(s: str) -> datetime | None:
    try:
        d = datetime.fromisoformat(s.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    return d if d.tzinfo else d.replace(tzinfo=timezone.utc)


def append_event(kind: str, message_id: str, *, outcome: str | None = None,
                 queue_key: str | None = None, label: str | None = None,
                 when: datetime | None = None) -> bool:
    """Under the ``flock`` on ``events.lock`` the core's rotation also holds, so a
    rotation cannot drop the line. Keys as the Swift encoder writes them, absent ones
    left out. The log holds private DMs, hence 0700 / 0600."""
    event: dict = {"at": iso(when), "id": message_id, "kind": kind}
    if label is not None:
        event["label"] = label
    if outcome is not None:
        event["outcome"] = outcome
    if queue_key is not None:
        event["queueKey"] = queue_key
    line = (json.dumps(event, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")
    try:
        comms_dir().mkdir(mode=0o700, parents=True, exist_ok=True)
        lock = os.open(str(comms_dir() / "events.lock"), os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            fd = os.open(str(events_path()), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
            try:
                os.write(fd, line)
            finally:
                os.close(fd)
        finally:
            os.close(lock)
    except OSError:
        return False
    return True


# MARK: - the Settings "Test" button


def auth() -> tuple[dict | None, str]:
    """``({userID, teamID, handle, team}, "")``, who Claude Code's Slack login is, or
    ``(None, why not)``. Over the tick's own transport and sign-in, so a pass here means
    the tick can poll. ``team`` is the workspace's name, ``teamID`` the key a sender's
    workspace is matched on. Never raises."""
    try:
        out = promptcore.cli(["comms-auth"], timeout=_sign_in_secs(tunables()) + _MARGIN_SECS)
    except (RuntimeError, promptcore.CoreBinaryMissing) as exc:
        return None, str(exc)
    try:
        answer = json.loads(out)
    except ValueError:
        answer = None
    if not isinstance(answer, dict):
        return None, "diplomat-core comms-auth answered something that is not an answer"
    if answer.get("ok") is not True:
        return None, str(answer.get("error") or "Slack did not say who the login is")
    return {"userID": str(answer.get("userId") or ""),
            "teamID": str(answer.get("teamId") or ""),
            "handle": str(answer.get("user") or ""),
            "team": str(answer.get("team") or "")}, ""
