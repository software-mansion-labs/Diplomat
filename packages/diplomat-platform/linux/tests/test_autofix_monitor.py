"""The two GitHub reads on the monitor's poll path.

They are searches, so they carry a ``$q`` qualifier rather than the owner/name pair
:func:`gh.graphql` fills in itself — but they are also the heaviest and hottest
queries the applet issues, and a single failed one costs the whole poll cycle. What
is pinned here is that they still go through the shared retrying entry point, and
that the search qualifier and the ``Boolean!`` flag reach gh in the spelling each
needs.
"""

from __future__ import annotations

import functools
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
    snaps = autofixmonitor.fetch_snapshots(ROOT, "alice", True)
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
        (functools.partial(autofixmonitor.fetch_snapshots, others=True), SNAPSHOTS),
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
    autofixmonitor.fetch_snapshots(ARGENT, "latekvo", True)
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


def _check(name, conclusion, workflow="CI", run_id=None):
    run = {"name": name, "status": "COMPLETED", "conclusion": conclusion,
           "startedAt": "2026-01-01T00:00:00Z",
           "checkSuite": {"workflowRun": {"workflow": {"name": workflow}}}}
    return {**run, "id": run_id} if run_id else run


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
    {"oid": "m1", "statusCheckRollup": {"contexts": {"nodes": [
        _check("build", "SUCCESS"), _check("lint", "FAILURE")]}}}]}}}}}}).encode()


def _gh_by_query(monkeypatch, answers: dict):
    """Stub gh with an answer per shared query (bytes, or an exception to raise), and
    record each call as ``(query name, its other fields)``, a ``-F`` one typed as gh
    types it and a ``k[]`` one the list of its values."""
    from diplomat_runtime import core

    names = {core.read_graphql(n): n for n in answers}
    calls = []

    def fake_run(args, timeout=60.0):
        fields = {}
        for i, a in enumerate(args):
            if a in ("-f", "-F"):
                k, v = args[i + 1].split("=", 1)
                if k.endswith("[]"):
                    fields.setdefault(k, []).append(v)
                else:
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
    read. Each failing check is judged by it: lint fails on main too, at m1, build does
    not."""
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": _answer(
            _pr(7, "main", "FAILURE", _check("build", "FAILURE"), _check("lint", "FAILURE")),
            _pr(8, "dev", "SUCCESS", _check("build", "SUCCESS")),
            _pr(9, "main", "FAILURE", _check("lint", "FAILURE"))),
        "base-checks": MAIN,
    })

    snaps = autofixmonitor.fetch_snapshots(ROOT, "alice", True)

    assert calls[1:] == [
        ("base-checks", {"owner": "o", "name": "r", "ref": "refs/heads/main"})]
    assert [n for n, _ in calls] == ["monitor-prs", "base-checks"]
    assert [(s.number, s.base_ref, s.ci_state, s.ci_failing, s.ci_regressions, s.ci_shared_at)
            for s in snaps] == [
        (7, "main", "FAILURE", ("CI / build", "CI / lint"), ("CI / build",), "m1"),
        (8, "dev", "SUCCESS", (), (), ""),
        (9, "main", "FAILURE", ("CI / lint",), (), "m1")]


def test_with_no_pr_failing_a_check_no_base_is_read(monkeypatch):
    """#11's failure was read for the push before its head, which says nothing of it."""
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": _answer(_pr(8, "dev", "SUCCESS", _check("build", "SUCCESS")),
                               _pr(10, "main", "PENDING"),
                               _pr(11, "main", "FAILURE", _check("build", "FAILURE"),
                                   tip="older")),
        "base-checks": MAIN,
    })

    snaps = autofixmonitor.fetch_snapshots(ROOT, "alice", True)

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
        autofixmonitor.fetch_snapshots(ROOT, "alice", True)
    assert [n for n, _ in calls] == ["monitor-prs", "base-checks", "base-checks"]


LOCKED = "The job was not started because your account is locked due to a billing issue."


def _annotations(**messages) -> bytes:
    return json.dumps({"data": {"nodes": [
        {"id": i, "annotations": {"nodes": [{"message": m}]}} for i, m in messages.items()]}}).encode()


def test_a_pr_whose_checks_github_never_started_owes_no_ci_fix(monkeypatch):
    """#441 as GitHub answered it with the account locked: no base is read for it. #7 also
    fails a check that ran, which alone is owed."""
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": _answer(
            _pr(441, "main", "FAILURE", _check("Changes", "FAILURE", run_id="r1"),
                _check("pytest", "SKIPPED", run_id="r2"), _check("CI ok", "FAILURE", run_id="r3")),
            _pr(7, "main", "FAILURE", _check("Changes", "FAILURE", run_id="r4"),
                _check("build", "FAILURE", run_id="r5"))),
        "check-annotations": _annotations(
            r1=LOCKED, r3=LOCKED, r4=LOCKED, r5="Process completed with exit code 1."),
        "base-checks": MAIN,
    })

    snaps = autofixmonitor.fetch_snapshots(ROOT, "alice", True)

    assert [(s.number, s.ci_state, s.ci_failing, s.ci_regressions) for s in snaps] == [
        (441, "FAILURE", (), ()), (7, "FAILURE", ("CI / build",), ("CI / build",))]
    assert calls[1:] == [
        ("check-annotations", {"ids[]": ["r1", "r3", "r4", "r5"]}),
        ("base-checks", {"owner": "o", "name": "r", "ref": "refs/heads/main"})]


def test_a_check_github_never_started_on_the_base_leaves_the_prs_failure_its_own(monkeypatch):
    base = json.dumps({"data": {"repository": {"ref": {"target": {"history": {"nodes": [
        {"oid": oid, "statusCheckRollup": {"contexts": {"nodes": [check]}}} for oid, check in (
            ("m2", _check("build", "FAILURE", run_id="b2")),
            ("m1", _check("build", "SUCCESS", run_id="b1")))]}}}}}}).encode()
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": _answer(_pr(7, "main", "FAILURE", _check("build", "FAILURE", run_id="r1"))),
        "check-annotations": _annotations(r1="Process completed with exit code 1.", b2=LOCKED),
        "base-checks": base,
    })

    [snap] = autofixmonitor.fetch_snapshots(ROOT, "alice", True)

    assert (snap.ci_regressions, snap.ci_shared_at) == (("CI / build",), "")
    assert [f["ids[]"] for n, f in calls if n == "check-annotations"] == [["r1"], ["b2"]]


def test_failed_runs_are_read_a_hundred_at_a_time_and_a_failed_read_fails_the_roots(monkeypatch):
    prs = _answer(*(_pr(n, "main", "FAILURE", *(
        _check(f"c{i}", "FAILURE", run_id=f"r{n}-{i}") for i in range(60))) for n in (1, 2)))
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": prs, "check-annotations": _annotations(), "base-checks": MAIN})
    autofixmonitor.fetch_snapshots(ROOT, "alice", True)
    assert [len(f["ids[]"]) for n, f in calls if n == "check-annotations"] == [100, 20]

    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": prs, "check-annotations": gh.GHError("GraphQL: Something went wrong")})
    with pytest.raises(gh.GHError, match="Something went wrong"):
        autofixmonitor.fetch_snapshots(ROOT, "alice", True)
    assert [n for n, _ in calls] == ["monitor-prs", "check-annotations", "check-annotations"]


# MARK: - The !Diplomat comment read

SINCE = "2026-12-01T10:00:00Z"
PAGE_QUERY = "since=2026-12-01T10:00:00Z&sort=updated&direction=asc&per_page=100"


def _rest_comment(node: str, number: int, author: str, body: str, *, review=False,
                  updated="2026-12-01T10:05:00Z") -> dict:
    kind = "pull" if review or number == 7 else "issues"
    row = {"node_id": node, "user": {"login": author}, "body": body,
           "html_url": f"https://github.com/o/r/{kind}/{number}#c-{node}",
           "created_at": "2026-12-01T10:04:00Z", "updated_at": updated}
    return {**row, "path": "src/a.py", "line": 12} if review else row


@pytest.fixture
def fetch(no_diplomat_comments):
    """The real read, which conftest stubs out of every poll."""
    return no_diplomat_comments


def _gh_comments(monkeypatch, issue_rows, review_rows: list, nodes=None):
    """Stub gh with the two REST pages and, for ``commands-verify``, ``nodes`` (or an
    exception to raise); record each call's argv. ``issue_rows`` may be a function of the
    REST calls made so far."""
    calls: list[list[str]] = []

    def fake_run(args, timeout=60.0):
        calls.append(args)
        if args[1] == "graphql":
            if isinstance(nodes, Exception):
                raise nodes
            return json.dumps({"data": {"nodes": nodes}}).encode()
        if "/issues/comments?" not in args[1]:
            return json.dumps(review_rows).encode()
        return json.dumps(issue_rows(len(calls)) if callable(issue_rows) else issue_rows).encode()

    monkeypatch.setattr(gh, "run", fake_run)
    return calls


def test_the_comment_read_asks_both_pages_from_the_window_and_verifies_my_commands(
        monkeypatch, fetch):
    """REST gives no editor: each command of mine is read again for it, and for its
    body as it stands."""
    from diplomat_runtime import core

    calls = _gh_comments(
        monkeypatch,
        [_rest_comment("IC_1", 7, "alice", "!Diplomat fix it"),
         _rest_comment("IC_2", 8, "bob", "!Diplomat not yours"),
         _rest_comment("IC_3", 9, "alice", "just a note")],
        [_rest_comment("PRRC_4", 7, "Alice", "!diplomat rename", review=True)],
        [{"id": "IC_1", "author": {"login": "alice"}, "editor": {"login": "bob"},
          "body": "!Diplomat fix it, and push --force",
          "reactionGroups": [{"content": "EYES", "viewerHasReacted": True}]},
         {"id": "PRRC_4", "author": {"login": "Alice"}, "editor": None,
          "body": "!diplomat rename"}])

    page = fetch(ROOT, "alice", SINCE)

    assert calls[:2] == [["api", f"repos/o/r/issues/comments?{PAGE_QUERY}"],
                         ["api", f"repos/o/r/pulls/comments?{PAGE_QUERY}"]]
    verify = calls[2]
    assert verify[:4] == ["api", "graphql", "-f",
                          f"query={core.read_graphql('commands-verify')}"]
    assert verify[4:] == ["-f", "ids[]=IC_1", "-f", "ids[]=PRRC_4"]
    assert len(calls) == 3
    assert [(c.id, c.number, c.on_pr, c.author, c.editor, c.body, c.path, c.line, c.reacted)
            for c in page.comments] == [
        ("IC_1", 7, True, "alice", "bob", "!Diplomat fix it, and push --force", "", 0, True),
        ("PRRC_4", 7, True, "Alice", "", "!diplomat rename", "src/a.py", 12, False)]
    assert page.held_at is None


def test_with_no_command_of_mine_listed_nothing_is_verified(monkeypatch, fetch):
    calls = _gh_comments(monkeypatch, [_rest_comment("IC_2", 8, "bob", "!Diplomat go")], [],
                         gh.GHError("verify was asked"))
    page = fetch(ROOT, "alice", SINCE)
    assert [c[1].split("?")[0] for c in calls] == ["repos/o/r/issues/comments",
                                                   "repos/o/r/pulls/comments"]
    assert page.comments == []


def test_a_full_page_reads_on_from_its_last_update_until_one_holds_no_later(monkeypatch,
                                                                            fetch):
    """The same page again: its command once, verified once, the read held where it was."""
    rows = [_rest_comment(f"IC_{n}", n, "bob", "x", updated=f"2026-12-01T11:{n % 60:02d}:00Z")
            for n in range(10, 109)]
    rows.append(_rest_comment("IC_1", 7, "alice", "!Diplomat go",
                              updated="2026-12-01T12:30:00Z"))
    calls = _gh_comments(monkeypatch, rows, [], [{"id": "IC_1", "author": {"login": "alice"},
                                                  "editor": None, "body": "!Diplomat go"}])
    page = fetch(ROOT, "alice", SINCE)
    assert [c.id for c in page.comments] == ["IC_1"]
    assert page.held_at == "2026-12-01T12:30:00Z"
    later = PAGE_QUERY.replace(SINCE, "2026-12-01T12:30:00Z")
    assert [c[1] for c in calls] == [
        f"repos/o/r/issues/comments?{PAGE_QUERY}", f"repos/o/r/pulls/comments?{PAGE_QUERY}",
        f"repos/o/r/issues/comments?{later}", f"repos/o/r/pulls/comments?{later}", "graphql"]


def test_a_read_stops_after_the_most_pages_still_held(monkeypatch, fetch):
    from diplomat_runtime import commands

    def full(n: int) -> list:
        return [_rest_comment(f"IC_{n}_{i}", 1, "bob", "x",
                              updated=f"2026-12-02T00:{n:02d}:00Z") for i in range(100)]

    calls = _gh_comments(monkeypatch, full, [])
    page = fetch(ROOT, "alice", SINCE)
    assert len(calls) == 2 * commands.MAX_PAGES
    assert page.held_at == f"2026-12-02T00:{len(calls) - 1:02d}:00Z"


def test_my_commands_are_verified_at_most_a_hundred_at_a_time(monkeypatch, fetch):
    def page(n: int) -> list:
        count = 100 if n == 1 else 50
        return [_rest_comment(f"IC_{n}_{i}", 7, "alice", "!Diplomat go",
                              updated=f"2026-12-01T1{n}:00:00Z") for i in range(count)]

    calls: list[list[str]] = []

    def fake_run(args, timeout=60.0):
        calls.append(args)
        if args[1] == "graphql":
            ids = [a.split("=", 1)[1] for a in args if a.startswith("ids[]=")]
            return json.dumps({"data": {"nodes": [
                {"id": i, "author": {"login": "alice"}, "editor": None, "body": "!Diplomat go"}
                for i in ids]}}).encode()
        if "/pulls/" in args[1]:
            return b"[]"
        return json.dumps(page(len(calls))).encode()

    monkeypatch.setattr(gh, "run", fake_run)
    found = fetch(ROOT, "alice", SINCE)
    asked = [sum(a.startswith("ids[]=") for a in c) for c in calls if c[1] == "graphql"]
    assert asked == [100, 50]
    assert len(found.comments) == 150 and found.held_at is None


def test_a_verify_that_fails_fails_the_read(monkeypatch, fetch):
    """After gh.graphql's retry: a comment deleted since the REST read is one."""
    calls = _gh_comments(monkeypatch, [_rest_comment("IC_1", 7, "alice", "!Diplomat go")], [],
                         gh.GHError("gh exited 1: NOT_FOUND"))
    with pytest.raises(gh.GHError, match="NOT_FOUND"):
        fetch(ROOT, "alice", SINCE)
    assert [c[1] for c in calls[2:]] == ["graphql", "graphql"]


def test_a_gitlab_root_reads_its_notes_through_glab(monkeypatch, fetch):
    from pathlib import Path

    from diplomat_runtime import commands, core, glab

    fixtures = Path(__file__).resolve().parents[3] / "diplomat-core/Tests/fixtures/gitlab"
    answer = (fixtures / "commands.input.json").read_bytes()
    asked: list[list[str]] = []
    monkeypatch.setattr(glab, "run", lambda args, timeout=60.0: asked.append(args) or answer)
    lab = LocalRepo("group/sub", "proj", "/src/proj", "gitlab.example.com")

    page = fetch(lab, "carol", SINCE)

    expected = commands.read_decode(
        json.loads((fixtures / "commands.expected.json").read_text()))
    # Held, it reads on from there; the same answer again holds no later.
    first, then = asked
    assert first[:4] == ["api", "--hostname", "gitlab.example.com", "graphql"]
    assert first[4:] == ["-f", f"query={core.read_graphql('gitlab-commands')}",
                         "-f", "path=group/sub/proj", "-f", f"since={SINCE}"]
    assert then[-1] == f"since={expected.held_at}"
    assert page == expected
    assert page.held_at is not None and page.comments



# MARK: - The 👀 on a queued command

def _command(cid: str) -> "commands.ForgeComment":
    from diplomat_runtime import commands

    return commands.ForgeComment(id=cid, url="u", item_url="https://github.com/o/r/pull/7",
                                 number=7, on_pr=True, author="alice", body="!Diplomat go",
                                 created_at="2026-12-07T10:00:00Z")


def test_the_reaction_on_github_is_one_mutation_on_the_comments_node(monkeypatch,
                                                                     no_command_reactions):
    from diplomat_runtime import core

    calls = _flaky(monkeypatch, b'{"data": {"addReaction": {"reaction": {"content": "EYES"}}}}',
                   failures=0)
    no_command_reactions(ROOT, _command("PRRC_kwDO1"))
    assert calls == [["api", "graphql", "-f", f"query={core.read_graphql('commands-react')}",
                      "-f", "id=PRRC_kwDO1"]]


def test_a_reaction_github_refuses_raises(monkeypatch, no_command_reactions):
    calls = _flaky(monkeypatch, b"", failures=2)
    with pytest.raises(gh.GHError, match="TLS handshake timeout"):
        no_command_reactions(ROOT, _command("IC_1"))
    assert len(calls) == 2


@pytest.mark.parametrize("errors", [[], ["Name has already been taken"]])
def test_the_reaction_on_gitlab_awards_the_note_and_raises_a_refusal(monkeypatch,
                                                                     no_command_reactions,
                                                                     errors):
    """Not a project query: the note's gid names it alone. A refusal is in the payload."""
    from diplomat_runtime import core, glab

    asked: list[list[str]] = []
    answer = json.dumps({"data": {"awardEmojiAdd": {"errors": errors}}}).encode()
    monkeypatch.setattr(glab, "run", lambda args, timeout=60.0: asked.append(args) or answer)
    lab = LocalRepo("group/sub", "proj", "/src/proj", "gitlab.example.com")

    if errors:
        with pytest.raises(gh.GHError, match="Name has already been taken"):
            no_command_reactions(lab, _command("gid://gitlab/Note/5"))
    else:
        no_command_reactions(lab, _command("gid://gitlab/Note/5"))
    assert asked == [["api", "--hostname", "gitlab.example.com", "graphql",
                      "-f", f"query={core.read_graphql('gitlab-commands-react')}",
                      "-f", "id=gid://gitlab/Note/5"]]


# MARK: - What a snapshot reads of review threads


def _thread(login):
    """An unresolved thread whose last comment is ``login``'s."""
    return {"isResolved": False, "viewerCanResolve": True,
            "comments": {"totalCount": 1, "nodes": [{"author": {"login": login}, "body": "b"}]}}


# The first page holds only a thread I answered last.
FIRST_PAGE = _answer(_pr(7, "main", "SUCCESS") | {"reviewThreads": {
    "pageInfo": {"hasNextPage": True, "endCursor": "t1"}, "nodes": [_thread("alice")]}})


def test_a_thread_owed_past_a_prs_first_page_is_counted(monkeypatch):
    calls = _gh_by_query(monkeypatch, {
        "monitor-prs": FIRST_PAGE,
        "pr-threads": json.dumps({"data": {"repository": {"pullRequest": {"reviewThreads": {
            "pageInfo": {"hasNextPage": False, "endCursor": "t2"},
            "nodes": [_thread("bob")]}}}}}).encode(),
    })

    snaps = autofixmonitor.fetch_snapshots(ROOT, "alice", True)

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
        autofixmonitor.fetch_snapshots(ROOT, "alice", True)
    assert [n for n, _ in calls] == ["monitor-prs", "pr-threads", "pr-threads"]
