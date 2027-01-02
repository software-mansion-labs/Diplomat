"""Pure PR auto-fix logic — the Python twin of DiplomatCore's Autofix.swift,
ReviewReconcile.swift, CIRead in CIFix.swift and the VerdictPolicy / AuthorAllowlist in
Review.swift.

Kept deterministic and side-effect-free so it's testable in isolation: the
GitHub and GitLab reads live in :mod:`autofixmonitor`, and the spawn/track/persistence in
the Store. This module only decides *what* should happen given snapshots and
prior state.
"""

from __future__ import annotations

import math
import re
from dataclasses import dataclass, replace

from . import core
from .prref import item_key_from_url, item_label, split_item_key

# MARK: - Snapshot + fingerprint


@dataclass(frozen=True)
class PRSnapshot:
    """One open PR of mine, as the monitor sees it each poll (mirrors PRSnapshot
    in Autofix.swift)."""

    number: int
    title: str
    url: str
    is_draft: bool
    mergeable: str  # "MERGEABLE" / "CONFLICTING" / "UNKNOWN"
    # "" / "CHANGES_REQUESTED" / "APPROVED" / …; "" too where the repo answers no one
    # else's threads, a verdict being another's review.
    review_decision: str
    # Unresolved threads the repo answers: every one, or with its switch off mine alone.
    threads_unresolved: int
    threads_i_owe: int
    # Head commit sha (headRefOid) - the "which push" part of :func:`ledger_key`.
    head_sha: str = ""
    # The branch it merges into (baseRefName), "" unread (GitLab).
    base_ref: str = ""
    # The head's statusCheckRollup.state ("SUCCESS", "FAILURE", "PENDING", ...), "" with
    # no checks or unread (GitLab).
    ci_state: str = ""
    # The checks failing at the head (:func:`ci_failing`).
    ci_failing: tuple[str, ...] = ()
    # Of ``ci_failing``, the checks the base branch does not fail too
    # (:meth:`judging_ci`): what the CI-fix reconciler owes a fix.
    ci_regressions: tuple[str, ...] = ()
    # The base commit the newest of the base's failures of ``ci_failing`` was read at
    # (:func:`ci_failed_at`), "" when the base fails none of them.
    ci_shared_at: str = ""

    @property
    def item(self) -> str | None:
        return item_key_from_url(self.url)

    def judging_ci(self, base: list[CIBaseCommit]) -> PRSnapshot:
        """This snapshot with its failing checks judged against its base branch's newest
        commits (:func:`ci_regressions`). Twin of ``PRSnapshot.judgingCI``."""
        regressions = ci_regressions(self.ci_failing, [b.checks for b in base])
        return replace(self, ci_regressions=tuple(regressions), ci_shared_at=ci_failed_at(
            [c for c in self.ci_failing if c not in regressions], base))


@dataclass(frozen=True)
class PRFingerprint:
    """The subset of a snapshot the edge-trigger compares poll-to-poll."""

    mergeable: str
    review_decision: str
    threads_unresolved: int


def compute_diff(
    prior: dict[str, PRFingerprint], now: list[PRSnapshot]
) -> tuple[list[tuple[str, PRSnapshot]], dict[str, PRFingerprint]]:
    """Edge-triggered diff (mirrors AutofixDiff.compute), fingerprints keyed by item.

    Returns ``(events, fingerprints)`` where each event is ``("conflict", snap)``
    or ``("review", snap)``. A PR with no prior fingerprint is seeded silently
    (never fires on first sighting). A transient ``UNKNOWN`` mergeable carries the
    prior value forward so a conflict is neither lost nor faked. A snapshot whose
    link names no PR has no key to remember it by, and is passed over.
    """
    events: list[tuple[str, PRSnapshot]] = []
    fingerprints: dict[str, PRFingerprint] = {}
    for s in now:
        item = s.item
        if item is None:
            continue
        p = prior.get(item)
        mergeable = s.mergeable
        if s.mergeable in ("UNKNOWN", "") and p is not None:
            mergeable = p.mergeable
        if p is not None:
            if p.mergeable != "CONFLICTING" and mergeable == "CONFLICTING":
                events.append(("conflict", s))
            more_threads = s.threads_unresolved > p.threads_unresolved
            now_changes = (
                p.review_decision != "CHANGES_REQUESTED"
                and s.review_decision == "CHANGES_REQUESTED"
            )
            if more_threads or now_changes:
                events.append(("review", s))
        fingerprints[item] = PRFingerprint(
            mergeable=mergeable,
            review_decision=s.review_decision,
            threads_unresolved=s.threads_unresolved,
        )
    return events, fingerprints


# MARK: - Which failing checks a PR owes a fix (mirrors CIRead in CIFix.swift)

CI_PASSED = "passed"
CI_FAILED = "failed"
# Stopped before it finished (a runner never picked it up, a timeout, a manual cancel):
# a head's still shows red, but a base's says nothing of its code, as a newer push
# cancels the run before it.
CI_CANCELLED = "cancelled"
# Still running, or ended without a verdict on the code: skipped, stale, or waiting on
# a person.
CI_UNDECIDED = "undecided"
# GitHub never started it (ci_unstarted).
CI_UNSTARTED = "unstarted"


@dataclass(frozen=True)
class CICheck:
    """One check's result on one commit, as ``monitor-prs`` or ``base-checks`` reads it.
    Twin of ``CICheck``."""

    key: str
    outcome: str  # CI_PASSED / CI_FAILED / CI_CANCELLED / CI_UNDECIDED / CI_UNSTARTED
    # When it started (a check run) or was posted (a status), ISO8601: what tells a
    # re-run from the run before it. "" for a check run with no start time.
    at: str


def ci_check_run(name: str, workflow: str | None, status: str | None,
                 conclusion: str | None, started_at: str | None) -> CICheck:
    """A check run, keyed ``<workflow> / <name>`` for a GitHub Actions job, as two
    workflows may each name one ``build``. Twin of ``CICheck(name:...)``."""
    wf = workflow or ""
    if status != "COMPLETED":
        outcome = CI_UNDECIDED
    elif conclusion in ("SUCCESS", "NEUTRAL"):
        outcome = CI_PASSED
    elif conclusion in ("FAILURE", "TIMED_OUT", "STARTUP_FAILURE"):
        outcome = CI_FAILED
    elif conclusion == "CANCELLED":
        outcome = CI_CANCELLED
    else:
        outcome = CI_UNDECIDED
    return CICheck(f"{wf} / {name}" if wf else name, outcome, started_at or "")


def ci_status(context: str, state: str | None, created_at: str | None) -> CICheck:
    """A commit status. Twin of ``CICheck(context:...)``."""
    outcome = {"SUCCESS": CI_PASSED, "FAILURE": CI_FAILED, "ERROR": CI_FAILED}.get(
        state or "", CI_UNDECIDED)
    return CICheck(context, outcome, created_at or "")


def ci_checks(rollup: dict | None,
              unstarted: set[str] | frozenset[str] = frozenset()) -> list[CICheck]:
    """A ``statusCheckRollup``'s checks: a ``CheckRun`` (``name``) or a ``StatusContext``
    (``context``), any other node skipped. ``unstarted``: the ids of the check runs GitHub
    never started. Twin of ``CIRead.Rollup.checks``."""
    out: list[CICheck] = []
    for c in ((rollup or {}).get("contexts") or {}).get("nodes") or []:
        if not c:
            continue
        if c.get("name") is not None:
            wf = (((c.get("checkSuite") or {}).get("workflowRun") or {})
                  .get("workflow") or {}).get("name")
            run = ci_check_run(c["name"], wf, c.get("status"), c.get("conclusion"),
                               c.get("startedAt"))
            out.append(replace(run, outcome=CI_UNSTARTED) if c.get("id") in unstarted else run)
        elif c.get("context") is not None:
            out.append(ci_status(c["context"], c.get("state"), c.get("createdAt")))
    return out


def ci_latest(checks: list[CICheck]) -> dict[str, str]:
    """Each key's newest outcome among ``checks``: a re-run's, not the run it replaced,
    and one with no start time's over any that has one; on a tie, the later-listed. A run
    GitHub never started replaces only cancelled ones: what an older run found still
    stands. Twin of ``CIRead.latest``."""
    def newest(checks: list[CICheck]) -> dict[str, str]:
        kept: dict[str, CICheck] = {}
        for c in checks:
            prior = kept.get(c.key)
            if prior is None or c.at == "" or (prior.at != "" and c.at >= prior.at):
                kept[c.key] = c
        return {k: c.outcome for k, c in kept.items()}

    found = newest([c for c in checks if c.outcome not in (CI_UNSTARTED, CI_CANCELLED)])
    return {k: found.get(k, o) if o == CI_UNSTARTED else o for k, o in newest(checks).items()}


def ci_failing(checks: list[CICheck]) -> list[str]:
    """The checks whose newest result among ``checks`` failed or was cancelled, sorted.
    Twin of ``CIRead.failing``."""
    return sorted(k for k, o in ci_latest(checks).items() if o in (CI_FAILED, CI_CANCELLED))


def ci_regressions(failing: list[str] | tuple[str, ...],
                   base: list[list[CICheck]]) -> list[str]:
    """Of ``failing``, in its order, the checks a base branch does not fail too. Each is
    judged by the newest of the base's commits (newest first) that passed or failed it,
    as the newest often has no result yet. One no base commit decided counts: a check
    that runs only on PRs has no result there. Twin of ``CIRead.regressions``."""
    judged = [ci_latest(c) for c in base]

    def base_verdict(key: str) -> str | None:
        return next((o for b in judged if (o := b.get(key)) in (CI_PASSED, CI_FAILED)), None)

    return [k for k in failing if base_verdict(k) != CI_FAILED]


def ci_failed_runs(answer: object) -> list[str]:
    """The ids of the failed check runs in a ``monitor-prs`` or ``base-checks`` answer:
    what ``check-annotations`` is asked of. Twin of ``CIRead.failedRuns``."""
    if isinstance(answer, list):
        return [i for v in answer for i in ci_failed_runs(v)]
    if not isinstance(answer, dict):
        return []
    if answer.get("conclusion") == "FAILURE" and answer.get("id"):
        return [answer["id"]]
    return [i for v in answer.values() for i in ci_failed_runs(v)]


def ci_unstarted(env: dict) -> set[str]:
    """Of the check runs in a ``check-annotations`` answer, the ids of those GitHub never
    started: the account locked over billing, a payment failed, a budget spent. Twin of
    ``CIRead.unstarted``."""
    return {run["id"] for run in env["data"]["nodes"]
            if any(((a or {}).get("message") or "").startswith("The job was not started because")
                   for a in ((run or {}).get("annotations") or {}).get("nodes") or [])}


def ci_read(node: dict, unstarted: set[str] | frozenset[str] = frozenset()
            ) -> tuple[str, tuple[str, ...]]:
    """One ``monitor-prs`` PR node's head (``tip``) ``statusCheckRollup.state`` ("" with
    none) and :func:`ci_failing` checks; neither when the commit read is not the head
    (``headRefOid``), as a lagging index can leave it behind a push. ``unstarted`` as
    :func:`ci_checks` takes it. Twin of ``CIRead.Tip.rollup(at:)``'s state and checks."""
    tip = (node.get("tip") or {}).get("nodes") or []
    commit = ((tip[-1] or {}).get("commit") or {}) if tip else {}
    head = node.get("headRefOid") or ""
    rollup = commit.get("statusCheckRollup") if head and commit.get("oid") == head else None
    return (rollup or {}).get("state") or "", tuple(ci_failing(ci_checks(rollup, unstarted)))


@dataclass(frozen=True)
class CIBaseCommit:
    """One of a base branch's newest commits. Twin of ``CIRead.BaseCommit``."""

    oid: str
    checks: list[CICheck]


def ci_base_commits(env: dict, unstarted: set[str] | frozenset[str] = frozenset()
                    ) -> list[CIBaseCommit]:
    """``base-checks``' answer: the branch's newest commits, newest first; none for a
    branch that is gone. An answer with no ``data`` is a failed read, not a base with no
    results. ``unstarted`` as :func:`ci_checks` takes it. Twin of
    ``CIRead.baseCommits``."""
    data = env.get("data")
    if not isinstance(data, dict):
        raise ValueError("base-checks answered no data")
    ref = (data.get("repository") or {}).get("ref") or {}
    history = ((ref.get("target") or {}).get("history") or {}).get("nodes") or []
    return [CIBaseCommit((c or {}).get("oid") or "",
                         ci_checks((c or {}).get("statusCheckRollup"), unstarted))
            for c in history]


def ci_base_ref(branch: str) -> str:
    """``base-checks``' ``$ref`` for a base branch. Twin of ``CIRead.baseRef``."""
    return f"refs/heads/{branch}"


def ci_failed_at(checks: list[str], commits: list[CIBaseCommit]) -> str:
    """The newest of the base's ``commits`` (newest first) that decided one of ``checks``
    as failed, by :func:`ci_regressions`' rule; "" when none did. Twin of
    ``CIRead.failedAt``."""
    judged = [ci_latest(c.checks) for c in commits]
    at = [i for key in checks
          if (i := next((j for j, b in enumerate(judged)
                         if b.get(key) in (CI_PASSED, CI_FAILED)), None)) is not None
          and judged[i][key] == CI_FAILED]
    return commits[min(at)].oid if at else ""


# The most checks :func:`ci_shared_comment` names. Twin of ``CIFixConfig.maxNamed``.
CI_MAX_NAMED = 10
# What Swift's ``Character.isNewline`` is true of.
_NEWLINES = frozenset("\n\v\f\r\x85\u2028\u2029")


def ci_shared_comment(s: PRSnapshot) -> str | None:
    """The comment left on ``s`` when every check failing at its head fails on its base
    too (``assets/ci.json``'s ``sharedComment``); None when one does not, or the base
    commit is unknown. Twin of ``CIRead.sharedComment``."""
    if not (s.ci_failing and not s.ci_regressions and s.ci_shared_at and s.head_sha
            and s.base_ref):
        return None
    try:
        texts = core.ci()["sharedComment"]
        template = texts["one"] if len(s.ci_failing) == 1 else texts["many"]
    except (core.CoreError, KeyError):
        return None
    named = ["**" + "".join(ch for ch in c if ch not in "*`" and ch not in _NEWLINES)[:120] + "**"
             for c in s.ci_failing[:CI_MAX_NAMED]]
    more = len(s.ci_failing) - len(named)
    items = named + [f"{more} more"] if more > 0 else named
    checks = items[0] if len(items) == 1 else ", ".join(items[:-1]) + " and " + items[-1]
    for key, value in (("{head}", s.head_sha), ("{checks}", checks), ("{base}", s.base_ref),
                       ("{baseHead}", s.ci_shared_at)):
        template = template.replace(key, value)
    return template


def ci_shared_posted(head: str, bodies: list[str]) -> bool:
    """Whether one of ``bodies`` is :func:`ci_shared_comment` at ``head``: its text up
    to the head. Twin of ``CIRead.sharedPosted``."""
    try:
        one = core.ci()["sharedComment"]["one"]
    except (core.CoreError, KeyError):
        return False
    at = one.find("{head}")
    if not head or at < 0:
        return False
    mark = one[:at] + head
    return any(mark in b for b in bodies)


def bases_needed(snaps: list[PRSnapshot]) -> list[str]:
    """The base branches whose checks ``snaps`` need judging against: those of PRs
    failing a check, sorted. Twin of ``CIRead.basesNeeded``."""
    return sorted({s.base_ref for s in snaps if s.ci_failing and s.base_ref})


# MARK: - Retry reconciler (mirrors ReviewReconcile.swift)

RETRY_BASE = 5 * 60.0  # 5 min between the 1st and 2nd attempt
RETRY_MAX_BACKOFF = 3 * 60 * 60.0  # 3 h ceiling
RE_REQUEST_COOLDOWN = 60 * 60.0  # 1 h suppression on a changed request stamp

# The ``ReviewAttempt.requested_at`` stamp each monitor files its dispatches under.
# The review-thread reconciler has no GitHub timestamp to use — the PR simply is or
# isn't in the state it watches — so a constant stands in. (A review request has a
# real timestamp, and ``"-"`` is :func:`decide`'s unknown-stamp sentinel for one that
# is missing; a CI or conflict fix's is its head sha.)
#
# Single-sourced because two places write the same stamp: the reconciler when it
# dispatches, and the queue when it runs a dispatch the cap deferred
# (``AgentJob.attempt_stamp``). Two spellings of "unresolved" would not fail
# anything loudly — :func:`decide` would just read the queue's record as a
# *different* request and hold the retry for the 1h re-request cooldown instead of
# the 5m→3h ladder. Twin of ``Store.AttemptStamp`` on macOS.
STAMP_UNRESOLVED_REVIEW = "unresolved"


def retry_delay(attempts: int) -> float:
    """Exponential backoff before the ``attempts``-th dispatch may retry: 5m, 10m,
    20m, … capped at 3h. ``attempts`` is the number already made."""
    if attempts < 1:
        return 0.0
    return min(RETRY_BASE * (2 ** (attempts - 1)), RETRY_MAX_BACKOFF)


@dataclass
class ReviewAttempt:
    """A record of the last dispatch for one PR (keyed by its item key)."""

    requested_at: str  # ISO8601 stamp, the sentinel "unresolved", or a head sha (CI, conflicts)
    last_dispatched_at: float  # epoch seconds
    attempts: int
    #: When a run for this request ended on its agent's own word that the turn was over
    #: (:attr:`agentstate.Resolution.reported`). It finished, so whatever it left on the
    #: PR - nothing included - is its answer, and the request is not retried.
    concluded_at: float | None = None
    #: CI: its base was seen failing every check failing at this head since the dispatch,
    #: so ``concluded_at`` does not hold the head (:func:`ci_rearmed`).
    rearmed: bool = False


def decide(
    prior: ReviewAttempt | None,
    stamp: str,
    in_flight: bool,
    banned: bool,
    now_ts: float,
) -> tuple[str, float]:
    """Whether to (re)dispatch an agent for a PR (mirrors ReviewReconcile.decide).

    Returns ``(action, value)`` where action is one of ``"banned"``,
    ``"in_flight"``, ``"cooling"`` (value = seconds remaining), ``"concluded"`` (a run
    for this very request finished on its own word and it is still owed: it chose to
    post nothing) or ``"dispatch"`` (value = attempt number, ``1`` for the first).
    """
    if banned:
        return ("banned", 0.0)
    if in_flight:
        return ("in_flight", 0.0)
    if prior is None:
        return ("dispatch", 1)
    elapsed = now_ts - prior.last_dispatched_at
    if prior.requested_at == stamp:
        if prior.concluded_at is not None:
            return ("concluded", 0.0)
        delay = retry_delay(prior.attempts)
        if elapsed < delay:
            return ("cooling", delay - elapsed)
        return ("dispatch", prior.attempts + 1)
    # A different request stamp (e.g. force-push churn): suppress for the cooldown.
    if elapsed < RE_REQUEST_COOLDOWN:
        return ("cooling", RE_REQUEST_COOLDOWN - elapsed)
    return ("dispatch", 1)


def ci_decide(prior: ReviewAttempt | None, head: str, in_flight: bool,
              now_ts: float) -> tuple[str, float]:
    """:func:`decide` for the CI reconciler, its stamp being the PR's head. A new failing
    head waits out :data:`RE_REQUEST_COOLDOWN` after the last dispatch, or the ladder's
    delay for the attempts so far if longer, and counts on from them: fixes that each
    fail again slow to the ladder's ceiling. Twin of ``CIReconcile.decide``."""
    if prior is None or prior.requested_at == head or in_flight:
        held = replace(prior, concluded_at=None) if prior is not None and prior.rearmed else prior
        return decide(held, head, in_flight, False, now_ts)
    delay = max(RE_REQUEST_COOLDOWN, retry_delay(prior.attempts))
    elapsed = now_ts - prior.last_dispatched_at
    if elapsed < delay:
        return ("cooling", delay - elapsed)
    return ("dispatch", prior.attempts + 1)


def ci_rearmed(prior: ReviewAttempt, head: str) -> ReviewAttempt:
    """``prior`` for a head whose every failing check its base fails too: a run that
    ended on it, before or after, does not conclude it, so once the base passes them the
    head is asked again, on the ladder. Twin of ``CIReconcile.rearmed``."""
    return replace(prior, rearmed=True) if prior.requested_at == head else prior


#: The runs a head gets while Settings sets none, and the range it may set.
CONFLICT_MAX_ATTEMPTS = 3
CONFLICT_ATTEMPTS_RANGE = range(1, 11)


def conflict_attempts(setting) -> int:
    """A setting of the runs per head as :func:`conflict_decide` takes it. Twin of
    ``ConflictReconcile.attempts``."""
    try:
        n = int(setting)
    except (TypeError, ValueError):
        return CONFLICT_MAX_ATTEMPTS
    return min(max(n, CONFLICT_ATTEMPTS_RANGE[0]), CONFLICT_ATTEMPTS_RANGE[-1])


def conflict_decide(prior: ReviewAttempt | None, head: str, in_flight: bool,
                    now_ts: float, attempts: int = CONFLICT_MAX_ATTEMPTS) -> tuple[str, float]:
    """:func:`decide` for the conflict reconciler, its stamp being the PR's head. A head
    ``attempts`` runs left conflicting is ``"exhausted"``, however they ended: only a new
    head, or the PR turning mergeable, starts over. Twin of ``ConflictReconcile.decide``."""
    action, val = decide(prior, head, in_flight, False, now_ts)
    if action == "dispatch" and val > attempts:
        return ("exhausted", 0.0)
    return (action, val)


def concluded(retired, verdicts: dict, kind: str | None = None) -> set[str]:
    """The items whose run of ``kind`` (a review requested of me, the default, or a CI
    or conflict fix) ended on its agent's own word: retired runs whose ledger key is
    ``kind``'s and whose verdict is ``reported``. A run that died, failed or was reaped
    says nothing about whether it meant to post, so its request stays on the retry
    ladder. Twin of ``ReviewReconcile.concluded``."""
    kind = WORK_REVIEW_REQ if kind is None else kind
    return {r.item for r in retired
            if r.ledger_key.startswith(kind + ":")
            and r.item is not None
            and getattr(verdicts.get(r.run_id), "reported", False)}


def conclude(attempts: dict, prs: set[str], now_ts: float) -> dict:
    """``attempts`` with each of ``prs``' records (item keys, as the review-request
    monitor keys them) stamped concluded."""
    return {k: (replace(a, concluded_at=now_ts) if k in prs else a)
            for k, a in attempts.items()}


def retained(attempts: dict, owed: dict, now_ts: float) -> dict:
    """The records worth keeping after a poll. Each is kept until it ages past the
    backoff ceiling, not the moment the review lands: a force-push dismisses my review
    (briefly un-owing it) then re-requests, and the record is what lets
    :data:`RE_REQUEST_COOLDOWN` read that as churn. A concluded record is kept for as
    long as that same request is still owed (``owed``: item key -> stamp), because
    dropping it re-dispatches the request. Twin of ``ReviewReconcile.retained``."""
    return {k: a for k, a in attempts.items()
            if now_ts - a.last_dispatched_at < RETRY_MAX_BACKOFF
            or (a.concluded_at is not None and owed.get(k) == a.requested_at)}


# MARK: - Review request (mirrors AutofixMonitor.ReviewRequest)


@dataclass(frozen=True)
class ReviewRequest:
    """A PR that has requested MY review, with the timestamps needed to decide
    whether I still owe a review."""

    number: int
    title: str
    url: str
    author: str
    author_association: str
    files: list[str]
    requested_at: str | None  # latest "review requested from me" (ISO8601)
    my_last_review_at: str | None  # my latest review submission (ISO8601)
    head_sha: str = ""  # head commit sha - the "@sha" part of :func:`ledger_key`
    my_last_comment_at: str | None = None  # my latest top-level comment (ISO8601)

    @property
    def item(self) -> str | None:
        return item_key_from_url(self.url)

    @property
    def my_last_response_at(self) -> str | None:
        """The most recent time I responded to this PR — a formal review submission
        OR a top-level comment, whichever is later: a top-level comment of mine answers
        the request too, and a review-only signal reads one answered that way as
        forever-owed. ISO8601 strings compare chronologically, so ``max``
        picks the latest."""
        times = [t for t in (self.my_last_review_at, self.my_last_comment_at) if t]
        return max(times) if times else None

    @property
    def stamp(self) -> str:
        """The ``ReviewAttempt.requested_at`` this request's dispatches are filed
        under — its own request timestamp, or :func:`decide`'s unknown-stamp
        sentinel when GitHub reported none. Read in two places (the monitor when it
        dispatches, the queue when it runs a dispatch the cap deferred), which is
        why it is one expression rather than two."""
        return self.requested_at or "-"

    @property
    def owe_review(self) -> bool:
        """I owe a review when I'm requested and that request is newer than my last
        response to this PR (review or comment). A genuine re-request stamps a newer
        timestamp and re-arms this even after I've responded once."""
        if self.requested_at is None:
            return True
        last = self.my_last_response_at
        if last is None:
            return True
        return self.requested_at > last


# MARK: - Verdict-withhold policy (mirrors VerdictPolicy in Review.swift)


def is_community(author_association: str) -> bool:
    """A PR author outside the trusted associations (OWNER/MEMBER/COLLABORATOR/
    CONTRIBUTOR by default, from filters.json)."""
    from . import core

    trusted = {a.upper() for a in (core.filters().get("trustedAssociations") or [])}
    if not trusted:
        trusted = {"OWNER", "MEMBER", "COLLABORATOR", "CONTRIBUTOR"}
    return author_association.upper() not in trusted


@dataclass(frozen=True)
class VerdictPolicy:
    """The three configurable suppressors for an auto-review's final verdict. A PR
    matching any enabled row gets inline comments only; otherwise it may get a
    verdict."""

    withhold_skill: bool = True
    withhold_installer: bool = True
    withhold_community: bool = True

    def withhold_reasons(self, files: list[str], author_association: str) -> list[str]:
        from .models import Filters

        reasons: list[str] = []
        if self.withhold_skill and any(Filters.is_skill_file(f) for f in files):
            reasons.append("touches a SKILL")
        if self.withhold_installer and any(Filters.is_installer_file(f) for f in files):
            reasons.append("touches the installer")
        if self.withhold_community and is_community(author_association):
            reasons.append("community PR")
        return reasons

    def allows_verdict(self, files: list[str], author_association: str) -> bool:
        return not self.withhold_reasons(files, author_association)


# MARK: - Auto-review author allowlist (mirrors AuthorAllowlist in Review.swift)
#
# Which PR authors the review-requests monitor may act on at all. The ban list
# answers "never this person"; this answers "only these people", and the two are read
# in that order - a listed author who is also banned is still not reviewed. It is
# stored as the raw line the operator typed rather than a parsed list, so what they
# edit is what is kept and :func:`parse_author_allowlist` is the one reader.
#
# EMPTY MEANS EVERYONE. The list narrows; an applet never told otherwise auto-reviews
# exactly what it always did.


def parse_author_allowlist(text: str) -> list[str]:
    """The logins in one operator-typed line: comma- or whitespace-separated, a
    leading ``@`` optional. A login repeated in another case is kept once - GitHub
    logins are case-insensitive, so two spellings are one person."""
    seen: set[str] = set()
    out: list[str] = []
    for field in re.split(r"[,\s]+", text or ""):
        login = field.lstrip("@")
        if not login or login.lower() in seen:
            continue
        seen.add(login.lower())
        out.append(login)
    return out


def author_allowed(login: str, allowed: list[str]) -> bool:
    """Whether this author's PR may be auto-reviewed. A non-empty list is closed, so
    an author GitHub could not name - a deleted account reaches the monitor as ``""`` -
    falls outside it."""
    if not allowed:
        return True
    low = (login or "").lower()
    return any(a.lower() == low for a in allowed)


# MARK: - Auto-review depth table (mirrors AutoReviewDepth in Review.swift)

AUTO_REVIEW_DEFAULT_DEPTH = "standard"


@dataclass(frozen=True)
class AutoReviewOverride:
    """One row of the auto-review depth table: PRs by ``login`` are reviewed at
    ``depth``. A ``None`` login is me, whoever that is in the repo under review; ``""``
    is a row whose login is not typed yet, and names nobody. ``to_json`` is the shape
    Swift's ``Codable`` writes, which leaves a ``nil`` login out."""

    login: str | None
    depth: str

    def to_json(self) -> dict:
        return {"depth": self.depth} if self.login is None else {
            "login": self.login, "depth": self.depth}

    @classmethod
    def from_json(cls, d: object) -> AutoReviewOverride | None:
        if not isinstance(d, dict):
            return None
        login, depth = d.get("login"), d.get("depth")
        if not isinstance(depth, str) or not isinstance(login, (str, type(None))):
            return None
        return cls(login, depth)


AUTO_REVIEW_SEED = (AutoReviewOverride(None, "max"),)


def auto_review_depth(author: str, me: str, overrides, otherwise: str) -> str:
    """The depth an auto-review runs at: that of the first table row naming the PR's
    author, else the operator's default. Logins compare case-insensitively, a leading
    ``@`` off."""
    who = (author or "").lower()
    if not who:
        return otherwise
    for row in overrides:
        login = me if row.login is None else row.login.strip().lstrip("@")
        if (login or "").lower() == who:
            return row.depth
    return otherwise


# MARK: - The monitors' kinds of work (mirrors AutofixWork in Autofix.swift)

WORK_REVIEW_REQ = "review"  # reviews requested of me → duty "review"
WORK_REVIEW_REPLY = "review-reply"  # replies to reviews on MY PRs → duty "review"
WORK_CONFLICTS = "conflicts"  # conflict fixes on MY PRs → duty "conflicts"
WORK_CI = "ci"  # CI fixes on MY PRs → duty "ci"


def _pr_ref(pr_url: str) -> str | None:
    """``<host>/<owner>/<repo>#<n>`` for a PR URL (a GitLab merge request's owner is its
    whole namespace), or None when it isn't one."""
    from urllib.parse import urlparse

    try:
        u = urlparse(pr_url)
    except ValueError:
        return None
    host = (u.hostname or "").lower()
    parts = [p for p in (u.path or "").split("/") if p]
    if not host or not parts or not parts[-1].isdigit():
        return None
    if len(parts) == 4 and parts[2] == "pull":
        return f"{host}/{parts[0]}/{parts[1]}#{parts[3]}"
    if len(parts) >= 5 and parts[-3:-1] == ["-", "merge_requests"]:
        return f"{host}/{'/'.join(parts[:-3])}#{parts[-1]}"
    return None


def ledger_key(kind: str, pr_url: str, head_sha: str) -> str:
    """The telemetry ledger's identity for one unit of monitor work:
    ``<kind>:<host>/<owner>/<repo>#<n>@<sha>``, and the same shape WITHOUT ``@sha``
    while the head sha is unknown. ``""`` when the URL is not a PR's.

    The sha-less fallback exists because the work still gets dispatched, and without
    an entry it would be missing from every figure on the Telemetry screen. Its cost
    is that two pushes to one PR fold into one ledger task while the sha is unknown,
    which understates the count rather than inventing one.
    """
    ref = _pr_ref(pr_url)
    if ref is None:
        return ""
    return f"{kind}:{ref}@{head_sha}" if head_sha else f"{kind}:{ref}"


# MARK: - Unified dispatch gate (one workflow, two triggers)
#
# The SPAWN buttons and the auto-monitors are two TRIGGERS for the very same workflow:
# run one agent job. Everything from "run X (on PR #n)" onward - the ban check,
# in-flight dedup, spawn focus, activity label, counters - is decided HERE, once, so the
# interfaces cannot drift apart. Triggers stay thin: a click, or a poll's backoff
# decision. (2026-07-20: the drift was not hypothetical - dedup lived only on some
# paths, dupes followed.)
#
# The intended trigger asymmetries, in full (anything else is a bug):
# - focus: a panel spawn brings the terminal forward, an auto spawn must not
#   steal focus (moot on Linux - review.spawn opens a new window or none);
# - capacity: only auto work is held to the device's automatic-task cap - a
#   human's click is one deliberate agent, not a monitor emptying its queue
#   (dispatch_decide);
# - disk: only auto work is held to the free-space floor (:mod:`diskfloor`) - a
#   human starting one agent on a tight disk is their call (dispatch_decide);
# - memory: only auto work is held to the free-memory floor (:mod:`memfloor`),
#   for the same reason (dispatch_decide);
# - budget: only auto work is held to what is left of the limits it spends
#   against - a human spending their own last slice is their call (dispatch_decide);
# - counters: only a monitor's FIRST dispatch counts as auto-handled work
#   (dispatch_bumps_counter);
# - label: auto work carries the "Auto · " prefix unless it is an ask, retries are
#   surfaced the same way on both (dispatch_label).
#
# Swift twin: AgentDispatchGate in DiplomatCore/Autofix.swift - keep semantics
# byte-equivalent (see the parity tests on both sides).

SOURCE_PANEL = "panel"
SOURCE_AUTO = "auto"

VERDICT_PROCEED = "proceed"
VERDICT_IN_FLIGHT = "in_flight"  # an agent already works this PR or fixes this issue - whoever asks
VERDICT_BANNED = "banned"  # prompt-injection ban on the author - whoever asks
VERDICT_AT_CAPACITY = "at_capacity"  # this device already runs its cap (auto only)
VERDICT_UNAFFORDABLE = "unaffordable"  # not enough rate limit left (auto only)
VERDICT_NOT_ALLOWED = "not_allowed"  # author outside the auto-review allowlist
VERDICT_LOW_DISK = "low_disk"  # the disk agents write to is below its floor (auto only)
VERDICT_LOW_MEMORY = "low_memory"  # this device's memory is below its floor (auto only)


def dispatch_decide(
    source: str,
    banned: bool,
    agent_on_pr: bool,
    at_capacity: bool,
    unaffordable: bool = False,
    outside_allowlist: bool = False,
    low_disk: bool = False,
    low_memory: bool = False,
    paused: bool = False,
    network: bool = False,
) -> str:
    """The one decision both interfaces obey, in fixed precedence: ban, then the
    auto-review allowlist, then in-flight, then (auto only) this device's free
    disk, its free memory, its concurrency cap and its rate-limit budget.

    The two author verdicts lead together because they are the same kind of fact -
    a standing statement about a person, true before this poll and after it - while
    everything below them is about this machine at this moment. ``outside_allowlist``
    is the caller's business to compute: it is a statement about the review monitor's
    work alone, so a sweep, a wizard press and the reconcilers over my own PRs
    all pass ``False``.

    A saturated device leaves the work for a later poll: the reconciler retries it
    on the next tick (the refusal writes no attempt record, so no backoff engages).

    The budget holds a job the same way: an account with nothing left to spend
    cannot finish the agent it would start, and holding the job costs nothing but
    the wait for a window to refill or a balance to be topped up. It ranks BELOW
    capacity only because capacity is the measurement already in hand - a saturated
    device has no slot to spend a budget on, so the probe is never worth taking.

    The disk leads both. An agent started on a nearly full disk cannot finish
    and pushes the machine toward ENOSPC, wherever its bay or its budget stands; a
    freed bay does not free space, so it is the hold the operator has to act on and
    the one the feed should name while several hold; and one ``statvfs`` is the
    cheapest of the measurements.

    Memory comes next, for the disk's reason: an agent started short of it pushes the
    machine toward swapping, wherever its bay or its budget stands.

    Capacity arrives as its two halves: ``at_capacity`` is this device running its
    cap, ``paused`` is the operator holding the work (a paused item, or the queue's
    auto-run off). Either one is ``at_capacity``.

    With ``network`` on another machine may run the job, so this device's disk,
    memory, cap and budget are not asked: they reach the daemon through
    :func:`network.admit`. ``paused`` still holds: it is about the work, not the machine."""
    if banned:
        return VERDICT_BANNED
    if outside_allowlist:
        return VERDICT_NOT_ALLOWED
    if agent_on_pr:
        return VERDICT_IN_FLIGHT
    if network:
        return VERDICT_AT_CAPACITY if source == SOURCE_AUTO and paused else VERDICT_PROCEED
    if source == SOURCE_AUTO and low_disk:
        return VERDICT_LOW_DISK
    if source == SOURCE_AUTO and low_memory:
        return VERDICT_LOW_MEMORY
    if source == SOURCE_AUTO and (at_capacity or paused):
        return VERDICT_AT_CAPACITY
    if source == SOURCE_AUTO and unaffordable:
        return VERDICT_UNAFFORDABLE
    return VERDICT_PROCEED


# MARK: - The device's automatic-task cap
#
# A poll finds every unit of pending work at once — N conflicted PRs, N reviews
# owed — and, before this cap existed, dispatched all of them in one pass: N
# terminal windows, N `claude` sessions, one machine. The cap is the device's,
# not the monitor's: it bounds how many automatic agents Diplomat has RUNNING
# here, so it holds across the review monitor and the conflict reconciler alike.

DEFAULT_AUTO_TASK_LIMIT = 2
MIN_AUTO_TASK_LIMIT = 1
MAX_AUTO_TASK_LIMIT = 16


def clamp_auto_task_limit(value: int) -> int:
    """The configured cap, held inside the range the UI offers. A stored 0 would
    silently stop all automatic work while both monitor toggles still read "on",
    so the floor is 1 — pausing is what those toggles are for."""
    return max(MIN_AUTO_TASK_LIMIT, min(MAX_AUTO_TASK_LIMIT, value))


# MARK: - The device's spending budget
#
# The cap above bounds how many automatic agents run at once; this bounds whether
# any of them should start at all. A machine can have three empty bays and 4% of
# its weekly window left, and spending that on an auto-review is how the operator
# finds the limit gone the next time they sit down to work.
#
# There are two currencies, because there are two ways an agent is paid for. Claude
# Code spends a rate-limit window Anthropic publishes only as a percentage; every
# other runner spends an account billed in money. The arithmetic below is the same
# either way and is written in neither unit — `budget_decide` compares what a
# ceiling has left against what a task needs, and the caller says which currency
# both are in.
#
# What a task costs is a measurement, not a guess: the telemetry ledger prices
# every finished agent — against the 7-day window (telemetry.summarize
# → `per_task_week`), or, for a runner billed in money, at what the provider charged for
# the model it ran on (`per_task_usd`). So the question "can we afford one more" has
# a statistical answer — and the one worth asking is about the NEXT task, not about
# the average one. The distribution is right-skewed (most small, a few enormous),
# so a gate set at the mean would wave through the expensive tail every time.
#
# Hence a one-sided upper PREDICTION bound, at the normal quantile for
# `autoBudgetConfidence`. Costs are not normal, and that quantile takes a short
# ledger's spread as exact, so the confidence sets how strict the gate is rather
# than how many tasks overrun it: on real ledgers, when the bound is priced from
# twenty tasks or more, more than 1% of tasks overrun the 99% bound they are
# gated on, and fewer than 20% overrun the 80% one.
#
# Swift twin: AgentDispatchGate in DiplomatCore/Autofix.swift.

#: Supported confidence levels (percent) and their ONE-SIDED standard-normal
#: quantiles. One-sided because only the upper tail is a budget question: nothing
#: goes wrong when a task turns out cheaper than predicted. (The Telemetry
#: screen's own band is a different statistic — a two-sided interval on the MEAN,
#: z = 1.96 — and the two are not interchangeable.)
BUDGET_CONFIDENCE_Z = {50: 0.0, 80: 0.8416, 90: 1.2816, 95: 1.6449, 99: 2.3263}

DEFAULT_BUDGET_CONFIDENCE = 95
#: Share of a window to keep in hand when the ledger cannot price a task yet.
DEFAULT_BUDGET_FLOOR_PCT = 20.0
#: Dollars to keep in hand for the same reason, on an account billed in money. A
#: floor expressed as a share would mean nothing there: the ceilings are a key's cap
#: and a credit balance, and 20% of a balance is 20% of however much was last topped
#: up rather than any fixed amount of work.
DEFAULT_BUDGET_RESERVE_USD = 1.0
#: The most it can be set to. A percentage has 100 to stop at and money has nothing,
#: so this is a chosen bound rather than a derived one — chosen well past any real
#: setting (it is four times this machine's whole weekly key cap) and shared with the
#: slider that sets it, because a knob whose range and whose clamp disagreed would
#: quietly rewrite a hand-edited file the first time it was touched.
MAX_BUDGET_RESERVE_USD = 100.0
#: A prediction bound needs a spread, and the sample standard deviation of one
#: observation is 0 — which would report a single cheap task as certainty. Below
#: this the ledger has no answer and the floor stands in, however the caller's own
#: minimum is configured.
MIN_BUDGET_SAMPLES = 2

WINDOW_WEEK = "week"  # the 7-day rate-limit window
WINDOW_KEY = "orKey"  # the OpenRouter API key's own spend cap
WINDOW_CREDITS = "orCredits"  # the OpenRouter account's credit balance

#: What a verdict's figures are denominated in. A rate limit is only ever published
#: as a percentage and an OpenRouter account only ever as money, so the unit follows
#: from which ceiling was read and is carried so the feed can say which it meant.
UNIT_PCT = "pct"
UNIT_USD = "usd"
#: All of a rate-limit window, in :data:`UNIT_PCT`: the most one task can be asked to
#: fit inside.
WHOLE_WINDOW_PCT = 100.0


def clamp_budget_confidence(value: int) -> int:
    """The configured confidence, snapped to a level :data:`BUDGET_CONFIDENCE_Z`
    has a quantile for.

    Rounds UP to the next supported level rather than to the nearest, so a
    hand-edited file lands on the stricter of the two neighbours: a value this
    table cannot honour should hold work back, never wave it through on a looser
    bound than was asked for."""
    levels = sorted(BUDGET_CONFIDENCE_Z)
    return next((lvl for lvl in levels if lvl >= value), levels[-1])


def budget_z(confidence: int) -> float:
    """The one-sided normal quantile for a confidence level (percent)."""
    return BUDGET_CONFIDENCE_Z[clamp_budget_confidence(confidence)]


def clamp_budget_floor_pct(value: float) -> float:
    """The configured floor, held to a real share of a window. 0 is allowed and
    means "spend it to the last drop while the ledger is still thin"."""
    if not math.isfinite(value):
        return DEFAULT_BUDGET_FLOOR_PCT
    return max(0.0, min(100.0, value))


def clamp_budget_reserve_usd(value: float) -> float:
    """The configured dollar reserve, held to what the knob can express. 0 is allowed
    and means "spend it to the last cent while the ledger is still thin"."""
    if not math.isfinite(value):
        return DEFAULT_BUDGET_RESERVE_USD
    return max(0.0, min(MAX_BUDGET_RESERVE_USD, value))


def task_cost_bound(mean: float, sd: float, count: int, *,
                    z: float, min_sample: int) -> float | None:
    """The prediction bound for one more auto-task, in whatever unit ``mean``/``sd``
    are measured in — the upper end of a one-sided prediction interval,
    ``mean + z·sd·√(1 + 1/n)``.

    The ``√(1 + 1/n)`` is what makes this a bound on the NEXT observation rather
    than on the mean: it carries the spread of the tasks themselves plus the
    uncertainty in where their average sits, and so stops narrowing as the ledger
    fills. (The interval the Telemetry screen draws is the other one, ``z·sd/√n``,
    and converges on the mean — a gate built from it would end up approving the
    average task and waving the expensive tail through.)

    None when the ledger cannot answer: fewer finished-and-priced tasks than the
    caller's minimum, or a non-finite figure from an unusable one. The caller then
    falls back to the configured floor."""
    if count < max(MIN_BUDGET_SAMPLES, min_sample):
        return None
    if not (math.isfinite(mean) and math.isfinite(sd) and math.isfinite(z)):
        return None
    return mean + z * sd * math.sqrt(1.0 + 1.0 / count)


@dataclass(frozen=True)
class Budget:
    """Whether what is left of the ceilings this machine spends against covers one
    more auto-task, and the arithmetic that decided it — the numbers the activity
    feed quotes back when work is held."""

    affordable: bool
    #: The ceiling the verdict came from: the one with the LEAST headroom, whether
    #: it refused or not, so the same field explains an approval and a refusal.
    #: Empty when none of them had a reading and nothing was decided.
    window: str = ""
    #: What that ceiling had left, and what a task was required to fit inside — both
    #: in :attr:`unit`, and only ever comparable to each other.
    left: float = 0.0
    needed: float = 0.0
    #: True when ``needed`` was priced from the ledger, False when the telemetry was
    #: too thin and the configured floor stood in for it.
    measured: bool = False
    #: Which currency the two figures are in (:data:`UNIT_PCT`, :data:`UNIT_USD`).
    unit: str = UNIT_PCT
    #: The Claude Code account the verdict is about, by name, where several are listed.
    account: str = ""


def budget_decide(windows: list[tuple[str, float | None, float | None]],
                  floor: float, unit: str = UNIT_PCT) -> Budget:
    """Can one more automatic task be afforded right now?

    ``windows`` is the ceilings this machine's work is spent against, each as
    ``(name, left, cost-of-one-task)`` in a single unit — percentages of a rate limit
    for a Claude Code machine, dollars for one billed by an OpenRouter account. Every
    one of them gates, because any can be the one that runs out: a key's cap is what
    stops work this week and the credit balance is what stops it altogether. A task has to fit inside what is left of
    each.

    A ceiling with no cost measurement falls back to ``floor`` — "keep this much in
    hand" — which is the whole of the answer on a machine whose ledger has not priced
    a task yet.

    So does a rate limit whose task is priced above the whole window
    (:data:`WHOLE_WINDOW_PCT`): no window could cover it, so nothing would start until
    the counts behind the price left the ledger's lookback, and one outlier count is
    enough to put it there.

    A ceiling with **no reading at all** is skipped, and a call where none has one is
    affordable. That is deliberate: a usage probe can be switched off
    (``DIPLOMAT_QUOTA_PROBE=0``, ``DIPLOMAT_SPEND_PROBE=0``), logged out, or simply
    offline, and a gate that read silence as "no budget" would take a machine's
    automatic work with it every time the network dropped. The gate exists to spend a
    *measured* limit carefully; with nothing measured it has no opinion, and the task
    cap is still in front of it.

    Ties go to the ceiling listed first, so a caller decides which of two equally
    binding ones it would rather name.
    """
    tightest: Budget | None = None
    for window, left, cost in windows:
        if left is None:
            continue
        if unit == UNIT_PCT and cost is not None and cost > WHOLE_WINDOW_PCT:
            cost = None
        needed = floor if cost is None else cost
        if tightest is not None and left - needed >= tightest.left - tightest.needed:
            continue  # an earlier ceiling is the binding one
        tightest = Budget(affordable=left >= needed, window=window, left=left,
                          needed=needed, measured=cost is not None, unit=unit)
    return tightest if tightest is not None else Budget(affordable=True, unit=unit)


def dispatch_label(source: str, core: str, attempt: int = 1,
                   requested: bool = False) -> str:
    """The activity/session label both interfaces produce: same core, the source
    prefix and retry suffix applied identically everywhere.

    ``requested`` drops the prefix for an ask (:attr:`AgentJob.requested`). A review from
    a PR sweep, say, is dispatched as ``SOURCE_AUTO`` in every other respect (it waits
    for the cap, it holds a bay while it runs), but "Auto · " would pass it off as a
    monitor's find, and the operator asked for that one. Without the flag a requested
    review of #12 and the review-reply monitor's own dispatch on #12 read as the same
    row."""
    retry = f" · retry {attempt}" if attempt > 1 else ""
    prefix = "Auto · " if source == SOURCE_AUTO and not requested else ""
    return f"{prefix}{core}{retry}"


def dispatch_bumps_counter(source: str, attempt: int) -> bool:
    """Auto-handled counters bump only on a monitor's first dispatch - a retry is
    not new work handled, and a manual run is the user's own action."""
    return source == SOURCE_AUTO and attempt == 1


# MARK: - The queue behind the cap (mirrors AgentTasks.swift)
#
# The panel answers one question — what is this machine doing about my PRs — with
# one list, so the automatic work its cap is HOLDING and the slots of that cap with
# nothing in them are rows of the same list. Both the order those rows are shown in
# and the order the queue is drained in are decided here, pure: the sequence the
# operator reads off the panel and the sequence the monitor actually runs are then
# the same rules, not two implementations of an intention.
#
# Most of the queue is a *view* of what the monitors would re-offer, not a second
# copy of their state: the cap defers work by writing no attempt record, so every
# poll re-offers everything GitHub still owes and the list is rebuilt from that. Only
# the operator's arrangement of it is remembered, because that is the one thing a
# poll cannot reconstruct.
#
# The exception is the work asked for (QUEUE_REQUESTED_ACTIONS) — reviews, issue
# fixes, investigations, ratings, and the operator's ``!Diplomat`` and Slack asks.
# GitHub has nothing to re-offer them from — a PR does not record that someone wanted it
# reviewed, nor an issue that someone swept it — so that ask is the front-end's own list
# (``Store.requested_work``), and it is the front-end that offers one task per item on
# each poll until each is dispatched, or the Pipeline no longer owes one of its own
# (``pipeline.withdrawn``).


def queue_key(audit_action: str, item: str) -> str:
    """A queued task's identity, stable across polls and applet restarts: the
    verb plus the item it is about: an item key (:func:`prref.item_key`), a GitLab merge
    request's rating's ``<root key>!<n>`` (:func:`merge_request`), a Linear issue's
    :func:`linear_item`, an investigation's Slack ts, a Slack ask's
    :func:`slack_ask_item` or a remote machine manifest's id. Not the ledger
    key (:func:`ledger_key`) - that one is scoped to a head sha, so a push during the
    wait would read as a different task and lose the operator's place for it.

    The verb is part of the key because a PR can owe two different monitors at once
    (a conflict *and* an unaddressed review); they are two tasks, and the one that
    dispatches first makes the other read as in-flight rather than overwriting it. It
    is also what keeps the numbering spaces apart: issue #421 and PR #421 are
    unrelated pieces of work, and only the verb says which one a key names."""
    return f"{audit_action}:{item}"


def linear_item(identifier: str) -> str:
    """``linear:ENG-12``: a space of its own, so a Linear fix's queue key is no GitHub
    item's. Twin of ``Store.linearItem``."""
    return "linear:" + identifier


_MERGE_REQUEST = re.compile(r"(?:https?://)?[A-Za-z0-9.-]+(?::[0-9]+)?/(?:[\w.-]+/)+[\w.-]+"
                            r"/-/merge_requests/[0-9]+(?:[/?#]|$)", re.IGNORECASE)


def merge_request(url: str) -> bool:
    """Whether ``url`` links a GitLab merge request. GitLab numbers those apart from its
    issues, so the Pipeline knows one by ``<root key>!<n>``, GitLab's own reference, not by
    the :func:`prref.item_key` its issue of that number has too."""
    return _MERGE_REQUEST.match(url.strip()) is not None


def item_of_key(key: str) -> str | None:
    """The item key a queue key (:func:`queue_key`) is about, or ``None`` for one about
    no item: an investigation's, numbered by a Slack ts, a Slack ask's, or a Linear
    issue's fix or rating; and for a GitLab merge request's rating (:func:`queued_root`)."""
    _, _, rest = key.partition(":")
    return rest if split_item_key(rest) is not None else None


def queued_root(key: str) -> str | None:
    """The root key of the item the task queued as ``key`` is about, a GitLab merge
    request's rating's too; ``None`` for an investigation's or a Linear issue's. Twin of
    ``Store.queuedItemRoot``."""
    split = split_item_key(key.partition(":")[2].replace("!", "#"))
    return split[0] if split else None


# The verbs asked-for work is queued under. The first two are a sweep's — the same
# ones the Review-PRs and Fix-issues spawns write to the activity feed, because each ask
# is that spawn, split into one task per PR / per issue. The third is a Comms
# investigation: numbered by the Slack message's ts, and about no PR. The fourth is a
# Pipeline rating, run headless rather than by an agent. The next two are the operator's
# ``!Diplomat`` comments on a PR / merge request and on an issue (``commands.PR_KIND``,
# ``commands.ISSUE_KIND``). The last is the operator's own Slack ask (``SlackAsk``),
# keyed by its channel and first message, about no PR.
QUEUE_REVIEW_ACTION = "review"
QUEUE_ISSUES_ACTION = "issues"
QUEUE_INVESTIGATE_ACTION = "investigate"
QUEUE_RATE_ACTION = "rate"
QUEUE_COMMAND_ACTION = "command"
QUEUE_COMMAND_ISSUE_ACTION = "command-issue"
QUEUE_SLACK_ACTION = "slack"
QUEUE_REQUESTED_ACTIONS = frozenset(
    {QUEUE_REVIEW_ACTION, QUEUE_ISSUES_ACTION, QUEUE_INVESTIGATE_ACTION, QUEUE_RATE_ACTION,
     QUEUE_COMMAND_ACTION, QUEUE_COMMAND_ISSUE_ACTION, QUEUE_SLACK_ACTION})

# Removing what an agent left on a remote machine past the time it declared, keyed by the
# manifest's id. Not asked for: the remote-machines daemon offers it while it is due
# (``remotemachines.cleanups``).
QUEUE_CLEANUP_ACTION = "cleanup"

# The bands whose work waits behind the rest, nearest-first — a requested review, then
# a rating, then a conflict or CI fix, then a requested issue fix, then an investigation,
# which waits behind everything. Matched off the queue key rather than the job, because
# the operator's saved arrangement is a list of keys and has to be banded the same way
# after a restart, with no job to consult (`queue_order`).
QUEUE_LAST_BANDS = (
    frozenset({QUEUE_REVIEW_ACTION}),
    frozenset({QUEUE_RATE_ACTION}),
    frozenset({"conflicts", "ci"}),
    frozenset({QUEUE_ISSUES_ACTION}),
    frozenset({QUEUE_INVESTIGATE_ACTION}),
)


def queue_band(key: str) -> int:
    """Which band of the queue a task waits in: -1 for a remote machine's cleanup, 0 for the
    monitors' own finds, 1 for a
    requested review, 2 for a Pipeline rating, 3 for a conflict or CI fix, 4 for a
    requested issue fix, 5 for an investigation somebody asked for in Slack. Bands
    outrank the operator's arrangement; within one, the arrangement decides.

    A cleanup is first because what it removes fills a machine every agent shares, and it
    takes minutes.

    A monitor's find is next because it is answering something GitHub is already owed
    — a review requested of me, a thread on my PR waiting on a reply — and that debt is
    visible to other people. A requested review is next: someone else's PR is waiting
    on my read of it, close kin to the debt above but one the operator chose the moment
    for. A requested issue fix is my own backlog, nothing blocked on it, so it bands
    behind the review — a sweep of fifty issues never buries a review the operator also
    asked for. Neither runs ahead of a monitor's find; a Review-PRs sweep of fifty
    drafts otherwise buries every review request behind it for a day. A rating is
    backlog too, but runs in minutes and decides whether a fix is owed at all, so it goes
    ahead of the fixes.

    A conflict or CI fix comes after the finds, reviews and ratings, as the work most
    often made unnecessary by the work ahead of it: a review-reply agent works the same
    branch and lands its own merge on the way, and a review of someone else's PR can
    leave this one behind a rebase. Run first, it spends a bay of the cap on the branch as it was
    BEFORE that work landed, often on a conflict gone by the time it opens the diff. It
    goes ahead of an issue fix and an investigation: it holds up a PR already written,
    where they start new work.

    An investigation comes last, being a triage's reading of a Slack message, not an ask
    of a known PR or issue.

    The operator's ``!Diplomat`` comments band 0 with the monitors' finds, on either
    verb, and so do their own Slack asks: each is their explicit ask, made right now."""
    verb, _, _ = key.partition(":")
    if verb == QUEUE_CLEANUP_ACTION:
        return -1
    return next((i + 1 for i, band in enumerate(QUEUE_LAST_BANDS) if verb in band), 0)


def still_owed(audit_action: str, item: str, conflicting: set[str],
               failing_ci: set[str], owing_reply: set[str], closed: set[str]) -> bool:
    """Does the evidence of THIS poll still owe a task the queue is holding?

    A queued task carries the prompt and the verdict of the poll that staged it, which
    can be a whole poll period old by the time a slot frees — and in that gap the
    agent ahead of it in the queue was working the very branch it is about to open. So
    the drain asks again before it spends a bay: a conflict fix on a PR GitHub no
    longer calls conflicting, a CI fix on a head whose checks no longer fail, or a
    reply on a PR whose threads are answered, is work somebody already did.

    A PR that has left the open state retires every verb, the operator's own ask
    included: merged or closed, there is no branch left to fix and a review lands on a
    diff nobody will open again. ``closed`` is positive evidence — the PRs this cycle
    SAW closed — so a PR missing from it reads as open and its row stands, which is
    the safe direction for the one answer that also forgets the ask behind the row.

    While the PR is open, only the verbs ``conflicting``/``failing_ci``/``owing_reply``
    come from are answerable — all are jobs on MY PRs, and ``snaps`` is the fetch of
    exactly those. A review requested of me lives in the other fetch, and nothing on
    this machine retires it: it is owed until I review it, which is what the agent is for.
    A requested review is owed for the same reason, by its asker's word rather than
    GitHub's. Unanswerable is not stale, so it stands.

    ``item`` and the sets are item keys. Only ever asked about a task whose number is
    a PR's. An issue fix is numbered in the other space entirely,
    and the caller stands it down rather than pricing issue #421 against the PRs closed
    this cycle. An investigation is numbered by a Slack ts and is about no PR, so it
    always stands."""
    if audit_action in (QUEUE_INVESTIGATE_ACTION, QUEUE_SLACK_ACTION):
        return True
    if item in closed:
        return False
    if audit_action == "conflicts":
        return item in conflicting
    if audit_action == WORK_CI:
        return item in failing_ci
    if audit_action == "review-reply":
        return item in owing_reply
    return True


def failing_ci(snaps: list[PRSnapshot]) -> set[str]:
    """:func:`still_owed`'s ``failing_ci``: items whose head fails checks its base branch
    does not. Twin of ``AgentTaskQueue.failingCI``."""
    return {s.item for s in snaps if s.ci_regressions and s.item is not None}


def free_slots(limit: int, running: int) -> int:
    """Slots of the device's automatic-task cap with nothing running in them — the
    empty bays the panel draws under the queue.

    Clamped at zero because ``running`` can legitimately exceed the cap: it counts
    agents this device did not necessarily start (an untracked ``claude`` in ``ps``
    counts as automatic), and lowering the cap while agents run leaves them running.
    Both would otherwise render as a negative number of free slots."""
    return max(0, limit - running)


def queue_order(offered: list[str], saved: list[str]) -> list[str]:
    """The queue for this poll: everything still offered, in the order the operator
    last dragged it into, with tasks they have never arranged appended in the order
    the monitors found them.

    Keys that are no longer offered fall out — the work was taken by an agent,
    resolved, or its author banned — because a queue that outlived its evidence
    would hand "execute now" a task GitHub no longer owes.

    Asked-for work and conflict and CI fixes fall to the back in band order whatever
    order they were found in (:func:`queue_band`). The
    monitors find their work mid-cycle — the conflict reconciler runs before the
    review-request fetch even begins — so without the bands a poll's own sequence would
    decide, and a sweep of fifty drafts offered first would hold up every review GitHub
    is waiting on."""
    live = set(offered)
    out: list[str] = []
    seen: set[str] = set()
    for key in saved:
        if key in live and key not in seen:
            out.append(key)
            seen.add(key)
    for key in offered:
        if key not in seen:
            out.append(key)
            seen.add(key)
    # Stable, so the band is the only thing this re-orders: everything above keeps
    # its place within the band it lands in.
    return sorted(out, key=queue_band)


def queue_reorder(order: list[str], moving: str, onto: str) -> list[str]:
    """One drag: ``moving`` lands where it was dropped relative to ``onto`` — after
    it when it came from above, before it when it came from below.

    Both directions are needed for every position to be reachable. An "always insert
    before the row you dropped on" rule can never move a task to the end of the
    queue, which is exactly the arrangement someone reaches for first (this one is
    not urgent — run it last).

    A drag onto a key that is not in the queue, onto itself, or into another band is
    not a rearrangement and leaves the order alone. The last of those is the same
    answer as the first two rather than a partial move, because a conflict fix dragged
    above a review would be re-banded on the next poll and snap back: a drag that
    cannot survive one poll is better refused than shown landing."""
    if moving == onto or moving not in order or onto not in order:
        return order
    if queue_band(moving) != queue_band(onto):
        return order
    out = list(order)
    from_i, to_i = out.index(moving), out.index(onto)
    out.remove(moving)
    anchor = out.index(onto)
    out.insert(anchor + 1 if from_i < to_i else anchor, moving)
    return out


def slack_ask_item(ask: dict) -> str:
    """Twin of ``SlackAsk.item``: the channel and the first message's ts."""
    messages = ask.get("messages") or [{}]
    first = messages[0] if isinstance(messages[0], dict) else {}
    return f"{ask.get('channelID', '')}/{first.get('ts') or ask.get('rootTS', '')}"


@dataclass(frozen=True)
class AgentJob:
    """One agent job, whoever triggers it. The trigger supplies WHAT to run
    (config -> prompt, labels, PR identity); the store's ``dispatch_agent`` owns
    everything that HAPPENS - ban check, in-flight dedup, spawn, registration,
    counters. Twin of Store.AgentJob on macOS."""

    # "review" | "issues" | "conflicts" | "ci" | "audit" | "investigate" | "rate" | "command"
    # | "command-issue" | "slack" | "cleanup"
    kind: str
    audit_action: str  # activity-feed verb
    label: str  # label core (source prefix / retry suffix added by dispatch_label)
    prompt: str
    # The PR or issue link its run records; None for neither.
    pr_url: str | None = None
    # Set for a PR-scoped job only, never an issue's, and None for a PR in another
    # listed checkout; with ``pr_url`` it makes :attr:`item`, the dedup key.
    pr_number: int | None = None
    author_login: str | None = None  # whose PR, issue or Slack ask - the ban dimension
    # An investigation's other ban dimensions, as their words reach its agent: the logins
    # of the other Slack senders its prompt quotes (``InvestigateConfig.banLogins`` less
    # ``author_login``).
    quoted_logins: tuple[str, ...] = ()
    # Telemetry ledger identity (see ledger_key). Set for auto jobs only: the screen
    # measures the MONITORS, and a wizard click is the operator's own doing.
    ledger_key: str = ""
    # "review_requests" | "my_reviews" | "conflicts" | "ci" | "pipeline" | "cleanup"
    counter: str | None = None
    # The stamp the monitor that owns this job records against the PR when an agent
    # launches (``ReviewAttempt.requested_at``) — the request timestamp for a review
    # request, the head sha for a CI or conflict fix, STAMP_UNRESOLVED_REVIEW for the
    # review-thread reconciler.
    # Carried on the job so a dispatch the *queue* runs later starts the same retry
    # backoff the reconciler's own dispatch would have. Read only on that path: a
    # panel spawn keeps no attempt record, and an ask has no reconciler's stamp to
    # carry. A rating's is instead the stamp its job runs at, a cleanup's its manifest's id.
    attempt_stamp: str = ""
    # The checkout the agent works in: a repo root's, or another one listed in Settings.
    # None is whichever root is primary at spawn time, so a monitor job, which can wait
    # in the queue past a change of primary, names its root's path.
    checkout: str | None = None
    # What the job's prompt allows, for its Diplomacy Network offer
    # (:func:`network.offer_for`): the PR is the operator's own, a review may approve or
    # request changes, work on their own PR may mark it ready, an issue fix or an audit
    # opens PRs. Each is off unless the config behind the prompt granted it.
    own_pr: bool = False
    verdict: bool = False
    mark_ready: bool = False
    opens_prs: bool = False
    # Queued by a sweep (:attr:`RequestedWork.swept`).
    swept: bool = False

    @property
    def item(self) -> str | None:
        return item_key_from_url(self.pr_url or "") if self.pr_number is not None else None

    @property
    def ban_logins(self) -> tuple[str, ...]:
        """Every login a ban of which refuses this job."""
        return tuple(login for login in (self.author_login, *self.quoted_logins) if login)

    @property
    def requested(self) -> bool:
        """Whether this exact unit of work is an ask, as opposed to a find the monitors
        re-derive every poll. Read off the verb, which already distinguishes them:
        ``review``, ``issues``, ``investigate``, ``rate``, ``command``,
        ``command-issue`` and ``slack`` are asks — a Review or Fix-issues wizard click,
        or one of ``Store.requested_work`` — while the monitors dispatch under
        ``review-req``, ``review-reply``, ``conflicts`` and ``ci``. It decides the label
        (:func:`dispatch_label`) and, in the front-end, which queued rows can be
        cancelled."""
        return self.audit_action in QUEUE_REQUESTED_ACTIONS


@dataclass(frozen=True)
class RequestedWork:
    """One PR to review, issue to fix, investigation to run or item to rate that was
    asked for, or one of the operator's ``!Diplomat`` or Slack asks, waiting for a free
    slot.

    A sweep is expanded into one of these per item it covers instead of one agent told
    to work through all fifty, so each gets a bay of the task cap to itself and the
    panel can show, hold and reorder them one by one.

    This is the only work in the queue the applet has to REMEMBER. Everything else
    there is a monitor's find, re-derived from GitHub on every poll — but a PR records
    nothing about somebody having wanted it reviewed, nor an issue about somebody
    having swept it, so if this list is lost the ask is lost with it. Hence the whole
    payload rather than a number: it is what the prompt is assembled from, at the press
    and again after a restart, so the agent that eventually runs is the one the wizard
    would have opened at the click.

    Twin of Store.RequestedWork on macOS.
    """

    #: The PR number, the issue number, or the Slack ts of an investigation or of a
    #: Slack ask's first message — three numbering spaces, told apart by the verb in
    #: :attr:`key` and nowhere else. 0 for a Linear issue's fix or rating.
    number: int
    url: str
    #: Whose PR / issue — the pipeline's ban dimension. Empty where the sweep names
    #: nobody (my own PRs, an association scope).
    author: str
    #: The wizard config's ``prompt_payload`` for this one item; a rating's is its own
    #: (``url``, ``stamp``, ``forced``) and builds no prompt. Its ``kind`` is also the
    #: queue verb the ask waits under, so the payload carries its own discriminator.
    config: dict
    #: The item's root, as its ``LocalRepo.key``; "" in a row single-repo builds stored.
    repo: str = ""
    #: The Diplomacy Network task this ask is offered as, "" while no offer carries it.
    #: An offer is not a start: the ask stands until the work has run.
    offered: str = ""
    #: Queued by the Pipeline screen's Start fix, not by a sync; for a rating, forced by
    #: its Rate now (``pipeline.withdrawn``).
    by_hand: bool = False
    #: Queued by a Review-PRs or Fix-issues sweep, which sweeping again asks for anew.
    swept: bool = False
    #: The Pipeline ask the network carries that this one took the place of
    #: (``Store._request``), whose offer a sync that no longer owes it takes back
    #: (``Store._withdraw_pipeline_asks``). Dropped once this one is offered, which waits
    #: for the Pipeline's run to leave the book and may reuse its task id.
    displaced: RequestedWork | None = None

    @property
    def linear(self) -> str:
        """The identifier (``ENG-12``) of the Linear issue a fix or rating is of, or ""."""
        issue = self.config.get("linear")
        return str(issue.get("identifier") or "") if isinstance(issue, dict) else ""

    @property
    def pipeline(self) -> bool:
        """Asked for by the Pipeline, so its master switch pauses it (``Store.is_paused``).
        Twin of ``RequestedConfig.isPipeline``."""
        return bool(self.config.get("pipeline") or self.config.get("fastTrack")
                    or self.linear)

    @property
    def item(self) -> str | None:
        """The item key of the PR or issue asked about, a GitLab merge request's rating its
        ``<root key>!<n>`` (:func:`merge_request`), or ``None`` for a row that names no
        GitHub or GitLab item: an investigation, a Linear issue's fix, or a legacy row not
        yet given a repo."""
        if (self.action in (QUEUE_INVESTIGATE_ACTION, QUEUE_SLACK_ACTION) or not self.repo
                or self.linear):
            return None
        mark = "!" if self.action == QUEUE_RATE_ACTION and merge_request(self.url) else "#"
        return f"{self.repo.lower()}{mark}{self.number}"

    @property
    def action(self) -> str:
        """The queue verb this ask waits under, which is also its
        :class:`AgentJob` kind and the verb its dispatch writes to the activity
        feed."""
        return self.config.get("kind") or QUEUE_REVIEW_ACTION

    @property
    def key(self) -> str:
        """This ask's identity everywhere it has one: the queued task's id, the row the
        panel draws it as, and what ``_forget_requested`` drops it by. An
        investigation keeps its Slack ts, being about no repo; a Linear issue's fix its
        :func:`linear_item`; a Slack ask its channel and first message (``SlackAsk.item``)."""
        if self.action == QUEUE_SLACK_ACTION:
            return queue_key(self.action, slack_ask_item(self.config))
        return queue_key(self.action, self.item
                         or (linear_item(self.linear) if self.linear else str(self.number)))

    @property
    def label(self) -> str:
        """The row this task wears in the panel and the activity feed, with one repo
        root loaded (:meth:`label_among`)."""
        return self.label_among(1)

    def label_among(self, roots: int) -> str:
        """The row this task wears while ``roots`` repo roots are loaded, its item named
        by :func:`item_label`. Carries the depth because that is the choice a sweep is
        worth re-reading later: the same PR queued from a `max` sweep and from a `quick`
        one are different jobs. A rating and a ``!Diplomat`` ask have none.

        An investigation's label comes from its config (``InvestigateConfig.label``):
        its number is a Slack ts, which reads as nothing on a row."""
        if self.action in (QUEUE_INVESTIGATE_ACTION, QUEUE_SLACK_ACTION):
            return str(self.config.get("label", ""))
        root, mark, n = (self.item or "").rpartition("!")
        named = (item_label(f"{root}#{n}", roots).replace("#", "!") if mark
                 else item_label(self.item, roots) if self.item
                 else self.linear or f"#{self.number}")
        if self.action == QUEUE_RATE_ACTION:
            return f"Rating · {named}"
        if self.action in (QUEUE_COMMAND_ACTION, QUEUE_COMMAND_ISSUE_ACTION):
            return f"!Diplomat · {named}"
        noun = "Issues" if self.action == QUEUE_ISSUES_ACTION else "Review"
        return f"{noun} · {named} · {self.config.get('depth', '')}"

    def to_json(self) -> dict:
        row = {"number": self.number, "url": self.url, "author": self.author,
               "config": self.config, "repo": self.repo}
        if self.offered:
            row["offered"] = self.offered
        if self.by_hand:
            row["byHand"] = True
        if self.swept:
            row["swept"] = True
        if self.displaced:
            row["displaced"] = self.displaced.to_json()
        return row

    @staticmethod
    def from_json(obj: dict) -> "RequestedWork | None":
        """One stored row, or ``None`` when it is not one. A hand-edited or
        part-written entry drops out of the list rather than taking the applet's whole
        queue down with it — the same degradation every other state file here gets."""
        try:
            # "pr" is the key the number was written under while this list held
            # reviews alone, so the asks a sweep left standing outlive the upgrade
            # that widened it.
            number = int(obj["number"] if "number" in obj else obj["pr"])
            config = obj["config"]
        except (KeyError, TypeError, ValueError):
            return None
        if not isinstance(config, dict):
            return None
        displaced = obj.get("displaced")
        return RequestedWork(number=number, url=str(obj.get("url", "")),
                             author=str(obj.get("author", "")), config=config,
                             repo=str(obj.get("repo", "")),
                             offered=str(obj.get("offered", "")),
                             by_hand=obj.get("byHand") is True,
                             swept=obj.get("swept") is True,
                             displaced=(RequestedWork.from_json(displaced)
                                        if isinstance(displaced, dict) else None))


@dataclass(frozen=True)
class QueuedTask:
    """One unit of automatic work nothing has started yet: the whole job, held by the
    device's task cap, by the rate-limit budget, or by a switch the operator set (its
    own monitor, or the queue itself), until a slot frees or the operator runs it.
    Rebuilt from live evidence on each poll — see ``Store.queued_tasks``. Twin of
    Store.QueuedAgentTask on macOS."""

    # :func:`queue_key` — stable across polls and applet restarts, which is what
    # lets the operator's drag order outlive the list itself.
    id: str
    job: AgentJob
    # The attempt number the monitor would have dispatched under, so a queued retry
    # keeps its place on the 5m→3h backoff ladder instead of restarting it.
    attempt: int


@dataclass(frozen=True)
class RunningAgent:
    """One automatic agent up on this device right now — a slot of the cap with
    something in it, and the row the panel draws where a free bay would be.

    Not a session: this front-end spawns a detached ``Popen`` and keeps no window
    handle, so what a row can say is what the *bookkeeping* knows, and how much of
    that there is differs per agent. A tracked one carries the label its dispatch
    logged and the moment it started; an agent found only in ``ps`` (``tracked`` is
    False) has neither — an applet restart loses the book while the agents run on —
    and is drawn by its PR alone, which is the whole of what ``ps`` yields.
    """

    pr_number: int
    # The label the activity feed and the queued row carried — already through
    # dispatch_label, so a retry keeps its "retry N". Empty for an untracked agent.
    label: str
    # AgentJob.kind, for the row's glyph and tint. Empty for an untracked agent,
    # which takes whatever look an unrecognised kind gets.
    kind: str
    tracked: bool
    started_at: float = 0.0  # epoch seconds; 0 when untracked (nothing to date it by)
    # What the run resolved to this tick (`agentstate.RunState`) and the one fact that
    # decided it. The reason is on the row because the states this list can now show
    # include "unknown", and a row that says only "unknown" invites exactly the
    # guesswork this whole mechanism replaced.
    state: str = "running"
    reason: str = ""
    # The run's PR or issue item key, read off its link; None for neither.
    item: str | None = None
    # An agent left up after its run ended (`agentstate.release_ended`): no work is its.
    released: bool = False

    @property
    def awaiting_input(self) -> bool:
        """The session finished its turn and sits at its prompt. Such a row keeps its
        place in the list — it is the one thing on screen that says why a window is
        still open — but it has given its bay back, so a free slot is drawn beside
        it."""
        return self.state == "awaiting_input"


_LIVE_AGENT_RE = re.compile(r"PR #([0-9]+) in ([\w.-]+(?:/[\w.-]+)+)")
#: The opening of ``assets/gitlab.json``'s ``promptNote``, which a prompt on a GitLab
#: repo carries.
_GITLAB_NOTE_RE = re.compile(
    r"hosted on GitLab at ([A-Za-z0-9.-]+) \(project ([\w.-]+(?:/[\w.-]+)+)\)")


def prompt_items(text: str, keys: set[str]):
    """Yield the item key of every ``PR #<n> in <owner>/<repo>`` in a prompt whose repo
    root's key is one of ``keys`` (``LocalRepo.key``), the owner a namespace of any
    depth. Every single-PR prompt the applet dispatches opens that way. The repo is
    GitLab's when the prompt's GitLab note names that project, else GitHub's.

    The longest leading run of path segments in ``keys`` is the repo.
    The prompt goes on ``. Use the `gh` CLI``, and ``.`` is a repo-name character, so
    the whole path read with a trailing dot is taken without it when only that is in
    ``keys``.
    """
    wanted = {k.lower() for k in keys}
    note = _GITLAB_NOTE_RE.search(text)
    host, project = (note[1].lower(), note[2].lower()) if note else ("", "")

    def key(slug: str) -> str:
        return f"{host}/{slug}" if slug == project else slug

    for m in _LIVE_AGENT_RE.finditer(text):
        segments = m.group(2).lower().split("/")
        for end in range(len(segments), 1, -1):
            slug = "/".join(segments[:end])
            if end == len(segments) and key(slug) not in wanted:
                slug = slug.rstrip(".")
            if key(slug) in wanted:
                yield f"{key(slug)}#{int(m.group(1))}"
                break
