import Foundation
import DiplomatCore

// macOS side of the PR auto-fix monitor: fetch a snapshot of my open PRs (one GraphQL
// call via `gh`, plus one per base branch a PR failing a check targets, one per page of
// a PR's review threads past the first and one per 100 failed check runs in those answers;
// one via `glab` on a GitLab root) so the shared AutofixDiff can decide what changed. The
// diffing lives in DiplomatCore; the spawn/track happens in Store. The queries live in
// `assets/graphql/`, shared with the Linux monitor. A GitLab answer is put in its GitHub
// twin's shape (`GitLab`), so one parser reads both.
enum AutofixMonitor {
    /// One GraphQL search over my open, authored PRs in `root`, with each PR's
    /// mergeability, review verdict, review-thread resolution and, on GitHub only, checks
    /// (`assets/graphql/monitor-prs`, `gitlab-monitor-prs` on GitLab). A PR failing a check
    /// is judged against its base branch's, read once per branch (`base-checks`), and left
    /// unjudged with no base branch read; that read failing fails the root's, as does a
    /// failed read of a PR's review threads past the first page (`pr-threads`) or of why
    /// check runs failed (`unstartedRuns`). GraphQL never makes GitLab check mergeability,
    /// so an unchecked merge request is re-read through `API.recheckedMergeable`, staying
    /// `UNKNOWN` if that has no definite answer.
    static func fetchSnapshots(root: PRRef.LocalRepo, me: String,
                               othersThreads: Bool) async throws -> [PRSnapshot] {
        guard root.isGitLab else {
            let q = "repo:\(root.owner)/\(root.repo) author:\(me) is:pr is:open"
            let mine = try await ReviewThreadPages.complete(
                try await GH.graphql("monitor-prs", repo: nil, variables: [("q", q)]),
                path: ["data", "search", "nodes"],
                page: { try await API.reviewThreadsPage(root, number: $0, after: $1) })
            let snaps = try parse(mine, me: me, othersThreads: othersThreads,
                                  unstarted: try await unstartedRuns(mine))
            var bases: [String: [CIRead.BaseCommit]] = [:]
            for base in CIRead.basesNeeded(snaps) {
                let answer = try await GH.graphql(
                    "base-checks", repo: (root.owner, root.repo), variables: [("ref", CIRead.baseRef(base))])
                bases[base] = try CIRead.baseCommits(answer, unstarted: try await unstartedRuns(answer))
            }
            return snaps.map { s in
                s.ciFailing.isEmpty ? s : bases[s.baseRef].map { s.judgingCI(base: $0) } ?? s
            }
        }
        var snaps: [PRSnapshot] = []
        for s in try parse(try GitLab.monitorPRs(try await GLab.graphql(
            "gitlab-monitor-prs", host: root.host,
            variables: [("path", root.slug), ("author", me)])), me: me, othersThreads: othersThreads) {
            guard s.mergeable == "UNKNOWN",
                  let m = try? await API.recheckedMergeable(number: s.number, root: root) else {
                snaps.append(s)
                continue
            }
            snaps.append(PRSnapshot(number: s.number, title: s.title, url: s.url, isDraft: s.isDraft,
                                    mergeable: m, reviewDecision: s.reviewDecision,
                                    threadsUnresolved: s.threadsUnresolved,
                                    threadsIOwe: s.threadsIOwe, headSha: s.headSha,
                                    baseRef: s.baseRef, ciState: s.ciState,
                                    ciFailing: s.ciFailing, ciRegressions: s.ciRegressions,
                                    ciSharedAt: s.ciSharedAt))
        }
        return snaps
    }

    /// Of the failed check runs in `answer` (`monitor-prs`' or `base-checks`'), those GitHub
    /// never started (`check-annotations`).
    private static func unstartedRuns(_ answer: Data) async throws -> Set<String> {
        let ids = try CIRead.failedRuns(answer)
        var out: Set<String> = []
        for start in stride(from: 0, to: ids.count, by: CommandRead.verifyBatch) {
            let batch = ids[start..<min(start + CommandRead.verifyBatch, ids.count)]
            out.formUnion(try CIRead.unstarted(try await GH.graphql(
                "check-annotations", repo: nil, variables: batch.map { ("ids[]", $0) })))
        }
        return out
    }

    /// The items (`PRRef.itemKey`) of the PRs this repo has recently merged or closed:
    /// what the queue is re-checked against (`assets/graphql/closed-prs`).
    ///
    /// Not scoped to me, to my queue, or to a monitor's verb: any PR can be sitting in
    /// the queue (a sweep asks for whoever's PRs the operator aimed it at), and a
    /// search cannot be given a list of numbers to ask about. So it asks the cheap
    /// question the other way round — who closed lately — and the caller intersects.
    static func fetchClosedPRs(root: PRRef.LocalRepo) async throws -> Set<String> {
        let data: Data
        if root.isGitLab {
            data = try GitLab.closedPRs(try await GLab.graphql(
                "gitlab-closed-prs", host: root.host, variables: [("path", root.slug)]))
        } else {
            let q = "repo:\(root.owner)/\(root.repo) is:pr is:closed sort:updated-desc"
            let query = try CoreAssets.graphql("closed-prs")
            data = try await GH.run(["api", "graphql", "-f", "query=\(query)", "-f", "q=\(q)"])
        }
        struct Resp: Decodable {
            let data: D
            struct D: Decodable { let search: S }
            struct S: Decodable { let nodes: [Node] }
            struct Node: Decodable { let number: Int? }
        }
        let r = try JSONDecoder().decode(Resp.self, from: data)
        return Set(r.data.search.nodes.compactMap(\.number).map {
            PRRef.itemKey(owner: root.owner, repo: root.repo, number: $0, host: root.host)
        })
    }

    /// A PR that has requested my review, with the timestamps needed to decide whether I
    /// still owe a review — robustly, without depending on observing a "request removed"
    /// transition (which a re-request can slip past).
    struct ReviewRequest {
        let number: Int
        let title: String
        let url: String
        let author: String
        let authorAssociation: String // OWNER / MEMBER / COLLABORATOR / CONTRIBUTOR / NONE / …
        let files: [String]         // changed file paths (for skill/installer verdict gating)
        let requestedAt: String?    // latest "review requested from me" (ISO8601)
        let myLastReviewAt: String? // my latest review submission (ISO8601)
        let headSha: String         // head commit sha - the ledger key's "@sha" part
        let myLastCommentAt: String? // my latest top-level comment (ISO8601)

        /// The most recent time I responded to this PR — a formal review submission OR a
        /// top-level comment, whichever is later: a top-level comment of mine answers the
        /// request too, and a review-only signal reads one answered that way as forever-owed. ISO8601 strings compare chronologically, so `max` picks the latest.
        var myLastResponseAt: String? {
            [myLastReviewAt, myLastCommentAt].compactMap { $0 }.max()
        }

        /// I owe a review when I'm requested and that request is newer than my last response
        /// to this PR (review or comment). A fresh re-request (newer timestamp) re-qualifies
        /// even after I responded once.
        var oweReview: Bool {
            guard let r = requestedAt else { return true } // requested but no event detail → assume owed
            guard let last = myLastResponseAt else { return true }
            return r > last
        }
    }

    /// PRs that request MY review, with request/last-review timestamps (one GraphQL
    /// call, `assets/graphql/review-requests`; on GitLab `gitlab-review-requests`, plus
    /// `GLab.members` reads past a full member page). `includeFiles` pulls each PR's changed
    /// paths for the verdict-withhold gate — a big chunk of the query's rate-limit
    /// cost, and pointless unless auto-approvals are on (verdicts are off by default),
    /// so the caller passes `false` then and the `@include` directive skips it.
    static func fetchReviewRequests(root: PRRef.LocalRepo, me: String,
                                    includeFiles: Bool = false) async throws -> [ReviewRequest] {
        let data: Data
        if root.isGitLab {
            data = try await GitLab.reviewRequests(try await GLab.graphql(
                "gitlab-review-requests", host: root.host,
                variables: [("path", root.slug), ("reviewer", me)],
                typedVariables: [("withFiles", "\(includeFiles)")]), reviewer: me,
                lookup: { try await GLab.members(host: root.host, slug: root.slug, ids: $0) })
        } else {
            let q = "repo:\(root.owner)/\(root.repo) review-requested:\(me) is:pr is:open"
            data = try await GH.graphql("review-requests", repo: nil,
                                        variables: [("q", q)],
                                        typedVariables: [("withFiles", "\(includeFiles)")])
        }
        struct Resp: Decodable {
            let data: D
            struct D: Decodable { let search: S }
            struct S: Decodable { let nodes: [Node] }
            struct Node: Decodable {
                let number: Int?
                let title: String?
                let url: String?
                let author: Login?
                let authorAssociation: String?
                let headRefOid: String?
                let files: FilesConn?
                let timelineItems: TL?
                let reviews: RVs?
                let comments: CVs?
            }
            struct Login: Decodable { let login: String? }
            struct FilesConn: Decodable { let nodes: [FileNode] }
            struct FileNode: Decodable { let path: String? }
            struct TL: Decodable { let nodes: [Ev] }
            struct Ev: Decodable { let createdAt: String?; let requestedReviewer: Login? }
            struct RVs: Decodable { let nodes: [RV] }
            struct RV: Decodable { let author: Login?; let submittedAt: String? }
            struct CVs: Decodable { let nodes: [CV] }
            struct CV: Decodable { let author: Login?; let createdAt: String? }
        }
        let r = try JSONDecoder().decode(Resp.self, from: data)
        let lower = me.lowercased()
        return r.data.search.nodes.compactMap { n -> ReviewRequest? in
            guard let number = n.number else { return nil }
            let reqAt = (n.timelineItems?.nodes ?? [])
                .filter { $0.requestedReviewer?.login?.lowercased() == lower }
                .compactMap { $0.createdAt }.max()
            let myReviewAt = (n.reviews?.nodes ?? [])
                .filter { $0.author?.login?.lowercased() == lower }
                .compactMap { $0.submittedAt }.max()
            let myCommentAt = (n.comments?.nodes ?? [])
                .filter { $0.author?.login?.lowercased() == lower }
                .compactMap { $0.createdAt }.max()
            return ReviewRequest(number: number, title: n.title ?? "", url: n.url ?? "",
                                 author: n.author?.login ?? "",
                                 authorAssociation: n.authorAssociation ?? "NONE",
                                 files: (n.files?.nodes ?? []).compactMap { $0.path },
                                 requestedAt: reqAt, myLastReviewAt: myReviewAt,
                                 headSha: n.headRefOid ?? "",
                                 myLastCommentAt: myCommentAt)
        }
    }

    /// `root`'s comments since `since` (`Commands.windowStart`), as `Commands.scan` reads
    /// them, each once: page after page, each from the last one's `heldAt`, until a short
    /// page, one held no later than its `since`, or `CommandRead.maxPages`; held at the
    /// last `heldAt`, nil after a short page. On GitHub, `me`'s commands among the
    /// conversation and inline comments (`CommandRead.github`), each read again for who
    /// last edited it, which REST does not say, and for my 👀 (`commands-verify`); on
    /// GitLab every user note, editor and 👀 included (`gitlab-commands`). Also counts the
    /// rows read and the candidates among them, for the live dump.
    static func readDiplomatComments(root: PRRef.LocalRepo, me: String, since: String) async throws
        -> (rows: Int, candidates: Int, page: CommandRead.Page) {
        let repo = "repos/\(root.owner)/\(root.repo)"
        func count(_ data: Data) -> Int { ((try? JSONSerialization.jsonObject(with: data)) as? [Any])?.count ?? 0 }
        var rows = 0
        var comments: [ForgeComment] = []
        var ids = Set<String>()
        var from = since
        var heldAt: String?
        for _ in 0..<CommandRead.maxPages {
            let page: CommandRead.Page
            if root.isGitLab {
                page = try CommandRead.decode(try GitLab.commands(try await GLab.graphql(
                    "gitlab-commands", host: root.host, variables: [("path", root.slug), ("since", from)])))
                rows += page.comments.count
            } else {
                let list = "?since=\(from)&sort=updated&direction=asc&per_page=\(CommandRead.githubPage)"
                let issues = try await GH.run(["api", "\(repo)/issues/comments\(list)"])
                let reviews = try await GH.run(["api", "\(repo)/pulls/comments\(list)"])
                page = try CommandRead.github(issueComments: issues, reviewComments: reviews, me: me)
                rows += count(issues) + count(reviews)
            }
            for c in page.comments where ids.insert(c.id).inserted { comments.append(c) }
            heldAt = page.heldAt
            guard let next = page.heldAt, next > from else { break }
            from = next
        }
        guard !root.isGitLab else {
            let mine = comments.filter { $0.author.lowercased() == me.lowercased() && Commands.isCommand($0.body) }
            return (rows, mine.count, CommandRead.Page(comments: comments, heldAt: heldAt))
        }
        var verified: [ForgeComment] = []
        for start in stride(from: 0, to: comments.count, by: CommandRead.verifyBatch) {
            let batch = Array(comments[start..<min(start + CommandRead.verifyBatch, comments.count)])
            let nodes = try await GH.graphql("commands-verify", repo: nil, variables: batch.map { ("ids[]", $0.id) })
            verified += try CommandRead.verified(batch, nodes: nodes)
        }
        return (rows, comments.count, CommandRead.Page(comments: verified, heldAt: heldAt))
    }

    /// `readDiplomatComments`' page: what a poll scans.
    static func fetchDiplomatComments(root: PRRef.LocalRepo, me: String, since: String) async throws
        -> CommandRead.Page {
        try await readDiplomatComments(root: root, me: me, since: since).page
    }

    /// Put 👀 on `c`, a command just queued (`commands-react`, `gitlab-commands-react` on
    /// GitLab). GitLab answers a refusal in its payload, which throws here.
    static func reactToCommand(root: PRRef.LocalRepo, comment c: ForgeComment) async throws {
        guard root.isGitLab else {
            _ = try await GH.graphql("commands-react", repo: nil, variables: [("id", c.id)])
            return
        }
        let answer = try await GLab.graphql("gitlab-commands-react", host: root.host, variables: [("id", c.id)])
        let refusal = CommandRead.refusal(answer)
        guard refusal.isEmpty else { throw GHError.unanswered(refusal) }
    }

    /// The bodies of `me`'s conversation comments on PR `number` of `root`, every page.
    static func commentBodies(root: PRRef.LocalRepo, number: Int, by me: String) async throws -> [String] {
        struct Comment: Decodable {
            let user: User?
            let body: String?
            struct User: Decodable { let login: String? }
        }
        let data = try await GH.run(["api", "repos/\(root.owner)/\(root.repo)/issues/\(number)/comments",
                                     "--paginate"])
        return try JSONDecoder().decode([Comment].self, from: data)
            .filter { $0.user?.login?.lowercased() == me.lowercased() }.compactMap(\.body)
    }

    /// Decode the GraphQL search response into snapshots. Non-PR search nodes (no
    /// `number`) are skipped. `me` distinguishes threads I still owe a reply on from ones
    /// waiting on the reviewer — via the shared `ThreadTriage.owed` rule (same one the
    /// Tool 6 list uses). `othersThreads` off, the review signals count only threads I
    /// started. `unstarted`: the ids of the check runs GitHub never started. Failing checks
    /// are judged against the base by `fetchSnapshots`.
    static func parse(_ data: Data, me: String = "", othersThreads: Bool,
                      unstarted: Set<String> = []) throws -> [PRSnapshot] {
        struct Resp: Decodable {
            let data: DataField
            struct DataField: Decodable { let search: Search }
            struct Search: Decodable { let nodes: [Node] }
            struct Node: Decodable {
                let number: Int?
                let title: String?
                let url: String?
                let isDraft: Bool?
                let mergeable: String?
                let reviewDecision: String?
                let headRefOid: String?
                let baseRefName: String?
                let reviewThreads: Threads?
                let tip: CIRead.Tip?
            }
            struct Author: Decodable { let login: String? }
            struct Threads: Decodable { let nodes: [Thread] }
            struct Thread: Decodable {
                let isResolved: Bool
                let viewerCanResolve: Bool?
                let comments: Comments?
                struct Comments: Decodable { let totalCount: Int?; let nodes: [Comment] }
                struct Comment: Decodable { let author: Author?; let body: String?; let replyTo: Reply? }
                struct Reply: Decodable { let author: Author? }
            }
        }
        let r = try JSONDecoder().decode(Resp.self, from: data)
        return r.data.search.nodes.compactMap { n -> PRSnapshot? in
            guard let number = n.number else { return nil }
            func opener(_ t: Resp.Thread) -> String? {
                let last = t.comments?.nodes.last
                return ThreadTriage.opener(commentCount: t.comments?.totalCount, lastAuthor: last?.author?.login,
                                           replyToAuthor: last?.replyTo?.author?.login)
            }
            let threads = (n.reviewThreads?.nodes ?? []).filter {
                othersThreads || ThreadTriage.isMine(opener: opener($0), me: me)
            }
            let unresolved = threads.filter { !$0.isResolved }.count
            let iOwe = threads.filter { t in
                ThreadTriage.owed(isResolved: t.isResolved, viewerCanResolve: t.viewerCanResolve,
                                  lastCommentAuthor: t.comments?.nodes.last?.author?.login, opener: opener(t),
                                  me: me, othersThreads: othersThreads,
                                  unansweredRunFinding: ThreadTriage.isUnansweredRunFinding(
                                      commentCount: t.comments?.totalCount,
                                      lastCommentBody: t.comments?.nodes.last?.body))
            }.count
            let head = n.headRefOid ?? ""
            // Nil when read for a commit behind the head: its CI is unread.
            let rollup = n.tip?.rollup(at: head)
            return PRSnapshot(
                number: number,
                title: n.title ?? "",
                url: n.url ?? "",
                isDraft: n.isDraft ?? false,
                mergeable: n.mergeable ?? "UNKNOWN",
                // A verdict is always someone else's review.
                reviewDecision: othersThreads ? n.reviewDecision ?? "" : "",
                threadsUnresolved: unresolved,
                threadsIOwe: iOwe,
                headSha: head,
                baseRef: n.baseRefName ?? "",
                ciState: rollup?.state ?? "",
                ciFailing: CIRead.failing(rollup?.checks(unstarted: unstarted) ?? []))
        }
    }
}

// Out of DiplomatApp.swift: CI reads every `DIPLOMAT_` variable read there as a launch mode.
extension Dump {
    /// The `!Diplomat` comment read of every repo root (real gh / glab) from a mark at
    /// `DIPLOMAT_COMMANDS_SINCE` (ISO-8601 UTC), by default the lookback's start: rows
    /// read, candidates, the commands a poll would queue and those my 👀 says were taken,
    /// where a full page holds the next read, and the prompt of the first command's ask.
    /// Queues nothing and writes no mark.
    static func diplomatComments() async {
        let now = Date()
        let days = Store.storedLookbackDays()
        let mark = CommandMark(since: ProcessInfo.processInfo.environment["DIPLOMAT_COMMANDS_SINCE"]
            ?? Commands.iso(now.addingTimeInterval(-TimeInterval(days) * 86_400)))
        let start = Commands.windowStart(mark, now: now, days: days)
        print("\n== !Diplomat comments since \(start) ==")
        for root in RepoPaths.roots {
            do {
                let me = root.isGitLab ? try await API.fetchGitLabViewer(host: root.host)
                                       : try await API.fetchViewerLogin()
                let read = try await AutofixMonitor.readDiplomatComments(root: root, me: me, since: start)
                let found = Commands.scan(read.page.comments, me: me, mark: mark, now: now, days: days)
                let reacted = Commands.scan(read.page.comments.filter(\.reacted)
                    .map { var c = $0; c.reacted = false; return c }, me: me, mark: mark, now: now, days: days)
                print("\(root.host)/\(root.slug) as @\(me): \(read.rows) rows, \(read.candidates) candidates, "
                    + "\(found.count) commands, \(reacted.count) already 👀'd, heldAt \(read.page.heldAt ?? "-")")
                for c in found {
                    let editor = c.editor.isEmpty ? "unedited" : "edited by @\(c.editor)"
                    print("  \(c.createdAt)  \(c.onPR ? CommandConfig.prKind : CommandConfig.issueKind) "
                        + "#\(c.number)  \(editor)  \(c.url)")
                }
                guard let first = found.first else { continue }
                var ask = CommandConfig(comment: first)
                for c in found.dropFirst() where c.itemURL == first.itemURL { ask = ask.adding(c) }
                ask.home = root
                print("\n----- !DIPLOMAT prompt (\(first.itemURL)) -----")
                print(ask.buildPrompt())
            } catch {
                print("\(root.host)/\(root.slug): READ ERROR \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
            }
        }
    }
}
