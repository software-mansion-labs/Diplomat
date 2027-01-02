"""GitHub and GitLab reads for the PR auto-fix monitor — the Linux port of
AutofixMonitor.swift.

Three GraphQL searches over the `gh` CLI, decoded into the pure types in
:mod:`autofix`. The queries themselves are the shared ones in ``assets/graphql/``
(single source of truth with the macOS monitor), driven by a search ``$q``
qualifier rather than the owner/name form :func:`gh.graphql` fills in itself. A GitLab
root asks their ``gitlab-*`` twins through ``glab``, which :mod:`gitlab` adapts into the
GitHub shape. Beside them, :func:`fetch_snapshots` reads the review threads past a PR's
first page (``pr-threads``) and the checks of a base branch a failing PR targets
(``base-checks``) in the owner/name form, and why check runs failed
(``check-annotations``) by their ids.

monitor-prs and review-requests are the heaviest requests the applet makes. They,
pr-threads, base-checks and check-annotations are on the poll's hot path: one failing
fails its root's read, and with every root's failed the queue drain stands down and
nothing is committed until a cycle succeeds. So they go through :func:`gh.graphql` for
its retry rather than issuing the request raw.
"""

from __future__ import annotations

import json
import urllib.parse

from diplomat_runtime import commands, core, gh, gitlab, glab
from diplomat_runtime.autofix import (PRSnapshot, ReviewRequest, bases_needed,
                                      ci_base_commits, ci_base_ref, ci_failed_runs, ci_read,
                                      ci_unstarted)
from diplomat_runtime.models import (API, complete_review_threads, is_unanswered_run_finding,
                                     thread_is_mine, thread_opener, thread_owed)
from diplomat_runtime.prref import LocalRepo, item_key


def _owed_thread(thread: dict, me: str, others: bool) -> bool:
    """A review thread I still owe a reply on (:func:`models.thread_owed`)."""
    comments = (thread.get("comments") or {}).get("nodes") or []
    last = comments[-1] if comments else None
    login = ((last or {}).get("author") or {}).get("login") if last else None
    return thread_owed(bool(thread.get("isResolved")), thread.get("viewerCanResolve"), login,
                       thread_opener(thread), me, others, is_unanswered_run_finding(thread))


def _unstarted_runs(env: dict) -> set[str]:
    """Of the failed check runs in ``env`` (``monitor-prs``' or ``base-checks``' answer),
    those GitHub never started (``check-annotations``)."""
    ids = ci_failed_runs(env)
    out: set[str] = set()
    for i in range(0, len(ids), commands.VERIFY_BATCH):
        batch = ids[i:i + commands.VERIFY_BATCH]
        out |= ci_unstarted(gh.graphql("check-annotations",
                                       variables=[("ids[]", c) for c in batch]))
    return out


def _parse_snapshots(env: dict, me: str, others: bool,
                     unstarted: set[str] | frozenset[str] = frozenset()) -> list[PRSnapshot]:
    """Twin of ``AutofixMonitor.parse``: ``others`` off, the review signals count only
    threads I started; ``unstarted``, the ids of the check runs GitHub never started."""
    nodes = ((env.get("data") or {}).get("search") or {}).get("nodes") or []
    out: list[PRSnapshot] = []
    for n in nodes:
        if not n:
            continue
        number = n.get("number")
        if number is None:  # non-PR search node
            continue
        threads = [t for t in (n.get("reviewThreads") or {}).get("nodes") or []
                   if t and (others or thread_is_mine(thread_opener(t), me))]
        unresolved = sum(1 for t in threads if not t.get("isResolved"))
        i_owe = sum(1 for t in threads if _owed_thread(t, me, others))
        # GitLab's adapter carries no checks, so its merge requests owe no CI fix.
        ci_state, ci_failing = ci_read(n, unstarted)
        out.append(
            PRSnapshot(
                number=number,
                title=n.get("title") or "",
                url=n.get("url") or "",
                is_draft=bool(n.get("isDraft")),
                mergeable=n.get("mergeable") or "UNKNOWN",
                # A verdict is always someone else's review.
                review_decision=(n.get("reviewDecision") or "") if others else "",
                threads_unresolved=unresolved,
                threads_i_owe=i_owe,
                head_sha=n.get("headRefOid") or "",
                base_ref=n.get("baseRefName") or "",
                ci_state=ci_state,
                ci_failing=ci_failing,
            )
        )
    return out


def _recheck(root: LocalRepo, number: int) -> str:
    """GitLab rechecks a merge status only when asked, and GraphQL never asks, so after
    a push to the target it reads unchecked. This REST read asks, and answers when it
    can; a failed read stays undecided."""
    project = urllib.parse.quote(root.slug, safe="")
    path = f"projects/{project}/merge_requests/{number}?with_merge_status_recheck=true"
    try:
        return gitlab.rest_mergeable(json.loads(
            glab.run(["api", "--hostname", root.host, path], timeout=30)))
    except Exception:  # noqa: BLE001 — never costs the root its read
        return "UNKNOWN"


def fetch_snapshots(root: LocalRepo, me: str, others: bool) -> list[PRSnapshot]:
    """One GraphQL search over my open, authored PRs (``assets/graphql/monitor-prs``);
    on GitHub, one read of each further page of a PR's review threads (``pr-threads``),
    one of each base branch a PR failing a check targets (``base-checks``) to judge
    those checks by, and one of why the check runs either names failed
    (``check-annotations``); on GitLab, a recheck of each merge request whose merge status
    is undecided. Any of these failing but the recheck fails the root's read; a recheck
    that fails leaves its merge status undecided."""
    if root.is_gitlab:
        env = gitlab.monitor_prs(glab.project("gitlab-monitor-prs", root, {"author": me}))
        for node in env["data"]["search"]["nodes"]:
            if node["mergeable"] == "UNKNOWN":
                node["mergeable"] = _recheck(root, node["number"])
        return _parse_snapshots(env, me, others)
    q = f"repo:{root.slug} author:{me} is:pr is:open"
    env = gh.graphql("monitor-prs", variables={"q": q})
    complete_review_threads(env["data"]["search"]["nodes"],
                            lambda number, after: API.review_threads_page(root, number, after))
    snaps = _parse_snapshots(env, me, others, _unstarted_runs(env))
    bases = {}
    for b in bases_needed(snaps):
        env = gh.graphql("base-checks", repo=(root.owner, root.repo),
                         variables={"ref": ci_base_ref(b)})
        bases[b] = ci_base_commits(env, _unstarted_runs(env))
    return [s.judging_ci(bases[s.base_ref]) if s.base_ref in bases else s for s in snaps]


def fetch_closed_prs(root: LocalRepo) -> set[str]:
    """The PRs (item keys) this repo has recently merged or closed — what the queue is
    re-checked against (``assets/graphql/closed-prs``).

    Not scoped to me, to my queue, or to a monitor's verb: any PR can be sitting in
    the queue (a sweep asks for whoever's PRs the operator aimed it at), and a search
    cannot be given a list of numbers to ask about. So it asks the cheap question the
    other way round — who closed lately — and the caller intersects.
    """
    if root.is_gitlab:
        env = gitlab.closed_prs(glab.project("gitlab-closed-prs", root))
    else:
        q = f"repo:{root.slug} is:pr is:closed sort:updated-desc"
        query = core.read_graphql("closed-prs")
        env = json.loads(gh.run(["api", "graphql", "-f", f"query={query}", "-f", f"q={q}"]))
    nodes = ((env.get("data") or {}).get("search") or {}).get("nodes") or []
    return {item_key(root.owner, root.repo, n["number"], root.host)
            for n in nodes if n and n.get("number") is not None}


def fetch_diplomat_comments(root: LocalRepo, me: str, since: str) -> commands.CommandPage:
    """The comments in ``root`` updated since ``since`` that may be ``me``'s ``!Diplomat``
    commands, for :meth:`Store._poll_diplomat_comments` to scan. Page after page, each read
    from the last one's ``held_at``, until one is short or holds no later, at most
    :data:`commands.MAX_PAGES`; the answer's ``held_at`` is the last page's. On GitHub, a page
    is one REST page each of conversation and review comments; ``me``'s commands among them
    are read again (``commands-verify``) for their editor, which REST does not give, their
    current body and 👀. On GitLab, every user note on the merge requests and issues updated
    since (``gitlab-commands``). Any of these failing fails the root's read."""
    found: dict[str, commands.ForgeComment] = {}
    held: str | None = None
    for _ in range(commands.MAX_PAGES):
        if root.is_gitlab:
            page = commands.read_decode(gitlab.commands(
                glab.project("gitlab-commands", root, {"since": since})))
        else:
            query = f"since={since}&sort=updated&direction=asc&per_page={commands.GITHUB_PAGE}"
            issue_rows, review_rows = (
                json.loads(gh.run(["api", f"repos/{root.slug}/{kind}/comments?{query}"]))
                for kind in ("issues", "pulls"))
            page = commands.read_github(issue_rows, review_rows, me)
        for c in page.comments:
            found.setdefault(c.id, c)
        held = page.held_at
        if held is None or held <= since:
            break
        since = held
    candidates = list(found.values())
    if root.is_gitlab:
        return commands.CommandPage(candidates, held)
    verified: list[commands.ForgeComment] = []
    for i in range(0, len(candidates), commands.VERIFY_BATCH):
        batch = candidates[i:i + commands.VERIFY_BATCH]
        env = gh.graphql("commands-verify", variables=[("ids[]", c.id) for c in batch])
        verified += commands.read_verified(batch, env)
    return commands.CommandPage(verified, held)


def react_to_command(root: LocalRepo, comment: commands.ForgeComment) -> None:
    """👀 on ``comment``, so its author sees an agent took it (``commands-react``; on
    GitLab ``gitlab-commands-react``, whose refusal comes in its payload and is raised
    here like a failed call)."""
    if not root.is_gitlab:
        gh.graphql("commands-react", variables={"id": comment.id})
        return
    why = commands.read_refusal(
        glab.graphql("gitlab-commands-react", root.host, {"id": comment.id}))
    if why:
        raise gh.GHError(why)


def fetch_my_pr_comments(root: LocalRepo, number: int, me: str) -> list[str]:
    """The bodies of ``me``'s conversation comments on PR ``number``, every page."""
    rows = json.loads(gh.run(["api", f"repos/{root.slug}/issues/{number}/comments", "--paginate"]))
    return [r.get("body") or "" for r in rows
            if ((r.get("user") or {}).get("login") or "").lower() == me.lower()]


def post_pr_comment(root: LocalRepo, number: int, body: str) -> None:
    gh.run(["pr", "comment", str(number), "-R", root.slug, "--body", body])


def _parse_review_requests(env: dict, me: str) -> list[ReviewRequest]:
    nodes = ((env.get("data") or {}).get("search") or {}).get("nodes") or []
    lower = me.lower()
    out: list[ReviewRequest] = []
    for n in nodes:
        if not n:
            continue
        number = n.get("number")
        if number is None:
            continue
        # Latest "review requested from me" event.
        req_times = [
            ev.get("createdAt")
            for ev in ((n.get("timelineItems") or {}).get("nodes") or [])
            if ev
            and ((ev.get("requestedReviewer") or {}).get("login") or "").lower() == lower
            and ev.get("createdAt")
        ]
        # My latest review submission on this PR.
        my_times = [
            rv.get("submittedAt")
            for rv in ((n.get("reviews") or {}).get("nodes") or [])
            if rv
            and ((rv.get("author") or {}).get("login") or "").lower() == lower
            and rv.get("submittedAt")
        ]
        # My latest top-level comment on this PR — it answers the request too.
        my_comment_times = [
            c.get("createdAt")
            for c in ((n.get("comments") or {}).get("nodes") or [])
            if c
            and ((c.get("author") or {}).get("login") or "").lower() == lower
            and c.get("createdAt")
        ]
        out.append(
            ReviewRequest(
                number=number,
                title=n.get("title") or "",
                url=n.get("url") or "",
                author=((n.get("author") or {}).get("login")) or "",
                author_association=n.get("authorAssociation") or "NONE",
                files=[
                    f.get("path")
                    for f in ((n.get("files") or {}).get("nodes") or [])
                    if f and f.get("path")
                ],
                requested_at=max(req_times) if req_times else None,
                my_last_review_at=max(my_times) if my_times else None,
                head_sha=n.get("headRefOid") or "",
                my_last_comment_at=max(my_comment_times) if my_comment_times else None,
            )
        )
    return out


def fetch_review_requests(
    root: LocalRepo, me: str, include_files: bool = False
) -> list[ReviewRequest]:
    """PRs that request MY review, with request/last-review timestamps
    (``assets/graphql/review-requests``). ``include_files`` pulls each PR's changed
    paths for the verdict-withhold gate — a big chunk of the rate-limit cost, so
    the caller passes ``False`` unless auto-approvals are on."""
    typed = {"withFiles": "true" if include_files else "false"}
    if root.is_gitlab:
        env = gitlab.review_requests(
            glab.project("gitlab-review-requests", root, {"reviewer": me}, typed), me,
            lambda ids: glab.members(root, ids))
    else:
        q = f"repo:{root.slug} review-requested:{me} is:pr is:open"
        env = gh.graphql("review-requests", variables={"q": q}, typed_variables=typed)
    return _parse_review_requests(env, me)
