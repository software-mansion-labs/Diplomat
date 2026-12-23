import Foundation

/// The floor a PR's diff puts under its rating, and the holds that keep a cleared PR from
/// merging: code, never the model, so nothing a PR or its issue says can talk its way past.
public enum PipelineGate {
    public struct ChangedFile: Equatable, Sendable {
        public let path: String
        public let additions: Int
        public let deletions: Int
        /// GitHub's `PatchStatus`.
        public let changeType: String

        public init(path: String, additions: Int, deletions: Int, changeType: String) {
            self.path = path
            self.additions = additions
            self.deletions = deletions
            self.changeType = changeType
        }
    }

    /// A path whose change floors a PR at high risk.
    public static func isDenied(_ path: String, _ floor: CoreAssets.PipelineModel.Floor) -> Bool {
        let parts = path.split(separator: "/").map { $0.lowercased() }
        guard let name = parts.last else { return true }
        let dirs = Set(floor.deniedDirs.map { $0.lowercased() })
        return parts.dropLast().contains(where: dirs.contains)
            || floor.deniedFiles.contains { glob($0.lowercased(), name) }
    }

    public static func isTest(_ path: String, _ floor: CoreAssets.PipelineModel.Floor) -> Bool {
        guard let name = path.split(separator: "/").last else { return false }
        return inTestDir(path, floor) || floor.testFiles.contains { glob($0, String(name)) }
    }

    static func inTestDir(_ path: String, _ floor: CoreAssets.PipelineModel.Floor) -> Bool {
        let dirs = Set(floor.testDirs.map { $0.lowercased() })
        return path.split(separator: "/").dropLast().contains { dirs.contains($0.lowercased()) }
    }

    /// `*` matches any run of characters; nothing else is special.
    static func glob(_ pattern: String, _ name: String) -> Bool {
        let parts = pattern.components(separatedBy: "*")
        guard parts.count > 1 else { return pattern == name }
        let first = parts[0], last = parts[parts.count - 1]
        guard name.hasPrefix(first) else { return false }
        var rest = Substring(name.dropFirst(first.count))
        guard rest.hasSuffix(last) else { return false }
        rest = rest.dropLast(last.count)
        for middle in parts[1..<(parts.count - 1)] where !middle.isEmpty {
            guard let hit = rest.range(of: middle) else { return false }
            rest = rest[hit.upperBound...]
        }
        return true
    }

    /// The least rating a diff allows, by `pipeline.json`'s floor.
    public static func floor(files: [ChangedFile], changedFiles: Int) -> PipelineRating {
        guard let f = (try? CoreAssets.pipeline())?.floor else { return PipelineRating(risk: .high, complexity: .high) }
        return floorWithReasons(files: files, changedFiles: changedFiles, floor: f).rating
    }

    /// The least rating a diff allows, and each reason for the level it holds either at.
    struct Floor {
        var rating: PipelineRating
        var risk: [String]
        var complexity: [String]
        var reasons: [String] { risk + complexity }
    }

    static func floorWithReasons(files: [ChangedFile], changedFiles: Int, floor f: CoreAssets.PipelineModel.Floor) -> Floor {
        var rating = PipelineRating(risk: .low, complexity: .low)
        var raises: [(of: WritableKeyPath<PipelineRating, PipelineLevel>, to: PipelineLevel, why: String)] = []
        func raise(_ level: WritableKeyPath<PipelineRating, PipelineLevel>, to floor: PipelineLevel, _ why: String) {
            rating[keyPath: level] = max(rating[keyPath: level], floor)
            raises.append((level, floor, why))
        }
        if changedFiles > f.maxFiles {
            raise(\.complexity, to: .medium, "changes \(changedFiles) files (limit \(f.maxFiles))")
        }
        // High risk, as what the read did not list could be a denied path.
        if files.count < changedFiles {
            raise(\.risk, to: .high, "changes files the read did not list")
        }
        let denied = files.filter { isDenied($0.path, f) }.map(\.path)
        if !denied.isEmpty {
            raise(\.risk, to: .high, "touches \(listed(denied)), " + (denied.count == 1 ? "a denied path" : "denied paths"))
        }
        // A name alone would let a new module called `test_*.py` pass as a test.
        let moved = files.filter { $0.changeType != "MODIFIED" && !($0.changeType == "ADDED" && inTestDir($0.path, f)) }
        for (type, moved) in Dictionary(grouping: moved, by: \.changeType).sorted(by: { $0.key < $1.key }) {
            raise(\.risk, to: .medium, "\(type.lowercased()) \(listed(moved.map(\.path)))")
        }
        let lineless = files.filter { $0.additions + $0.deletions == 0 }.map(\.path)
        if !lineless.isEmpty {
            raise(\.risk, to: .medium, "changes \(listed(lineless)) with no lines (binary or mode)")
        }
        let tests = files.filter { isTest($0.path, f) }
        let source = files.filter { !isTest($0.path, f) }
        if tests.isEmpty { raise(\.risk, to: .medium, "changes no test") }
        if source.count > f.maxSourceFiles {
            raise(\.complexity, to: .medium,
                  "changes \(source.count) files outside tests (limit \(f.maxSourceFiles))")
        }
        let sourceLines = source.reduce(0) { $0 + $1.additions + $1.deletions }
        if sourceLines > f.maxSourceLines {
            raise(\.complexity, to: .medium,
                  "changes \(sourceLines) lines outside tests (limit \(f.maxSourceLines))")
        }
        let testLines = tests.reduce(0) { $0 + $1.additions + $1.deletions }
        if testLines > f.maxTestLines {
            raise(\.complexity, to: .medium, "changes \(testLines) test lines (limit \(f.maxTestLines))")
        }
        func reasons(_ level: WritableKeyPath<PipelineRating, PipelineLevel>) -> [String] {
            raises.filter { $0.of == level && $0.to == rating[keyPath: level] }.map(\.why)
        }
        return Floor(rating: rating, risk: reasons(\.risk), complexity: reasons(\.complexity))
    }

    /// `names`, past four the first three and how many more.
    static func listed(_ names: [String]) -> String {
        names.count > 4 ? names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more" : names.joined(separator: ", ")
    }

    /// What the diff's text adds to `floor`. A moved submodule is high risk: GitHub lists it
    /// as one modified line whatever it pulls in. So is what the rater cannot read: a binary
    /// file's content, or a Git LFS file's, whose diff is its pointer; and a denied path
    /// renamed away, which the files list names by its new path only.
    static func diffFloor(_ diff: String) -> (rating: PipelineRating, reasons: [String]) {
        var rating = PipelineRating(risk: .low, complexity: .low)
        var reasons: [String] = []
        let moved = diff.split(separator: "\n").contains {
            $0.hasPrefix("+Subproject commit ") || $0.hasPrefix("-Subproject commit ")
        }
        if moved {
            rating.risk = .high
            reasons.append("moves a submodule")
        }
        let lines = diff.split(separator: "\n")
        if lines.contains(where: { $0.hasPrefix("Binary files ") && $0.hasSuffix(" differ") }) {
            rating.risk = .high
            reasons.append("changes a binary file")
        }
        if lines.contains(where: { $0.hasPrefix("+oid sha256:") }) {
            rating.risk = .high
            reasons.append("changes a Git LFS file")
        }
        if let f = (try? CoreAssets.pipeline())?.floor {
            for line in lines where line.hasPrefix("rename from ") {
                // Unquoted: git quotes a path with a special character in it.
                let path = String(line.dropFirst("rename from ".count)).trimmingCharacters(in: ["\""])
                if isDenied(path, f) {
                    rating.risk = .high
                    reasons.append("renames \(path), a denied path")
                }
            }
        }
        return (rating, reasons)
    }

    public struct Candidate: Equatable, Sendable {
        public var state: String
        public var author: String
        public var isCrossRepository: Bool
        public var baseRef: String
        public var defaultBranch: String
        /// The author of each review and PR comment: nil for a bot, "" for a deleted
        /// account.
        public var participants: [String?]
        /// More reviews or comments exist than the read lists.
        public var participantsUnseen: Bool
        public var reviewDecision: String
        public var unresolvedThreads: Int
        public var rating: PipelineRating?
        public var floor: PipelineRating
        /// Its root's: the highest rating and floor it may merge at.
        public var limit: PipelineRating
        public var mergeable: String
        public var headSha: String
        /// The commit `ciState` was read for, which a lagging index can leave behind
        /// `headSha`.
        public var ciCommit: String
        /// `statusCheckRollup.state`, "" when the commit has no checks at all.
        public var ciState: String
        /// A comment or review of the operator's lacks Diplomat's tag, so a person wrote it.
        public var operatorUntagged: Bool
        public var reviewRequests: Int
        /// Who besides the operator authored or committed a commit; "" for an author with no
        /// GitHub account, or for commits past what the read lists.
        public var foreignCommits: [String]
        /// Both of Diplomat's fast-track labels are on it.
        public var trackLabels: Bool
        /// Every issue it closes is a candidate: within its root's limit or taken over, and one
        /// Diplomat may act on; and it closes one, unless it is taken over itself.
        public var fixesCandidate: Bool
        /// The issues it would close that Diplomat did not read.
        public var closesUnwritable: [String]
        /// Not every check on the head was skipped.
        public var ciRan: Bool
        public var wasReady: Bool
        /// GitHub's `mergeStateStatus`.
        public var mergeState: String
        /// The commits its base branch has that its head lacks; nil when unread.
        public var behindBy: Int?
        /// Its base branch still has what its head shares with the base's tip as of the clear;
        /// nil when unread.
        public var baseKept: Bool?
        /// Its base branch has a merge queue, which `--admin` would skip.
        public var mergeQueue: Bool
        /// The `stopLabels` it carries.
        public var stopLabels: [String]
        /// The status checks its base branch requires, nil when unread; and those that passed
        /// on the head as required ones.
        public var requiredChecks: [String]?
        public var passedChecks: Set<String>
        /// Its base branch's rules: each active ruleset rule's type and each protection
        /// setting on, by GraphQL field name; nil when unread.
        public var baseRules: [String]?
        /// A commit is not signed and verified, or not read.
        public var unsignedCommits: Bool
        /// The `gh pr merge` flag it would merge with.
        public var mergeFlag: String
        /// The operator took it over: neither its rating nor its diff floor holds it.
        public var takenOver: Bool

        /// The fields after `ciState` default to what lets a PR merge.
        public init(state: String, author: String, isCrossRepository: Bool, baseRef: String,
                    defaultBranch: String, participants: [String?], participantsUnseen: Bool = false,
                    reviewDecision: String, unresolvedThreads: Int, rating: PipelineRating?,
                    floor: PipelineRating, mergeable: String, headSha: String, ciCommit: String,
                    ciState: String, operatorUntagged: Bool = false, reviewRequests: Int = 0,
                    foreignCommits: [String] = [], trackLabels: Bool = true, fixesCandidate: Bool = true,
                    closesUnwritable: [String] = [], ciRan: Bool = true, wasReady: Bool = false,
                    mergeState: String = "CLEAN", behindBy: Int? = 0, baseKept: Bool? = true, mergeQueue: Bool = false,
                    stopLabels: [String] = [],
                    requiredChecks: [String]? = [], passedChecks: Set<String> = [], baseRules: [String]? = [],
                    unsignedCommits: Bool = false, mergeFlag: String = "--squash", takenOver: Bool = false,
                    limit: PipelineRating = .low) {
            self.state = state
            self.author = author
            self.isCrossRepository = isCrossRepository
            self.baseRef = baseRef
            self.defaultBranch = defaultBranch
            self.participants = participants
            self.participantsUnseen = participantsUnseen
            self.reviewDecision = reviewDecision
            self.unresolvedThreads = unresolvedThreads
            self.rating = rating
            self.floor = floor
            self.limit = limit
            self.mergeable = mergeable
            self.headSha = headSha
            self.ciCommit = ciCommit
            self.ciState = ciState
            self.operatorUntagged = operatorUntagged
            self.reviewRequests = reviewRequests
            self.foreignCommits = foreignCommits
            self.trackLabels = trackLabels
            self.fixesCandidate = fixesCandidate
            self.closesUnwritable = closesUnwritable
            self.ciRan = ciRan
            self.wasReady = wasReady
            self.mergeState = mergeState
            self.behindBy = behindBy
            self.baseKept = baseKept
            self.mergeQueue = mergeQueue
            self.stopLabels = stopLabels
            self.requiredChecks = requiredChecks
            self.passedChecks = passedChecks
            self.baseRules = baseRules
            self.unsignedCommits = unsignedCommits
            self.mergeFlag = mergeFlag
            self.takenOver = takenOver
        }
    }

    /// Why a cleared PR is not merged.
    public enum Hold: Equatable, Sendable {
        case closed
        case notMine(String)
        case fork
        case notDefaultBase(String)
        case mergeQueue
        case baseRulesUnread
        case baseRules([String])
        case human(String)
        case participantsUnseen
        case operatorComment
        case reviewRequested(Int)
        case redrafted
        case foreignCommits(String)
        case changesRequested
        case threads(Int)
        case stopLabel(String)
        case offTrack
        case notAFix
        case closesUnwritable(String)
        case rated(PipelineRating?)
        case floor(PipelineRating)
        case conflicting
        case mergeabilityUnknown
        case behind
        case uncompared
        case baseRewritten
        case ciStale
        case ciPending
        case ciFailing(String)
        /// No hold above stands: it is marked ready, as CI may skip drafts, and merged once
        /// the CI holds below clear.
        case draft
        case ciMissing
        case ciSkipped
        case requiredUnread
        case requiredChecks([String])

        /// A stable spelling for the log.
        public var code: String {
            switch self {
            case .closed: return "closed"
            case .notMine: return "not-mine"
            case .fork: return "fork"
            case .notDefaultBase: return "base"
            case .mergeQueue: return "merge-queue"
            case .baseRulesUnread: return "base-rules-unread"
            case .baseRules: return "base-rules"
            case .human: return "human"
            case .participantsUnseen: return "participants-unseen"
            case .operatorComment: return "operator-comment"
            case .reviewRequested: return "review-requested"
            case .redrafted: return "redrafted"
            case .foreignCommits: return "foreign-commits"
            case .changesRequested: return "changes-requested"
            case .threads: return "threads"
            case .stopLabel: return "stop-label"
            case .offTrack: return "off-track"
            case .notAFix: return "not-a-fix"
            case .closesUnwritable: return "closes-unwritable"
            case .rated: return "rated"
            case .floor: return "floor"
            case .conflicting: return "conflicting"
            case .mergeabilityUnknown: return "mergeability-unknown"
            case .behind: return "behind"
            case .uncompared: return "uncompared"
            case .baseRewritten: return "base-rewritten"
            case .ciStale: return "ci-stale"
            case .ciPending: return "ci-pending"
            case .ciFailing: return "ci-failing"
            case .draft: return "draft"
            case .ciMissing: return "ci-missing"
            case .ciSkipped: return "ci-skipped"
            case .requiredUnread: return "required-unread"
            case .requiredChecks: return "required-checks"
            }
        }

        public var message: String {
            func pair(_ r: PipelineRating?) -> String {
                r.map { "\($0.risk.rawValue) risk, \($0.complexity.rawValue) complexity" } ?? "unrated"
            }
            switch self {
            case .closed: return "no longer open"
            case .notMine(let who): return "authored by @\(who.isEmpty ? "ghost" : who), not me"
            case .fork: return "comes from a fork"
            case .notDefaultBase(let base): return "targets \(base), not the default branch"
            case .mergeQueue: return "its base branch merges through a merge queue"
            case .baseRulesUnread: return "the rules on its base branch could not be read"
            case .baseRules(let rules):
                return rules.count == 1 ? "its base branch has a rule Diplomat does not check: \(rules[0])"
                    : "its base branch has rules Diplomat does not check: \(rules.joined(separator: ", "))"
            case .human(let who): return "@\(who.isEmpty ? "ghost" : who) has commented or reviewed"
            case .participantsUnseen: return "has more reviews or comments than one read lists"
            case .operatorComment: return "I commented on or reviewed it myself, not through Diplomat"
            case .reviewRequested(let n): return "waits on \(n) requested review\(n == 1 ? "" : "s")"
            case .redrafted: return "turned back into a draft after it was ready for review"
            case .foreignCommits(let who):
                return who.isEmpty ? "has commits by someone other than me" : "has commits by @\(who)"
            case .changesRequested: return "has changes requested"
            case .threads(let n): return "has \(n) unresolved review thread\(n == 1 ? "" : "s")"
            case .stopLabel(let label): return "carries the label \(label)"
            case .offTrack: return "lacks a fast-track label"
            case .notAFix: return "closes no issue, or one that is not a candidate Diplomat may act on"
            case .closesUnwritable(let what): return "would close \(what), which Diplomat did not read or may not write to"
            case .rated(let r): return "rated \(pair(r))"
            case .floor(let r): return "its diff allows no less than \(pair(r))"
            case .conflicting: return "conflicts with its base"
            case .mergeabilityUnknown: return "mergeability not computed yet"
            case .behind: return "is behind its base branch"
            case .uncompared: return "could not be compared with its base branch"
            case .baseRewritten: return "its base branch lost commits it had when it was cleared"
            case .ciStale: return "CI was read for an older commit"
            case .ciPending: return "CI still running"
            case .ciFailing(let state): return "CI \(state.lowercased())"
            case .draft: return "still a draft; it is marked ready first, then merged at a later sync"
            case .ciMissing: return "has no CI checks"
            case .ciSkipped: return "every CI check was skipped"
            case .requiredUnread: return "the checks its base branch requires could not be read"
            case .requiredChecks(let names):
                return names.count == 1 ? "the required check \(names[0]) has not passed"
                    : "the required checks \(names.joined(separator: ", ")) have not passed"
            }
        }
    }

    /// The hold on `c`, or nil when it may merge. The first broken rule wins: who the PR is
    /// and who has seen it, then what it changes, then what GitHub is still computing, so a
    /// PR that can never merge says why rather than "CI still running". A required check
    /// that never reported is missing from `ciState`'s rollup, so each must pass by name.
    public static func hold(_ c: Candidate, me: String) -> Hold? {
        if c.state != "open" && c.state != "draft" { return .closed }
        let mine = me.lowercased()
        if c.author.lowercased() != mine || mine.isEmpty { return .notMine(c.author) }
        if c.isCrossRepository { return .fork }
        if c.baseRef != c.defaultBranch || c.baseRef.isEmpty { return .notDefaultBase(c.baseRef) }
        if c.mergeQueue { return .mergeQueue }
        guard let rules = c.baseRules else { return .baseRulesUnread }
        let unchecked = rules.filter { !checks($0, c) }
        if !unchecked.isEmpty { return .baseRules(unchecked) }
        if let other = c.participants.first(where: { $0 != nil && $0!.lowercased() != mine }) {
            return .human(other ?? "")
        }
        if c.participantsUnseen { return .participantsUnseen }
        if c.operatorUntagged { return .operatorComment }
        if c.reviewRequests > 0 { return .reviewRequested(c.reviewRequests) }
        if c.state == "draft" && c.wasReady { return .redrafted }
        if let who = c.foreignCommits.first { return .foreignCommits(who) }
        if c.reviewDecision == "CHANGES_REQUESTED" { return .changesRequested }
        if c.unresolvedThreads > 0 { return .threads(c.unresolvedThreads) }
        if let label = c.stopLabels.first { return .stopLabel(label) }
        if !c.trackLabels { return .offTrack }
        if let held = closes(c.fixesCandidate, c.closesUnwritable) { return held }
        if !c.takenOver && c.rating?.fits(c.limit) != true { return .rated(c.rating) }
        if !c.takenOver && !c.floor.floorFits(c.limit) { return .floor(c.floor) }
        if c.mergeable == "CONFLICTING" { return .conflicting }
        if c.mergeable != "MERGEABLE" || ["", "UNKNOWN"].contains(c.mergeState) { return .mergeabilityUnknown }
        // `--admin` merges a PR behind its base without testing it against the base; GitHub
        // says BEHIND only of a base that requires branches to be up to date.
        if c.mergeState == "BEHIND" || c.behindBy ?? 0 > 0 { return .behind }
        if c.behindBy == nil { return .uncompared }
        // A base force-pushed back reads not behind, yet the head still has the commits it dropped.
        guard let kept = c.baseKept else { return .uncompared }
        if !kept { return .baseRewritten }
        if c.ciCommit != c.headSha { return .ciStale }
        switch c.ciState {
        case "SUCCESS", "": break
        case "PENDING", "EXPECTED": return .ciPending
        default: return .ciFailing(c.ciState)
        }
        if c.state == "draft" { return .draft }
        if c.ciState.isEmpty { return .ciMissing }
        if !c.ciRan { return .ciSkipped }
        guard let required = c.requiredChecks else { return .requiredUnread }
        let missing = required.filter { !c.passedChecks.contains($0) }
        if !missing.isEmpty { return .requiredChecks(missing) }
        return nil
    }

    /// The hold on what a PR would close, nil when that is only candidates.
    static func closes(_ fixesCandidate: Bool, _ unwritable: [String]) -> Hold? {
        if !fixesCandidate { return .notAFix }
        return unwritable.isEmpty ? nil : .closesUnwritable(unwritable.joined(separator: ", "))
    }

    /// Whether `hold` checks `rule`, or it is the review requirement `--admin` exists to
    /// skip: `--admin` would bypass any other.
    static func checks(_ rule: String, _ c: Candidate) -> Bool {
        switch rule {
        case "PULL_REQUEST", "REQUIRED_STATUS_CHECKS", "NON_FAST_FORWARD", "DELETION", "CREATION": return true
        case "REQUIRED_LINEAR_HISTORY", "requiresLinearHistory": return c.mergeFlag != "--merge"
        // GitHub cannot sign the commits a rebase merge makes.
        case "REQUIRED_SIGNATURES", "requiresCommitSignatures": return c.mergeFlag != "--rebase" && !c.unsignedCommits
        default: return false
        }
    }
}
