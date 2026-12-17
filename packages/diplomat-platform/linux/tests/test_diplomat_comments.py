"""The ``!Diplomat`` comment monitor: each command the operator's own account leaves on a
PR or issue in a root, and has not put 👀 on, is queued once, as an ask of its item.

What counts as a command, the window and the mark are :mod:`commands`'s, pinned in
``test_commands.py``; this is the poll around them. The store fixture and the evidence
stub come from ``test_autofix``.
"""

from __future__ import annotations

import dataclasses
import json
from datetime import datetime, timedelta, timezone

import pytest
from test_autofix import _failing, fake_probes, store  # noqa: F401 - fixture

from diplomat_app.panel import _queued_label
from diplomat_app.store import GITHUB_LOGIN_UNKNOWN
from diplomat_runtime import activity, autofix, commands, gh, review
from diplomat_runtime.prref import LocalRepo

pytest.importorskip("PySide6")

ROOT = LocalRepo("o", "r", "/src/r")
LAB = LocalRepo("g", "p", "/src/p", "gitlab.com")

#: Agents this applet has no record of, filling every bay of the default cap, so a
#: poll's drain starts nothing and the queue holds what the monitor put there.
CAP_FULL = {90, 91}


@pytest.fixture(autouse=True)
def _one_root(monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT])


def _at(minutes: float = 0) -> str:
    return commands.iso(datetime.now(timezone.utc) + timedelta(minutes=minutes))


def _comment(number: int = 7, cid: str = "IC_1", *, author: str = "alice", editor: str = "",
             body: str = "!Diplomat fix the flake", on_pr: bool = True, minutes: float = 0,
             root: LocalRepo = ROOT, reacted: bool = False) -> commands.ForgeComment:
    item = root.link("pull" if on_pr else "issues", number)
    return commands.ForgeComment(id=cid, url=f"{item}#note-{cid}", item_url=item,
                                 number=number, on_pr=on_pr, author=author, editor=editor,
                                 body=body, created_at=_at(minutes), reacted=reacted)


@pytest.fixture
def watched(store, monkeypatch):  # noqa: F811 - the shared Store fixture
    """The store, the cap full, and a poll whose comment read answers ``found``, ending
    a page at ``held_at``. Each read is recorded as ``(root key, me, since)``, each
    prompt payload in ``prompts``, each 👀 as ``(root key, comment id)`` in
    ``reacted``."""
    fake_probes(monkeypatch, live_prs=CAP_FULL)
    monkeypatch.setattr("diplomat_app.autofixmonitor.fetch_snapshots", lambda *a, **k: [])
    monkeypatch.setattr("diplomat_app.autofixmonitor.fetch_review_requests",
                        lambda *a, **k: [])
    store.found, store.held_at, store.reads, store.prompts = [], None, [], []
    store.reacted = []
    monkeypatch.setattr("diplomat_app.autofixmonitor.react_to_command",
                        lambda root, c: store.reacted.append((root.key, c.id)))

    def fetch(root, me, since):
        store.reads.append((root.key, me, since))
        return commands.CommandPage(list(store.found), store.held_at)

    monkeypatch.setattr("diplomat_app.autofixmonitor.fetch_diplomat_comments", fetch)
    monkeypatch.setattr(
        "diplomat_runtime.promptcore.build_prompt",
        lambda cfg: store.prompts.append(cfg)
        or f"PROMPT:{cfg.get('kind')}:{len(cfg.get('comments') or ())}")
    return store


def _marks(store) -> dict:
    raw = store._settings.value("diplomatCommentReads", "", str)
    return json.loads(raw) if raw else {}


def _feed(action: str) -> list[str]:
    """Oldest first."""
    return [e.detail for e in reversed(activity.read()) if e.action == action]


def _row(store, key: str) -> autofix.QueuedTask:
    [task] = [t for t in store.queued_tasks if t.id == key]
    return task


def _later(monkeypatch, minutes: float) -> None:
    """The store's clock ``minutes`` ahead: a poll after the machine slept."""
    class Later(datetime):
        @classmethod
        def now(cls, tz=None):
            return datetime.now(tz) + timedelta(minutes=minutes)

    monkeypatch.setattr("diplomat_app.store.datetime", Later)


# ---- the mark ---------------------------------------------------------------


#: Weeks back, inside the lookback.
WEEKS_AGO = -20 * 24 * 60


def _lookback_start() -> str:
    return commands.iso(datetime.now(timezone.utc) - commands.LOOKBACK)


def _reads_the_lookback(store, poll) -> None:
    """``poll`` reads ``o/r`` once, from :data:`commands.LOOKBACK` ago."""
    before = _lookback_start()
    poll()
    [(key, me, since)] = store.reads
    assert (key, me) == ("o/r", "alice")
    assert before <= since <= _lookback_start()


def test_a_first_read_reads_the_lookback_and_queues_a_command_without_my_eyes(watched):
    c = _comment(minutes=WEEKS_AGO)
    watched.found[:] = [c]
    _reads_the_lookback(watched, watched._autofix_poll_once)

    assert [a.key for a in watched.requested_work] == ["command:o/r#7"]
    assert watched.reacted == [("o/r", c.id)]


def test_a_first_read_goes_back_the_days_set_and_an_older_command_is_not_queued(watched):
    """Ten days set: a command from WEEKS_AGO, inside the default lookback, is past it."""
    watched.diplomat_comments_lookback_days = 10
    watched.found[:] = [_comment(7, "IC_1", minutes=WEEKS_AGO), _comment(8, "IC_2", minutes=-60)]
    now = datetime.now(timezone.utc)
    watched._autofix_poll_once()

    [(_, _, since)] = watched.reads
    assert commands.iso(now - timedelta(days=10)) <= since < commands.iso(now - timedelta(days=9))
    assert [a.key for a in watched.requested_work] == ["command:o/r#8"]


def test_a_command_with_my_eyes_is_not_queued(watched):
    """An agent took it, on this machine or another."""
    watched.found[:] = [_comment(7, "IC_1", reacted=True), _comment(8, "IC_2")]
    watched._autofix_poll_once()

    assert [a.key for a in watched.requested_work] == ["command:o/r#8"]
    assert watched.reacted == [("o/r", "IC_2")]


def test_a_mark_under_the_old_key_is_ignored_and_the_key_removed(watched):
    """Its marks may stand past a command never taken: every root reads afresh once."""
    from diplomat_app.store import Store

    old = {"o/r": commands.CommandMark(_at()).to_json()}
    watched._settings.setValue("diplomatCommentMarks", json.dumps(old))
    reopened = Store()
    reopened.me = "alice"

    assert not reopened._settings.contains("diplomatCommentMarks")
    _reads_the_lookback(watched, lambda: reopened._poll_diplomat_comments([ROOT]))
    # Its own key outlives a restart.
    assert list(_marks(Store())) == ["o/r"]


def test_a_read_asks_from_the_mark_less_the_overlap(watched):
    watched._autofix_poll_once()
    since = _marks(watched)["o/r"]["since"]
    watched._autofix_poll_once()

    assert watched.reads[-1] == ("o/r", "alice", commands.window_start(
        commands.CommandMark(since), datetime.now(timezone.utc)))


def test_a_full_page_holds_the_mark_where_it_ended(watched):
    watched._autofix_poll_once()
    watched.held_at = _at(-3)
    watched._autofix_poll_once()
    assert _marks(watched)["o/r"]["since"] == watched.held_at


# ---- the ask ----------------------------------------------------------------


def test_a_command_on_a_pr_is_queued_as_the_operators_ask_of_it(watched):
    watched._autofix_poll_once()
    c = _comment(7)
    watched.found[:] = [c]
    watched._autofix_poll_once()

    [ask] = watched.requested_work
    assert (ask.key, ask.number, ask.url, ask.author, ask.repo) == (
        "command:o/r#7", 7, c.item_url, "", "o/r")
    assert ask.config == commands.CommandConfig.from_comment(c).to_json()
    task = _row(watched, "command:o/r#7")
    job = task.job
    assert (job.kind, job.audit_action, job.label, job.pr_url, job.pr_number,
            job.author_login, job.counter, job.ledger_key, job.checkout) == (
        "command", "command", "!Diplomat · #7", c.item_url, 7, None, None, "", "/src/r")
    # No "Auto · ", and a cancel button: the operator asked for it.
    assert job.requested and _queued_label(task) == "!Diplomat · #7"
    assert job.prompt == "PROMPT:command:1"
    payload = watched.prompts[-1]
    assert (payload["kind"], payload["number"], payload["url"], payload["home"]["path"]) == (
        "command", 7, c.item_url, "/src/r")
    assert [x["body"] for x in payload["comments"]] == ["!Diplomat fix the flake"]
    assert _feed("command") == [f"!Diplomat comment on #7 - queued: {c.url}"]
    assert _marks(watched)["o/r"]["seen"] == {c.id: c.created_at}


def test_a_command_on_an_issue_carries_no_pr_number(watched):
    watched._autofix_poll_once()
    c = _comment(9, on_pr=False)
    watched.found[:] = [c]
    watched._autofix_poll_once()

    job = _row(watched, "command-issue:o/r#9").job
    assert (job.kind, job.pr_url, job.pr_number, job.label) == (
        "command-issue", "https://github.com/o/r/issues/9", None, "!Diplomat · #9")
    assert watched.prompts[-1]["kind"] == "command-issue"
    # Offered to the network as the issue it is, not a hash of its prompt.
    assert watched._offer_target(job) == ("o/r", 9)
    assert _feed("command-issue") == [f"!Diplomat comment on #9 - queued: {c.url}"]


def test_a_command_runs_ahead_of_a_ci_fix(watched, monkeypatch):
    monkeypatch.setattr("diplomat_app.autofixmonitor.fetch_snapshots",
                        lambda *a, **k: [_failing(5)])
    watched._autofix_poll_once()
    watched.found[:] = [_comment(7)]
    watched._autofix_poll_once()
    assert [t.id for t in watched.queued_tasks] == ["command:o/r#7", "ci:o/r#5"]


def test_a_gitlab_root_is_commanded_by_glabs_login(watched, monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [LAB])
    monkeypatch.setattr("diplomat_runtime.models.API.fetch_viewer_login",
                        lambda host=None: "carol" if host == "gitlab.com" else "alice")
    watched._autofix_poll_once()
    issue = dataclasses.replace(
        _comment(3, "IC_3", author="carol", on_pr=False, root=LAB),
        item_url="https://gitlab.com/g/p/-/work_items/3")
    watched.found[:] = [_comment(3, author="carol", root=LAB), _comment(4, "IC_2", root=LAB),
                        issue]
    watched._autofix_poll_once()

    assert watched.reads[-1][:2] == ("gitlab.com/g/p", "carol")
    assert [a.key for a in watched.requested_work] == [
        "command:gitlab.com/g/p#3", "command-issue:gitlab.com/g/p#3"]
    assert watched.reacted == [("gitlab.com/g/p", "IC_1"), ("gitlab.com/g/p", "IC_3")]
    assert watched.prompts[-1]["home"]["host"] == "gitlab.com"
    # The item's own link, as the forge gave it.
    assert _row(watched, "command-issue:gitlab.com/g/p#3").job.pr_url == issue.item_url


# ---- who commands -----------------------------------------------------------


@pytest.mark.parametrize("fields", [
    {"author": "bob"},
    {"editor": "bob"},
    {"body": "!Diplomatic fix it"},
    {"minutes": -30},
], ids=["another author", "edited by another", "another word", "before the window"])
def test_a_comment_that_is_no_command_of_mine_is_not_queued(watched, fields):
    watched._autofix_poll_once()
    watched.found[:] = [_comment(**fields)]
    watched._autofix_poll_once()

    assert (watched.requested_work, watched.reacted) == ([], [])
    assert _marks(watched)["o/r"]["seen"] == {}


def test_the_username_override_commands_nothing(watched):
    """It can name anyone."""
    watched.username_override = "bob"
    watched._autofix_poll_once()
    watched.found[:] = [_comment(8, "IC_2", author="bob"), _comment(7, "IC_1")]
    watched._autofix_poll_once()

    assert watched.reads[-1][1] == "alice"
    assert [a.key for a in watched.requested_work] == ["command:o/r#7"]


def test_with_an_override_the_signed_in_login_is_read_for_it(watched, monkeypatch):
    """The poll reads gh's login only while no override stands in for it."""
    monkeypatch.setattr("diplomat_runtime.models.API.fetch_viewer_login",
                        lambda host=None: "alice")
    watched.username_override = "bob"
    watched._autofix_poll_once()
    watched.me = ""
    watched.found[:] = [_comment(7)]
    watched._autofix_poll_once()

    assert [r[:2] for r in watched.reads[1:]] == [("o/r", "alice")]
    assert [a.key for a in watched.requested_work] == ["command:o/r#7"]


def test_a_root_whose_login_is_unknown_fails_and_keeps_its_mark(watched, monkeypatch):
    def unknown(host=None):
        raise gh.GHError("gh: not signed in")

    monkeypatch.setattr("diplomat_runtime.models.API.fetch_viewer_login", unknown)
    watched._autofix_poll_once()
    mark, reads = _marks(watched), list(watched.reads)
    watched.me, watched.username_override = "", "bob"
    watched.found[:] = [_comment(8, author="bob")]

    watched._poll_diplomat_comments([ROOT])

    assert (watched.reads, watched.requested_work, _marks(watched)) == (reads, [], mark)
    assert _feed("root-read-failed") == [
        f"!Diplomat comments of o/r unreadable, its work waits: {GITHUB_LOGIN_UNKNOWN}"]


# ---- one ask per item -------------------------------------------------------


def test_a_second_command_on_a_waiting_ask_is_added_to_it(watched):
    watched._autofix_poll_once()
    first = _comment(7, "IC_1", body="!Diplomat first")
    watched.found[:] = [first]
    watched._autofix_poll_once()
    second = _comment(7, "IC_2", body="!Diplomat second", minutes=1)
    watched.found[:] = [first, second]
    watched._autofix_poll_once()

    [ask] = watched.requested_work
    assert [x["body"] for x in ask.config["comments"]] == ["!Diplomat first", "!Diplomat second"]
    assert [t.id for t in watched.queued_tasks] == ["command:o/r#7"]
    assert _row(watched, "command:o/r#7").job.prompt == "PROMPT:command:2"
    assert _feed("command") == [
        f"!Diplomat comment on #7 - queued: {first.url}",
        f"!Diplomat comment on #7 - added to the queued ask: {second.url}"]
    assert set(_marks(watched)["o/r"]["seen"]) == {"IC_1", "IC_2"}
    # Each once, as it went into the ask.
    assert watched.reacted == [("o/r", "IC_1"), ("o/r", "IC_2")]


def test_the_row_carries_an_added_comment_at_once(watched):
    """Before the poll's own commit, which a failed cycle never reaches."""
    watched._autofix_poll_once()
    watched.found[:] = [_comment(7, "IC_1")]
    watched._autofix_poll_once()

    assert watched._add_to_ask("command:o/r#7", _comment(7, "IC_2", minutes=1)) is True
    assert _row(watched, "command:o/r#7").job.prompt == "PROMPT:command:2"


def test_two_commands_read_at_once_are_one_ask(watched):
    watched._autofix_poll_once()
    watched.found[:] = [_comment(7, "IC_2", body="!Diplomat later", minutes=1),
                        _comment(7, "IC_1", body="!Diplomat earlier")]
    watched._autofix_poll_once()

    [ask] = watched.requested_work
    assert [x["body"] for x in ask.config["comments"]] == [
        "!Diplomat earlier", "!Diplomat later"]


def test_a_command_on_a_starting_ask_waits_for_the_next_poll(watched):
    watched._autofix_poll_once()
    first = _comment(7, "IC_1")
    watched.found[:] = [first]
    watched._autofix_poll_once()
    row = _row(watched, "command:o/r#7")
    watched._begin_starting(row)
    second = _comment(7, "IC_2", body="!Diplomat also this", minutes=1)
    watched.found[:] = [first, second]
    watched._autofix_poll_once()

    [ask] = watched.requested_work
    assert len(ask.config["comments"]) == 1
    assert "IC_2" not in _marks(watched)["o/r"]["seen"]

    # It started: its dispatch settles the ask (Store._settle_requested).
    watched._end_starting(row.id)
    watched._forget_requested(row.id)
    watched._autofix_poll_once()

    [ask] = watched.requested_work
    assert [x["body"] for x in ask.config["comments"]] == ["!Diplomat also this"]


def test_a_command_left_for_a_starting_ask_holds_the_mark_past_the_overlap(watched,
                                                                         monkeypatch):
    """So a poll more than the overlap later, as after the machine slept, still reads it."""
    watched._autofix_poll_once()
    watched.found[:] = [_comment(7, "IC_1")]
    watched._autofix_poll_once()
    row = _row(watched, "command:o/r#7")
    watched._begin_starting(row)
    left = _comment(7, "IC_2", body="!Diplomat also this")
    watched.found[:] = [left]
    _later(monkeypatch, 15)
    watched._autofix_poll_once()
    assert _marks(watched)["o/r"]["since"] == left.created_at
    assert watched.reacted == [("o/r", "IC_1")]

    watched._end_starting(row.id)
    watched._forget_requested(row.id)
    _later(monkeypatch, 18)
    watched._autofix_poll_once()

    [ask] = watched.requested_work
    assert [x["body"] for x in ask.config["comments"]] == ["!Diplomat also this"]
    assert watched.reacted == [("o/r", "IC_1"), ("o/r", "IC_2")]


def test_a_command_on_an_ask_the_network_carries_waits_for_its_run(watched, monkeypatch):
    """The network has that ask's prompt: the comment is neither added to it, logged nor
    seen, and holds the mark until the run is over and a poll asks afresh."""
    watched._autofix_poll_once()
    first = _comment(7, "IC_1")
    watched.found[:] = [first]
    watched._autofix_poll_once()
    watched._mark_offered("command:o/r#7", "t1")
    left = _comment(7, "IC_2", body="!Diplomat also this")
    watched.found[:] = [left]
    _later(monkeypatch, 15)
    watched._poll_diplomat_comments([ROOT])

    [ask] = watched.requested_work
    assert len(ask.config["comments"]) == 1
    assert "IC_2" not in _marks(watched)["o/r"]["seen"]
    assert _marks(watched)["o/r"]["since"] == left.created_at
    assert _feed("command") == [f"!Diplomat comment on #7 - queued: {first.url}"]
    assert watched.reacted == [("o/r", "IC_1")]

    # The run ended (Store._retire_finished).
    watched._forget_offered("t1")
    _later(monkeypatch, 18)
    watched._autofix_poll_once()

    [ask] = watched.requested_work
    assert [x["body"] for x in ask.config["comments"]] == ["!Diplomat also this"]
    assert _feed("command")[-1] == f"!Diplomat comment on #7 - queued: {left.url}"
    assert watched.reacted == [("o/r", "IC_1"), ("o/r", "IC_2")]


def test_a_command_on_an_ask_that_started_but_is_not_yet_running_waits_too(watched):
    """Its dispatch settles the ask before the start ends."""
    watched._autofix_poll_once()
    watched.found[:] = [_comment(7, "IC_1")]
    watched._autofix_poll_once()
    row = _row(watched, "command:o/r#7")
    watched._begin_starting(row)
    watched._forget_requested(row.id)
    watched.found[:] = [_comment(7, "IC_2", minutes=1)]
    watched._autofix_poll_once()

    assert watched.requested_work == []
    assert "IC_2" not in _marks(watched)["o/r"]["seen"]


def test_a_comment_is_not_added_to_an_ask_that_started_or_went_meanwhile(watched,
                                                                         monkeypatch):
    """Both while its prompt is assembled, off the lock: an execute-now or a cancel."""
    watched._autofix_poll_once()
    watched.found[:] = [_comment(7, "IC_1")]
    watched._autofix_poll_once()
    key = "command:o/r#7"
    row = _row(watched, key)
    build = watched._requested_task

    def starting(entry):
        watched._begin_starting(row)
        return build(entry)

    monkeypatch.setattr(watched, "_requested_task", starting)
    assert watched._add_to_ask(key, _comment(7, "IC_2", minutes=1)) is None
    assert len(watched.requested_work[0].config["comments"]) == 1
    watched._end_starting(key)

    def cancelled(entry):
        watched._forget_requested(key)
        return build(entry)

    monkeypatch.setattr(watched, "_requested_task", cancelled)
    assert watched._add_to_ask(key, _comment(7, "IC_2", minutes=1)) is None
    assert watched.requested_work == []


def test_a_queued_comment_is_not_queued_again(watched):
    watched._autofix_poll_once()
    watched.found[:] = [_comment(7)]
    watched._autofix_poll_once()
    watched.cancel_requested_work("command:o/r#7")
    watched._autofix_poll_once()

    assert watched.requested_work == []
    assert len(_feed("command")) == 1


def test_a_comment_already_in_its_ask_is_taken_without_a_line(watched):
    """As a poll that failed after queueing it reads it again."""
    watched._autofix_poll_once()
    c = _comment(7)
    watched.found[:] = [c]
    watched._autofix_poll_once()
    marks = _marks(watched)
    marks["o/r"]["seen"] = {}
    watched._settings.setValue("diplomatCommentReads", json.dumps(marks))
    watched._autofix_poll_once()

    [ask] = watched.requested_work
    assert len(ask.config["comments"]) == 1
    assert len(_feed("command")) == 1
    assert c.id in _marks(watched)["o/r"]["seen"]
    assert watched.reacted == [("o/r", c.id)]


# ---- the 👀 ------------------------------------------------------------------


def test_the_reaction_comes_after_the_mark_is_stored(watched, monkeypatch):
    """So a slow or failing one costs no ask and no mark."""
    watched._autofix_poll_once()
    stored: list = []
    monkeypatch.setattr("diplomat_app.autofixmonitor.react_to_command",
                        lambda root, c: stored.append(
                            (c.id, set(_marks(watched)["o/r"]["seen"]),
                             [a.key for a in watched.requested_work])))
    watched.found[:] = [_comment(7, "IC_1")]
    watched._autofix_poll_once()
    assert stored == [("IC_1", {"IC_1"}, ["command:o/r#7"])]


def _gitlab_refusing(monkeypatch) -> list[list[str]]:
    from diplomat_runtime import glab

    monkeypatch.setattr(review, "repo_roots", lambda: [LAB])
    monkeypatch.setattr("diplomat_runtime.models.API.fetch_viewer_login",
                        lambda host=None: "alice")
    asked: list[list[str]] = []
    monkeypatch.setattr(glab, "run", lambda args, timeout=60.0: asked.append(args) or json.dumps(
        {"data": {"awardEmojiAdd": {"errors": ["Name has already been taken"]}}}).encode())
    return asked


def _github_refusing(monkeypatch) -> list[list[str]]:
    monkeypatch.setattr(gh.time, "sleep", lambda _: None)
    asked: list[list[str]] = []

    def fake_run(args, timeout=60.0):
        asked.append(args)
        raise gh.GHError("gh exited 1: Could not resolve to a node")

    monkeypatch.setattr(gh, "run", fake_run)
    return asked


@pytest.mark.parametrize("forge, refusing, why", [
    ("github", _github_refusing, "gh exited 1: Could not resolve to a node"),
    ("gitlab", _gitlab_refusing, "Name has already been taken"),
])
def test_a_reaction_that_fails_is_a_line_and_the_ask_and_mark_stand(
        watched, monkeypatch, no_command_reactions, forge, refusing, why):
    """Through the real call: gh failing, or GitLab refusing in its payload. Not tried
    again."""
    monkeypatch.setattr("diplomat_app.autofixmonitor.react_to_command", no_command_reactions)
    asked = refusing(monkeypatch)
    root = LAB if forge == "gitlab" else ROOT
    watched._autofix_poll_once()
    c = _comment(7, "IC_1", root=root)
    watched.found[:] = [c]
    watched._autofix_poll_once()

    assert asked, "the reaction reached the forge"
    assert watched.autofix_poll_error is None
    assert [a.key for a in watched.requested_work] == [f"command:{root.key}#7"]
    assert "IC_1" in _marks(watched)[root.key]["seen"]
    assert _feed("command") == [
        f"!Diplomat comment on #7 - queued: {c.url}",
        f"!Diplomat comment on #7 - queued, but 👀 could not be added to {c.url}: {why}"]
    calls = len(asked)
    watched._autofix_poll_once()
    assert len(asked) == calls and len(_feed("command")) == 2


# ---- reads that fail --------------------------------------------------------


def test_a_failed_read_is_logged_and_keeps_the_mark(watched, monkeypatch):
    """Not a poll failure: nothing owed is read from it."""
    watched._autofix_poll_once()
    mark = _marks(watched)

    def down(root, me, since):
        raise gh.GHError("gh: network down")

    monkeypatch.setattr("diplomat_app.autofixmonitor.fetch_diplomat_comments", down)
    watched._autofix_poll_once()
    assert watched.autofix_poll_error is None
    assert _marks(watched) == mark
    assert _feed("root-read-failed") == [
        "!Diplomat comments of o/r unreadable, its work waits: gh: network down"]


def test_a_failed_verify_fails_the_roots_read(watched, monkeypatch, no_diplomat_comments):
    """Through the real read: REST lists a command of mine, reading it again fails."""
    monkeypatch.setattr(gh.time, "sleep", lambda _: None)
    row = {"node_id": "IC_1", "html_url": "https://github.com/o/r/pull/7#issuecomment-1",
           "user": {"login": "alice"}, "body": "!Diplomat go", "created_at": _at(),
           "updated_at": _at()}

    def fake_run(args, timeout=60.0):
        if args[1] == "graphql":
            raise gh.GHError("gh exited 1: Could not resolve to a node with the global id")
        return json.dumps([row] if "/issues/" in args[1] else []).encode()

    watched._autofix_poll_once()
    mark = _marks(watched)
    monkeypatch.setattr("diplomat_app.autofixmonitor.fetch_diplomat_comments",
                        no_diplomat_comments)
    monkeypatch.setattr(gh, "run", fake_run)
    watched._autofix_poll_once()

    assert (watched.requested_work, _marks(watched)) == ([], mark)
    [line] = _feed("root-read-failed")
    assert line.startswith("!Diplomat comments of o/r unreadable") and "global id" in line


def test_an_unreadable_mark_reads_as_a_root_not_read_yet(watched):
    watched._settings.setValue("diplomatCommentReads", json.dumps({"o/r": {"since": 3}}))
    watched.found[:] = [_comment(7, minutes=WEEKS_AGO)]
    _reads_the_lookback(watched, watched._autofix_poll_once)
    assert watched.autofix_poll_error is None
    assert [a.key for a in watched.requested_work] == ["command:o/r#7"]


def test_a_full_rest_page_makes_the_same_poll_read_on_from_its_last_update(
        watched, monkeypatch, no_diplomat_comments):
    """Through the real read: the poll's one read ends unheld, its command queued."""
    from urllib.parse import parse_qs, urlsplit

    monkeypatch.setattr("diplomat_app.autofixmonitor.fetch_diplomat_comments",
                        no_diplomat_comments)
    last = _at(-60)
    full = [{"node_id": f"IC_{n}", "html_url": f"https://github.com/o/r/pull/9#c-{n}",
             "user": {"login": "bob"}, "body": "hi", "created_at": _at(-120),
             "updated_at": last if n == commands.GITHUB_PAGE - 1 else _at(-90)}
            for n in range(commands.GITHUB_PAGE)]
    mine = {"node_id": "IC_go", "html_url": "https://github.com/o/r/pull/7#c-go",
            "user": {"login": "alice"}, "body": "!Diplomat go", "created_at": _at(-30),
            "updated_at": _at(-30)}
    since: list[str] = []

    def fake_run(args, timeout=60.0):
        if args[1] == "graphql":
            return json.dumps({"data": {"nodes": [
                {"id": "IC_go", "author": {"login": "alice"}, "editor": None,
                 "body": "!Diplomat go", "reactionGroups": []}]}}).encode()
        if "/pulls/" in args[1]:
            return b"[]"
        [at] = parse_qs(urlsplit(args[1]).query)["since"]
        since.append(at)
        return json.dumps(full if len(since) == 1 else [mine]).encode()

    monkeypatch.setattr(gh, "run", fake_run)
    before = _at()
    watched._autofix_poll_once()

    assert since[1:] == [last]
    assert [a.key for a in watched.requested_work] == ["command:o/r#7"]
    assert _marks(watched)["o/r"]["since"] >= before


# ---- the switch and the roots -----------------------------------------------


def test_switched_off_it_reads_nothing_and_back_on_it_reads_from_its_mark(watched,
                                                                        monkeypatch):
    """So a command left while it was off runs."""
    watched._autofix_poll_once()
    marks = _marks(watched)
    watched.diplomat_comments_enabled = False
    assert _marks(watched) == marks

    _later(monkeypatch, 60)
    watched.found[:] = [_comment(7, minutes=30)]
    watched._autofix_poll_once()
    assert (len(watched.reads), watched.requested_work, _marks(watched)) == (1, [], marks)

    watched.diplomat_comments_enabled = True
    watched._autofix_poll_once()
    assert watched.reads[-1][2] == commands.window_start(
        commands.CommandMark(marks["o/r"]["since"]), datetime.now(timezone.utc))
    assert [a.key for a in watched.requested_work] == ["command:o/r#7"]


def test_a_removed_roots_mark_is_dropped_once_every_root_resolves(watched, monkeypatch):
    other = LocalRepo("o", "other", "/src/other")
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, other])
    watched._autofix_poll_once()
    assert set(_marks(watched)) == {"o/r", "o/other"}
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT])
    monkeypatch.setattr(review, "roots_complete", lambda: False)
    watched._autofix_poll_once()
    assert set(_marks(watched)) == {"o/r", "o/other"}
    monkeypatch.setattr(review, "roots_complete", lambda: True)
    watched._autofix_poll_once()
    assert set(_marks(watched)) == {"o/r"}


# ---- the queue --------------------------------------------------------------


def test_the_drain_drops_a_command_whose_pr_closed_and_keeps_an_issues(watched, monkeypatch):
    watched._autofix_poll_once()
    watched.found[:] = [_comment(7), _comment(8, "IC_2", on_pr=False)]
    watched._autofix_poll_once()
    monkeypatch.setattr("diplomat_app.autofixmonitor.fetch_closed_prs",
                        lambda root: {"o/r#7", "o/r#8"})
    watched._autofix_poll_once()

    assert [a.key for a in watched.requested_work] == ["command-issue:o/r#8"]
    assert [t.id for t in watched.queued_tasks] == ["command-issue:o/r#8"]
    assert _feed("queue-drop") == ["!Diplomat · #7 — PR no longer open, not run"]


def test_an_ask_outlives_a_restart(watched):
    from diplomat_app.store import Store

    watched._autofix_poll_once()
    watched.found[:] = [_comment(7, "IC_1"), _comment(7, "IC_2", minutes=1)]
    watched._autofix_poll_once()

    reopened = Store()
    assert reopened.requested_work == watched.requested_work
    [ask] = reopened.requested_work
    job = reopened._requested_task(ask).job
    assert (job.kind, job.label, job.pr_number, job.prompt) == (
        "command", "!Diplomat · #7", 7, "PROMPT:command:2")


def test_a_started_ask_is_settled(watched):
    watched._autofix_poll_once()
    watched.found[:] = [_comment(7)]
    watched._autofix_poll_once()
    watched._settle_requested(_row(watched, "command:o/r#7"), "spawned")
    assert watched.requested_work == []