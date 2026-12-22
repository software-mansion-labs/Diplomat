"""The panel's open PRs are read from prs.graphql a page at a time, each page asked for
after the cursor the one before it ended on (mirrors the Swift smoke's paging check),
and a PR's review threads past its first page from pr-threads."""

from __future__ import annotations

from diplomat_runtime import gh
from diplomat_runtime.models import API, ReviewThread, complete_review_threads
from diplomat_runtime.prref import LocalRepo

ROOT = LocalRepo("o", "r", "/src/r")


def _pr(number):
    return {"number": number, "title": "t", "url": "u", "isDraft": False,
            "createdAt": "2026-01-01T00:00:00Z", "reviewDecision": None,
            "mergeable": "MERGEABLE", "author": {"login": "a"}, "files": {"nodes": []},
            "timelineItems": {"nodes": []}, "reviewThreads": {"nodes": []}}


def _pages(monkeypatch, pages):
    """Stub gh.graphql with `pages` (cursor -> (number, next cursor or None)); returns
    the log of what each call asked for."""
    calls = []

    def graphql(name, *, repo=None, variables=None):
        after = (variables or {}).get("after")
        calls.append((name, repo, after))
        number, nxt = pages[after]
        info = {"hasNextPage": nxt is not None, "endCursor": nxt or "end"}
        return {"data": {"repository": {"pullRequests": {
            "pageInfo": info, "nodes": [_pr(number)]}}}}

    monkeypatch.setattr(gh, "graphql", graphql)
    return calls


def test_four_pages_are_read_in_order_and_no_fifth(monkeypatch):
    calls = _pages(monkeypatch, {None: (1, "c1"), "c1": (2, "c2"), "c2": (3, "c3"),
                                 "c3": (4, "c4"), "c4": (5, "c5")})
    assert [p.number for p in API.fetch_open_prs(ROOT)] == [1, 2, 3, 4]
    assert calls == [("prs", ("o", "r"), None), ("prs", ("o", "r"), "c1"),
                     ("prs", ("o", "r"), "c2"), ("prs", ("o", "r"), "c3")]


def test_the_last_page_ends_the_reading(monkeypatch):
    calls = _pages(monkeypatch, {None: (1, "c1"), "c1": (2, None)})
    assert [p.number for p in API.fetch_open_prs(ROOT)] == [1, 2]
    assert [after for _, _, after in calls] == [None, "c1"]


def _thread(login):
    """An unresolved thread whose last comment is ``login``'s."""
    return {"isResolved": False, "viewerCanResolve": True,
            "comments": {"totalCount": 1, "nodes": [{"author": {"login": login}, "body": "b"}]}}


def _threads(*logins, after=None):
    """A page of review threads, followed by one at ``after`` if given."""
    return {"pageInfo": {"hasNextPage": after is not None, "endCursor": after},
            "nodes": [_thread(login) for login in logins]}


def _threads_answer(threads):
    return {"data": {"repository": {"pullRequest": {"reviewThreads": threads}}}}


def test_a_prs_further_thread_pages_are_appended_in_order():
    """Only a PR with a next page is paged: not one without, nor one whose threads carry
    no pageInfo (GitLab's), nor a non-PR search node."""
    nodes = [{"number": 1, "reviewThreads": _threads("a", after="t1")},
             {"number": 2, "reviewThreads": _threads("d")},
             {"number": 3, "reviewThreads": {"nodes": [_thread("e")]}},
             {}, None]
    pages = {(1, "t1"): _threads("b", after="t2"), (1, "t2"): _threads("c")}
    calls = []

    def page(number, after):
        calls.append((number, after))
        return _threads_answer(pages[number, after])

    complete_review_threads(nodes, page)

    assert calls == [(1, "t1"), (1, "t2")]
    assert [[t["comments"]["nodes"][0]["author"]["login"] for t in n["reviewThreads"]["nodes"]]
            for n in nodes[:3]] == [["a", "b", "c"], ["d"], ["e"]]
    complete_review_threads(nodes, page)
    assert calls == [(1, "t1"), (1, "t2")], "a completed node asks for nothing more"


def test_a_thread_past_a_prs_first_page_is_owed(monkeypatch):
    """The first page holds only a thread I answered last; the reviewer's is on the next."""
    calls = []

    def graphql(name, *, repo=None, variables=None, typed_variables=None):
        calls.append((name, repo, variables, typed_variables))
        if name == "pr-threads":
            return _threads_answer(_threads("rev"))
        pr = _pr(1) | {"reviewThreads": _threads("me", after="t1")}
        return {"data": {"repository": {"pullRequests": {
            "pageInfo": {"hasNextPage": False, "endCursor": "end"}, "nodes": [pr]}}}}

    monkeypatch.setattr(gh, "graphql", graphql)
    [pr] = API.fetch_open_prs(ROOT)

    assert calls[1:] == [("pr-threads", ("o", "r"), {"after": "t1"}, {"number": "1"})]
    assert pr.review_threads == [ReviewThread(False, True, "me", opener="me"),
                                 ReviewThread(False, True, "rev", opener="rev")]
    assert pr.unaddressed_threads("me", True) == [ReviewThread(False, True, "rev", opener="rev")]
