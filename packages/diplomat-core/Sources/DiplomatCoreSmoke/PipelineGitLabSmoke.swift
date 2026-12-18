import Foundation
import DiplomatCore

// The pipeline on a GitLab root, through `PipelineTick.run` with `glab`, `gh` and `claude`
// stubbed: each sync is asserted by exactly the calls it made and what it wrote.

private let host = "gl.example.com"
private let path = "group/sub/proj"
private let project = "projects/group%2Fsub%2Fproj"
private let slug = "\(host)/\(path)"
private func issueURL(_ n: Int) -> String { "https://\(host)/\(path)/-/issues/\(n)" }
private func mrURL(_ n: Int) -> String { "https://\(host)/\(path)/-/merge_requests/\(n)" }
private func json(_ object: Any) -> Data { (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data() }

/// One GitLab project, a GitHub repo with nothing open, and the rater, as one stub.
private final class GitLabProject {
    struct Issue {
        var iid: Int
        var title: String
        var author = "reporter"
        var assignees: [String] = []
        var labels: [String] = []
        var state = "opened"
    }
    struct File {
        var path: String
        var diff: String
        var added = false
        var tooLarge = false
    }
    struct MR {
        var iid: Int
        var title: String
        var author = "op"
        var labels: [String] = []
        var fork = false
        var target = "main"
        var head: String
        var files: [File]
        var state = "opened"
    }

    var issues: [Issue] = []
    var mrs: [MR] = []
    var projectLabels: Set<String> = []
    var ratings: [String: (risk: String, complexity: String)] = [:]
    var me = "op"
    /// The project reads as GitLab answers one it does not find.
    var missing = false
    /// A merge request's read by its iid fails.
    var mrReadDown = false
    /// Label adds GitLab refuses, by `"<#|!><iid>"`, and those it answers without making.
    var refuse: Set<String> = []
    var ignore: Set<String> = []
    /// Label removals GitLab answers without making, by `"<#|!><iid>"`.
    var keep: Set<String> = []
    /// A read of more open issues a page than this times out, as GitLab's GraphQL does.
    var timeOutAbove: Int?

    var glabCalls: [[String]] = []
    var ghCalls: [[String]] = []
    var writes: [String] = []
    /// The rater's stdin, by the title it rated.
    var rated: [String: String] = [:]

    var io: PipelineIO {
        PipelineIO(gh: { self.gh($0) }, glab: { self.glab($0) }, claude: { self.claude($0, $1, $2, $3) },
                   linear: { _ in (500, [:], Data()) }, linearAuth: { nil })
    }

    func ok(_ object: Any) -> PipelineIO.Exit { .init(status: 0, stdout: json(object)) }
    func failed(_ why: String) -> PipelineIO.Exit { .init(status: 1, stderr: "glab: \(why)\n") }

    func gh(_ args: [String]) -> PipelineIO.Exit {
        ghCalls.append(args)
        guard args.starts(with: ["api", "graphql"]), args.contains("operationName=Repo") else {
            return .init(status: 1, stderr: "gh: unexpected call \(args)\n")
        }
        let none: [String: Any] = ["pageInfo": ["hasNextPage": false], "nodes": [Any]()]
        return ok(["data": ["viewer": ["login": "op"],
                            "repository": ["nameWithOwner": "acme/app", "defaultBranchRef": ["name": "main"],
                                           "issues": none, "pullRequests": none, "done": none]]])
    }

    func labels(_ names: [String]) -> [String: Any] {
        ["count": names.count, "pageInfo": ["hasNextPage": false], "nodes": names.map { ["title": $0] }]
    }

    func issueNode(_ i: Issue) -> [String: Any] {
        ["iid": String(i.iid), "id": "gid://gitlab/Issue/\(i.iid)", "title": i.title, "description": "",
         "webUrl": issueURL(i.iid), "updatedAt": "2026-11-20T10:0\(i.iid % 10):00+01:00", "state": i.state,
         "author": ["username": i.author], "assignees": ["nodes": i.assignees.map { ["username": $0] }],
         "labels": labels(i.labels)]
    }

    func mrNode(_ m: MR) -> [String: Any] {
        ["iid": String(m.iid), "title": m.title, "description": "", "webUrl": mrURL(m.iid),
         "updatedAt": "2026-11-20T11:0\(m.iid % 10):00+01:00", "state": m.state, "draft": false,
         "sourceProjectId": m.fork ? 9 : 1, "targetProjectId": 1, "sourceBranch": "fix-\(m.iid)",
         "targetBranch": m.target, "diffHeadSha": m.head.isEmpty ? NSNull() : m.head, "author": ["username": m.author],
         "assignees": ["nodes": [Any]()], "labels": labels(m.labels), "diffStatsSummary": ["fileCount": m.files.count]]
    }

    func glab(_ args: [String]) -> PipelineIO.Exit {
        glabCalls.append(args)
        guard args.count >= 3, args[0] == "api", args[1] == "--hostname", args[2] == host else {
            return failed("unexpected call \(args)")
        }
        func field(_ name: String) -> String? {
            args.first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }
        }
        if args[3] == "graphql" {
            guard field("path") == path, !missing else { return ok(["data": ["project": NSNull()]]) }
            if let most = timeOutAbove, let asked = field("issues").flatMap({ Int($0) }), asked > most {
                let why = "Request timed out. Please try a less complex query or a smaller set of records."
                return .init(status: 1, stdout: json(["errors": [["message": why]]]), stderr: "glab: \(why)\n")
            }
            var project: [String: Any] = ["repository": ["rootRef": "main"]]
            let size = field("issues").flatMap { Int($0) } ?? field("prs").flatMap { Int($0) } ?? 100
            func page(_ nodes: [[String: Any]]) -> [String: Any] {
                let start = field("after").flatMap { Int($0) } ?? 0, end = min(nodes.count, start + size)
                return ["pageInfo": ["hasNextPage": end < nodes.count, "endCursor": "\(end)"] as [String: Any],
                        "nodes": Array(nodes[min(start, nodes.count)..<end])]
            }
            let open = issues.filter { $0.state == "opened" }.map(issueNode)
            let openMRs = mrs.filter { $0.state == "opened" }.map(mrNode)
            switch field("operationName") {
            case "Repo"?:
                project["fullPath"] = path
                project["issues"] = page(open)
                project["mergeRequests"] = page(openMRs)
                project["merged"] = ["nodes": mrs.filter { $0.state == "merged" }.map(mrNode)]
                project["closed"] = ["nodes": mrs.filter { $0.state == "closed" }.map(mrNode)]
                return ok(["data": ["currentUser": ["username": me], "project": project]])
            case "Issues"?:
                project["issues"] = page(open)
            case "MergeRequests"?:
                project["mergeRequests"] = page(openMRs)
            case "Issue"?:
                project["issue"] = issues.first { String($0.iid) == field("iid") }.map(issueNode) ?? NSNull()
            case "MergeRequest"?:
                if mrReadDown { return failed("HTTP 502 (Bad Gateway)") }
                project["mergeRequest"] = mrs.first { String($0.iid) == field("iid") }.map(mrNode) ?? NSNull()
            default:
                return failed("no operation \(field("operationName") ?? "")")
            }
            return ok(["data": ["project": project]])
        }
        if args.count == 4, args[3].hasPrefix("\(project)/repository/compare?") {
            guard let m = mrs.first(where: { args[3] == "\(project)/repository/compare?from=\($0.target)&to=\($0.head)&straight=false" })
            else { return failed("404 Not found (HTTP 404)") }
            return ok(["compare_timeout": false, "diffs": m.files.map { f -> [String: Any] in
                ["old_path": f.path, "new_path": f.path, "a_mode": f.added ? "0" : "100644", "b_mode": "100644",
                 "new_file": f.added, "renamed_file": false, "deleted_file": false, "too_large": f.tooLarge,
                 "collapsed": false, "diff": f.tooLarge ? "" : f.diff]
            }])
        }
        guard args.count >= 6, args[3] == "-X" else { return failed("unexpected call \(args)") }
        switch (args[4], args[5]) {
        case ("POST", "\(project)/labels"):
            let name = field("name") ?? ""
            if projectLabels.contains(name) { return failed("Label already exists (HTTP 409)") }
            projectLabels.insert(name)
            writes.append("label \(name) \(field("color") ?? "")")
            return ok(["name": name])
        case ("PUT", let item) where item.hasPrefix("\(project)/issues/") || item.hasPrefix("\(project)/merge_requests/"):
            let isMR = item.contains("/merge_requests/")
            guard let iid = item.split(separator: "/").last.flatMap({ Int($0) }) else { return failed("400 (HTTP 400)") }
            let ref = (isMR ? "!" : "#") + String(iid)
            var have: [String]
            if isMR, let k = mrs.firstIndex(where: { $0.iid == iid }) { have = mrs[k].labels }
            else if !isMR, let k = issues.firstIndex(where: { $0.iid == iid }) { have = issues[k].labels }
            else { return failed("404 Not found (HTTP 404)") }
            if let add = field("add_labels") {
                if refuse.contains(ref) { return failed("403 Forbidden (HTTP 403)") }
                if ignore.contains(ref) { return ok(["iid": iid, "labels": have]) }
                if !have.contains(add) { have.append(add) }
                writes.append("+\(add) \(ref)")
            }
            if let remove = field("remove_labels") {
                if keep.contains(ref) { return ok(["iid": iid, "labels": have]) }
                have.removeAll { $0 == remove }
                writes.append("-\(remove) \(ref)")
            }
            if isMR { mrs[mrs.firstIndex { $0.iid == iid }!].labels = have }
            else { issues[issues.firstIndex { $0.iid == iid }!].labels = have }
            return ok(["iid": iid, "labels": have])
        default:
            return failed("unexpected call \(args)")
        }
    }

    func claude(_ args: [String], _ input: Data, _ cwd: String, _ timeout: TimeInterval) -> PipelineIO.Exit {
        let stdin = String(decoding: input, as: UTF8.self)
        guard let title = ratings.keys.sorted().first(where: { stdin.contains("| " + $0 + "\n") }),
              let r = ratings[title] else { return .init(status: 1, stderr: "no stub answer") }
        rated[title] = stdin + "\n" + (args.last ?? "")
        return .init(status: 0, stdout: json(["type": "result", "is_error": false,
                                              "structured_output": ["risk": r.risk, "complexity": r.complexity,
                                                                    "why": "stub"]]))
    }
}

/// One sync, each rating it asked for run as its queued job, and the sync that applies them.
private func sync(_ g: GitLabProject, _ settings: PipelineSettings, _ dir: URL, _ now: Date) -> PipelineTickResult {
    let r = PipelineTick.run(settings: settings, now: now, dir: dir, io: g.io)
    for case .rate(_, _, let url, let stamp, _, _) in r.effects {
        _ = PipelineRateJob.run(item: url, stamp: stamp, dir: dir, io: g.io)
    }
    var again = settings
    again.force = nil
    let applied = PipelineTick.run(settings: again, now: now.addingTimeInterval(1), dir: dir, io: g.io)
    return PipelineTickResult(at: applied.at, items: applied.items, graph: applied.graph, effects: r.effects + applied.effects,
                              events: applied.events, notices: r.notices + applied.notices.filter { !r.notices.contains($0) },
                              unread: applied.unread, fixable: applied.fixable, read: applied.read)
}

func pipelineGitLabSmoke() throws {
    section("pipeline on GitLab")
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-pipeline-gitlab-\(getpid())")
    defer { try? FileManager.default.removeItem(at: base) }
    func dir(_ name: String) -> URL { base.appendingPathComponent(name) }
    let banDir = dir("ban")
    try FileManager.default.createDirectory(at: banDir, withIntermediateDirectories: true)
    let banEnv = ProcessInfo.processInfo.environment["DA_BAN_DIR"]
    setenv("DA_BAN_DIR", banDir.path, 1)
    defer { if let banEnv { setenv("DA_BAN_DIR", banEnv, 1) } else { unsetenv("DA_BAN_DIR") } }
    let t0 = CommsLog.parseISO("2026-11-20T12:00:00Z")!
    let root = PipelineSettings.Root(owner: "group/sub", repo: "proj", path: "/tmp/proj", me: "op", host: host)
    check(root.slug == slug, "a GitLab root is named by its host and path: \(root.slug)")
    let encoded = String(decoding: try CommsLog.encoder.encode(root), as: UTF8.self)
    check(try CommsLog.decoder.decode(PipelineSettings.Root.self, from: Data(encoded.utf8)) == root
          && encoded.contains(#""host":"gl.example.com""#), "a GitLab root round-trips with its host: \(encoded)")
    let hub = PipelineSettings.Root(owner: "acme", repo: "app", path: "/tmp/app", me: "op")
    check(!String(decoding: try CommsLog.encoder.encode(hub), as: UTF8.self).contains("host"),
          "a GitHub root is encoded with no host")

    func project() -> GitLabProject {
        let g = GitLabProject()
        let tested = [GitLabProject.File(path: "src/a.swift", diff: "@@ -1 +1 @@\n-old\n+new"),
                      GitLabProject.File(path: "tests/a_test.swift", diff: "@@ -1 +1,2 @@\n x\n+y")]
        g.issues = [.init(iid: 5, title: "Typo in the footer"),
                    .init(iid: 6, title: "Theirs to fix", assignees: ["alice"])]
        g.mrs = [.init(iid: 5, title: "Fix the footer typo", head: String(repeating: "a", count: 40), files: tested),
                 .init(iid: 7, title: "Alice's change", author: "alice", head: String(repeating: "b", count: 40), files: tested),
                 .init(iid: 8, title: "Add a module", head: String(repeating: "c", count: 40),
                       files: tested + [.init(path: "src/new.swift", diff: "@@ -0,0 +1 @@\n+new", added: true)])]
        g.ratings = ["Typo in the footer": ("low", "low"), "Theirs to fix": ("low", "low"),
                     "Fix the footer typo": ("low", "low"), "Add a module": ("low", "low")]
        return g
    }
    let all = PipelineSettings(roots: [root], rate: true, mirrorGitLab: true, mirrorScope: .all,
                               fix: true, fastTrack: true, merge: true, fracture: true)

    // ---- Read, rated and mirrored ----
    let g = project()
    let r = sync(g, all, dir("mirror"), t0)
    check(g.ghCalls.isEmpty, "a GitLab root alone asks gh nothing: \(g.ghCalls)")
    let issue5 = r.items.first { $0.id == issueURL(5) }, mr5 = r.items.first { $0.id == mrURL(5) }
    check(issue5?.label == "#5" && mr5?.label == "!5" && issue5?.source == .gitlab && mr5?.source == .gitlab
          && issue5?.repo == slug && mr5?.kind == .pr,
          "an issue and a merge request of one iid are two items: \(String(describing: issue5)) \(String(describing: mr5))")
    let rateRepos = Set(r.effects.compactMap { e -> String? in if case .rate(let repo, _, _, _, _, _) = e { return repo }; return nil })
    check(rateRepos == [slug], "a GitLab item's rating is asked in its root, by its slug: \(rateRepos)")
    check(g.rated["Alice's change"] == nil, "someone else's merge request is not rated")
    check(g.rated["Fix the footer typo"]?.contains("| diff --git a/src/a.swift b/src/a.swift\n| --- a/src/a.swift\n"
                                                    + "| +++ b/src/a.swift\n| @@ -1 +1 @@\n| -old\n| +new\n") == true
          && g.rated["Fix the footer typo"]?.contains("rate one merge request of \(slug)") == true,
          "the rater reads a merge request's compare as a git diff: \(g.rated["Fix the footer typo"] ?? "")")
    check(g.rated["Add a module"]?.contains("| diff --git a/src/new.swift b/src/new.swift\n| new file mode 100644\n"
                                             + "| --- /dev/null\n| +++ b/src/new.swift\n") == true,
          "an added file reads as git prints one: \(g.rated["Add a module"] ?? "")")
    let mediumRisk = PipelineRating(risk: .medium, complexity: .low)
    check(mr5?.rating == .low && r.items.first { $0.id == mrURL(8) }.map { $0.rating == .low && $0.floor == mediumRisk } == true,
          "an added module floors its merge request's risk, as the compare tells: "
          + "\(String(describing: r.items.first { $0.id == mrURL(8) }))")
    check(g.writes.filter { $0.hasPrefix("label ") }.sorted() == ["label complexity:low #5856D6", "label risk:low #5856D6"],
          "each rating label is made once in the project, in Diplomat's color: \(g.writes)")
    check(Set(g.writes.filter { !$0.hasPrefix("label ") }) == ["+risk:low #5", "+complexity:low #5", "+risk:low !5",
                                                               "+complexity:low !5", "+risk:low !8", "+complexity:low !8"],
          "the ratings Diplomat may write go on as labels, the merge request's apart from the issue's: \(g.writes)")
    check(g.issues.first { $0.iid == 6 }?.labels == [] && g.mrs.first { $0.iid == 7 }?.labels == [],
          "an item assigned to someone else, or someone else's, gets no label")
    check(issue5?.stage == .candidate && issue5?.hold == "on GitLab, Diplomat only rates and labels"
          && mr5?.stage == .human && mr5?.hold == nil,
          "a GitLab issue within its limit is held from its fix, and a merge request stays a person's: "
          + "\(String(describing: issue5?.hold)) \(String(describing: mr5?.stage))")
    check(!r.effects.contains { if case .rate = $0 { return false }; return true },
          "no fix or review is asked on GitLab: \(r.effects)")
    check(!g.writes.contains { $0.contains("diplomat:") }, "no fast-track label goes on a GitLab merge request")
    check(r.notices.isEmpty, "a sync of a readable project notices nothing: \(r.notices)")

    // A later sync writes nothing more: the labels say the ratings.
    let before = g.writes.count
    let again = sync(g, all, dir("mirror"), t0.addingTimeInterval(600))
    check(g.writes.count == before && again.items.first { $0.id == issueURL(5) }?.ratedBy == "local",
          "labels already worn are not written again: \(g.writes.dropFirst(before))")
    check(again.items.first { $0.id == mrURL(8) }?.floor == mediumRisk, "a merge request's floor, kept to the next sync")

    // ---- A patch GitLab leaves out, and a lower label a person put on ----
    let big = project()
    big.mrs[0].files[0].tooLarge = true
    big.issues[0].labels = ["risk:low"]
    big.ratings["Typo in the footer"] = ("medium", "low")
    let br = sync(big, all, dir("big"), t0)
    check(br.items.first { $0.id == mrURL(5) }.map { $0.rating == .low && $0.floor == PipelineRating(risk: .high, complexity: .low) } == true
          && big.mrs[0].labels.contains("risk:low"),
          "a file whose patch GitLab leaves out floors its merge request's risk high: "
          + "\(String(describing: br.items.first { $0.id == mrURL(5) }))")
    check(big.writes.contains("+risk:medium #5") && big.writes.contains("-risk:low #5")
          && Set(big.issues[0].labels) == ["risk:medium", "complexity:low"],
          "a rating above a person's label takes that label's place: \(big.writes) \(big.issues[0].labels)")

    // ---- Each tracker's mirror is its own ----
    let off = project()
    var github = all
    (github.mirrorGitHub, github.mirrorGitLab) = (true, false)
    _ = sync(off, github, dir("mirror-off"), t0)
    check(!off.rated.isEmpty && off.writes.isEmpty, "GitHub's mirror writes nothing on GitLab: \(off.writes)")
    let prs = project()
    var onlyPRs = all
    onlyPRs.mirrorScope = .prs
    _ = sync(prs, onlyPRs, dir("mirror-prs"), t0)
    check(!prs.writes.contains { $0.hasSuffix(" #5") } && prs.writes.contains("+risk:low !5"),
          "My PRs mirrors onto merge requests alone: \(prs.writes)")

    // ---- A refused label is a notice, tried again later ----
    let refused = project()
    refused.refuse = ["!5"]
    let rr = sync(refused, all, dir("refused"), t0)
    check(rr.notices.contains { $0.hasPrefix("!5: could not add risk:low: ") } && refused.mrs[0].labels.isEmpty
          && refused.issues[0].labels == ["risk:low", "complexity:low"],
          "a refused label is a notice, and the other items are labelled: \(rr.notices)")

    // ---- What the operator asks of a GitLab item ----
    let asked = project()
    var forced = all
    forced.force = .init(rate: [], fracture: [issueURL(5)], takeover: [issueURL(5)])
    let fr = PipelineTick.run(settings: forced, now: t0, dir: dir("forced"), io: asked.io)
    check(fr.notices.contains("#5 was not taken over: on GitLab, Diplomat only rates and labels")
          && fr.notices.contains("#5 was not split: on GitLab, Diplomat only rates and labels")
          && fr.items.first { $0.id == issueURL(5) }?.takeoverRefused == "on GitLab, Diplomat only rates and labels",
          "a GitLab issue is neither taken over nor split: \(fr.notices)")

    // ---- A queued item gone from the read is read by itself ----
    let queued = project()
    queued.issues.append(.init(iid: 9, title: "Closed since", state: "closed"))
    var withQueued = all
    withQueued.queued = [issueURL(9), mrURL(404)]
    let qr = PipelineTick.run(settings: withQueued, now: t0, dir: dir("queued"), io: queued.io)
    check(qr.items.first { $0.id == issueURL(9) }?.stage == .closed && qr.read.contains(issueURL(9)),
          "a queued GitLab issue the read missed is read by its iid: \(String(describing: qr.items.first { $0.id == issueURL(9) }))")
    check(qr.notices.contains("\(mrURL(404)), which an ask, an attempt record or a merge whose end no read saw names, "
                              + "could not be read: it was not found"), "a queued iid GitLab does not find: \(qr.notices)")

    let doneMR = project()
    doneMR.mrs.append(.init(iid: 3, title: "Merged since", labels: ["risk:low", "complexity:low"],
                            head: String(repeating: "d", count: 40), files: [], state: "merged"))
    doneMR.mrs.append(.init(iid: 4, title: "Merged unlabelled", head: String(repeating: "e", count: 40), files: [],
                            state: "merged"))
    doneMR.mrs.append(.init(iid: 2, title: "Bob's, merged", author: "bob", labels: ["risk:low", "complexity:low"],
                            head: String(repeating: "f", count: 40), files: [], state: "merged"))
    var queuedMR = all
    queuedMR.queued = [mrURL(4)]
    let dr = PipelineTick.run(settings: queuedMR, now: t0, dir: dir("done"), io: doneMR.io)
    check(dr.items.first { $0.id == mrURL(3) }?.lane == .done && dr.items.first { $0.id == mrURL(3) }?.label == "!3",
          "a merged merge request wearing a rating is shown done: \(String(describing: dr.items.first { $0.id == mrURL(3) }))")
    check(dr.items.first { $0.id == mrURL(4) }?.stage == .merged && dr.notices.isEmpty,
          "a queued merge request the read missed is read as one: \(dr.notices)")
    let mine = dr.items.filter { $0.mine == true }.map(\.label).sorted()
    check(mine == ["!3", "!4", "!5", "!8"] && dr.items.first { $0.id == mrURL(2) }?.lane == .done,
          "mine: the operator's merge requests, open or done: \(mine)")

    // ---- A label the project has already ----
    let made = project()
    made.projectLabels = ["risk:low"]
    let mdr = sync(made, all, dir("made"), t0)
    check(mdr.notices.isEmpty && made.issues[0].labels == ["risk:low", "complexity:low"]
          && !made.writes.contains { $0.hasPrefix("label risk:low") },
          "a label the project has is taken, not made again: \(mdr.notices) \(made.writes)")

    // ---- Fast-track labels a person put on my merge request ----
    let worn = project()
    worn.mrs[0].labels = ["diplomat:fast-track", "diplomat:cleared"]
    let wr = sync(worn, all, dir("worn"), t0)
    check(wr.items.first { $0.id == mrURL(5) }?.stage == .human && wr.items.first { $0.id == mrURL(5) }?.hold == nil
          && worn.mrs[0].labels.contains("diplomat:cleared")
          && !wr.effects.contains { if case .review = $0 { return true }; return false },
          "a person's fast-track labels on a GitLab merge request start no review and stay on: "
          + "\(String(describing: wr.items.first { $0.id == mrURL(5) })) \(worn.writes)")

    // ---- My merge request from a fork is rated, not labelled ----
    let fork = project()
    fork.mrs[0].fork = true
    _ = sync(fork, all, dir("fork"), t0)
    check(fork.rated["Fix the footer typo"] != nil && fork.mrs[0].labels.isEmpty,
          "my merge request from a fork is rated but not labelled: \(fork.writes)")
    // Taken in, at another head: its rating stands, labelled with no second call.
    fork.mrs[0].fork = false
    fork.mrs[0].head = String(repeating: "f", count: 40)
    fork.rated = [:]
    _ = sync(fork, all, dir("fork"), t0.addingTimeInterval(600))
    check(fork.rated.isEmpty && fork.mrs[0].labels == ["risk:low", "complexity:low"],
          "a GitLab rating is no first rating to take again at a new head: \(fork.rated.keys) \(fork.writes)")

    // ---- A banned author's issue ----
    try json(["banned": [["login": "reporter"]]]).write(to: banDir.appendingPathComponent("banned.json"))
    let banned = project()
    let bnr = sync(banned, all, dir("banned"), t0)
    try FileManager.default.removeItem(at: banDir.appendingPathComponent("banned.json"))
    check(banned.rated["Typo in the footer"] == nil && banned.issues[0].labels.isEmpty
          && bnr.items.first { $0.id == issueURL(5) }?.hold == "@reporter is on the prompt-injection ban list"
          && banned.mrs[0].labels == ["risk:low", "complexity:low"],
          "a banned author's GitLab issue is neither rated nor labelled: \(String(describing: bnr.items.first { $0.id == issueURL(5) }))")

    // ---- A label GitLab answers without making ----
    let dropped = project()
    dropped.ignore = ["!5"]
    let dpr = sync(dropped, all, dir("dropped"), t0)
    let puts = { dropped.glabCalls.filter { $0.contains("\(project)/merge_requests/5") }.count }
    let first = puts()
    _ = sync(dropped, all, dir("dropped"), t0.addingTimeInterval(600))
    check(dpr.notices.contains("!5: could not add risk:low: GitLab answered it without applying it")
          && !dpr.events.contains { $0.item == mrURL(5) && $0.kind == .labelled } && puts() == first,
          "a label GitLab drops is a notice, not a label, and waits to be tried again: \(dpr.notices)")

    let kept = project()
    kept.keep = ["#5"]
    kept.issues[0].labels = ["risk:low"]
    kept.ratings["Typo in the footer"] = ("medium", "low")
    let kr = sync(kept, all, dir("kept"), t0)
    check(kr.notices.contains("#5: could not remove risk:low: GitLab answered it without applying it"),
          "a label removal GitLab drops is a notice: \(kr.notices)")

    // ---- A rating left pending, finished at the next sync ----
    let pending = project()
    let pr1 = PipelineTick.run(settings: all, now: t0, dir: dir("pending"), io: pending.io)
    for case .rate(_, _, let url, let stamp, _, _) in pr1.effects { _ = PipelineRateJob.run(item: url, stamp: stamp, dir: dir("pending"), io: pending.io) }
    pending.mrReadDown = true
    let pr2 = PipelineTick.run(settings: all, now: t0.addingTimeInterval(1), dir: dir("pending"), io: pending.io)
    pending.mrReadDown = false
    let pr3 = PipelineTick.run(settings: all, now: t0.addingTimeInterval(600), dir: dir("pending"), io: pending.io)
    check(pr2.notices.contains { $0.hasPrefix("!5 was not written to: it could not be read again") }
          && Set(pending.mrs[0].labels) == ["risk:low", "complexity:low"] && pr3.items.first { $0.id == mrURL(5) }?.rating == .low
          && !pr3.notices.contains { $0.contains("below what its diff allows") },
          "a merge request's rating left pending is finished by its compare's floor: \(pr2.notices) \(pr3.notices) \(pending.mrs[0].labels)")
    let vanished = project()
    let vr = PipelineTick.run(settings: all, now: t0, dir: dir("vanished"), io: vanished.io)
    for case .rate(_, _, let url, let stamp, _, _) in vr.effects { _ = PipelineRateJob.run(item: url, stamp: stamp, dir: dir("vanished"), io: vanished.io) }
    vanished.mrReadDown = true
    _ = PipelineTick.run(settings: all, now: t0.addingTimeInterval(1), dir: dir("vanished"), io: vanished.io)
    (vanished.mrReadDown, vanished.mrs[0].head) = (false, "")
    _ = PipelineTick.run(settings: all, now: t0.addingTimeInterval(600), dir: dir("vanished"), io: vanished.io)
    check(!vanished.glabCalls.contains { $0.last?.contains("&to=&") == true } && vanished.mrs[0].labels.isEmpty,
          "a rating left pending is not finished at a head GitLab no longer names: \(vanished.mrs[0].labels)")

    // ---- A merge request GitLab names no head for ----
    let headless = project()
    headless.mrs[0].head = ""
    let hr = PipelineTick.run(settings: all, now: t0, dir: dir("headless"), io: headless.io)
    check(hr.notices.contains("!5 was not rated: its diff could not be read: it has no head")
          && !headless.glabCalls.contains { $0.last?.contains("&to=&") == true },
          "a merge request with no head is not compared: \(hr.notices)")

    // ---- A page GitLab times out on ----
    let slow = project()
    slow.timeOutAbove = 50
    let sr = PipelineTick.run(settings: all, now: t0, dir: dir("slow"), io: slow.io)
    let sizes = slow.glabCalls.compactMap { $0.first { $0.hasPrefix("issues=") } }
    check(sizes == ["issues=100", "issues=50"] && sr.unread.isEmpty && sr.notices.isEmpty
          && sr.items.contains { $0.id == issueURL(5) },
          "a page GitLab times out on is read again at half its size: \(sizes) \(sr.notices)")

    // ---- A project bearing a GitHub root's name ----
    let twin = project()
    var named2 = all
    named2.roots = [hub, PipelineSettings.Root(owner: "group/sub", repo: "proj", path: "/tmp/gh-proj", me: "op"), root]
    let tr = PipelineTick.run(settings: named2, now: t0, dir: dir("twin"), io: twin.io)
    check(tr.items.first { $0.id == issueURL(5) }?.label == "\(slug)#5" && tr.items.first { $0.id == mrURL(5) }?.label == "\(slug)!5",
          "a GitLab project bearing a GitHub root's name is labelled with its host: "
          + "\(String(describing: tr.items.first { $0.id == issueURL(5) }?.label))")
    var hosts = all
    hosts.roots = [hub, PipelineSettings.Root(owner: "group/sub", repo: "proj", path: "/tmp/other", me: "op", host: "gl.other.com"), root]
    let hr2 = PipelineTick.run(settings: hosts, now: t0, dir: dir("hosts"), io: twin.io)
    check(hr2.items.first { $0.id == issueURL(5) }?.label == "\(slug)#5",
          "a GitLab project bearing another host's project's path is labelled with its host: "
          + "\(String(describing: hr2.items.first { $0.id == issueURL(5) }?.label))")

    // ---- A project that cannot be read ----
    let gone = project()
    gone.missing = true
    let gr = PipelineTick.run(settings: all, now: t0, dir: dir("missing"), io: gone.io)
    check(gr.notices.contains("\(slug) could not be read: \(host) answered no project \(path)") && gr.unread == [slug]
          && gone.writes.isEmpty, "a project GitLab does not answer is unread: \(gr.notices) \(gr.unread)")

    // ---- glab's account, not the one Settings names ----
    let other = project()
    var named = all
    named.roots = [PipelineSettings.Root(owner: "group/sub", repo: "proj", path: "/tmp/proj", me: "someone", host: host)]
    let nr = PipelineTick.run(settings: named, now: t0, dir: dir("me"), io: other.io)
    check(nr.notices.contains("glab acts as @op on \(host), not @someone, so Diplomat judges by @op")
          && nr.items.first { $0.id == mrURL(5) }?.writable == true,
          "a GitLab root is judged by glab's account: \(nr.notices)")

    // ---- Beside a GitHub root ----
    let mixed = project()
    var both = all
    both.roots = [hub, root]
    let mr = sync(mixed, both, dir("mixed"), t0)
    check(mixed.ghCalls.count == 2 && mixed.ghCalls.allSatisfy { $0.contains("owner=acme") },
          "the GitHub root is read by gh alone: \(mixed.ghCalls)")
    check(mr.items.first { $0.id == issueURL(5) }?.label == "\(path)#5" && mr.items.first { $0.id == mrURL(5) }?.label == "\(path)!5",
          "outside the first root a GitLab item is labelled with its project's path")
    check(mixed.writes.contains("+risk:low !5"), "a GitLab root second in line is mirrored too: \(mixed.writes)")
}
