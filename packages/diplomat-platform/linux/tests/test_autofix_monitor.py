"""The two GitHub reads on the monitor's poll path.

They are searches, so they carry a ``$q`` qualifier rather than the owner/name pair
:func:`gh.graphql` fills in itself — but they are also the heaviest and hottest
queries the applet issues, and a single failed one costs the whole poll cycle. What
is pinned here is that they still go through the shared retrying entry point, and
that the search qualifier and the ``Boolean!`` flag reach gh in the spelling each
needs.
"""

from __future__ import annotations

import json

import pytest

from diplomat_app import autofixmonitor
from diplomat_runtime import gh
from diplomat_runtime.prref import LocalRepo

ROOT = LocalRepo("o", "r", "/src/r")
ARGENT = LocalRepo("software-mansion", "argent", "/src/argent")

SNAPSHOTS = json.dumps({"data": {"search": {"nodes": [{
    "number": 7,
    "title": "Seven",
    "url": "https://github.com/o/r/pull/7",
    "isDraft": False,
    "mergeable": "CONFLICTING",
    "reviewDecision": "",
    "reviewThreads": {"nodes": []},
    "headRefOid": "abc123",
}]}}}).encode()

REVIEW_REQUESTS = json.dumps({"data": {"search": {"nodes": [{
    "number": 9,
    "title": "Nine",
    "url": "https://github.com/o/r/pull/9",
    "author": {"login": "bob"},
    "authorAssociation": "CONTRIBUTOR",
    "headRefOid": "def456",
    "timelineItems": {"nodes": []},
    "reviews": {"nodes": []},
    "comments": {"nodes": []},
    "files": {"nodes": []},
}]}}}).encode()


@pytest.fixture(autouse=True)
def instant_backoff(monkeypatch):
    """The retry's 0.8s wait, spent for nothing in a test that never reaches GitHub."""
    monkeypatch.setattr(gh.time, "sleep", lambda _: None)


def _flaky(monkeypatch, payload: bytes, failures: int):
    """Stub gh so the first ``failures`` calls blow up the way a network hole does."""
    calls = []

    def fake_run(args, timeout=60.0):
        calls.append(args)
        if len(calls) <= failures:
            raise gh.GHError(
                'gh exited 1: Post "https://api.github.com/graphql": '
                "net/http: TLS handshake timeout"
            )
        return payload

    monkeypatch.setattr(gh, "run", fake_run)
    return calls


# MARK: - A blip costs an attempt, not the cycle


def test_snapshot_fetch_survives_a_transient_failure(monkeypatch):
    calls = _flaky(monkeypatch, SNAPSHOTS, failures=1)
    snaps = autofixmonitor.fetch_snapshots(ROOT, "alice")
    assert [s.number for s in snaps] == [7]
    assert snaps[0].mergeable == "CONFLICTING"
    assert len(calls) == 2


def test_review_request_fetch_survives_a_transient_failure(monkeypatch):
    calls = _flaky(monkeypatch, REVIEW_REQUESTS, failures=1)
    reqs = autofixmonitor.fetch_review_requests(ROOT, "alice")
    assert [r.number for r in reqs] == [9]
    assert reqs[0].author == "bob"
    assert len(calls) == 2


@pytest.mark.parametrize(
    "fetch, payload",
    [
        (autofixmonitor.fetch_snapshots, SNAPSHOTS),
        (autofixmonitor.fetch_review_requests, REVIEW_REQUESTS),
    ],
)
def test_a_failure_that_outlasts_the_retry_still_reaches_the_poll(
    monkeypatch, fetch, payload
):
    """The retry absorbs a blip, never an outage: the poll has to hear about the
    second failure or it would treat an empty answer as "no work"."""
    calls = _flaky(monkeypatch, payload, failures=2)
    with pytest.raises(gh.GHError, match="TLS handshake timeout"):
        fetch(ROOT, "alice")
    assert len(calls) == 2


# MARK: - What reaches gh


def test_snapshot_fetch_searches_for_my_open_prs(monkeypatch):
    calls = _flaky(monkeypatch, SNAPSHOTS, failures=0)
    autofixmonitor.fetch_snapshots(ARGENT, "latekvo")
    args = calls[0]
    assert args[:3] == ["api", "graphql", "-f"]
    assert "-f" in args and "q=repo:software-mansion/argent author:latekvo is:pr is:open" in args
    # A search takes its repo through $q; owner/name would be an undeclared variable.
    assert not any(a.startswith(("owner=", "name=")) for a in args)


@pytest.mark.parametrize("include_files, expected", [(True, "true"), (False, "false")])
def test_review_request_fetch_types_the_with_files_flag(
    monkeypatch, include_files, expected
):
    """``$withFiles`` is a ``Boolean!``, so it goes through ``-F`` (gh parses the
    value) — sent through ``-f`` it would arrive as the string "true"."""
    calls = _flaky(monkeypatch, REVIEW_REQUESTS, failures=0)
    autofixmonitor.fetch_review_requests(
        ARGENT, "latekvo", include_files=include_files
    )
    args = calls[0]
    assert args[args.index(f"withFiles={expected}") - 1] == "-F"
    assert "q=repo:software-mansion/argent review-requested:latekvo is:pr is:open" in args


# MARK: - What a snapshot reads of CI


def _check(name, conclusion, workflow="CI"):
    return {"name": name, "status": "COMPLETED", "conclusion": conclusion,
            "startedAt": "2026-01-01T00:00:00Z",
            "checkSuite": {"workflowRun": {"workflow": {"name": workflow}}}}


def _pr(number, base, state, *checks, tip=None):
    """A PR whose head is ``h<number>``, its checks read for ``tip`` (the head's own by
    default)."""
    return {"number": number, "title": f"PR {number}", "url": f"https://github.com/o/r/pull/{number}",
            "isDraft": False, "mergeable": "MERGEABLE", "reviewDecision": "",
            "reviewThreads": {"nodes": []}, "headRefOid": f"h{number}", "baseRefName": base,
            "tip": {"nodes": [{"commit": {"oid": tip or f"h{number}", "statusCheckRollup": {
                "state": state, "contexts": {"nodes": list(checks)}}}}]}}


def _answer(*prs) -> bytes:
    return json.dumps({"data": {"search": {"nodes": list(prs)}}}).encode()


MAIN = json.dumps({"data": {"repository": {"ref": {"target": {"history": {"nodes": [
    {"statusCheckRollup": {"contexts": {"nodes": [
        _check("build", "SUCCESS"), _check("lint", "FAILURE")]}}}]}}}}}}).encode()


def _gh_by_query(monkeypatch, answers: dict):
    """Stub gh with an answer per shared query (bytes, or an exception to raise), and
    record each call as ``(query name, its other fields)``, a ``-F`` one typed as gh
    types it."""
    from diplomat_runtime import core

    names = {core.read_graphql(n): n for n in answers}
    calls = []

    def fake_run(args, timeout=60.0):
        fields = {}
        for i, a in enumerate(args):
            if a in ("-f", "-F"):
                k, v = args[i + 1].split("=", 1)
                fields[k] = v if a == "-f" else json.loads(v)
        name = names[fields.pop("query")]
        calls.append((name, fields))
        if isinstance(answers[name], Exception):
            raise answers[name]
        return answers[name]

    monkeypatch.setattr(gh, "run", fake_run)
    return calls


def test_a_base_branch_is_read_once_for_the_failing_prs_that_target_it(monkeypatch):
    """Two PRs failing into main read main's checks once; a passing PR's base is not
    read. Each failing check is judged by it: lint fails on main too, build does not."""
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": _answer(
            _pr(7, "main", "FAILURE", _check("build", "FAILURE"), _check("lint", "FAILURE")),
            _pr(8, "dev", "SUCCESS", _check("build", "SUCCESS")),
            _pr(9, "main", "FAILURE", _check("lint", "FAILURE"))),
        "base-checks": MAIN,
    })

    snaps = autofixmonitor.fetch_snapshots(ROOT, "alice")

    assert calls[1:] == [
        ("base-checks", {"owner": "o", "name": "r", "ref": "refs/heads/main"})]
    assert [n for n, _ in calls] == ["monitor-prs", "base-checks"]
    assert [(s.number, s.base_ref, s.ci_state, s.ci_failing, s.ci_regressions)
            for s in snaps] == [
        (7, "main", "FAILURE", ("CI / build", "CI / lint"), ("CI / build",)),
        (8, "dev", "SUCCESS", (), ()),
        (9, "main", "FAILURE", ("CI / lint",), ())]


def test_with_no_pr_failing_a_check_no_base_is_read(monkeypatch):
    """#11's failure was read for the push before its head, which says nothing of it."""
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": _answer(_pr(8, "dev", "SUCCESS", _check("build", "SUCCESS")),
                               _pr(10, "main", "PENDING"),
                               _pr(11, "main", "FAILURE", _check("build", "FAILURE"),
                                   tip="older")),
        "base-checks": MAIN,
    })

    snaps = autofixmonitor.fetch_snapshots(ROOT, "alice")

    assert [n for n, _ in calls] == ["monitor-prs"]
    assert [(s.ci_state, s.ci_failing, s.ci_regressions) for s in snaps] == [
        ("SUCCESS", (), ()), ("PENDING", (), ()), ("", (), ())]


def test_a_base_read_that_fails_fails_the_roots_read(monkeypatch):
    """Not read as a base with no results, which would owe a fix for every failing
    check: the root's read fails, as monitor-prs failing does, after gh.graphql's retry."""
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": _answer(_pr(7, "main", "FAILURE", _check("build", "FAILURE"))),
        "base-checks": gh.GHError("GraphQL: Something went wrong"),
    })

    with pytest.raises(gh.GHError, match="Something went wrong"):
        autofixmonitor.fetch_snapshots(ROOT, "alice")
    assert [n for n, _ in calls] == ["monitor-prs", "base-checks", "base-checks"]


# MARK: - What a snapshot reads of review threads


def _thread(login):
    """An unresolved thread whose last comment is ``login``'s."""
    return {"isResolved": False, "viewerCanResolve": True,
            "comments": {"totalCount": 1, "nodes": [{"author": {"login": login}, "body": "b"}]}}


# argent#817's shape: the first page holds only a thread I answered last.
FIRST_PAGE = _answer(_pr(7, "main", "SUCCESS") | {"reviewThreads": {
    "pageInfo": {"hasNextPage": True, "endCursor": "t1"}, "nodes": [_thread("alice")]}})


def test_a_thread_owed_past_a_prs_first_page_is_counted(monkeypatch):
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": FIRST_PAGE,
        "pr-threads": json.dumps({"data": {"repository": {"pullRequest": {"reviewThreads": {
            "pageInfo": {"hasNextPage": False, "endCursor": "t2"},
            "nodes": [_thread("bob")]}}}}}).encode(),
    })

    snaps = autofixmonitor.fetch_snapshots(ROOT, "alice")

    assert calls[1:] == [
        ("pr-threads", {"owner": "o", "name": "r", "after": "t1", "number": 7})]
    assert [(s.number, s.threads_unresolved, s.threads_i_owe) for s in snaps] == [(7, 2, 1)]


def test_a_thread_page_read_that_fails_fails_the_roots_read(monkeypatch):
    """Not read as a PR with no more threads, which would owe nothing on them."""
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": FIRST_PAGE,
        "pr-threads": gh.GHError("GraphQL: Something went wrong"),
    })

    with pytest.raises(gh.GHError, match="Something went wrong"):
        autofixmonitor.fetch_snapshots(ROOT, "alice")
    assert [n for n, _ in calls] == ["monitor-prs", "pr-threads", "pr-threads"]
