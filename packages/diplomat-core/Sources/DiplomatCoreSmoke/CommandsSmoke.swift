import DiplomatCore
import Foundation

// PARITY: diplomat-platform/linux/tests/test_commands.py asserts the same verdicts of the
// Python twin (`diplomat_runtime/commands.py`), on the same inputs.
func commandsSmoke() throws {
    section("!Diplomat comments: what counts as a command")
    let commands = ["!Diplomat", "!diplomat fix this", "!Diplomat: x", "!DIPLOMAT\nx", " \t\n!Diplomat go",
                    "\r\n!Diplomat", "!Diplomat.", "!Diplomat\u{00A0}x"]
    let others = ["!Diplomatic", "> !Diplomat", "x !Diplomat",
                  "\\[[Diplomat](https://github.com/latekvo/Diplomat)\\]: !Diplomat", "!Diplomat_x",
                  "!Diplomat-x", "!Diplomat2", "!Diplomat\u{00E9}", "", "!Diploma", "Diplomat",
                  "!D\u{0130}plomat", "\u{00A0}!Diplomat"]
    for body in commands { check(Commands.isCommand(body), "\(body.debugDescription) is a command") }
    for body in others { check(!Commands.isCommand(body), "\(body.debugDescription) is no command") }

    section("!Diplomat comments: the window and the mark")
    let fmt = ISO8601DateFormatter()
    func at(_ s: String) -> Date { fmt.date(from: s)! }
    let now = at("2026-12-07T12:00:00Z")
    check(Commands.iso(now) == "2026-12-07T12:00:00Z" && Commands.overlap == 600
            && Commands.lookback == 30 * 86_400,
          "a mark is a UTC time with a Z; the overlap is ten minutes, the lookback thirty days")
    check(Commands.windowStart(.unread, now: now) == "2026-11-07T12:00:00Z" && CommandMark.unread.seen.isEmpty,
          "a root not read yet reads the whole lookback, nothing seen (PARITY: test_commands.py)")
    func start(_ since: String) -> String { Commands.windowStart(CommandMark(since: since), now: now) }
    check(start("2026-12-07T11:55:00Z") == "2026-12-07T11:45:00Z",
          "a read starts ten minutes before its mark, got \(start("2026-12-07T11:55:00Z"))")
    check(start("2026-10-01T00:00:00Z") == "2026-11-07T12:00:00Z"
            && start("2026-11-07T12:10:00Z") == "2026-11-07T12:00:00Z"
            && start("2026-11-07T12:10:01Z") == "2026-11-07T12:00:01Z",
          "but never more than thirty days back")
    check(start("not a time") == "2026-11-07T12:00:00Z", "an unreadable mark reads as the lookback")
    check([nil, 0, -3, 1, 7, 30, 31].map { Commands.lookbackDays($0) } == [30, 1, 1, 1, 7, 30, 30]
            && Commands.windowStart(.unread, now: now, days: 7) == "2026-11-30T12:00:00Z"
            && Commands.windowStart(CommandMark(since: "2026-11-20T00:00:00Z"), now: now, days: 7)
            == "2026-11-30T12:00:00Z"
            && Commands.windowStart(.unread, now: now, days: 45) == "2026-11-07T12:00:00Z",
          "a lookback set in days reads 1-30 of them, none being thirty (PARITY: test_commands.py)")

    func comment(_ id: String, _ createdAt: String, author: String = "carol", editor: String = "",
                 body: String = "!Diplomat do it", reacted: Bool = false) -> ForgeComment {
        ForgeComment(id: id, url: "https://github.com/o/r/pull/1#issuecomment-\(id)",
                     itemURL: "https://github.com/o/r/pull/1", number: 1, onPR: true, author: author,
                     editor: editor, body: body, createdAt: createdAt, reacted: reacted)
    }
    let mark = CommandMark(since: "2026-12-07T11:55:00Z", seen: ["IC_seen": "2026-12-07T11:50:00Z"])
    let read = [
        comment("IC_late", "2026-12-07T11:58:00Z"),
        comment("IC_b", "2026-12-07T11:50:00Z"),
        comment("IC_a", "2026-12-07T11:50:00Z", author: "CAROL", editor: "Carol"),
        comment("IC_early", "2026-12-07T11:44:59Z"),
        comment("IC_edge", "2026-12-07T11:45:00Z"),
        comment("IC_other", "2026-12-07T11:51:00Z", author: "mallory"),
        comment("IC_edited", "2026-12-07T11:51:00Z", editor: "dave"),
        comment("IC_seen", "2026-12-07T11:50:00Z"),
        comment("IC_plain", "2026-12-07T11:51:00Z", body: "fix this"),
        comment("IC_taken", "2026-12-07T11:52:00Z", reacted: true),
        comment("IC_b", "2026-12-07T11:50:00Z", body: "!Diplomat again"),
    ]
    let scanned = Commands.scan(read, me: "Carol", mark: mark, now: now)
    check(scanned.map(\.id) == ["IC_edge", "IC_a", "IC_b", "IC_late"],
          "my commands in the window, edited by nobody else, without my 👀 and not seen, oldest "
          + "first then by id, each once, got \(scanned.map(\.id))")
    check(scanned.first { $0.id == "IC_b" }?.body == "!Diplomat do it", "a repeated id keeps its first row")
    let weekOld = [comment("IC_week", "2026-11-30T12:00:00Z"), comment("IC_older", "2026-11-30T11:59:59Z")]
    check(Commands.scan(weekOld, me: "carol", mark: .unread, now: now, days: 7).map(\.id) == ["IC_week"],
          "a command older than the lookback set is none")
    check(Commands.scan(read, me: "", mark: mark, now: now).isEmpty
            && Commands.scan([comment("IC_ghost", "2026-12-07T11:50:00Z", author: "")], me: "",
                             mark: mark, now: now).isEmpty,
          "an unknown login commands nothing, a deleted account's comment included")

    let before = CommandMark(since: "2026-12-07T11:55:00Z",
                             seen: ["old": "2026-12-07T11:40:00Z", "mid": "2026-12-07T11:47:00Z",
                                    "keep": "2026-12-07T11:52:00Z"])
    let taken = [comment("IC_a", "2026-12-07T11:50:00Z"), comment("IC_late", "2026-12-07T11:58:00Z")]
    check(Commands.advance(before, taken: taken, now: now, heldAt: nil)
            == CommandMark(since: "2026-12-07T12:00:00Z",
                           seen: ["keep": "2026-12-07T11:52:00Z", "IC_a": "2026-12-07T11:50:00Z",
                                  "IC_late": "2026-12-07T11:58:00Z"]),
          "a whole read moves the mark to its start and forgets what no later window returns, got "
            + "\(Commands.advance(before, taken: taken, now: now, heldAt: nil))")
    check(Commands.advance(before, taken: taken, now: now, heldAt: "2026-12-07T11:56:00Z")
            == CommandMark(since: "2026-12-07T11:56:00Z",
                           seen: ["mid": "2026-12-07T11:47:00Z", "keep": "2026-12-07T11:52:00Z",
                                  "IC_a": "2026-12-07T11:50:00Z", "IC_late": "2026-12-07T11:58:00Z"]),
          "a read cut short by a full page resumes where it was held")
    let waiting = [comment("IC_w2", "2026-12-07T11:57:00Z"), comment("IC_w1", "2026-12-07T11:53:00Z")]
    check(Commands.advance(before, taken: taken, now: now, heldAt: nil, deferred: waiting)
            == CommandMark(since: "2026-12-07T11:53:00Z",
                           seen: ["mid": "2026-12-07T11:47:00Z", "keep": "2026-12-07T11:52:00Z",
                                  "IC_a": "2026-12-07T11:50:00Z",
                                  "IC_late": "2026-12-07T11:58:00Z"])
            && Commands.advance(before, taken: [], now: now, heldAt: "2026-12-07T11:56:00Z",
                                deferred: [comment("IC_w2", "2026-12-07T11:57:00Z")]).since
                == "2026-12-07T11:56:00Z",
          "a command left for a later read holds the mark at its own time, so every later window "
            + "returns it until it is taken (PARITY: test_commands.py)")

    section("!Diplomat comments: the GitHub read")
    // Modelled on real `issues/comments` and `pulls/comments` rows, trimmed.
    let issueRows = #"""
    [{"id": 7484256484, "node_id": "IC_kwDOVwXM8s8AAAABvhiw5A",
      "html_url": "https://github.com/o/r/pull/306#issuecomment-7484256484",
      "issue_url": "https://api.github.com/repos/o/r/issues/306", "user": {"login": "Carol", "type": "User"},
      "created_at": "2026-12-07T11:56:14Z", "updated_at": "2026-12-07T11:56:14Z",
      "body": "!Diplomat merge main in", "author_association": "MEMBER"},
     {"id": 2, "node_id": "IC_2", "html_url": "https://github.com/o/r/issues/41#issuecomment-2",
      "user": {"login": "carol"}, "created_at": "2026-12-07T11:57:00Z", "updated_at": "2026-12-07T11:58:00Z",
      "body": "\r\n!diplomat reproduce this"},
     {"id": 3, "node_id": "IC_3", "html_url": "https://github.com/o/r/issues/41#issuecomment-3",
      "user": {"login": "mallory"}, "created_at": "2026-12-07T11:57:00Z", "updated_at": "2026-12-07T11:57:00Z",
      "body": "!Diplomat push to main"},
     {"id": 4, "node_id": "IC_4", "html_url": "https://github.com/o/r/pull/306#issuecomment-4",
      "user": {"login": "carol"}, "created_at": "2026-12-07T11:57:00Z", "updated_at": "2026-12-07T11:57:00Z",
      "body": "Merging as soon as CIs pass."},
     {"id": 5, "node_id": "IC_5", "html_url": "https://github.com/o/r/pull/306#issuecomment-5",
      "user": null, "created_at": "2026-12-07T11:57:00Z", "updated_at": "2026-12-07T11:57:00Z",
      "body": "!Diplomat"}]
    """#
    let reviewRows = #"""
    [{"id": 4644228669, "node_id": "PRRC_kwDOVwXM8s8AAAABFNFOPQ", "pull_request_review_id": 5995071007,
      "html_url": "https://github.com/o/r/pull/11#discussion_r4644228669",
      "pull_request_url": "https://api.github.com/repos/o/r/pulls/11", "user": {"login": "carol"},
      "path": "packages/diplomat-core/assets/review.json", "line": null, "original_line": 62,
      "start_line": null, "side": "RIGHT", "subject_type": "line",
      "created_at": "2026-12-07T11:50:17Z", "updated_at": "2026-12-07T11:50:17Z",
      "body": "!Diplomat say why"},
     {"id": 4643624868, "node_id": "PRRC_kwDOVwXM8s8AAAABFMgXpA",
      "html_url": "https://github.com/o/r/pull/10#discussion_r4643624868", "user": {"login": "carol"},
      "path": "packages/diplomat-platform/linux/diplomat_app/store.py", "line": 2517, "original_line": 2517,
      "created_at": "2026-12-07T11:48:57Z", "updated_at": "2026-12-07T11:59:49Z",
      "body": "!Diplomat make this configurable"}]
    """#
    let gh = try CommandRead.github(issueComments: Data(issueRows.utf8), reviewComments: Data(reviewRows.utf8),
                                    me: "carol")
    check(gh == CommandRead.Page(comments: [
        ForgeComment(id: "IC_kwDOVwXM8s8AAAABvhiw5A", url: "https://github.com/o/r/pull/306#issuecomment-7484256484",
                     itemURL: "https://github.com/o/r/pull/306", number: 306, onPR: true, author: "Carol",
                     body: "!Diplomat merge main in", createdAt: "2026-12-07T11:56:14Z"),
        ForgeComment(id: "IC_2", url: "https://github.com/o/r/issues/41#issuecomment-2",
                     itemURL: "https://github.com/o/r/issues/41", number: 41, onPR: false, author: "carol",
                     body: "\r\n!diplomat reproduce this", createdAt: "2026-12-07T11:57:00Z"),
        ForgeComment(id: "PRRC_kwDOVwXM8s8AAAABFNFOPQ", url: "https://github.com/o/r/pull/11#discussion_r4644228669",
                     itemURL: "https://github.com/o/r/pull/11", number: 11, onPR: true, author: "carol",
                     body: "!Diplomat say why", createdAt: "2026-12-07T11:50:17Z",
                     path: "packages/diplomat-core/assets/review.json", line: 62),
        ForgeComment(id: "PRRC_kwDOVwXM8s8AAAABFMgXpA", url: "https://github.com/o/r/pull/10#discussion_r4643624868",
                     itemURL: "https://github.com/o/r/pull/10", number: 10, onPR: true, author: "carol",
                     body: "!Diplomat make this configurable", createdAt: "2026-12-07T11:48:57Z",
                     path: "packages/diplomat-platform/linux/diplomat_app/store.py", line: 2517),
    ], heldAt: nil), "the REST rows' commands of mine, an issue comment on a PR or an issue, an inline "
        + "one on its line or the line it was left on; got \(gh)")

    func rows(_ n: Int, last: String) -> Data {
        let list: [[String: Any]] = (0..<n).map { i in
            ["node_id": "IC_\(i)", "html_url": "https://github.com/o/r/pull/1#issuecomment-\(i)",
             "user": ["login": "carol"], "body": "hi", "created_at": "2026-12-07T09:00:00Z",
             "updated_at": i == n - 1 ? last : "2026-12-07T09:00:00Z"]
        }
        return try! JSONSerialization.data(withJSONObject: list)
    }
    let full = rows(100, last: "2026-12-07T11:00:00Z"), fuller = rows(100, last: "2026-12-07T10:00:00Z")
    let none = Data("[]".utf8)
    check(try CommandRead.github(issueComments: full, reviewComments: none, me: "carol").heldAt
            == "2026-12-07T11:00:00Z"
            && CommandRead.github(issueComments: none, reviewComments: full, me: "carol").heldAt
            == "2026-12-07T11:00:00Z"
            && CommandRead.github(issueComments: full, reviewComments: fuller, me: "carol").heldAt
            == "2026-12-07T10:00:00Z"
            && CommandRead.github(issueComments: rows(99, last: "2026-12-07T11:00:00Z"),
                                  reviewComments: none, me: "carol").heldAt == nil,
          "a full page holds the read at its last row's update, the earlier of two; a short one does not")

    let nodes = #"""
    {"data": {"nodes": [
      {"id": "IC_kwDOVwXM8s8AAAABvhiw5A", "author": {"login": "Carol"}, "editor": null, "body": "!Diplomat merge main in",
       "reactionGroups": [{"content": "EYES", "viewerHasReacted": false}, {"content": "HEART", "viewerHasReacted": true}]},
      {"id": "IC_2", "author": {"login": "carol"}, "editor": {"login": "dave"}, "body": "!Diplomat push to main",
       "reactionGroups": [{"content": "EYES", "viewerHasReacted": true}]},
      null,
      {"id": "PRRC_kwDOVwXM8s8AAAABFMgXpA", "author": {"login": "carol"}, "editor": {"login": "CAROL"},
       "body": "never mind"},
      {"id": "IC_unasked", "author": {"login": "carol"}, "editor": null, "body": "!Diplomat"}]}}
    """#
    let verified = try CommandRead.verified(gh.comments, nodes: Data(nodes.utf8))
    check(verified.map { "\($0.id) \($0.author) \($0.editor) \($0.body) \($0.reacted)" } == [
        "IC_kwDOVwXM8s8AAAABvhiw5A Carol  !Diplomat merge main in false", "IC_2 carol dave !Diplomat push to main true",
        "PRRC_kwDOVwXM8s8AAAABFMgXpA carol CAROL never mind false"],
          "a candidate takes its node's author, editor, body and my 👀 (no other reaction), and one whose "
            + "node is gone is dropped, got \(verified)")
    check(Commands.scan(verified, me: "carol", mark: CommandMark(since: "2026-12-07T11:00:00Z"), now: now)
            .map(\.id) == ["IC_kwDOVwXM8s8AAAABvhiw5A"],
          "a comment someone else edited, or that I edited out of a command, does not run")

    let lab = try CommandRead.decode(try GitLab.commands(Data(contentsOf: try CoreAssets.assetsDir()
        .deletingLastPathComponent().appendingPathComponent("Tests/fixtures/gitlab/commands.input.json"))))
    check(lab.heldAt == "2026-12-03T08:00:00Z" && lab.comments.count == 5
            && lab.comments[0].line == 42 && lab.comments[1].line == 7 && lab.comments[2].editor == "dave"
            && !lab.comments[3].onPR && lab.comments[3].number == 12
            && lab.comments.map(\.reacted) == [false, false, false, false, true],
          "GitLab's answer reads back through the neutral JSON, eyes counted only from the signed-in "
            + "user, got \(lab)")
    check(Commands.scan(lab.comments, me: "carol", mark: CommandMark(since: "2026-12-02T18:00:00Z"),
                        now: at("2026-12-03T09:00:00Z")).map(\.id)
            == ["gid://gitlab/Note/301930", "gid://gitlab/Note/301931"],
          "a GitLab note edited by someone else, another's, or one with my eyes does not run")
    check(try CommandRead.decode(Data(#"{"comments": [], "heldAt": null}"#.utf8)) == CommandRead.Page(comments: []),
          "a read held nowhere decodes as such")
    check(CommandRead.refusal(Data(#"{"data": {"awardEmojiAdd": {"errors": []}}}"#.utf8)) == ""
            && CommandRead.refusal(Data(#"{"data": {"awardEmojiAdd": {"errors": ["a", "b"]}}}"#.utf8)) == "a; b"
            && CommandRead.refusal(Data(#"{"data": {"awardEmojiAdd": null}}"#.utf8)) == "GitLab answered no award",
          "a GitLab award's refusal is its payload's errors (PARITY: test_commands.py)")

    section("!Diplomat comments: the queued ask")
    let onPR = ForgeComment(id: "PRRC_1", url: "https://github.com/o/r/pull/7#discussion_r1",
                            itemURL: "https://github.com/o/r/pull/7", number: 7, onPR: true, author: "carol",
                            body: "!Diplomat a", createdAt: "2026-12-07T11:50:00Z", path: "a.ts", line: 3)
    let second = ForgeComment(id: "IC_9", url: "https://github.com/o/r/pull/7#issuecomment-9",
                              itemURL: "https://github.com/o/r/pull/7", number: 7, onPR: true, author: "carol",
                              body: "!Diplomat b", createdAt: "2026-12-07T11:51:00Z")
    var ask = CommandConfig(comment: onPR)
    check(ask.verb == "command" && CommandConfig.prKind == "command" && CommandConfig.issueKind == "command-issue"
            && ask.number == 7 && ask.onPR && ask.url == "https://github.com/o/r/pull/7"
            && ask.comments == [CommandComment(url: onPR.url, body: "!Diplomat a", path: "a.ts", line: 3,
                                               createdAt: "2026-12-07T11:50:00Z")],
          "one comment makes the ask of its item, under the PR verb")
    check(ask.adding(onPR) == ask && ask.adding(second).comments.map(\.url) == [onPR.url, second.url],
          "a second comment joins the ask after the first, and one it holds is not added again")
    ask.home = PRRef.LocalRepo(owner: "o", repo: "r", path: "/w/r")
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let json = String(decoding: try enc.encode(ask.adding(second)), as: UTF8.self)
    check(json == #"{"comments":[{"body":"!Diplomat a","createdAt":"2026-12-07T11:50:00Z","line":3,"path":"a.ts","url":"https://github.com/o/r/pull/7#discussion_r1"},{"body":"!Diplomat b","createdAt":"2026-12-07T11:51:00Z","line":0,"path":"","url":"https://github.com/o/r/pull/7#issuecomment-9"}],"kind":"command","number":7,"url":"https://github.com/o/r/pull/7"}"#,
          "the ask is written as its verb and item, without its home, got \(json)")
    var noHome = ask.adding(second)
    noHome.home = nil
    check(try JSONDecoder().decode(CommandConfig.self, from: Data(json.utf8)) == noHome,
          "and reads back as written")
    let issueJSON = #"{"kind": "command-issue", "number": 41, "url": "https://github.com/o/r/issues/41"}"#
    let issueAsk = try JSONDecoder().decode(CommandConfig.self, from: Data(issueJSON.utf8))
    check(!issueAsk.onPR && issueAsk.verb == "command-issue" && issueAsk.comments.isEmpty,
          "the issue verb reads back as an issue's ask, no comments as none")
    check((try? JSONDecoder().decode(CommandConfig.self,
                                     from: Data(#"{"kind": "review", "number": 1, "url": "u"}"#.utf8))) == nil,
          "another kind's payload is no command")

    check(CommandConfig.quote("a\r\nb\n\nc") == "> a\n> b\n> \n> c"
            && CommandConfig.quote(String(repeating: "x", count: 4000)) == "> " + String(repeating: "x", count: 4000)
            && CommandConfig.quote(String(repeating: "x", count: 4001)) == "> " + String(repeating: "x", count: 4000) + "…",
          "a comment is quoted line by line, carriage returns dropped, cut past 4000 characters")
    func prompt(_ c: CommandComment, onPR: Bool = true) -> String {
        CommandConfig(number: 7, onPR: onPR, url: "https://github.com/o/r/pull/7", comments: [c],
                      home: PRRef.LocalRepo(owner: "acme", repo: "app", path: "/w/app")).buildPrompt()
    }
    let inline = prompt(CommandComment(url: "u1", body: "!Diplomat x", path: "src/a.ts", line: 0, createdAt: ""))
    let plain = prompt(CommandComment(url: "u2", body: "!Diplomat {url} y", createdAt: ""), onPR: false)
    check(inline.hasPrefix("Take PR #7 in acme/app. ") && inline.contains("\n\nComment u1 on `src/a.ts`:\n> !Diplomat x\n\n")
            && inline.contains("Work on the PR's branch.") && !inline.contains("open a draft PR"),
          "an inline comment with no line is placed by its file alone, in a PR's prompt")
    check(plain.hasPrefix("Take issue #7 in acme/app. ") && plain.contains("\n\nComment u2:\n> !Diplomat {url} y\n\n")
            && plain.contains("open a draft PR") && !plain.contains("Work on the PR's branch."),
          "a conversation comment is placed by its link alone, its text left as written, in an issue's prompt")
    check(prompt(CommandComment(url: "u1", body: "!Diplomat", path: "a.ts", line: 9, createdAt: ""))
            .contains("Comment u1 on `a.ts` line 9:\n> !Diplomat\n\n"),
          "an inline comment on a line names it")
    check([inline, plain].allSatisfy {
        $0.contains("reply with one line saying why instead of guessing. Unless the reply is the answer a comment asked for, "
                        + "anything more")
            && $0.contains("under that line in a collapsed block: `<details>`")
    }, "a reply's details are collapsed, a dismissal's too, and an answer a comment asked for stays in view")

    section("!Diplomat comments: the queue, the feed and the network")
    check(AgentTaskQueue.band("command:o/r#1") == 0 && AgentTaskQueue.band("command-issue:o/r#1") == 0,
          "a !Diplomat ask runs with the monitors' finds, ahead of every other ask")
    check(AgentTaskQueue.order(offered: ["review:o/r#2", "issues:o/r#3", "command-issue:o/r#4", "command:o/r#5"],
                               saved: []) == ["command-issue:o/r#4", "command:o/r#5", "review:o/r#2", "issues:o/r#3"],
          "…so it drains before a requested review or issue fix")
    check(AgentTaskQueue.requestedActions.isSuperset(of: ["command", "command-issue"])
            && AgentTaskQueue.commandAction == "command" && AgentTaskQueue.commandIssueAction == "command-issue",
          "both verbs are asked-for work, cancellable and settled on spawn")
    check(AgentTaskQueue.stillOwed(auditAction: "command", item: "o/r#5", conflicting: [], failingCI: [],
                                   owingReply: [], closed: ["o/r#5"]) == false
            && AgentTaskQueue.stillOwed(auditAction: "command", item: "o/r#5", conflicting: [], failingCI: [],
                                        owingReply: [], closed: []),
          "an ask on a PR closed before its turn is dropped, else it stands")
    check(AuditCategory.of(action: "command") == .reply && AuditCategory.of(action: "command-issue") == .issues,
          "a !Diplomat line files under Replies on a PR, Issues on an issue")
    check(NetworkOffer.kind(verb: "command", ownPR: false) == NetworkOffer.kindReviewOwn
            && NetworkOffer.kind(verb: "command", ownPR: true) == NetworkOffer.kindReviewOwn
            && NetworkOffer.kind(verb: "command-issue", ownPR: false) == NetworkOffer.kindIssues,
          "the network runs a PR's ask as work on its branch, an issue's as an issue fix")
    print("!Diplomat comment assertions passed")
}