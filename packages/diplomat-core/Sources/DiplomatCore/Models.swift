import Foundation

// MARK: - Domain models

public struct OpenPR: Identifiable {
    public let number: Int
    public let title: String
    public let url: String
    public let isDraft: Bool
    public let author: String
    public let createdAt: Date
    /// Timestamp of the last "marked ready for review" event, if the PR was ever
    /// a draft that got converted. nil means it was opened ready ("born ready").
    public let readyForReviewAt: Date?
    public let files: [String]
    /// GitHub's aggregate review state: "APPROVED" / "CHANGES_REQUESTED" /
    /// "REVIEW_REQUIRED", or nil when no review is required.
    public let reviewDecision: String?
    /// GitHub's mergeability: "MERGEABLE" / "CONFLICTING" / "UNKNOWN" (still computing).
    public let mergeable: String
    public let reviewThreads: [ReviewThread]

    public var id: Int { number }
    /// Best-effort "has been ready since" timestamp.
    public var readyAt: Date { readyForReviewAt ?? createdAt }
    /// The PR has merge conflicts with its base branch.
    public var hasConflicts: Bool { mergeable == "CONFLICTING" }

    public init(number: Int, title: String, url: String, isDraft: Bool, author: String,
                createdAt: Date, readyForReviewAt: Date?, files: [String],
                reviewDecision: String?, mergeable: String = "UNKNOWN",
                reviewThreads: [ReviewThread]) {
        self.number = number
        self.title = title
        self.url = url
        self.isDraft = isDraft
        self.author = author
        self.createdAt = createdAt
        self.readyForReviewAt = readyForReviewAt
        self.files = files
        self.reviewDecision = reviewDecision
        self.mergeable = mergeable
        self.reviewThreads = reviewThreads
    }

    /// Review threads on *my* PR that I still owe a response on (`ThreadTriage.owed`).
    public func unaddressedThreads(me: String, othersThreads: Bool) -> [ReviewThread] {
        reviewThreads.filter {
            ThreadTriage.owed(isResolved: $0.isResolved, viewerCanResolve: $0.viewerCanResolve,
                              lastCommentAuthor: $0.lastCommentAuthor, opener: $0.opener, me: me,
                              othersThreads: othersThreads, unansweredRunFinding: $0.unansweredRunFinding)
        }
    }
}

/// THE definition of "a review thread I still owe a reply on" — shared by the Tool 6
/// list and the auto-fix monitor's reconcile signal, which used to implement it twice
/// with divergent semantics (one case-sensitive, one not) so the panel and the
/// automation could disagree about the same thread.
public enum ThreadTriage {
    /// Owed = unresolved, resolvable by me, mine unless `othersThreads` (the repo answers
    /// threads others started), and either the latest comment isn't mine (so the
    /// reviewer is waiting on me) or the thread is a run's unanswered finding: a run posts
    /// under my login, so its finding would otherwise read as answered. Login comparison is
    /// case-insensitive — GitHub logins are — and a missing `viewerCanResolve` defaults to owed.
    public static func owed(isResolved: Bool, viewerCanResolve: Bool?,
                            lastCommentAuthor: String?, opener: String?, me: String,
                            othersThreads: Bool, unansweredRunFinding: Bool) -> Bool {
        guard !isResolved, viewerCanResolve ?? true,
              othersThreads || isMine(opener: opener, me: me) else { return false }
        return unansweredRunFinding || lastCommentAuthor?.lowercased() != me.lowercased()
    }

    /// A thread I started, whoever replied in it since. An unknown opener is not me.
    public static func isMine(opener: String?, me: String) -> Bool {
        opener?.lowercased() == me.lowercased()
    }

    /// Who started a thread, read off its last comment: a reply's `replyTo` is the thread's
    /// first comment, and a thread of one comment is its own.
    public static func opener(commentCount: Int?, lastAuthor: String?, replyToAuthor: String?) -> String? {
        replyToAuthor ?? (commentCount == 1 ? lastAuthor : nil)
    }

    /// A thread that is one tagged comment and nothing else: a finding a run opened that
    /// no one has replied to.
    public static func isUnansweredRunFinding(commentCount: Int?, lastCommentBody: String?) -> Bool {
        commentCount == 1 && (lastCommentBody ?? "").drop(while: \.isWhitespace).hasPrefix(ReviewAudit.tag)
    }
}

/// A PR review conversation thread (one inline comment chain).
public struct ReviewThread {
    public let isResolved: Bool
    /// nil when the answer does not say (a GitLab discussion without notes).
    public let viewerCanResolve: Bool?
    public let lastCommentAuthor: String?
    /// Who wrote its first comment (`ThreadTriage.opener`), nil when unknown.
    public let opener: String?
    public let unansweredRunFinding: Bool

    public init(isResolved: Bool, viewerCanResolve: Bool?, lastCommentAuthor: String?,
                opener: String? = nil, unansweredRunFinding: Bool = false) {
        self.isResolved = isResolved
        self.viewerCanResolve = viewerCanResolve
        self.lastCommentAuthor = lastCommentAuthor
        self.opener = opener
        self.unansweredRunFinding = unansweredRunFinding
    }
}

/// The review threads a `prs` or `monitor-prs` read holds only the first page of.
public enum ReviewThreadPages {
    /// `data` with each PR node at `path` whose threads run past that page given the rest,
    /// read by `page(number, after)`, a `pr-threads` answer (`API.reviewThreadsPage`).
    public static func complete(_ data: Data, path: [String],
                                page: (Int, String) async throws -> Data) async throws -> Data {
        guard let env = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let nodes = value(env, path) as? [Any],
              nodes.contains(where: { next(value($0, ["reviewThreads"])) != nil }) else { return data }
        var full: [Any] = []
        for node in nodes {
            guard var n = node as? [String: Any], var threads = n["reviewThreads"] as? [String: Any],
                  let number = n["number"] as? Int else { full.append(node); continue }
            var all = threads["nodes"] as? [Any] ?? []
            while let after = next(threads) {
                let answer = try JSONSerialization.jsonObject(with: try await page(number, after))
                guard let more = value(answer, ["data", "repository", "pullRequest", "reviewThreads"])
                    as? [String: Any] else {
                    throw GHError.unanswered("pr-threads answered no threads for #\(number)")
                }
                all += more["nodes"] as? [Any] ?? []
                threads["pageInfo"] = more["pageInfo"]
            }
            threads["nodes"] = all
            n["reviewThreads"] = threads
            full.append(n)
        }
        return try JSONSerialization.data(withJSONObject: setting(env, path[...], to: full))
    }

    /// The cursor after a `reviewThreads` page, nil on its last.
    private static func next(_ threads: Any?) -> String? {
        let info = value(threads, ["pageInfo"]) as? [String: Any]
        return info?["hasNextPage"] as? Bool == true ? info?["endCursor"] as? String : nil
    }

    private static func value(_ object: Any?, _ path: [String]) -> Any? {
        path.reduce(object) { ($0 as? [String: Any])?[$1] }
    }

    private static func setting(_ object: Any, _ path: ArraySlice<String>, to new: Any) -> Any {
        guard let key = path.first, var dict = object as? [String: Any] else { return new }
        dict[key] = setting(dict[key] as Any, path.dropFirst(), to: new)
        return dict
    }
}

public struct OpenIssue: Identifiable {
    public let number: Int
    public let title: String
    public let url: String
    public let author: String
    public let authorAssociation: String
    public let createdAt: Date
    public let updatedAt: Date
    public let commentCount: Int
    public let assignees: [String]
    public let labels: [String]
    public let memberResponded: Bool

    public var id: Int { number }
    public var isExternal: Bool { !Filters.orgAssociations.contains(authorAssociation) }
    public var isAddressed: Bool { memberResponded || !assignees.isEmpty }

    public init(number: Int, title: String, url: String, author: String,
                authorAssociation: String, createdAt: Date, updatedAt: Date,
                commentCount: Int, assignees: [String], labels: [String],
                memberResponded: Bool) {
        self.number = number
        self.title = title
        self.url = url
        self.author = author
        self.authorAssociation = authorAssociation
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.commentCount = commentCount
        self.assignees = assignees
        self.labels = labels
        self.memberResponded = memberResponded
    }
}

// MARK: - Filters (the tool logic, data-driven from assets/filters.json)

public enum Filters {
    private static let cfg: CoreAssets.Filters? = try? CoreAssets.filters()

    public static func isSkillFile(_ path: String) -> Bool {
        guard let suffix = cfg?.skillSuffix else { return false }
        // Match the FILENAME, not a raw suffix: a raw `hasSuffix("skill.md")` also
        // matched e.g. "docs/reskill.md", feeding false positives into the
        // verdict-withhold gate.
        let name = path.lowercased().split(separator: "/").last.map(String.init) ?? ""
        return name == suffix || name.hasSuffix(".\(suffix)")
    }
    public static var installerPrefixes: [String] { cfg?.installerPrefixes ?? [] }
    public static func isInstallerFile(_ path: String) -> Bool {
        installerPrefixes.contains { path.contains($0) }
    }
    /// Associations that count as "the team already touched this".
    public static let team: Set<String> = Set((try? CoreAssets.filters())?.team ?? [])
    /// Associations that count as "an org member authored this".
    public static let orgAssociations: Set<String> =
        Set((try? CoreAssets.filters())?.orgAssociations ?? [])

    public static func skillPRs(_ prs: [OpenPR]) -> [OpenPR] {
        prs.filter { $0.files.contains(where: isSkillFile) }
    }
    public static func installerPRs(_ prs: [OpenPR]) -> [OpenPR] {
        prs.filter { $0.files.contains(where: isInstallerFile) }
    }
    public static func staleReadyPRs(_ prs: [OpenPR], now: Date = Date()) -> [OpenPR] {
        let days = Double(cfg?.staleReadyDays ?? 10)
        return prs.filter { !$0.isDraft && now.timeIntervalSince($0.readyAt) > days * 86400 }
    }
    public static func unaddressedExternalIssues(_ issues: [OpenIssue]) -> [OpenIssue] {
        issues.filter { $0.isExternal && !$0.isAddressed }
    }
    public static func myApprovedPRs(_ prs: [OpenPR], me: String) -> [OpenPR] {
        guard !me.isEmpty else { return [] }
        let approved = cfg?.approvedDecision ?? "APPROVED"
        return prs.filter { $0.author == me && $0.reviewDecision == approved }
    }
    public static func myUnaddressedReviewPRs(_ prs: [OpenPR], me: String, othersThreads: Bool) -> [OpenPR] {
        guard !me.isEmpty else { return [] }
        return prs.filter { $0.author == me && !$0.unaddressedThreads(me: me, othersThreads: othersThreads).isEmpty }
    }

    /// The PRs one Review-PRs sweep covers: `author`'s open PRs, in whichever of the
    /// draft/ready scope the wizard's two boxes leave ticked.
    ///
    /// This is what the sweep is *expanded* into — one queued review per PR rather
    /// than one agent told to work through all of them — so it decides how many
    /// agents a single SPAWN eventually starts, and the two front-ends must agree on
    /// it exactly.
    ///
    /// The login compare is case-insensitive because one side of it is typed by hand
    /// into the wizard's username field, and GitHub logins are: `@OctoCat` asking for
    /// octocat's PRs is not a request for nothing.
    public static func sweptPRs(_ prs: [OpenPR], author: String,
                                includeDrafts: Bool, includeReady: Bool) -> [OpenPR] {
        guard !author.isEmpty else { return [] }
        let handle = author.lowercased()
        return prs.filter {
            $0.author.lowercased() == handle && ($0.isDraft ? includeDrafts : includeReady)
        }
    }

    /// The issues one Fix-issues sweep covers: the repo's open issues narrowed to the
    /// chosen scope, and to the unclaimed ones when that filter is on.
    ///
    /// This is what the sweep is *expanded* into — one queued fix per issue rather
    /// than one agent told to work through all of them — so it decides how many
    /// agents a single SPAWN eventually starts, and the two front-ends must agree on
    /// it exactly.
    ///
    /// The association scopes are cut here rather than in the prompt because the open
    /// issues the panel already holds carry `authorAssociation` (the GraphQL fetch
    /// asks for it), so the whole six-way axis is one filter over one list. `author`
    /// is `IssueConfig.sweepAuthor` — read only by the two scopes that name a person,
    /// and compared case-insensitively because one side of it is typed by hand into
    /// the wizard's username field while GitHub logins are: `@OctoCat` asking for
    /// octocat's issues is not a request for nothing.
    ///
    /// `.specific` sweeps nothing: that scope names its one issue by hand, and the
    /// wizard dispatches it directly instead of queueing.
    public static func sweptIssues(_ issues: [OpenIssue], target: IssueTarget,
                                   author: String, unassignedOnly: Bool) -> [OpenIssue] {
        let inScope: [OpenIssue]
        switch target {
        case .all:
            inScope = issues
        case .mine, .someone:
            let handle = author.lowercased()
            guard !handle.isEmpty else { return [] }
            inScope = issues.filter { $0.author.lowercased() == handle }
        case .contributors:
            inScope = issues.filter(\.isExternal)
        case .members:
            inScope = issues.filter { !$0.isExternal }
        case .specific:
            return []
        }
        return unassignedOnly ? inScope.filter { $0.assignees.isEmpty } : inScope
    }
}

// MARK: - Tiny formatting helpers

public enum Fmt {
    public static func age(_ date: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(date))
        if s >= 86400 { return "\(Int(s / 86400))d" }
        if s >= 3600 { return "\(Int(s / 3600))h" }
        return "\(Int(s / 60))m"
    }
    public static func days(_ date: Date, now: Date = Date()) -> Int {
        Int(max(0, now.timeIntervalSince(date)) / 86400)
    }
    /// ".../argent-native-profiler/SKILL.md" -> "argent-native-profiler"
    public static func skillName(_ path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.count >= 2 ? String(parts[parts.count - 2]) : path
    }
    public static func shortPath(_ path: String) -> String {
        path.replacingOccurrences(of: "packages/", with: "")
    }
    public static func clock(_ date: Date?) -> String {
        guard let date else { return "—" }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
    /// A compact elapsed-duration label from a raw seconds count: "just now", "12m",
    /// "1h 3m", "2d 4h". Used for how long an in-use device has been held.
    public static func duration(_ seconds: TimeInterval) -> String {
        let s = clampedInt(max(0, seconds))
        if s < 60 { return "just now" }
        let m = (s / 60) % 60
        let h = (s / 3600) % 24
        let d = s / 86400
        if d > 0 { return h > 0 ? "\(d)d \(h)h" : "\(d)d" }
        if h > 0 { return m > 0 ? "\(h)h \(m)m" : "\(h)h" }
        return "\(m)m"
    }
}

/// Non-trapping Double→Int for a value decoded from a file or a daemon's snapshot,
/// either of which may be corrupt or hand-edited. Swift's `Int(Double)`
/// TRAPS (fatalError) once the magnitude exceeds Int's range, so an absurd
/// *finite* value (e.g. `1e300`) would crash the app the moment it renders. This
/// clamps instead. For in-range values it truncates toward zero exactly like `Int(Double)`,
/// so normal display output is unchanged; only the out-of-range / non-finite case differs.
public func clampedInt(_ x: Double) -> Int {
    guard x.isFinite else { return 0 }
    if x >= 9.0e18 { return Int.max }   // < Int.max (~9.22e18); above this Int(x) would trap
    if x <= -9.0e18 { return Int.min }
    return Int(x)
}

// MARK: - GitHub API (GraphQL via the gh CLI)

public enum API {
    /// The authenticated user's GitHub login — needed to find "my" PRs.
    public static func fetchViewerLogin() async throws -> String {
        try await graphqlDecoded("viewer", repo: nil, as: ViewerResponse.self).data.viewer.login
    }

    /// The signed-in GitLab user on `host`: what a GitLab root reads as "me".
    public static func fetchGitLabViewer(host: String) async throws -> String {
        try GitLab.viewer(try await GLab.graphql("gitlab-viewer", host: host), host: host)
    }

    /// How many `prs.graphql` pages the panel reads: the 100 newest open PRs.
    static let openPRPages = 4

    public static func fetchOpenPRs(_ root: PRRef.LocalRepo) async throws -> [OpenPR] {
        guard !root.isGitLab else {
            let data = try GitLab.prs(try await GLab.graphql("gitlab-prs", host: root.host,
                                                             variables: [("path", root.slug)]))
            return openPRs(try decoded(data, as: PRResponse.self).data.repository.pullRequests.nodes)
        }
        var nodes: [PRResponse.Node] = []
        var after: String?
        for _ in 0..<openPRPages {
            let data = try await ReviewThreadPages.complete(
                try await GH.graphql("prs", repo: (root.owner, root.repo),
                                     variables: after.map { [("after", $0)] } ?? []),
                path: ["data", "repository", "pullRequests", "nodes"],
                page: { try await reviewThreadsPage(root, number: $0, after: $1) })
            let page = try decoded(data, as: PRResponse.self).data.repository.pullRequests
            nodes += page.nodes
            guard let info = page.pageInfo, info.hasNextPage, let next = info.endCursor else { break }
            after = next
        }
        return openPRs(nodes)
    }

    /// One `pr-threads` page: PR `number`'s review threads after `after`.
    public static func reviewThreadsPage(_ root: PRRef.LocalRepo, number: Int,
                                         after: String) async throws -> Data {
        try await GH.graphql("pr-threads", repo: (root.owner, root.repo),
                             variables: [("after", after)], typedVariables: [("number", "\(number)")])
    }

    /// The panel's PR list from `prs.graphql`-shaped nodes.
    private static func openPRs(_ nodes: [PRResponse.Node]) -> [OpenPR] {
        nodes.map { n in
            OpenPR(
                number: n.number,
                title: n.title,
                url: n.url,
                isDraft: n.isDraft,
                author: n.author?.login ?? "ghost",
                createdAt: n.createdAt,
                readyForReviewAt: n.timelineItems.nodes.compactMap { $0.createdAt }.first,
                files: n.files.nodes.map { $0.path },
                reviewDecision: n.reviewDecision,
                mergeable: n.mergeable ?? "UNKNOWN",
                reviewThreads: n.reviewThreads.nodes.map { t in
                    let last = t.comments.nodes.last
                    return ReviewThread(
                        isResolved: t.isResolved,
                        viewerCanResolve: t.viewerCanResolve,
                        lastCommentAuthor: last?.author?.login,
                        opener: ThreadTriage.opener(commentCount: t.comments.totalCount,
                                                    lastAuthor: last?.author?.login,
                                                    replyToAuthor: last?.replyTo?.author?.login),
                        unansweredRunFinding: ThreadTriage.isUnansweredRunFinding(
                            commentCount: t.comments.totalCount,
                            lastCommentBody: t.comments.nodes.last?.body)
                    )
                }
            )
        }
    }

    /// A PR's or merge request's state — "OPEN", "CLOSED", or "MERGED". Marks a tracked
    /// agent session's PR merged once it lands; one cheap read per tracked PR.
    public static func fetchPRState(number: Int, root: PRRef.LocalRepo) async throws -> String {
        struct R: Decodable { let state: String }
        return try JSONDecoder().decode(R.self, from: try await prView(number, root, "state")).state
    }

    public static func fetchPRAuthor(number: Int, root: PRRef.LocalRepo) async throws -> String? {
        struct R: Decodable { struct A: Decodable { let login: String? }; let author: A? }
        return try JSONDecoder().decode(R.self, from: try await prView(number, root, "author"))
            .author?.login
    }

    /// `gh pr view --json <fields>`, or a merge request's `gitlab-mr` read in its shape.
    private static func prView(_ number: Int, _ root: PRRef.LocalRepo, _ fields: String)
        async throws -> Data {
        guard root.isGitLab else {
            return try await GH.run(["pr", "view", "\(number)", "--repo", root.slug, "--json", fields])
        }
        return try GitLab.mergeRequest(try await GLab.graphql(
            "gitlab-mr", host: root.host, variables: [("path", root.slug), ("iid", "\(number)")]))
    }

    /// A merge request's `mergeable`, asking GitLab to recheck it: after a push to the
    /// target branch it reads unchecked until something asks, and no GraphQL read does. The
    /// recheck runs in the background, so this may still answer `UNKNOWN`; the next read
    /// sees the result.
    public static func recheckedMergeable(number: Int, root: PRRef.LocalRepo) async throws -> String {
        GitLab.mergeable(rest: try await GLab.run(
            ["api", "--hostname", root.host,
             "projects/\(GLab.projectID(root.slug))/merge_requests/\(number)?with_merge_status_recheck=true"]))
    }

    public static func fetchOpenIssues(_ root: PRRef.LocalRepo) async throws -> [OpenIssue] {
        try openIssues(root.isGitLab
            ? try await GitLab.issues(try await GLab.graphql("gitlab-issues", host: root.host,
                                                             variables: [("path", root.slug)]),
                                      lookup: { try await GLab.members(host: root.host, slug: root.slug, ids: $0) })
            : try await GH.graphql("issues", repo: (root.owner, root.repo)))
    }

    /// The panel's issue list from an `issues.graphql`-shaped answer.
    static func openIssues(_ data: Data) throws -> [OpenIssue] {
        let resp = try decoded(data, as: IssueResponse.self)
        return resp.data.repository.issues.nodes.map { n in
            OpenIssue(
                number: n.number,
                title: n.title,
                url: n.url,
                author: n.author?.login ?? "ghost",
                authorAssociation: n.authorAssociation,
                createdAt: n.createdAt,
                updatedAt: n.updatedAt,
                commentCount: n.comments.totalCount,
                assignees: n.assignees.nodes.map { $0.login },
                labels: n.labels.nodes.map { $0.name },
                memberResponded: n.comments.nodes.contains { Filters.team.contains($0.authorAssociation) }
            )
        }
    }

    /// Run a GraphQL query and decode it. The transport retry belongs to
    /// `GH.graphql`, which every GraphQL caller shares; what is left here is
    /// deterministic — a payload that fails to decode fails the same way twice.
    private static func graphqlDecoded<T: Decodable>(_ queryName: String, repo: (owner: String, repo: String)?,
                                                     variables: [(String, String)] = [],
                                                     as: T.Type) async throws -> T {
        try decoded(try await GH.graphql(queryName, repo: repo, variables: variables), as: T.self)
    }

    private static func decoded<T: Decodable>(_ data: Data, as: T.Type) throws -> T {
        try checkGraphQLErrors(data)
        return try makeDecoder().decode(T.self, from: data)
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static func checkGraphQLErrors(_ data: Data) throws {
        if let env = try? JSONDecoder().decode(GQLEnvelope.self, from: data),
           let errs = env.errors, !errs.isEmpty {
            throw GHError.graphql(messages: errs.map { $0.message })
        }
    }
}

// MARK: - GraphQL decode shapes (private to this file)

private struct GQLEnvelope: Decodable {
    struct E: Decodable { let message: String }
    let errors: [E]?
}

private struct ViewerResponse: Decodable {
    let data: D
    struct D: Decodable { let viewer: V }
    struct V: Decodable { let login: String }
}

private struct PRResponse: Decodable {
    let data: D
    struct D: Decodable { let repository: Repo }
    struct Repo: Decodable { let pullRequests: Conn }
    /// nil in a `gitlab-prs` answer, which is one page.
    struct Conn: Decodable { let pageInfo: PageInfo?; let nodes: [Node] }
    struct PageInfo: Decodable { let hasNextPage: Bool; let endCursor: String? }
    struct Node: Decodable {
        let number: Int
        let title: String
        let url: String
        let isDraft: Bool
        let createdAt: Date
        let reviewDecision: String?
        let mergeable: String?
        let author: Author?
        let files: Files
        let timelineItems: Timeline
        let reviewThreads: Threads
    }
    struct Author: Decodable { let login: String }
    struct Files: Decodable { let nodes: [PathNode] }
    struct PathNode: Decodable { let path: String }
    struct Timeline: Decodable { let nodes: [TLNode] }
    struct TLNode: Decodable { let createdAt: Date? }
    struct Threads: Decodable { let nodes: [Thread] }
    struct Thread: Decodable {
        let isResolved: Bool
        let viewerCanResolve: Bool?
        let comments: ThreadComments
    }
    struct ThreadComments: Decodable {
        let totalCount: Int?
        let nodes: [ThreadComment]
        struct ThreadComment: Decodable { let author: Author?; let body: String?; let replyTo: Reply? }
        struct Reply: Decodable { let author: Author? }
    }
}

private struct IssueResponse: Decodable {
    let data: D
    struct D: Decodable { let repository: Repo }
    struct Repo: Decodable { let issues: Conn }
    struct Conn: Decodable { let nodes: [Node] }
    struct Node: Decodable {
        let number: Int
        let title: String
        let url: String
        let createdAt: Date
        let updatedAt: Date
        let authorAssociation: String
        let author: Author?
        let assignees: Logins
        let labels: Names
        let comments: Comments
    }
    struct Author: Decodable { let login: String }
    struct Logins: Decodable {
        let nodes: [Item]
        struct Item: Decodable { let login: String }
    }
    struct Names: Decodable {
        let nodes: [Item]
        struct Item: Decodable { let name: String }
    }
    struct Comments: Decodable {
        let totalCount: Int
        let nodes: [Item]
        struct Item: Decodable { let authorAssociation: String }
    }
}
