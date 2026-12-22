"""The per-repo switch keeping agents off review threads others started.

PARITY: diplomat-core/Sources/DiplomatCoreSmoke/OwnThreadsSmoke.swift (the prompts) and
QueueTest.othersThreads (the poll).
"""

from __future__ import annotations

import json

import pytest

from diplomat_app import autofixmonitor
from diplomat_app.store import Store, app_settings
from diplomat_runtime import review
from diplomat_runtime.prref import LocalRepo
from diplomat_runtime.commands import CommandComment, CommandConfig
from diplomat_runtime.prtarget import PRTarget
from diplomat_runtime.review import ReviewConfig, SpecificAuthor

from test_autofix import ROOT, SLUG, _fixture_root, _spawn_recorder, store  # noqa: F401
from test_autofix_monitor import _gh_by_query
from test_settings_view import app, make_view, no_kicks  # noqa: F401

RULE = "Review threads others started are theirs to answer"


def _review(target: PRTarget, author=SpecificAuthor.UNKNOWN, others=False) -> ReviewConfig:
    return ReviewConfig(depth="standard", target=target, username="someuser", me="latekvo",
                        reply_to_reviews=others,
                        specific_pr="440" if target == PRTarget.SPECIFIC else "",
                        specific_author=author)


REVIEWS = {
    "my sweep": (PRTarget.MINE,),
    "their sweep": (PRTarget.SOMEONE,),
    "my PR": (PRTarget.SPECIFIC, SpecificAuthor.MINE),
    "their PR": (PRTarget.SPECIFIC, SpecificAuthor.THEIRS),
    "a PR of unknown author": (PRTarget.SPECIFIC,),
}


@pytest.mark.parametrize("label", REVIEWS)
def test_a_review_answers_others_threads_only_when_switched_on(label):
    off = _review(*REVIEWS[label]).build_prompt()
    assert RULE in off and "its first comment is by @latekvo" in off
    assert RULE not in _review(*REVIEWS[label], others=True).build_prompt()


def test_a_review_is_off_unless_told_otherwise():
    assert RULE in ReviewConfig(me="latekvo").build_prompt()
    assert ReviewConfig(me="latekvo").prompt_payload()["othersThreads"] is False


def test_a_command_answers_my_comment_but_nothing_else_in_anothers_thread():
    ask = CommandConfig(337, True, "https://github.com/acme/widget/pull/337", (
        CommandComment("https://github.com/acme/widget/pull/337#discussion_r1", "!Diplomat fix",
                       "2026-12-21T00:00:00Z", "a.swift", 3),))
    off = ask.build_prompt()
    assert RULE in off and off.index("reply to each comment") < off.index(RULE)
    on = CommandConfig(ask.number, True, ask.url, ask.comments, others_threads=True)
    assert RULE not in on.build_prompt()
    assert on.to_json() == ask.to_json(), "read when the prompt is built, never stored"


def _thread(count: int, by: str, reply_to: str | None = None, body: str = "b") -> dict:
    last = {"author": {"login": by}, "body": body}
    if reply_to:
        last["replyTo"] = {"author": {"login": reply_to}}
    return {"isResolved": False, "viewerCanResolve": True,
            "comments": {"totalCount": count, "nodes": [last]}}


FINDING = _thread(1, "alice", body="\\[[Diplomat](x)\\]: finding")  # mine, unanswered
THEIRS = _thread(1, "rev")
ANSWERED_IN_MINE = _thread(2, "rev", reply_to="Alice")


def _pr(number: int, *threads: dict) -> dict:
    return {"number": number, "title": f"PR {number}",
            "url": f"https://github.com/{SLUG}/pull/{number}", "isDraft": False,
            "mergeable": "MERGEABLE", "reviewDecision": "CHANGES_REQUESTED",
            "headRefOid": f"h{number}", "reviewThreads": {"nodes": list(threads)}}


SEARCH = {"data": {"search": {"nodes": [_pr(7, FINDING, THEIRS, ANSWERED_IN_MINE),
                                        _pr(8, THEIRS)]}}}


@pytest.mark.parametrize("others,want", [
    (False, [(7, 2, 2, ""), (8, 0, 0, "")]),
    (True, [(7, 3, 3, "CHANGES_REQUESTED"), (8, 1, 1, "CHANGES_REQUESTED")]),
])
def test_a_snapshot_counts_only_my_threads_unless_switched_on(others, want):
    snaps = autofixmonitor._parse_snapshots(SEARCH, "alice", others)
    assert [(s.number, s.threads_unresolved, s.threads_i_owe, s.review_decision)
            for s in snaps] == want


@pytest.mark.parametrize("others,answered", [(False, ["7"]), (True, ["7", "8"])])
def test_a_poll_answers_a_pr_only_over_a_thread_of_mine_unless_switched_on(
        store, monkeypatch, others, answered):  # noqa: F811
    _gh_by_query(monkeypatch, {"monitor-prs": json.dumps(SEARCH).encode()})
    monkeypatch.setattr(autofixmonitor, "fetch_closed_prs", lambda root: [])
    configs = []
    monkeypatch.setattr("diplomat_runtime.promptcore.build_prompt",
                        lambda cfg: configs.append(cfg) or f"PROMPT:{cfg.get('specificPR')}")
    _spawn_recorder(monkeypatch, finish=True)
    store.review_requests_enabled = False
    store.auto_task_limit = 5
    store.set_others_threads(ROOT.key, others)

    snaps, _closed, read = store._fetch_my_prs([ROOT])
    store._poll_my_prs(snaps)

    reviews = [c for c in configs if c.get("kind") == "review"]
    assert read == [ROOT]
    assert sorted(c["specificPR"] for c in reviews) == answered
    assert {c["othersThreads"] for c in reviews} == {others}


def test_the_settings_row_switches_each_repo_on_and_a_new_one_starts_off(make_view, monkeypatch):  # noqa: F811
    roots = [ROOT, LocalRepo("o", "r", "/src/olab", host="gitlab.example.com")]
    monkeypatch.setattr(review, "repo_roots", lambda: roots)
    view = make_view()
    view.select("repos")
    row = view.row("othersThreadsRoots")
    assert [(k, sw.isChecked()) for k, sw in row.editor.switches.items()] == [
        ("o/r", False), ("gitlab.example.com/o/r", False)]

    row.editor.switches["gitlab.example.com/o/r"].setChecked(True)
    assert json.loads(app_settings().value("othersThreadsRoots", "", str)) == [
        "gitlab.example.com/o/r"]
    assert [Store().others_threads_on(r.key) for r in roots] == [False, True]
    roots.append(LocalRepo("a", "b", "/src/b"))
    view.store.local_repos_changed.emit()
    assert [(k, sw.isChecked()) for k, sw in row.editor.switches.items()] == [
        ("o/r", False), ("gitlab.example.com/o/r", True), ("a/b", False)]
