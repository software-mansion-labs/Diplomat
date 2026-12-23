"""The Pipeline, as the Linux front-end reaches it.

Everything the pipeline decides is ``DiplomatCore``'s, reached through the
``diplomat-core`` CLI (``pipeline-tick``, ``pipeline-last``, ``pipeline-rate``), which
reads and writes ``$DIPLOMAT_PIPELINE_DIR`` (default ``~/.diplomat/pipeline``). What lives
here is calling it, the sync period, the Linear teams parse, and the rules the store reads
a result and its attempt records by, each the twin of the macOS one its docstring names.

Stdlib-only, like the rest of the runtime.
"""

from __future__ import annotations

import contextlib
import json
import math
import os
import re
import uuid
from collections.abc import Callable, Set
from dataclasses import replace
from datetime import datetime
from pathlib import Path
from urllib.parse import urlsplit

from . import comms, core, promptcore
from .autofix import (QUEUE_ISSUES_ACTION, QUEUE_RATE_ACTION, QUEUE_REVIEW_ACTION,
                      RETRY_MAX_BACKOFF, linear_item, merge_request)
from .prref import item_key_from_url, repo_of_key, split_item_key

#: What :func:`last` raises.
Failure = (RuntimeError, promptcore.CoreBinaryMissing, ValueError)

#: A personal Linear API key, which wins over the Linear login (:func:`linear_login`).
TOKEN_ENV = "DIPLOMAT_LINEAR_TOKEN"


def pipeline_dir() -> Path:
    """Must match ``PipelineLog.dir``: the core reads ``control.json`` there."""
    env = os.environ.get("DIPLOMAT_PIPELINE_DIR")
    return Path(os.path.expanduser(env)) if env else Path.home() / ".diplomat" / "pipeline"


#: The switches a running sync re-reads from ``control.json`` before each outward action.
CONTROL_KEYS = ("enabled", "rate", "mirrorGitHub", "mirrorLinear", "mirrorGitLab", "fix",
                "fastTrack", "merge", "fracture")

#: ``PipelineMirrorScope``'s cases, narrowest first.
MIRROR_SCOPES = ("prs", "mine", "all")
#: ``PipelineFixScope``'s cases.
FIX_SCOPES = ("mine", "contributors", "all")

#: ``PipelineLevel``, lowest first.
LEVELS = ("low", "medium", "high")
#: ``PipelineRating``'s.
DIMENSIONS = ("risk", "complexity")


def limit(value: object) -> dict:
    """A root's fast-track limit, ``{"risk", "complexity"}``, from what was stored: a
    dimension missing or not a level reads low."""
    value = value if isinstance(value, dict) else {}
    return {dim: value.get(dim) if value.get(dim) in LEVELS else "low" for dim in DIMENSIONS}


def read_limits(raw: str) -> dict:
    """The ``pipelineLimits`` setting's JSON, each root's :func:`limit` by its ``LocalRepo.key``
    lowercased; text that is no JSON object reads as none. Twin of ``Store.pipelineLimits(_:)``."""
    try:
        obj = json.loads(raw)
    except ValueError:
        return {}
    return {slug.lower(): limit(v) for slug, v in obj.items()} if isinstance(obj, dict) else {}


def lowered(old: dict, new: dict) -> bool:
    """Twin of ``Store.pipelineLimitLowered``."""
    return any(LEVELS.index(new[dim]) < LEVELS.index(old[dim]) for dim in DIMENSIONS)


def read_roots(raw: str) -> set[str] | None:
    """The ``pipelineRoots`` setting's JSON, the ``LocalRepo.key``s, lowercased, of the roots
    the pipeline is on for; unset, None: every root. Text that is no JSON array reads as
    none. Twin of ``Store.pipelineRoots(_:)``."""
    if not raw:
        return None
    try:
        obj = json.loads(raw)
    except ValueError:
        return set()
    return {k.lower() for k in obj if isinstance(k, str)} if isinstance(obj, list) else set()


def write_control(switches: dict) -> None:
    """The switches, the mirror scope (``prs`` unless one of :data:`MIRROR_SCOPES`), the fix
    scope (``all`` unless one of :data:`FIX_SCOPES`), the limits, the roots the pipeline is
    on for (when set), and the ``revoke`` asks (when any), which a running sync applies right
    before each merge and its asks. Never raises: a sync that cannot read ``control.json``, or
    finds a key missing, goes by the settings it was started with. Twin of
    ``Store.writePipelineControl``."""
    folder = pipeline_dir()
    tmp = folder / f"control.json.tmp-{os.getpid()}-{uuid.uuid4().hex}"
    try:
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            control: dict = {k: bool(switches.get(k)) for k in CONTROL_KEYS}
            scope = switches.get("mirrorScope")
            control["mirrorScope"] = scope if scope in MIRROR_SCOPES else "prs"
            scope = switches.get("fixScope")
            control["fixScope"] = scope if scope in FIX_SCOPES else "all"
            control["limits"] = switches["limits"]
            if switches.get("roots") is not None:
                control["roots"] = sorted(switches["roots"])
            if switches.get("revoke"):
                control["revoke"] = sorted(switches["revoke"])
            json.dump(control, fh, sort_keys=True)
        os.replace(tmp, folder / "control.json")
    except OSError:
        with contextlib.suppress(OSError):
            tmp.unlink()


def control_revokes() -> list[str]:
    """The ``revoke`` asks ``control.json`` holds; none when it is missing or unreadable."""
    try:
        revoke = json.loads((pipeline_dir() / "control.json").read_text()).get("revoke")
    except (OSError, ValueError, AttributeError):
        return []
    return [r for r in revoke if isinstance(r, str)] if isinstance(revoke, list) else []


def tunables() -> dict:
    try:
        return core.pipeline()
    except core.CoreError:
        return {}


#: Each limit a ``PipelineSettings.Policy`` may stand in for, by its name there, and where
#: ``pipeline.json`` holds it. Twin of ``CoreAssets.PipelineModel.policyLimits``.
POLICY_LIMITS = {"maxFiles": ("floor", "maxFiles"), "maxSourceFiles": ("floor", "maxSourceFiles"),
                 "maxSourceLines": ("floor", "maxSourceLines"),
                 "maxTestLines": ("floor", "maxTestLines")}


def _whole(value: object) -> int | None:
    """An integer, or the decimal digits QSettings hands one back as; never a bool."""
    if isinstance(value, int) and not isinstance(value, bool):
        return value
    if isinstance(value, str) and re.fullmatch(r"[+-]?[0-9]+", value):
        return int(value)
    return None


def policy_limit(name: str) -> tuple[int, int, int] | None:
    """``pipeline.json``'s value of the policy limit ``name``, and the least and most an
    override of it is held to; None while the file cannot be read. Twin of
    ``CoreAssets.PipelineModel.policyLimit``."""
    t = tunables()
    section, key = POLICY_LIMITS[name]
    value = _whole((t.get(section) or {}).get(key))
    span = (t.get("settingsRanges") or {}).get(name)
    if value is None or not isinstance(span, list) or len(span) != 2:
        return None
    least, most = (_whole(v) for v in span)
    return None if least is None or most is None or least > most else (value, least, most)


def stored_limit(name: str, stored: object) -> int:
    """A stored policy limit within its range, else the file's value. Twin of
    ``Store.pipelinePolicyLimit``."""
    limit = policy_limit(name)
    if limit is None:
        return 0
    value, least, most = limit
    held = _whole(stored)
    return held if held is not None and least <= held <= most else value


def clamped_limit(name: str, value: int) -> int:
    """``value`` held to the range of the policy limit ``name``. Twin of
    ``Store.pipelinePolicyClamped``."""
    limit = policy_limit(name)
    return value if limit is None else min(max(value, limit[1]), limit[2])


#: Well inside a ``QTimer`` interval's int32 milliseconds.
MAX_SYNC_SECS = 86400.0


SECS_ENV = "DIPLOMAT_PIPELINE_SECS"
_DECIMAL = re.compile(r"[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?", re.ASCII)


#: The pipeline's sync setting's bounds, in minutes. Twin of ``Store.pipelineSyncRange``.
SYNC_MINUTES = (1, 120)


def default_sync_minutes() -> int:
    """The sync setting until it is set: ``syncSecs`` in whole minutes. Twin of
    ``Store.pipelineSyncDefault``."""
    secs = float(tunables().get("syncSecs", 300))
    low, high = SYNC_MINUTES
    return min(high, max(low, int(secs if math.isfinite(secs) else 300) // 60))


def sync_secs(minutes: int) -> float:
    """``$DIPLOMAT_PIPELINE_SECS``, else ``minutes`` (the sync setting); never under
    ``minSyncSecs`` (a sync may spend ``claude`` calls), nor over a day. Twin of
    ``Store.pipelineSyncInterval``."""
    raw = os.environ.get(SECS_ENV, "")
    secs = float(raw) if _DECIMAL.fullmatch(raw) else math.nan
    if not math.isfinite(secs):
        secs = float(minutes * 60)
    return min(MAX_SYNC_SECS, max(float(tunables().get("minSyncSecs", 60)), secs))


#: ``GH.timeout`` plus the five seconds ``GH.stop`` waits before its SIGKILL.
_GH_CALL_SECS = 65
#: Per rating or split claim: a diff, label creates, adds and removes.
_GH_CALLS_PER_CLAUDE = 16
#: Per split part: a re-read, the parts filed before (twice after a failed create), the
#: create and its sub-issue link.
_GH_CALLS_PER_PART = 5
#: Per kept rating a mirror labels past those answered (``labels.mirrorPerSync``): a re-read,
#: then for each of its two labels a create, an add and the other levels' removal.
_GH_CALLS_PER_MIRROR = 9
#: Per takeover or revoke asked: a re-read, then the fast-track label's create and add, or
#: the fast-track labels' removal; and a PR's clear in the same sync, as `cleared`'s. As many
#: for each PR a sync puts on the fast track (``labels.fastTrackPerSync``).
_GH_CALLS_PER_TAKEOVER = 6
#: A root's merges: each PR read twice before ``gh pr merge`` (once without Linear) and
#: once after, and the three compares and two trees that keep it cleared past its base merged
#: into it.
_MERGES_PER_ROOT = 3
_GH_CALLS_PER_MERGE = 9
#: Linear's reads (300 issues, paged), its label and child writes, and the re-read of
#: their candidates: 3 calls of 100 at ``httpTimeoutSecs``; and the login's refresh.
_LINEAR_SECS = 300 + 4 * 30
#: The login shell's lookups of ``gh`` and ``claude``, and a margin for the rest.
_LOOKUP_SECS = 10
_MARGIN_SECS = 30


def _read_calls(t: dict) -> int:
    """The ``gh`` (on GitLab ``glab``) calls of a root's read at ``githubMaxItems`` open
    issues and as many open PRs, every page ``githubPage.least`` long, as timeouts may halve
    it to: ``Repo`` carries the first page of each, and each halving is a call of its own."""
    page = t.get("githubPage") or {}
    least = max(1, int(page.get("least", 3)))
    halvings = 0
    for size in (int(page.get("issues", 100)), int(page.get("prs", 12))):
        while size > least:
            size = max(least, size // 2)
            halvings += 1
    return 2 * math.ceil(max(1, int(t.get("githubMaxItems", 300))) / least) - 1 + halvings


def tick_timeout(settings: dict) -> float:
    """How long ``pipeline-tick`` runs before it is killed: every call a sync may make, at
    its timeout. Its ``claude`` calls are the splits'; a rating runs as a queued job
    (:func:`rate`), the sync reading the diff it rates and writing the labels it answers.
    It bounds a wedged core, not a slow sync, so it is generous."""
    t = tunables()
    rater = t.get("rater") or {}
    force = settings.get("force") or {}
    splits = 1 + len(force.get("fracture") or [])
    ratings = int(rater.get("asks", 4)) + len(force.get("rate") or [])
    per_claude = float(rater.get("timeoutSecs", 300)) + 5 + _GH_CALLS_PER_CLAUDE * _GH_CALL_SECS
    per_split = (int((t.get("fracture") or {}).get("maxChildren", 6)) * _GH_CALLS_PER_PART
                 * _GH_CALL_SECS)
    takeovers = len(force.get("takeover") or []) + len(force.get("revoke") or [])
    if settings.get("fastTrack"):
        takeovers += int((t.get("labels") or {}).get("fastTrackPerSync", 10))
    mirrors = (int((t.get("labels") or {}).get("mirrorPerSync", 10))
               if settings.get("mirrorGitHub") or settings.get("mirrorLinear")
               or settings.get("mirrorGitLab") else 0)
    roots = max(1, len(settings.get("roots") or []))
    return min(MAX_SYNC_SECS, ratings * _GH_CALLS_PER_CLAUDE * _GH_CALL_SECS
               + splits * (per_claude + per_split)
               + takeovers * _GH_CALLS_PER_TAKEOVER * _GH_CALL_SECS
               + mirrors * _GH_CALLS_PER_MIRROR * _GH_CALL_SECS
               + roots * (_read_calls(t) + _MERGES_PER_ROOT * _GH_CALLS_PER_MERGE) * _GH_CALL_SECS
               + len(settings.get("queued") or []) * _GH_CALL_SECS
               + (_LINEAR_SECS if settings.get("linearTeams") else 0)
               + _LOOKUP_SECS + _MARGIN_SECS)


#: Spaces, tabs and a pasted CRLF line's carriage return, never Unicode spacing.
_SPACE = " \t\r\v\f"
_TEAM = re.compile(r"([A-Za-z0-9]+)[ \t\r\v\f]*=[ \t\r\v\f]*([\w.-]+/[\w.-]+)", re.ASCII)


def parse_linear_teams(raw: str) -> tuple[list[dict], list[str]]:
    """``PipelineSettings.linearTeams`` from the Settings text ``ENG=owner/repo,
    OPS=owner/other``, and the entries that are not ``KEY=owner/repo``, as typed. Keys are
    read in capitals, as Linear spells them; a team named twice keeps its first repo. Twin
    of ``PipelineSettings.LinearTeam.parse``, which ``diplomat-core pipeline-teams``
    answers with."""
    teams: list[dict] = []
    bad: list[str] = []
    for entry in (e.strip(_SPACE) for e in re.split(r"[,;\n]", raw or "")):
        if not entry:
            continue
        m = _TEAM.fullmatch(entry)
        if m is None:
            bad.append(entry)
            continue
        key = m[1].upper()
        if all(t["key"] != key for t in teams):
            teams.append({"key": key, "repo": m[2]})
    return teams, bad


def _result(obj: object) -> dict | None:
    if not isinstance(obj, dict) or not isinstance(obj.get("items"), list):
        return None
    graph = obj.get("graph") if isinstance(obj.get("graph"), dict) else {}

    def rows(value: object) -> list[dict]:
        return [r for r in value if isinstance(r, dict)] if isinstance(value, list) else []

    def strings(value: object) -> list[str]:
        return [s for s in value if isinstance(s, str)] if isinstance(value, list) else []

    return {**obj, "items": rows(obj["items"]),
            "graph": {"nodes": rows(graph.get("nodes")), "edges": rows(graph.get("edges"))},
            "effects": rows(obj.get("effects")), "events": rows(obj.get("events")),
            "notices": strings(obj.get("notices")), "unread": strings(obj.get("unread")),
            "fixable": strings(obj.get("fixable")), "read": strings(obj.get("read"))}


def tick(settings: dict, started: Callable | None = None) -> dict:
    """``pipeline-tick``'s ``PipelineTickResult``, else ``{"error": why}``; never raises.
    ``started`` is handed the core's process (:func:`promptcore.cli`)."""
    try:
        out = json.loads(promptcore.cli(["pipeline-tick"], stdin=settings,
                                        timeout=tick_timeout(settings), started=started))
    except Failure as exc:
        return {"error": str(exc)}
    result = _result(out)
    if result is None:
        return {"error": "diplomat-core pipeline-tick answered something that is not a sync"}
    return result


def rate(item: str, stamp: str, *, cancel: bool = False,
         started: Callable | None = None) -> dict:
    """``pipeline-rate``'s ``{"outcome", "detail"}`` for the rating a sync asked of ``item``
    (its effect's ``url``) at ``stamp``, else ``{"error": why}``; never raises. Run, it
    makes the rater's call, so it is given the rater's ``timeoutSecs`` and a margin; with
    ``cancel``, it cancels the ask instead. ``started`` is handed the core's process
    (:func:`promptcore.cli`)."""
    timeout = (30.0 if cancel else float((tunables().get("rater") or {}).get("timeoutSecs", 300))
               + 5 + _MARGIN_SECS)
    ask = {"item": item, "stamp": stamp, **({"cancel": True} if cancel else {})}
    try:
        out = json.loads(promptcore.cli(["pipeline-rate"], stdin=ask, timeout=timeout,
                                        started=started))
    except Failure as exc:
        return {"error": str(exc)}
    if not isinstance(out, dict) or not isinstance(out.get("outcome"), str):
        return {"error": "diplomat-core pipeline-rate answered something that is not an outcome"}
    return {"outcome": out["outcome"], "detail": str(out.get("detail") or "")}


#: The date of a result no sync produced: ``pipeline-last``'s before the first sync, and a
#: locked-out ``pipeline-tick``'s.
NEVER = "1970-01-01T00:00:00Z"


def last() -> dict | None:
    """The last sync's result; None before the first sync."""
    result = _result(json.loads(promptcore.cli(["pipeline-last"])))
    if result is None:
        raise ValueError("diplomat-core pipeline-last answered something that is not a sync")
    return None if result.get("at") == NEVER else result


def _epoch(iso: str) -> float | None:
    try:
        return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def ran_since(result: dict, started: float) -> bool:
    """Whether ``result`` is a sync begun at or after ``started`` (epoch seconds), not the
    last one answered again because the core could not take ``tick.lock``. Results are
    dated to the second. Twin of ``Store.pipelineRan``."""
    at = _epoch(str(result.get("at") or ""))
    return at is not None and at >= math.floor(started)


# MARK: - the Linear login


#: ``SlackAPI.curl``'s grace past a request's timeout.
_HTTP_GRACE_SECS = 5


def _linear_call_secs(t: dict) -> float:
    return float(t.get("httpTimeoutSecs", 30)) + _HTTP_GRACE_SECS


def _linear_answer(verb: str, timeout: float, started: Callable | None = None,
                   line: Callable | None = None,
                   stdin: object = None) -> tuple[dict | None, str]:
    """The last line of ``diplomat-core <verb>``'s stdout, read as an object."""
    try:
        out = promptcore.cli([verb], stdin=stdin, timeout=timeout, started=started, line=line)
    except (RuntimeError, promptcore.CoreBinaryMissing) as exc:
        return None, str(exc)
    try:
        answer = json.loads((out.strip().splitlines() or [""])[-1])
    except ValueError:
        answer = None
    if not isinstance(answer, dict):
        return None, f"diplomat-core {verb} answered something that is not an answer"
    return answer, ""


def _signed_in(answer: dict | None, error: str) -> tuple[dict | None, str]:
    if answer is None:
        return None, error
    if answer.get("ok") is not True:
        return None, str(answer.get("error") or "Linear sign-in did not say why it failed")
    return {"user": str(answer.get("user") or ""),
            "organization": str(answer.get("organization") or "")}, ""


def linear_login(started: Callable | None = None,
                 page: Callable[[str], None] | None = None) -> tuple[dict | None, str]:
    """``({"user", "organization"}, "")`` once signed in through Linear's MCP server in
    the browser, else ``(None, why not)``. ``page`` is handed the consent page to open,
    ``started`` the core's process, whose SIGTERM cancels a sign-in still waiting for the
    browser. Bounded by ``signInSecs`` and six Linear calls: the client's registration,
    the code's exchange, the three that ask the MCP server who the token is, and a sync's
    refresh holding the login's lock. Never raises."""
    def line(text: str) -> None:
        with contextlib.suppress(ValueError, AttributeError):
            url = json.loads(text).get("url")
            if isinstance(url, str) and page is not None:
                page(url)

    t = tunables()
    timeout = (float((t.get("linearMCP") or {}).get("signInSecs", 300))
               + 6 * _linear_call_secs(t) + _MARGIN_SECS)
    return _signed_in(*_linear_answer("linear-login", timeout, started, line))


def linear_login_key(key: str) -> tuple[dict | None, str]:
    """``({"user", "organization"}, "")`` once Linear has said who ``key``, a personal API
    key, is and it is saved as the login, else ``(None, why not)``. The key reaches the
    core on its stdin alone. Bounded by that call and a sync's refresh holding the login's
    lock. Never raises."""
    return _signed_in(*_linear_answer("linear-login-key",
                                      2 * _linear_call_secs(tunables()) + _MARGIN_SECS,
                                      stdin={"key": key}))


def linear_logout() -> tuple[bool, str]:
    """``(True, why Linear did not revoke the login, else "")`` once it is forgotten, else
    ``(False, why not)``. Never raises."""
    answer, error = _linear_answer(
        "linear-logout", 2 * _linear_call_secs(tunables()) + _MARGIN_SECS)
    if answer is None:
        return False, error
    if answer.get("ok") is not True:
        return False, str(answer.get("error") or "Linear sign-out did not say why it failed")
    return True, str(answer.get("warning") or "")


def linear_whoami() -> dict | None:
    """``{"user", "organization", "method"}`` of the saved login, ``method`` ``"key"`` or
    ``"mcp"``, without a call to Linear; None when there is none, or the core cannot say.
    Never raises."""
    answer, _ = _linear_answer("linear-whoami", 10)
    if answer is None or "user" not in answer:
        return None
    return {"user": str(answer["user"]), "organization": str(answer.get("organization") or ""),
            "method": str(answer.get("method") or "")}


# MARK: - reading a result


def fresh_events(result: dict, previous: dict | None) -> list[dict]:
    """The ``merged`` and ``fractured`` events of ``result`` newer than anything
    ``previous`` showed: none older than its newest, nor one it held (events are stamped
    to the second, so two syncs can share one). With no ``previous``, those stamped with
    ``result``'s own date. Twin of ``Store.pipelineFreshEvents``."""
    shown = (previous or {}).get("events") or []
    newest = (max((str(e.get("at") or "") for e in shown), default=None)
              if previous is not None else str(result.get("at") or ""))
    return [e for e in result.get("events") or []
            if e.get("kind") in ("merged", "fractured")
            and (newest is None or str(e.get("at") or "") >= newest)
            and e not in shown]


def event_line(event: dict, result: dict) -> str:
    """``#12: merged abc1234 with --admin --squash``. Twin of ``Store.pipelineEventLine``."""
    item = str(event.get("item") or "")
    label = next((str(i.get("label") or "") for i in result.get("items") or []
                  if i.get("id") == item), "") or item
    return f"{label}: {event.get('detail') or ''}"


# MARK: - the attempt records of runs


def identity(url: str) -> str:
    """What a pipeline item is known by across the links that name it: a GitHub or GitLab
    item key, but a GitLab merge request's ``<root key>!<n>`` (:func:`autofix.merge_request`),
    a Linear issue's :func:`autofix.linear_item` (not its URL's last segment, a title
    slug), else the link itself. Twin of ``Store.pipelineIdentity``."""
    key = item_key_from_url(url)
    if key is not None:
        return key.replace("#", "!") if merge_request(url) else key
    parts = urlsplit(url)
    host = parts.netloc.rpartition("@")[2].partition(":")[0]
    if parts.scheme and host.endswith("linear.app"):
        segments = [p for p in parts.path.split("/") if p]
        if "issue" in segments:
            i = segments.index("issue")
            if i + 1 < len(segments):
                return linear_item(segments[i + 1])
    return url


def run_identity(item: str | None, kind: str) -> str | None:
    """The :func:`identity` of what a run or queued task of ``kind`` about ``item`` (an
    item key) is on. A GitLab item key names an issue and a merge request alike; a fix's or
    a rating's is the issue, any other's the merge request."""
    split = split_item_key(item or "")
    if (split is None or kind in (QUEUE_ISSUES_ACTION, QUEUE_RATE_ACTION)
            or not repo_of_key(split[0]).is_gitlab):
        return item
    return f"{split[0]}!{split[1]}"


#: An attempt record's key: one of these, then its effect's link.
_REVIEW_PREFIX = "pipeline-review:"
_FIX_PREFIX = "pipeline-fix:"


def _open_keys(attempts: dict, kind: str, url: str) -> list[str]:
    """The open records a run of ``kind`` on ``url`` is the attempt of. Twin of
    ``Store.pipelineOpenKeys``."""
    prefix = {QUEUE_REVIEW_ACTION: _REVIEW_PREFIX, QUEUE_ISSUES_ACTION: _FIX_PREFIX}.get(kind)
    if prefix is None:
        return []
    item = identity(url)
    return [k for k, a in attempts.items()
            if a.concluded_at is None and k.startswith(prefix)
            and identity(k[len(prefix):]) == item]


def concluded(attempts: dict, runs, now_ts: float) -> dict:
    """``attempts`` with the record of each of ``runs`` (``kind``, ``pr_url``,
    ``pipeline``) stamped concluded: its agent said its turn was over, so what it left
    is its answer. Only a run the pipeline dispatched answers it: a monitor's, another
    asker's or a wizard's answers its own. Twin of ``Store.pipelineConcluded``."""
    out = dict(attempts)
    for run in runs:
        if not run.pipeline:
            continue
        for k in _open_keys(attempts, run.kind, run.pr_url or ""):
            out[k] = replace(out[k], concluded_at=now_ts)
    return out


CONCLUDED_KEEP_SECS = 30 * 86400.0


def fix_answered(said: str | None) -> str:
    """The hold :func:`answered` puts on a candidate issue, which Start fix looks past: what
    its fix run ``said`` on it, if anything. Twin of ``Store.pipelineFixAnswered``."""
    ended = f'ended with "{said}"' if said else "reported back or was cancelled"
    return f"its fix run {ended}, so no sync asks for another: Start fix does"


def _said_since(item: dict, since: float) -> str | None:
    """What the last fix run of ``item`` said on it, unless before ``since``: an earlier run's."""
    outcome = item.get("outcome") or {}
    at = comms.parse_iso(str(outcome.get("at") or ""))
    return outcome.get("text") if at is not None and at.timestamp() >= since else None


def answered(result: dict, attempts: dict) -> dict:
    """``result`` with each item whose fix or review effect ``attempts`` concluded at the
    stamp the sync owes it (:func:`autofix.decide`'s ``concluded``) held, saying so: no sync
    asks for that work again. Twin of ``Store.pipelineAnswered``."""
    holds = {}
    items = {i.get("id"): i for i in result.get("items") or []}
    for e in result.get("effects") or []:
        a = attempts.get(str(e.get("key") or ""))
        if a is None or a.concluded_at is None or a.requested_at != str(e.get("stamp") or ""):
            continue
        holds[e.get("url")] = (
            f"its review at {str(e.get('headSha') or '')[:7]} reported back or was cancelled, "
            f"so no sync asks for another at that head" if e.get("kind") == "review"
            else fix_answered(_said_since(items.get(e.get("url")) or {}, a.last_dispatched_at)))
    return {**result, "items": [{**i, "hold": holds[i.get("id")]} if i.get("id") in holds else i
                                for i in result.get("items") or []]}


def _root_of(url: str, teams: list[dict]) -> str:
    """The root, lowercased, an item's fix or review runs in; "" for none."""
    item = identity(url)
    linear = linear_item("")
    if item.startswith(linear):
        team = item[len(linear):].rpartition("-")[0].upper()
        return next((t["repo"].lower() for t in teams if t["key"] == team), "")
    split = split_item_key(item.replace("!", "#"))
    return split[0].lower() if split else ""


def _short(result: dict, handed: list[str] | None) -> Callable[[str], bool]:
    """Whether a root (lowercased) was judged on less than all it holds: in ``unread``,
    or not ``handed`` to the sync (None when every root path resolved)."""
    unread = {r.lower() for r in result.get("unread") or []}
    given = None if handed is None else {r.lower() for r in handed}
    return lambda root: root in unread or (given is not None and root not in given)


def retained(attempts: dict, result: dict, now: float, teams: list[dict], *,
             handed: list[str] | None = None) -> dict:
    """The records a sync keeps: each it may have left out (:func:`_short`, not ``read``);
    each while it owes the effect, so its retry ladder and its conclusion stand; for the
    backoff ceiling after its last dispatch, so an effect a failed read left out is not
    taken for a new one when it is back; and a concluded one for
    :data:`CONCLUDED_KEEP_SECS`, so a fix of its own whose PR was closed unmerged is not
    asked for again. Twin of ``Store.retainedPipelineAttempts``."""
    owed = {str(e.get("key") or "") for e in result.get("effects") or []}
    short = _short(result, handed)
    read = {identity(i) for i in result.get("read") or []}

    def unseen(url: str) -> bool:
        return short(_root_of(url, teams)) and identity(url) not in read

    return {k: a for k, a in attempts.items()
            if k in owed or unseen(k.partition(":")[2])
            or now - a.last_dispatched_at < RETRY_MAX_BACKOFF
            or (a.concluded_at is not None and now - a.concluded_at < CONCLUDED_KEEP_SECS)}


#: The queue verb of each effect kind's ask.
_ACTIONS = {"fixIssue": QUEUE_ISSUES_ACTION, "fixLinear": QUEUE_ISSUES_ACTION,
            "review": QUEUE_REVIEW_ACTION, "rate": QUEUE_RATE_ACTION}


def withdrawn(asks: list, result: dict | None, *, fix: bool, fast_track: bool, rate: bool,
              handed: list[str] | None = None, off: Set[str] = frozenset()) -> list[str]:
    """The keys of the pipeline's ``asks`` (``RequestedWork``) no longer owed: each in a root
    of ``off`` (keys of the roots switched off), by hand too; one a sync queued while its
    kind's switch is off; one ``result`` (a sync's own; None judges by the switches alone)
    judged and emitted no effect for, for a rating none at its stamp; and a Start fix in a
    root judged in full whose issue is not ``fixable``. A rating Rate now forced goes by its
    stamp alone. Twin of ``Store.pipelineWithdrawn``."""
    def owing(action: str | None, url: str, stamp: object) -> tuple:
        return action, identity(url), str(stamp or "") if action == QUEUE_RATE_ACTION else ""

    owed = {owing(_ACTIONS.get(e.get("kind")), str(e.get("url") or ""), e.get("stamp"))
            for e in (result or {}).get("effects") or []}
    fixable = {identity(i) for i in (result or {}).get("fixable") or []}
    seen = set() if result is None else set(judged(asks, result, handed=handed))
    short = _short(result or {}, handed)
    out = []
    for ask in asks:
        if not ask.pipeline:
            continue
        rating = ask.action == QUEUE_RATE_ACTION
        on = {QUEUE_REVIEW_ACTION: fast_track, QUEUE_RATE_ACTION: rate}.get(ask.action, fix)
        if ask.repo.lower() in off or (not ask.by_hand and not on):
            out.append(ask.key)
        elif result is None:
            continue
        elif ask.by_hand and not rating:
            if not short(ask.repo.lower()) and identity(ask.url) not in fixable:
                out.append(ask.key)
        elif owing(ask.action, ask.url, ask.config.get("stamp")) not in owed and ask.key in seen:
            out.append(ask.key)
    return out


def judged(asks: list, result: dict, *, handed: list[str] | None = None) -> list[str]:
    """The keys of the pipeline's ``asks`` whose item ``result`` (a sync's own) judged: in
    a root it judged in full (:func:`_short`), or by reading it. Twin of
    ``Store.pipelineJudgedAsks``."""
    short = _short(result, handed)
    read = {identity(i) for i in result.get("read") or []}
    return [a.key for a in asks
            if a.pipeline and (not short(a.repo.lower()) or identity(a.url) in read)]


def queued(asks: list, attempts: dict) -> list[str]:
    """``PipelineSettings.queued``: the items of the pipeline's ``asks`` and of its
    ``attempts`` records, which a sync that reads the item lets :func:`retained` prune.
    Twin of ``Store.pipelineQueued``."""
    return sorted({a.url for a in asks if a.pipeline} | {k.partition(":")[2] for k in attempts})


def spawned(attempts: dict, kind: str, url: str, now_ts: float) -> dict:
    """``attempts`` with the record of the job (``kind`` on ``url``) that just spawned
    dated then, so its retry backoff runs from the run, not its wait in the queue. Twin of
    ``Store.pipelineSpawned``."""
    out = dict(attempts)
    for k in _open_keys(attempts, kind, url):
        out[k] = replace(out[k], last_dispatched_at=now_ts)
    return out


def preempted(attempts: dict, asks: list) -> dict:
    """``attempts`` with the open record of each of the pipeline's ``asks`` another
    asker's took the place of set to no attempts, its stamp and date kept: the
    pipeline's next ask for it is its first. Twin of ``Store.pipelinePreempted``."""
    out = dict(attempts)
    for ask in asks:
        for k in _open_keys(out, ask.action, ask.url):
            out[k] = replace(out[k], attempts=0)
    return out


def cancelled(attempts: dict, kind: str, url: str, now_ts: float) -> dict:
    """``attempts`` with the record of the ask (``kind`` on ``url``) the operator cancelled
    stamped concluded, so no sync asks for it again. Twin of ``Store.pipelineCancelled``."""
    out = dict(attempts)
    for k in _open_keys(attempts, kind, url):
        out[k] = replace(out[k], concluded_at=now_ts)
    return out
