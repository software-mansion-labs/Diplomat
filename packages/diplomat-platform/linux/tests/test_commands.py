"""The operator's ``!Diplomat`` comments: the Python twin (``diplomat_runtime/commands.py``,
``gitlab.commands``) against the verdicts the Swift smoke asserts.

PARITY: every case here is asserted on the same inputs by the Swift smoke's
``commandsSmoke`` (``diplomat-core/Sources/DiplomatCoreSmoke/CommandsSmoke.swift``).
"""

from __future__ import annotations

import json
from datetime import datetime, timezone
from pathlib import Path

import pytest

from diplomat_runtime import autofix, commands, gh, gitlab, network
from diplomat_runtime.commands import CommandComment, CommandConfig, CommandMark, ForgeComment

FIXTURES = Path(__file__).resolve().parents[3] / "diplomat-core/Tests/fixtures/gitlab"


def _at(s: str) -> datetime:
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


NOW = _at("2026-12-07T12:00:00Z")

# ---- what counts as a command --------------------------------------------------------

COMMANDS = ["!Diplomat", "!diplomat fix this", "!Diplomat: x", "!DIPLOMAT\nx", " \t\n!Diplomat go",
            "\r\n!Diplomat", "!Diplomat.", "!Diplomat\u00a0x"]
OTHERS = ["!Diplomatic", "> !Diplomat", "x !Diplomat",
          "\\[[Diplomat](https://github.com/latekvo/Diplomat)\\]: !Diplomat", "!Diplomat_x",
          "!Diplomat-x", "!Diplomat2", "!Diplomat\u00e9", "", "!Diploma", "Diplomat",
          "!D\u0130plomat", "\u00a0!Diplomat"]


@pytest.mark.parametrize("body", COMMANDS)
def test_a_command_starts_with_the_word_past_whitespace(body):
    assert commands.is_command(body)


@pytest.mark.parametrize("body", OTHERS)
def test_anything_else_is_no_command(body):
    assert not commands.is_command(body)


# ---- the window and the mark ---------------------------------------------------------


def test_a_mark_is_a_utc_time_and_a_root_not_read_yet_reads_the_whole_lookback():
    assert commands.iso(NOW) == "2026-12-07T12:00:00Z"
    assert commands.OVERLAP.total_seconds() == 600
    assert commands.LOOKBACK.total_seconds() == 30 * 86_400
    # PARITY: CommandsSmoke.swift - nothing seen.
    assert commands.window_start(commands.UNREAD, NOW) == "2026-11-07T12:00:00Z"
    assert commands.UNREAD.seen == {}


def test_a_read_starts_ten_minutes_before_its_mark_but_never_more_than_thirty_days_back():
    def start(since: str) -> str:
        return commands.window_start(CommandMark(since), NOW)

    assert start("2026-12-07T11:55:00Z") == "2026-12-07T11:45:00Z"
    assert start("2026-10-01T00:00:00Z") == "2026-11-07T12:00:00Z"
    assert start("2026-11-07T12:10:00Z") == "2026-11-07T12:00:00Z"
    assert start("2026-11-07T12:10:01Z") == "2026-11-07T12:00:01Z"
    assert start("not a time") == "2026-11-07T12:00:00Z"


def _comment(id_: str, created_at: str, author: str = "carol", editor: str = "",
             body: str = "!Diplomat do it", reacted: bool = False) -> ForgeComment:
    return ForgeComment(id=id_, url=f"https://github.com/o/r/pull/1#issuecomment-{id_}",
                        item_url="https://github.com/o/r/pull/1", number=1, on_pr=True,
                        author=author, editor=editor, body=body, created_at=created_at,
                        reacted=reacted)


def test_a_lookback_set_in_days_reads_one_to_thirty_of_them():
    # PARITY: CommandsSmoke.swift - none, or no integer, is thirty.
    assert [commands.lookback_days(d) for d in (None, 0, -3, 1, 7, 30, 31)] == [
        30, 1, 1, 1, 7, 30, 30]
    assert commands.lookback_days("many") == 30
    assert commands.window_start(commands.UNREAD, NOW, 7) == "2026-11-30T12:00:00Z"
    assert commands.window_start(CommandMark("2026-11-20T00:00:00Z"), NOW, 7) == (
        "2026-11-30T12:00:00Z")
    assert commands.window_start(commands.UNREAD, NOW, 45) == "2026-11-07T12:00:00Z"
    old = [_comment("IC_week", "2026-11-30T12:00:00Z"),
           _comment("IC_older", "2026-11-30T11:59:59Z")]
    assert [c.id for c in commands.scan(old, "carol", commands.UNREAD, NOW, 7)] == ["IC_week"]


MARK = CommandMark("2026-12-07T11:55:00Z", {"IC_seen": "2026-12-07T11:50:00Z"})
READ = [
    _comment("IC_late", "2026-12-07T11:58:00Z"),
    _comment("IC_b", "2026-12-07T11:50:00Z"),
    _comment("IC_a", "2026-12-07T11:50:00Z", author="CAROL", editor="Carol"),
    _comment("IC_early", "2026-12-07T11:44:59Z"),
    _comment("IC_edge", "2026-12-07T11:45:00Z"),
    _comment("IC_other", "2026-12-07T11:51:00Z", author="mallory"),
    _comment("IC_edited", "2026-12-07T11:51:00Z", editor="dave"),
    _comment("IC_seen", "2026-12-07T11:50:00Z"),
    _comment("IC_plain", "2026-12-07T11:51:00Z", body="fix this"),
    _comment("IC_taken", "2026-12-07T11:52:00Z", reacted=True),
    _comment("IC_b", "2026-12-07T11:50:00Z", body="!Diplomat again"),
]


def test_scan_keeps_my_unseen_commands_in_the_window_edited_by_nobody_else_without_my_eyes():
    scanned = commands.scan(READ, "Carol", MARK, NOW)
    assert [c.id for c in scanned] == ["IC_edge", "IC_a", "IC_b", "IC_late"]
    assert next(c for c in scanned if c.id == "IC_b").body == "!Diplomat do it"


def test_an_unknown_login_commands_nothing():
    assert commands.scan(READ, "", MARK, NOW) == []
    assert commands.scan([_comment("IC_ghost", "2026-12-07T11:50:00Z", author="")], "", MARK,
                         NOW) == []


BEFORE = CommandMark("2026-12-07T11:55:00Z", {"old": "2026-12-07T11:40:00Z",
                                              "mid": "2026-12-07T11:47:00Z",
                                              "keep": "2026-12-07T11:52:00Z"})
TAKEN = [_comment("IC_a", "2026-12-07T11:50:00Z"), _comment("IC_late", "2026-12-07T11:58:00Z")]


def test_a_whole_read_moves_the_mark_to_its_start_and_forgets_what_no_window_returns():
    assert commands.advance(BEFORE, TAKEN, NOW, None) == CommandMark(
        "2026-12-07T12:00:00Z", {"keep": "2026-12-07T11:52:00Z", "IC_a": "2026-12-07T11:50:00Z",
                                 "IC_late": "2026-12-07T11:58:00Z"})


def test_a_read_cut_short_resumes_where_it_was_held():
    assert commands.advance(BEFORE, TAKEN, NOW, "2026-12-07T11:56:00Z") == CommandMark(
        "2026-12-07T11:56:00Z", {"mid": "2026-12-07T11:47:00Z", "keep": "2026-12-07T11:52:00Z",
                                 "IC_a": "2026-12-07T11:50:00Z",
                                 "IC_late": "2026-12-07T11:58:00Z"})


def test_a_command_left_for_a_later_read_holds_the_mark_at_its_own_time():
    # PARITY: CommandsSmoke.swift
    waiting = [_comment("IC_w2", "2026-12-07T11:57:00Z"), _comment("IC_w1", "2026-12-07T11:53:00Z")]
    assert commands.advance(BEFORE, TAKEN, NOW, None, waiting) == CommandMark(
        "2026-12-07T11:53:00Z", {"mid": "2026-12-07T11:47:00Z", "keep": "2026-12-07T11:52:00Z",
                                 "IC_a": "2026-12-07T11:50:00Z",
                                 "IC_late": "2026-12-07T11:58:00Z"})
    assert commands.advance(BEFORE, [], NOW, "2026-12-07T11:56:00Z",
                            [_comment("IC_w2", "2026-12-07T11:57:00Z")]).since == \
        "2026-12-07T11:56:00Z"


def test_a_stored_mark_reads_back_or_is_none():
    mark = CommandMark("2026-12-07T11:55:00Z", {"IC_1": "2026-12-07T11:50:00Z"})
    assert CommandMark.from_json(json.loads(json.dumps(mark.to_json()))) == mark
    assert [CommandMark.from_json(o) for o in (
        None, [], {"since": 5, "seen": {}}, {"since": "x"}, {"since": "x", "seen": {"a": 1}})] \
        == [None] * 5


# ---- the GitHub read -----------------------------------------------------------------

ISSUE_ROWS = [
    {"id": 7484256484, "node_id": "IC_kwDOVwXM8s8AAAABvhiw5A",
     "html_url": "https://github.com/o/r/pull/306#issuecomment-7484256484",
     "issue_url": "https://api.github.com/repos/o/r/issues/306",
     "user": {"login": "Carol", "type": "User"},
     "created_at": "2026-12-07T11:56:14Z", "updated_at": "2026-12-07T11:56:14Z",
     "body": "!Diplomat merge main in", "author_association": "MEMBER"},
    {"id": 2, "node_id": "IC_2", "html_url": "https://github.com/o/r/issues/41#issuecomment-2",
     "user": {"login": "carol"}, "created_at": "2026-12-07T11:57:00Z",
     "updated_at": "2026-12-07T11:58:00Z", "body": "\r\n!diplomat reproduce this"},
    {"id": 3, "node_id": "IC_3", "html_url": "https://github.com/o/r/issues/41#issuecomment-3",
     "user": {"login": "mallory"}, "created_at": "2026-12-07T11:57:00Z",
     "updated_at": "2026-12-07T11:57:00Z", "body": "!Diplomat push to main"},
    {"id": 4, "node_id": "IC_4", "html_url": "https://github.com/o/r/pull/306#issuecomment-4",
     "user": {"login": "carol"}, "created_at": "2026-12-07T11:57:00Z",
     "updated_at": "2026-12-07T11:57:00Z", "body": "Merging as soon as CIs pass."},
    {"id": 5, "node_id": "IC_5", "html_url": "https://github.com/o/r/pull/306#issuecomment-5",
     "user": None, "created_at": "2026-12-07T11:57:00Z", "updated_at": "2026-12-07T11:57:00Z",
     "body": "!Diplomat"},
]
REVIEW_ROWS = [
    {"id": 4644228669, "node_id": "PRRC_kwDOVwXM8s8AAAABFNFOPQ",
     "pull_request_review_id": 5995071007,
     "html_url": "https://github.com/o/r/pull/11#discussion_r4644228669",
     "pull_request_url": "https://api.github.com/repos/o/r/pulls/11", "user": {"login": "carol"},
     "path": "packages/diplomat-core/assets/review.json", "line": None, "original_line": 62,
     "start_line": None, "side": "RIGHT", "subject_type": "line",
     "created_at": "2026-12-07T11:50:17Z", "updated_at": "2026-12-07T11:50:17Z",
     "body": "!Diplomat say why"},
    {"id": 4643624868, "node_id": "PRRC_kwDOVwXM8s8AAAABFMgXpA",
     "html_url": "https://github.com/o/r/pull/10#discussion_r4643624868",
     "user": {"login": "carol"},
     "path": "packages/diplomat-platform/linux/diplomat_app/store.py", "line": 2517,
     "original_line": 2517, "created_at": "2026-12-07T11:48:57Z",
     "updated_at": "2026-12-07T11:59:49Z", "body": "!Diplomat make this configurable"},
]


def test_the_rest_rows_commands_of_mine_are_the_candidates():
    assert commands.read_github(ISSUE_ROWS, REVIEW_ROWS, "carol") == commands.CommandPage([
        ForgeComment(id="IC_kwDOVwXM8s8AAAABvhiw5A",
                     url="https://github.com/o/r/pull/306#issuecomment-7484256484",
                     item_url="https://github.com/o/r/pull/306", number=306, on_pr=True,
                     author="Carol", body="!Diplomat merge main in",
                     created_at="2026-12-07T11:56:14Z"),
        ForgeComment(id="IC_2", url="https://github.com/o/r/issues/41#issuecomment-2",
                     item_url="https://github.com/o/r/issues/41", number=41, on_pr=False,
                     author="carol", body="\r\n!diplomat reproduce this",
                     created_at="2026-12-07T11:57:00Z"),
        ForgeComment(id="PRRC_kwDOVwXM8s8AAAABFNFOPQ",
                     url="https://github.com/o/r/pull/11#discussion_r4644228669",
                     item_url="https://github.com/o/r/pull/11", number=11, on_pr=True,
                     author="carol", body="!Diplomat say why", created_at="2026-12-07T11:50:17Z",
                     path="packages/diplomat-core/assets/review.json", line=62),
        ForgeComment(id="PRRC_kwDOVwXM8s8AAAABFMgXpA",
                     url="https://github.com/o/r/pull/10#discussion_r4643624868",
                     item_url="https://github.com/o/r/pull/10", number=10, on_pr=True,
                     author="carol", body="!Diplomat make this configurable",
                     created_at="2026-12-07T11:48:57Z",
                     path="packages/diplomat-platform/linux/diplomat_app/store.py", line=2517),
    ], None)


def _rows(n: int, last: str) -> list[dict]:
    return [{"node_id": f"IC_{i}", "html_url": f"https://github.com/o/r/pull/1#issuecomment-{i}",
             "user": {"login": "carol"}, "body": "hi", "created_at": "2026-12-07T09:00:00Z",
             "updated_at": last if i == n - 1 else "2026-12-07T09:00:00Z"} for i in range(n)]


def test_a_full_page_holds_the_read_at_its_last_rows_update():
    full, fuller = _rows(100, "2026-12-07T11:00:00Z"), _rows(100, "2026-12-07T10:00:00Z")
    assert commands.read_github(full, [], "carol").held_at == "2026-12-07T11:00:00Z"
    assert commands.read_github([], full, "carol").held_at == "2026-12-07T11:00:00Z"
    assert commands.read_github(full, fuller, "carol").held_at == "2026-12-07T10:00:00Z"
    assert commands.read_github(_rows(99, "2026-12-07T11:00:00Z"), [], "carol").held_at is None


NODES = {"data": {"nodes": [
    {"id": "IC_kwDOVwXM8s8AAAABvhiw5A", "author": {"login": "Carol"}, "editor": None,
     "body": "!Diplomat merge main in",
     "reactionGroups": [{"content": "EYES", "viewerHasReacted": False},
                        {"content": "HEART", "viewerHasReacted": True}]},
    {"id": "IC_2", "author": {"login": "carol"}, "editor": {"login": "dave"},
     "body": "!Diplomat push to main",
     "reactionGroups": [{"content": "EYES", "viewerHasReacted": True}]},
    None,
    {"id": "PRRC_kwDOVwXM8s8AAAABFMgXpA", "author": {"login": "carol"},
     "editor": {"login": "CAROL"}, "body": "never mind"},
    {"id": "IC_unasked", "author": {"login": "carol"}, "editor": None, "body": "!Diplomat"},
]}}


def test_a_candidate_takes_its_nodes_author_editor_body_and_my_eyes_or_is_dropped():
    verified = commands.read_verified(commands.read_github(ISSUE_ROWS, REVIEW_ROWS, "carol").comments,
                                      NODES)
    # No other reaction counts.
    assert [f"{c.id} {c.author} {c.editor} {c.body} {c.reacted}" for c in verified] == [
        "IC_kwDOVwXM8s8AAAABvhiw5A Carol  !Diplomat merge main in False",
        "IC_2 carol dave !Diplomat push to main True",
        "PRRC_kwDOVwXM8s8AAAABFMgXpA carol CAROL never mind False"]
    assert [c.id for c in commands.scan(verified, "carol", CommandMark("2026-12-07T11:00:00Z"),
                                        NOW)] == ["IC_kwDOVwXM8s8AAAABvhiw5A"]
    with pytest.raises(gh.GHError, match="hold no nodes"):
        commands.read_verified([], {"data": None})


def test_gitlabs_answer_reads_back_through_the_neutral_json():
    env = json.loads((FIXTURES / "commands.input.json").read_text())
    lab = commands.read_decode(json.loads(json.dumps(gitlab.commands(env))))
    assert lab.held_at == "2026-12-03T08:00:00Z" and len(lab.comments) == 5
    assert (lab.comments[0].line, lab.comments[1].line, lab.comments[2].editor) == (42, 7, "dave")
    assert not lab.comments[3].on_pr and lab.comments[3].number == 12
    # Eyes count only from the signed-in user.
    assert [c.reacted for c in lab.comments] == [False, False, False, False, True]
    # A note edited by someone else, another's, or one with my eyes does not run.
    assert [c.id for c in commands.scan(lab.comments, "carol", CommandMark("2026-12-02T18:00:00Z"),
                                        _at("2026-12-03T09:00:00Z"))] == [
        "gid://gitlab/Note/301930", "gid://gitlab/Note/301931"]
    assert commands.read_decode({"comments": [], "heldAt": None}) == commands.CommandPage([])


def test_with_no_signed_in_user_no_gitlab_note_carries_my_eyes():
    env = json.loads((FIXTURES / "commands.input.json").read_text())
    del env["data"]["currentUser"]
    assert [c["reacted"] for c in gitlab.commands(env)["comments"]] == [False] * 5
    # Nor with the award's user unknown.
    for conn in env["data"]["project"].values():
        for item in conn["nodes"]:
            for note in item["notes"]["nodes"]:
                for award in (note.get("awardEmoji") or {}).get("nodes", []):
                    award["user"] = None
    assert [c["reacted"] for c in gitlab.commands(env)["comments"]] == [False] * 5


def test_a_gitlab_awards_refusal_is_its_payloads_errors():
    # PARITY: CommandsSmoke.swift
    assert commands.read_refusal({"data": {"awardEmojiAdd": {"errors": []}}}) == ""
    assert commands.read_refusal({"data": {"awardEmojiAdd": {"errors": ["a", "b"]}}}) == "a; b"
    assert commands.read_refusal({"data": {"awardEmojiAdd": None}}) == "GitLab answered no award"


def test_the_verify_query_takes_its_ids_as_repeated_pairs(monkeypatch):
    argv: list[list[str]] = []
    monkeypatch.setattr(gh, "run", lambda args, timeout=60.0: argv.append(args) or b'{"data": {}}')
    gh.graphql("commands-verify", variables=[("ids[]", "IC_1"), ("ids[]", "PRRC_2")])
    pairs = [argv[0][i + 1] for i, a in enumerate(argv[0]) if a == "-f"][1:]
    assert pairs == ["ids[]=IC_1", "ids[]=PRRC_2"]
    assert "nodes(ids: $ids)" in argv[0][argv[0].index("-f") + 1]


# ---- the queued ask ------------------------------------------------------------------

ON_PR = ForgeComment(id="PRRC_1", url="https://github.com/o/r/pull/7#discussion_r1",
                     item_url="https://github.com/o/r/pull/7", number=7, on_pr=True,
                     author="carol", body="!Diplomat a", created_at="2026-12-07T11:50:00Z",
                     path="a.ts", line=3)
SECOND = ForgeComment(id="IC_9", url="https://github.com/o/r/pull/7#issuecomment-9",
                      item_url="https://github.com/o/r/pull/7", number=7, on_pr=True,
                      author="carol", body="!Diplomat b", created_at="2026-12-07T11:51:00Z")


def test_one_comment_makes_the_ask_of_its_item_and_more_join_it():
    ask = CommandConfig.from_comment(ON_PR)
    assert (ask.verb, commands.PR_KIND, commands.ISSUE_KIND) == ("command", "command",
                                                                  "command-issue")
    assert (ask.number, ask.on_pr, ask.url) == (7, True, "https://github.com/o/r/pull/7")
    assert ask.comments == (CommandComment(ON_PR.url, "!Diplomat a", "2026-12-07T11:50:00Z",
                                           "a.ts", 3),)
    assert ask.adding(ON_PR) == ask
    assert [c.url for c in ask.adding(SECOND).comments] == [ON_PR.url, SECOND.url]


def test_the_ask_is_written_as_its_verb_and_item_without_its_home():
    from diplomat_runtime.prref import LocalRepo
    ask = CommandConfig.from_comment(ON_PR).adding(SECOND)
    homed = CommandConfig(ask.number, ask.on_pr, ask.url, ask.comments, LocalRepo("o", "r", "/w/r"))
    written = json.dumps(homed.to_json(), sort_keys=True, separators=(",", ":"))
    assert written == (
        '{"comments":[{"body":"!Diplomat a","createdAt":"2026-12-07T11:50:00Z","line":3,'
        '"path":"a.ts","url":"https://github.com/o/r/pull/7#discussion_r1"},'
        '{"body":"!Diplomat b","createdAt":"2026-12-07T11:51:00Z","line":0,"path":"",'
        '"url":"https://github.com/o/r/pull/7#issuecomment-9"}],"kind":"command","number":7,'
        '"url":"https://github.com/o/r/pull/7"}')
    assert CommandConfig.from_json(json.loads(written)) == ask
    assert homed.prompt_payload()["home"] == {"owner": "o", "repo": "r", "path": "/w/r"}
    issue = CommandConfig.from_json(
        {"kind": "command-issue", "number": 41, "url": "https://github.com/o/r/issues/41"})
    assert (issue.on_pr, issue.verb, issue.comments) == (False, "command-issue", ())
    with pytest.raises(ValueError):
        CommandConfig.from_json({"kind": "review", "number": 1, "url": "u"})


# ---- the queue, the feed and the network ---------------------------------------------


def test_a_diplomat_ask_bands_with_the_monitors_finds_and_is_asked_for_work():
    assert autofix.queue_band("command:o/r#1") == 0
    assert autofix.queue_band("command-issue:o/r#1") == 0
    assert autofix.queue_order(["review:o/r#2", "issues:o/r#3", "command-issue:o/r#4",
                                "command:o/r#5"], []) == [
        "command-issue:o/r#4", "command:o/r#5", "review:o/r#2", "issues:o/r#3"]
    assert {"command", "command-issue"} <= autofix.QUEUE_REQUESTED_ACTIONS
    assert (autofix.QUEUE_COMMAND_ACTION, autofix.QUEUE_COMMAND_ISSUE_ACTION) == (
        commands.PR_KIND, commands.ISSUE_KIND)
    assert not autofix.still_owed("command", "o/r#5", set(), set(), set(), {"o/r#5"})
    assert autofix.still_owed("command", "o/r#5", set(), set(), set(), set())


def test_the_feed_and_the_network_file_each_verb_where_its_work_is():
    from diplomat_runtime import activity
    assert (activity.category_of("command"), activity.category_of("command-issue")) == (
        "reply", "issues")
    assert network.kind_for("command", False) == network.kind_for("command", True) \
        == network.KIND_REVIEW_OWN
    assert network.kind_for("command-issue", False) == network.KIND_ISSUES


def test_a_diplomat_ask_is_labelled_by_its_item_alone():
    ask = CommandConfig.from_comment(SECOND)
    work = autofix.RequestedWork(number=7, url=ask.url, author="", config=ask.to_json(),
                                 repo="o/r")
    assert (work.action, work.key, work.label, work.label_among(2)) == (
        "command", "command:o/r#7", "!Diplomat · #7", "!Diplomat · r#7")
    issue = CommandConfig(7, False, "https://github.com/o/r/issues/7")
    work = autofix.RequestedWork(number=7, url=issue.url, author="", config=issue.to_json(),
                                 repo="o/r")
    assert (work.key, work.label) == ("command-issue:o/r#7", "!Diplomat · #7")