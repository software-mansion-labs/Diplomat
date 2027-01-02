import Foundation

// MARK: - Pipeline: the model
//
// Every open issue of every source (the GitHub and GitLab roots, Linear teams), and the
// operator's open PRs, is rated for risk and complexity, and one within its root's limit
// outside GitLab goes down the fast track:
// issue -> fix PR -> the PR rated on its own -> reviewed until clean -> rated again at that
// head if the review changed it -> merged with no human review. Anything else is left to a human. The state is
// `PipelineLog.dir`, the ratings included, the trackers' `diplomat:` labels, and Diplomat's
// clean-marker reviews. The Linux front-end reaches `PipelineTick` through `diplomat-core
// pipeline-tick`, never by reimplementing it.

public enum PipelineLevel: String, Codable, CaseIterable, Comparable, Sendable {
    case low, medium, high

    public static func < (a: Self, b: Self) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

public struct PipelineRating: Codable, Equatable, Sendable {
    public var risk: PipelineLevel
    public var complexity: PipelineLevel

    public init(risk: PipelineLevel, complexity: PipelineLevel) {
        self.risk = risk
        self.complexity = complexity
    }

    public static let low = PipelineRating(risk: .low, complexity: .low)

    public func fits(_ limit: PipelineRating) -> Bool { risk <= limit.risk && complexity <= limit.complexity }

    /// `fits`, for a PR's diff floor: a high-risk one (`PipelineGate`'s hard stops) fits no limit.
    public func floorFits(_ limit: PipelineRating) -> Bool { risk < .high && fits(limit) }

    public func atLeast(_ floor: PipelineRating) -> PipelineRating {
        PipelineRating(risk: max(risk, floor.risk), complexity: max(complexity, floor.complexity))
    }
}

public enum PipelineSource: String, Codable, Sendable { case github, linear, gitlab }

/// Which items a mirrored tracker gets rating labels on, each taking in the one before: the
/// operator's PRs, also their issues (opened by or assigned to them), every item Diplomat may
/// write to.
public enum PipelineMirrorScope: String, Codable, CaseIterable, Comparable, Sendable {
    case prs, mine, all

    public static func < (a: Self, b: Self) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// Whose candidate issues get a fix asked for unprompted: the operator's (opened by or assigned
/// to them), those filed from outside the org (`filters.json` `orgAssociations`), or every one.
public enum PipelineFixScope: String, Codable, CaseIterable, Sendable {
    case mine, contributors, all
}

public enum PipelineKind: String, Codable, Sendable { case issue, pr }

/// Where an item stands. An issue: `unrated`, then `human` or `candidate` (within its limit, or
/// taken over), or `fractured` into children; `fixing` once an open PR fixes it; `closed`. A PR:
/// `unrated`, then `human` or `fast-track`; `clean` once a Diplomat clean marker names its
/// head; `cleared` once its rating at that head, this Diplomat's second or the one kept for a change
/// the review left as it was, is within its limit, or Diplomat put `cleared`
/// on it there for a takeover (its log or state says so:
/// the `cleared` label alone, which anyone with triage rights can add, does not), and at a
/// later head carrying that head's change unchanged; `merged` or `closed`.
public enum PipelineStage: String, Codable, CaseIterable, Sendable {
    case unrated, human, candidate, fractured, fixing
    case fastTrack = "fast-track"
    case clean, cleared, merged, closed
}

/// The view's lanes: `fast` is a candidate issue, a fast-track, clean or cleared PR, or an
/// issue a fast-track PR is fixing; `done` is merged or closed.
public enum PipelineLane: String, Codable, CaseIterable, Sendable {
    case unrated, fast, human, fractured, done
}

/// How a fix run ended: the first paragraph of its comment on the issue, on one line, and when
/// it was posted.
public struct PipelineOutcome: Codable, Equatable, Sendable {
    public var text: String
    public var at: Date

    public init(text: String, at: Date) {
        self.text = text
        self.at = at
    }
}

public struct PipelineItem: Codable, Equatable, Sendable {
    /// Its URL: GitHub's or GitLab's issue or PR page; for Linear, its issue page without the
    /// title's slug, `https://linear.app/<workspace>/issue/<IDENTIFIER>`, so a retitle keeps it.
    public var id: String
    public var source: PipelineSource
    public var kind: PipelineKind
    /// `#12` in the first root, `o/r#12` in another, `ENG-12` on Linear; a GitLab merge
    /// request's `!12`, and `host/o/r#12` on GitLab when another root has its `o/r`.
    public var label: String
    public var title: String
    /// Its root's `slug`; a Linear team key.
    public var repo: String
    /// `open`, `draft`, `merged` or `closed`.
    public var state: String
    public var author: String?
    public var assignees: [String]
    /// Diplomat may write its labels and act on it: open, with no labels past what one read
    /// lists, unassigned or assigned to the operator only, and for a PR, the operator's own
    /// from a branch of the repository itself into its default branch.
    public var writable: Bool
    public var rating: PipelineRating?
    /// `local` when the rating Diplomat keeps stands, `label` when the tracker's labels set or
    /// raise it; nil while unrated.
    public var ratedBy: String?
    /// The rater's one sentence, when Diplomat rated it.
    public var why: String?
    /// A PR's: the least rating its diff allows.
    public var floor: PipelineRating?
    public var stage: PipelineStage
    public var lane: PipelineLane
    /// Why it is not moving on: a cleared PR's merge hold, an issue that would not split,
    /// a candidate with no repository to fix it in.
    public var hold: String?
    public var headSha: String?
    /// The head the latest Diplomat clean marker names.
    public var cleanAt: String?
    public var updatedAt: Date?
    /// For an issue Diplomat split off another, the author whose text it carries (the
    /// root ancestor's): its fix's ban dimension, as `PipelineEffect`'s `author`.
    public var splitFrom: String?
    /// Why a sync would refuse Rate now or Fracture on it; nil when it would go ahead. What
    /// a front-end gates those buttons on.
    public var rateRefused: String?
    public var fractureRefused: String?
    /// The operator took it over, open: neither its rating nor its triage holds it, nor a
    /// PR's diff floor. Nil when not.
    public var takenOver: Bool?
    /// Why a sync would refuse to take it over; nil when it would go ahead, or it is taken
    /// over already.
    public var takeoverRefused: String?
    /// The operator opened it or is assigned it (on Linear, the signed-in user). Nil when not.
    public var mine: Bool?
    /// A GitHub candidate's whose fix was asked for: the last comment of Diplomat's on it.
    public var outcome: PipelineOutcome?

    public init(id: String, source: PipelineSource, kind: PipelineKind, label: String,
                title: String, repo: String, state: String, author: String? = nil,
                assignees: [String] = [], writable: Bool, rating: PipelineRating? = nil,
                ratedBy: String? = nil, why: String? = nil, floor: PipelineRating? = nil,
                stage: PipelineStage, lane: PipelineLane, hold: String? = nil,
                headSha: String? = nil, cleanAt: String? = nil, updatedAt: Date? = nil,
                splitFrom: String? = nil, rateRefused: String? = nil, fractureRefused: String? = nil,
                takenOver: Bool? = nil, takeoverRefused: String? = nil, mine: Bool? = nil,
                outcome: PipelineOutcome? = nil) {
        self.id = id
        self.source = source
        self.kind = kind
        self.label = label
        self.title = title
        self.repo = repo
        self.state = state
        self.author = author
        self.assignees = assignees
        self.writable = writable
        self.rating = rating
        self.ratedBy = ratedBy
        self.why = why
        self.floor = floor
        self.stage = stage
        self.lane = lane
        self.hold = hold
        self.headSha = headSha
        self.cleanAt = cleanAt
        self.updatedAt = updatedAt
        self.splitFrom = splitFrom
        self.rateRefused = rateRefused
        self.fractureRefused = fractureRefused
        self.takenOver = takenOver
        self.takeoverRefused = takeoverRefused
        self.mine = mine
        self.outcome = outcome
    }
}

public struct PipelineGraph: Codable, Equatable, Sendable {
    public struct Node: Codable, Equatable, Sendable {
        public var id: String
        public var column: Int
        public var row: Int

        public init(id: String, column: Int, row: Int) {
            self.id = id
            self.column = column
            self.row = row
        }
    }

    public enum EdgeKind: String, Codable, Sendable {
        /// Parent issue -> a child issue (GitHub sub-issue, Linear child).
        case child
        /// Issue -> the PR fixing it.
        case fixes
        /// PR -> the PR whose base branch is its head branch.
        case stacked
    }

    public struct Edge: Codable, Equatable, Sendable {
        public var from: String
        public var to: String
        public var kind: EdgeKind

        public init(from: String, to: String, kind: EdgeKind) {
            self.from = from
            self.to = to
            self.kind = kind
        }
    }

    public var nodes: [Node]
    public var edges: [Edge]

    public init(nodes: [Node] = [], edges: [Edge] = []) {
        self.nodes = nodes
        self.edges = edges
    }
}

public struct PipelineEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case rated, labelled, fastTrack = "fast-track", clean, rerated, cleared, merged, held
        case fractured, child, asked, takeover, error
    }

    public var at: Date
    /// The item's id.
    public var item: String
    public var kind: Kind
    public var detail: String
    /// A PR's `rated` or `rerated`: the head it was rated at; a `cleared`: the head it was
    /// cleared at, none for a clear carried to a later head.
    public var head: String?
    /// A `rated` or `rerated`: the rating given, never below the labels or the diff's floor.
    public var rating: PipelineRating?

    public init(at: Date, item: String, kind: Kind, detail: String, head: String? = nil,
                rating: PipelineRating? = nil) {
        self.at = at
        self.item = item
        self.kind = kind
        self.detail = detail
        self.head = head
        self.rating = rating
    }
}

/// Work a sync asks the front-end to queue. The front-end dedupes it by `key` and `stamp`:
/// a fix or review through its attempt records, as it does a review request; a rating by
/// the stamp its job runs at (`PipelineRateJob.run`).
///
/// JSON, flat: `{"kind": "fixIssue", "repo", "number", "url"}`, `{"kind": "fixLinear",
/// "repo", "identifier", "url", "text"}`, `{"kind": "review", "repo", "number", "url",
/// "headSha"}`, `{"kind": "rate", "repo", "number", "url", "stamp", "forced"}`, each with its
/// `author`, `key` and `stamp` beside (the last two written, never read back but a rating's
/// `stamp`).
///
/// `author` is the work's ban dimension, which a front-end checks against the ban list:
/// the issue's author, or for a split's part, its root ancestor's; "" only for the
/// operator's own (a review of their PR).
public enum PipelineEffect: Codable, Equatable, Sendable {
    /// A Fix-issues run for one GitHub issue of the root `repo`.
    case fixIssue(repo: String, number: Int, url: String, author: String)
    /// A Fix-issues run in the root `repo` for one Linear issue, whose text Diplomat read.
    case fixLinear(repo: String, identifier: String, url: String, text: String, author: String)
    /// A fast-track review of the operator's PR at `headSha`.
    case review(repo: String, number: Int, url: String, headSha: String, author: String)
    /// A rating of one item of the root `repo` (`number` 0 for a Linear issue), run at
    /// `stamp`; `forced` by Rate now.
    case rate(repo: String, number: Int, url: String, stamp: String, forced: Bool, author: String)

    public var url: String {
        switch self {
        case .fixIssue(_, _, let url, _), .fixLinear(_, _, let url, _, _), .review(_, _, let url, _, _),
             .rate(_, _, let url, _, _, _): return url
        }
    }

    public var author: String {
        switch self {
        case .fixIssue(_, _, _, let a), .fixLinear(_, _, _, _, let a), .review(_, _, _, _, let a),
             .rate(_, _, _, _, _, let a): return a
        }
    }

    /// One per item and kind of work.
    public var key: String {
        switch self {
        case .fixIssue, .fixLinear: return "pipeline-fix:" + url
        case .review: return "pipeline-review:" + url
        case .rate: return "pipeline-rate:" + url
        }
    }

    /// What a new attempt is owed for: a review per head; a fix once; a rating per ask.
    public var stamp: String {
        switch self {
        case .review(_, _, _, let sha, _): return sha
        case .rate(_, _, _, let stamp, _, _): return stamp
        case .fixIssue, .fixLinear: return "fix"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, repo, number, url, identifier, text, headSha, author, key, stamp, forced
    }

    /// An effect without its `author` does not decode: a missing one must not read as
    /// the operator's own.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        let repo = try c.decode(String.self, forKey: .repo)
        let url = try c.decode(String.self, forKey: .url)
        let author = try c.decode(String.self, forKey: .author)
        switch kind {
        case "fixIssue":
            self = .fixIssue(repo: repo, number: try c.decode(Int.self, forKey: .number), url: url, author: author)
        case "fixLinear":
            self = .fixLinear(repo: repo, identifier: try c.decode(String.self, forKey: .identifier),
                              url: url, text: try c.decode(String.self, forKey: .text), author: author)
        case "review":
            self = .review(repo: repo, number: try c.decode(Int.self, forKey: .number), url: url,
                           headSha: try c.decode(String.self, forKey: .headSha), author: author)
        case "rate":
            self = .rate(repo: repo, number: try c.decode(Int.self, forKey: .number), url: url,
                         stamp: try c.decode(String.self, forKey: .stamp),
                         forced: try c.decode(Bool.self, forKey: .forced), author: author)
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c,
                                                   debugDescription: "unknown effect \(kind)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .fixIssue(let repo, let number, _, _):
            try c.encode("fixIssue", forKey: .kind)
            try c.encode(repo, forKey: .repo)
            try c.encode(number, forKey: .number)
        case .fixLinear(let repo, let identifier, _, let text, _):
            try c.encode("fixLinear", forKey: .kind)
            try c.encode(repo, forKey: .repo)
            try c.encode(identifier, forKey: .identifier)
            try c.encode(text, forKey: .text)
        case .review(let repo, let number, _, let headSha, _):
            try c.encode("review", forKey: .kind)
            try c.encode(repo, forKey: .repo)
            try c.encode(number, forKey: .number)
            try c.encode(headSha, forKey: .headSha)
        case .rate(let repo, let number, _, _, let forced, _):
            try c.encode("rate", forKey: .kind)
            try c.encode(repo, forKey: .repo)
            try c.encode(number, forKey: .number)
            try c.encode(forced, forKey: .forced)
        }
        try c.encode(author, forKey: .author)
        try c.encode(url, forKey: .url)
        try c.encode(key, forKey: .key)
        try c.encode(stamp, forKey: .stamp)
    }
}

public struct PipelineSettings: Codable, Equatable, Sendable {
    /// A GitHub or GitLab root: its checkout, and `me`, which a sync takes from the account
    /// `gh` (on GitLab, `glab`) acts as.
    public struct Root: Codable, Equatable, Sendable {
        /// On GitLab, the project's namespace, `/` and all.
        public var owner: String
        public var repo: String
        public var path: String
        public var me: String
        /// The highest rating its fast track takes.
        public let limit: PipelineRating
        /// A GitLab root's host; nil on GitHub.
        public var host: String?
        /// Its `owner/repo` as the forge spells it to a sync, which on GitHub a rename or
        /// transfer makes differ from the configured one; never encoded.
        var nameWithOwner: String?

        public init(owner: String, repo: String, path: String, me: String, limit: PipelineRating = .low,
                    host: String? = nil) {
            self.owner = owner
            self.repo = repo
            self.path = path
            self.me = me
            self.limit = limit
            self.host = host
        }

        private enum CodingKeys: String, CodingKey { case owner, repo, path, me, limit, host }

        /// A missing `limit` reads as low/low, a missing `host` as GitHub.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(owner: try c.decode(String.self, forKey: .owner), repo: try c.decode(String.self, forKey: .repo),
                      path: try c.decode(String.self, forKey: .path), me: try c.decode(String.self, forKey: .me),
                      limit: try c.decodeIfPresent(PipelineRating.self, forKey: .limit) ?? .low,
                      host: try c.decodeIfPresent(String.self, forKey: .host))
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(owner, forKey: .owner)
            try c.encode(repo, forKey: .repo)
            try c.encode(path, forKey: .path)
            try c.encode(me, forKey: .me)
            try c.encode(limit, forKey: .limit)
            try c.encodeIfPresent(host, forKey: .host)
        }

        /// The root as configured, which the settings, `unread` and effects name it by:
        /// `owner/repo`, on GitLab `host/owner/repo`.
        public var slug: String { host.map { "\($0)/\(owner)/\(repo)" } ?? "\(owner)/\(repo)" }
        /// The name its links carry and its calls use.
        var name: String { nameWithOwner ?? "\(owner)/\(repo)" }
    }

    /// A Linear team tracked, and the root (`owner/repo`) its issues are fixed in.
    public struct LinearTeam: Codable, Equatable, Sendable {
        public var key: String
        public var repo: String

        public init(key: String, repo: String) {
            self.key = key
            self.repo = repo
        }
    }

    /// What the operator asked for from the view, past a sync's own limits on asks and splits:
    /// items to rate, to split, to take over and whose takeover to revoke.
    public struct Force: Codable, Equatable, Sendable {
        public var rate: [String]
        public var fracture: [String]
        public var takeover: [String]
        public var revoke: [String]

        public init(rate: [String] = [], fracture: [String] = [], takeover: [String] = [], revoke: [String] = []) {
            self.rate = rate
            self.fracture = fracture
            self.takeover = takeover
            self.revoke = revoke
        }

        private enum CodingKeys: String, CodingKey { case rate, fracture, takeover, revoke }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(rate: try c.decodeIfPresent([String].self, forKey: .rate) ?? [],
                      fracture: try c.decodeIfPresent([String].self, forKey: .fracture) ?? [],
                      takeover: try c.decodeIfPresent([String].self, forKey: .takeover) ?? [],
                      revoke: try c.decodeIfPresent([String].self, forKey: .revoke) ?? [])
        }

        public var isEmpty: Bool { rate.isEmpty && fracture.isEmpty && takeover.isEmpty && revoke.isEmpty }
    }

    /// The operator's policy, global to every root, overriding `pipeline.json` where set
    /// (`CoreAssets.PipelineModel.applying`). A field missing or of another type is unset.
    public struct Policy: Codable, Equatable, Sendable {
        /// Override `rater.model` (rates and splits issues) and `rater.prModel`; blank keeps
        /// the file's.
        public var issueModel: String
        public var prModel: String
        /// Override each of `CoreAssets.PipelineModel.policyLimits`, by name; one outside its
        /// `settingsRanges` range keeps the file's.
        public var limits: [String: Int]
        /// Override `triageLabels` and `stopLabels` whole, as typed: labels between commas or
        /// new lines; none keeps the file's.
        public var skipLabels: String
        public var stopLabels: String

        public init(issueModel: String = "", prModel: String = "", limits: [String: Int] = [:],
                    skipLabels: String = "", stopLabels: String = "") {
            self.issueModel = issueModel
            self.prModel = prModel
            self.limits = limits
            self.skipLabels = skipLabels
            self.stopLabels = stopLabels
        }

        private enum CodingKeys: String, CodingKey { case issueModel, prModel, limits, skipLabels, stopLabels }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func text(_ key: CodingKeys) -> String { ((try? c.decodeIfPresent(String.self, forKey: key)) ?? nil) ?? "" }
            self.init(issueModel: text(.issueModel), prModel: text(.prModel),
                      limits: ((try? c.decodeIfPresent([String: Int].self, forKey: .limits)) ?? nil) ?? [:],
                      skipLabels: text(.skipLabels), stopLabels: text(.stopLabels))
        }
    }

    public var roots: [Root]
    public var linearTeams: [LinearTeam]
    /// The `slug`s, lowercased, of the roots switched off: a Linear team mapped to one is not
    /// read, yet a merge still checks its issues.
    public var offRoots: [String]
    /// Rate items unasked, and finish the ratings a sync could not. It stops nothing else: a
    /// forced rating, a PR's first rating left pending, and each other switch's steps, go on with
    /// it off.
    public var rate: Bool
    /// Write each rating as labels on GitHub, on Linear, on GitLab, onto the items
    /// `mirrorScope` takes in.
    public var mirrorGitHub: Bool
    public var mirrorLinear: Bool
    public var mirrorGitLab: Bool
    public var mirrorScope: PipelineMirrorScope
    /// Ask for a fix PR for each candidate issue `fixScope` takes in.
    public var fix: Bool
    public var fixScope: PipelineFixScope
    /// Label PRs within their root's limit `fastTrack` and ask for their reviews.
    public var fastTrack: Bool
    /// Merge cleared PRs past the review requirement, while `fastTrack` is on too.
    public var merge: Bool
    /// Split writable issues more complex than their root's limit into low-complexity children.
    public var fracture: Bool
    public var force: Force?
    /// The ids of the items the front-end holds a pipeline ask or attempt record for, which a
    /// sync reads even past a cap or once closed, so `read` can take each back.
    public var queued: [String]
    public var policy: Policy

    public init(roots: [Root], linearTeams: [LinearTeam] = [], offRoots: [String] = [], rate: Bool = false,
                mirrorGitHub: Bool = false, mirrorLinear: Bool = false, mirrorGitLab: Bool = false,
                mirrorScope: PipelineMirrorScope = .prs,
                fix: Bool = false, fixScope: PipelineFixScope = .all,
                fastTrack: Bool = false, merge: Bool = false, fracture: Bool = false,
                force: Force? = nil, queued: [String] = [], policy: Policy = Policy()) {
        self.roots = roots
        self.linearTeams = linearTeams
        self.offRoots = offRoots
        self.rate = rate
        self.mirrorGitHub = mirrorGitHub
        self.mirrorLinear = mirrorLinear
        self.mirrorGitLab = mirrorGitLab
        self.mirrorScope = mirrorScope
        self.fix = fix
        self.fixScope = fixScope
        self.fastTrack = fastTrack
        self.merge = merge
        self.fracture = fracture
        self.force = force
        self.queued = queued
        self.policy = policy
    }

    private enum CodingKeys: String, CodingKey {
        case roots, linearTeams, offRoots, rate, mirrorGitHub, mirrorLinear, mirrorGitLab, mirrorScope, fix,
             fixScope, fastTrack, merge, fracture, force, queued, policy
    }

    /// A missing field reads as empty, a missing switch as off, a missing mirror scope as `prs`, a
    /// missing fix scope as `all`, and a missing or non-object policy as none.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func on(_ key: CodingKeys) throws -> Bool { try c.decodeIfPresent(Bool.self, forKey: key) ?? false }
        self.init(roots: try c.decodeIfPresent([Root].self, forKey: .roots) ?? [],
                  linearTeams: try c.decodeIfPresent([LinearTeam].self, forKey: .linearTeams) ?? [],
                  offRoots: try c.decodeIfPresent([String].self, forKey: .offRoots) ?? [],
                  rate: try on(.rate), mirrorGitHub: try on(.mirrorGitHub), mirrorLinear: try on(.mirrorLinear),
                  mirrorGitLab: try on(.mirrorGitLab),
                  mirrorScope: try c.decodeIfPresent(PipelineMirrorScope.self, forKey: .mirrorScope) ?? .prs,
                  fix: try on(.fix),
                  fixScope: try c.decodeIfPresent(PipelineFixScope.self, forKey: .fixScope) ?? .all,
                  fastTrack: try on(.fastTrack),
                  merge: try on(.merge), fracture: try on(.fracture),
                  force: try c.decodeIfPresent(Force.self, forKey: .force),
                  queued: try c.decodeIfPresent([String].self, forKey: .queued) ?? [],
                  policy: ((try? c.decodeIfPresent(Policy.self, forKey: .policy)) ?? nil) ?? Policy())
    }
}

extension CoreAssets.PipelineModel {
    /// Each limit `PipelineSettings.Policy.limits` may override, by its key there.
    static var policyLimits: [(name: String, path: WritableKeyPath<Self, Int>)] {
        [("maxFiles", \.floor.maxFiles), ("maxSourceFiles", \.floor.maxSourceFiles),
         ("maxSourceLines", \.floor.maxSourceLines), ("maxTestLines", \.floor.maxTestLines)]
    }

    /// The file's value of limit `name` (a `PipelineSettings.Policy.limits` key) and the range
    /// an override is held to; nil for an unknown name or one without a valid range.
    public func policyLimit(_ name: String) -> (value: Int, range: ClosedRange<Int>)? {
        guard let path = Self.policyLimits.first(where: { $0.name == name })?.path,
              let r = settingsRanges[name], r.count == 2, r[0] <= r[1] else { return nil }
        return (self[keyPath: path], r[0]...r[1])
    }

    /// This model with `policy` overriding what it sets.
    public func applying(_ policy: PipelineSettings.Policy) -> Self {
        var m = self
        let issue = policy.issueModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let pr = policy.prModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !issue.isEmpty { m.rater.model = issue }
        if !pr.isEmpty { m.rater.prModel = pr }
        for (name, path) in Self.policyLimits {
            if let v = policy.limits[name], policyLimit(name)?.range.contains(v) == true { m[keyPath: path] = v }
        }
        let skip = CommsSettings.keywordList(policy.skipLabels), stop = CommsSettings.keywordList(policy.stopLabels)
        if !skip.isEmpty { m.triageLabels = skip }
        if !stop.isEmpty { m.stopLabels = stop }
        return m
    }
}

/// The pipeline's switches as the front-end has them now: `control.json` in
/// `PipelineLog.dir`, which it rewrites whole whenever one changes, a takeover or revoke is
/// asked, and before each sync. A sync reads it right before every outward step and rating
/// call, and skips a step whose switch, or `enabled`, is off; a forced step needs only
/// `enabled` and `roots`, and taking back the sync's own split claim needs neither. It can
/// only stop what the settings allow: any root's limit below the sync's stops every fix,
/// fast-track and merge step, and any root left out of `roots` every step but that undo. A
/// missing, incomplete or unreadable file leaves the settings as they were.
public struct PipelineControl: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var rate: Bool
    public var mirrorGitHub: Bool
    public var mirrorLinear: Bool
    public var mirrorGitLab: Bool
    public var mirrorScope: PipelineMirrorScope
    public var fix: Bool
    public var fixScope: PipelineFixScope
    public var fastTrack: Bool
    public var merge: Bool
    public var fracture: Bool
    /// The items whose takeover the operator revoked and no sync has answered yet: a sync
    /// running applies them right before each merge and its asks.
    public var revoke: [String]?
    /// Each root's limit by its `slug`, lowercased, a root missing from it at low/low; nil
    /// stops nothing.
    public var limits: [String: PipelineRating]?
    /// The `slug`s, lowercased, of the roots the pipeline is on for; nil stops nothing.
    public var roots: [String]?

    public init(enabled: Bool, rate: Bool, mirrorGitHub: Bool, mirrorLinear: Bool, mirrorGitLab: Bool,
                mirrorScope: PipelineMirrorScope, fix: Bool, fixScope: PipelineFixScope = .all,
                fastTrack: Bool, merge: Bool, fracture: Bool,
                revoke: [String]? = nil, limits: [String: PipelineRating]? = nil, roots: [String]? = nil) {
        self.enabled = enabled
        self.rate = rate
        self.mirrorGitHub = mirrorGitHub
        self.mirrorLinear = mirrorLinear
        self.mirrorGitLab = mirrorGitLab
        self.mirrorScope = mirrorScope
        self.fix = fix
        self.fixScope = fixScope
        self.fastTrack = fastTrack
        self.merge = merge
        self.fracture = fracture
        self.revoke = revoke
        self.limits = limits
        self.roots = roots
    }

    public init(settings: PipelineSettings) {
        self.init(enabled: true, rate: settings.rate, mirrorGitHub: settings.mirrorGitHub,
                  mirrorLinear: settings.mirrorLinear, mirrorGitLab: settings.mirrorGitLab,
                  mirrorScope: settings.mirrorScope, fix: settings.fix, fixScope: settings.fixScope,
                  fastTrack: settings.fastTrack, merge: settings.merge, fracture: settings.fracture,
                  limits: Dictionary(settings.roots.map { ($0.slug.lowercased(), $0.limit) }) { a, _ in a },
                  roots: settings.roots.map { $0.slug.lowercased() })
    }

    public func limit(_ slug: String) -> PipelineRating? {
        limits.map { $0[slug.lowercased()] ?? .low }
    }

    public func on(_ slug: String) -> Bool {
        roots.map { $0.contains(slug.lowercased()) } ?? true
    }
}

public struct PipelineTickResult: Codable, Equatable, Sendable {
    public var at: Date
    public var items: [PipelineItem]
    public var graph: PipelineGraph
    public var effects: [PipelineEffect]
    /// The log's latest events, newest last.
    public var events: [PipelineEvent]
    /// What failed this sync, one line per source or action.
    public var notices: [String]
    /// The roots (each `Root.slug`) this sync could not judge in full, whose effects it may
    /// have left out: a front-end withdraws a queued ask on them only for an item in `read`.
    public var unread: [String]
    /// The ids of every issue this sync read that a fix may act on, the ones `items` leaves
    /// out included: what keeps a fix the operator started queued.
    public var fixable: [String]
    /// The ids of every item this sync read, the ones `items` leaves out included, but none
    /// of a root it only read and showed, nor a Linear issue whose mapped root it did not
    /// read or that it could not read again before its fix, nor of a sync blocked or without
    /// the ban list: in an `unread` root, the asks a front-end may still judge.
    public var read: [String]

    public init(at: Date, items: [PipelineItem] = [], graph: PipelineGraph = PipelineGraph(),
                effects: [PipelineEffect] = [], events: [PipelineEvent] = [],
                notices: [String] = [], unread: [String] = [], fixable: [String] = [],
                read: [String] = []) {
        self.at = at
        self.items = items
        self.graph = graph
        self.effects = effects
        self.events = events
        self.notices = notices
        self.unread = unread
        self.fixable = fixable
        self.read = read
    }
}

/// A Linear issue as Diplomat read it, for a fix run that cannot read Linear itself.
public struct LinearIssue: Codable, Equatable, Sendable {
    public var identifier: String
    public var url: String
    public var text: String

    public init(identifier: String, url: String, text: String) {
        self.identifier = identifier
        self.url = url
        self.text = text
    }
}

extension PipelineSettings.LinearTeam {
    /// The Settings line `ENG=owner/repo, OPS=owner/other` (commas, semicolons or new
    /// lines between entries) as teams, and the entries that are not `KEY=owner/repo`, as
    /// typed. A key is ASCII letters and digits, read in capitals as Linear spells it; an
    /// owner and a repo are ASCII letters, digits, `_`, `.` and `-`. A team named twice
    /// keeps its first repo. Twin of `pipeline.parse_linear_teams`, which
    /// `diplomat-core pipeline-teams` pins it to.
    public static func parse(_ raw: String) -> (teams: [Self], bad: [String]) {
        // Spaces, tabs and the carriage return of a pasted CRLF line, never Unicode
        // spacing: Python's `strip()` and Foundation's whitespace sets disagree on it.
        let space = CharacterSet(charactersIn: " \t\r\u{0B}\u{0C}")
        let alnum: [ClosedRange<Unicode.Scalar>] = ["a"..."z", "A"..."Z", "0"..."9"]
        func ascii(_ s: String, also extra: String) -> Bool {
            !s.isEmpty && s.unicodeScalars.allSatisfy { c in
                alnum.contains { $0.contains(c) } || extra.unicodeScalars.contains(c)
            }
        }
        // By scalar: a `\r\n` is one Character, which would hide its `\n`.
        var entries: [String] = []
        var piece = String.UnicodeScalarView()
        for c in raw.unicodeScalars {
            if c == "," || c == ";" || c == "\n" {
                entries.append(String(piece))
                piece = String.UnicodeScalarView()
            } else {
                piece.append(c)
            }
        }
        entries.append(String(piece))
        var teams: [Self] = []
        var bad: [String] = []
        for entry in entries.map({ $0.trimmingCharacters(in: space) }) where !entry.isEmpty {
            let scalars = entry.unicodeScalars
            guard let eq = scalars.firstIndex(of: "=") else {
                bad.append(entry)
                continue
            }
            let key = String(scalars[..<eq]).trimmingCharacters(in: space)
            let repo = String(scalars[scalars.index(after: eq)...]).trimmingCharacters(in: space)
            let parts = repo.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard ascii(key, also: ""), parts.count == 2, parts.allSatisfy({ ascii($0, also: "_.-") }) else {
                bad.append(entry)
                continue
            }
            let upper = key.uppercased()
            if !teams.contains(where: { $0.key == upper }) { teams.append(Self(key: upper, repo: repo)) }
        }
        return (teams, bad)
    }
}
