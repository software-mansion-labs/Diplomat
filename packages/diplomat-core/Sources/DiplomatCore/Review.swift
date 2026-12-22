import Foundation

/// One level of a prompt's rigor ladder, hydrated from a shared asset — the review
/// ladder in `assets/review.json`, the Fix-issues one in `assets/issues.json`.
public struct PromptDepth: Identifiable {
    public let id: String
    public let title: String
    public let blurb: String
    public let fragment: String
    /// What this depth adds on a branch we fix, appended only when we may actually
    /// commit. `nil` where it adds nothing, and on ladders with no such split (the
    /// issue one, whose delivery is a toggle).
    public let onBranch: String?

    public init(id: String, title: String, blurb: String, fragment: String, onBranch: String? = nil) {
        self.id = id
        self.title = title
        self.blurb = blurb
        self.fragment = fragment
        self.onBranch = onBranch
    }

    /// The level `id` names, falling back to the ladder's default and then to its
    /// first — so a depth id that no longer exists (a renamed level, a config saved
    /// by an older build) still resolves to a real fragment instead of an empty one.
    static func resolve(_ all: [PromptDepth], id: String, defaultID: String) -> PromptDepth {
        if let match = all.first(where: { $0.id == id }) { return match }
        if let def = all.first(where: { $0.id == defaultID }) { return def }
        return all.first ?? PromptDepth(id: "", title: "", blurb: "", fragment: "")
    }

    /// A ladder's levels, each one that `extends` another carrying that level's text
    /// ahead of its own.
    static func ladder(_ entries: [CoreAssets.DepthEntry]) -> [PromptDepth] {
        func join(_ parts: String?...) -> String? {
            let text = parts.compactMap { $0 }
            return text.isEmpty ? nil : text.joined(separator: " ")
        }
        var out: [PromptDepth] = []
        for e in entries {
            let base = out.first { $0.id == e.extends }
            out.append(PromptDepth(id: e.id, title: e.title, blurb: e.blurb,
                                   fragment: join(base?.fragment, e.fragment) ?? "",
                                   onBranch: join(base?.onBranch, e.onBranch)))
        }
        return out
    }
}

/// Read-only access to the review-prompt model in `assets/review.json`.
public enum ReviewCatalog {
    public static func depths() -> [PromptDepth] {
        guard let r = try? CoreAssets.review() else { return [] }
        return PromptDepth.ladder(r.depths)
    }
    public static func defaultDepthID() -> String {
        (try? CoreAssets.review())?.defaultDepth ?? depths().first?.id ?? ""
    }
    public static func depth(id: String) -> PromptDepth {
        PromptDepth.resolve(depths(), id: id, defaultID: defaultDepthID())
    }
}

/// Who authored a specific PR under review, when known. Selects the prompt (fix-on-
/// branch vs review-only vs author-gated) and which action toggles even apply.
/// Raw values are the wire spelling the `build-prompt` CLI reads and the Python twin's
/// `SpecificAuthor` writes, so the one vocabulary covers the config in memory, the
/// payload between the front-ends, and a config a front-end stores (a queued review
/// keeps the whole config until it is dispatched).
public enum SpecificAuthor: String, Equatable, Codable {
    case unknown   // specific PR, author not polled yet / poll failed — offer everything
    case mine      // fix on the branch (CASE A)
    case theirs    // review only (CASE B)
}

/// Everything the Review-PRs wizard collects, plus the logic that turns it into
/// the prompt handed to a fresh `claude` session. Pure value type — the prompt
/// text comes from `assets/review.json`, plus `pipeline.json` for a fast-track review
/// and `gitlab.json` for a GitLab repo; only the assembly order/conditions live
/// here, shared verbatim with the Linux front-end. The one thing `buildPrompt`
/// looks up off the machine is which model the agent runs on (`AgentModel`),
/// which the attribution tag names.
public struct ReviewConfig: Codable, Equatable {
    /// Whose PRs we review — the same axis the Resolve-conflicts wizard uses.
    public typealias Target = PRTarget

    public var depth: String          // depth id; "" -> default
    public var target: Target
    public var username: String
    /// The authenticated viewer login (from the Store), used as the @handle for "mine".
    public var me: String

    public var markReady: Bool        // mark perfectly-clean PRs ready for review
    public var leaveReviews: Bool     // formal review — for OTHERS' PRs (and a specific PR)
    /// May post on, and resolve, threads and comments others started; off, the prompt
    /// forbids it (`blocks.ownThreadsOnly`). Stored as `othersThreads`: a queued config
    /// without that key reads as off.
    public var replyToReviews: Bool {
        get { othersThreads == true }
        set { othersThreads = newValue }
    }
    private var othersThreads: Bool?

    public var includeDrafts: Bool
    public var includeReady: Bool
    public var specificPR: String

    /// The local checkouts besides the home repo that a pasted link may name
    /// (Settings → Other checkouts). Optional so a queued config stored without it decodes.
    public var localRepos: [PRRef.LocalRepo]?

    /// The repo a bare number and a sweep target, and where the agent works: nil for
    /// `assets/config.json`'s repo in the default repo root.
    public var home: PRRef.LocalRepo?

    /// The "final pass" escalation: a culminating full-E2E verdict pass. Off by default.
    public var finalPass: Bool

    /// The review-request monitor may submit a verdict at its selected depth.
    /// Optional so previously queued manual reviews retain their final E2E pass.
    public var automaticVerdict: Bool?

    /// Soft-approve: when a review-only PR comes back perfectly clean, submit a COMMENT
    /// review whose body is a friendly "ran the sweep, all clean, thanks for contributing"
    /// — but NEVER an APPROVE action. On by default. Independent of `finalPass`; when `finalPass` submits a real
    /// verdict it takes precedence and this is moot.
    public var softApprove: Bool

    /// For a specific PR: whether it's mine, someone else's, or not yet determined. The
    /// wizard polls the PR's author and sets this; `forPR` and the monitors set it
    /// directly. Ignored unless single-PR.
    public var specificAuthor: SpecificAuthor

    /// A single PR of mine on the pipeline's fast track (read only with `specificAuthor`
    /// `.mine`): reviewed until clean and marked so, never marked ready. Optional so a
    /// queued config stored without it decodes.
    public var fastTrack: Bool?

    public init(depth: String = "", target: Target = .mine, username: String = "",
                me: String = "", markReady: Bool = true, leaveReviews: Bool = true,
                replyToReviews: Bool = false, includeDrafts: Bool = true,
                includeReady: Bool = true, specificPR: String = "", finalPass: Bool = false,
                softApprove: Bool = true, specificAuthor: SpecificAuthor = .unknown,
                fastTrack: Bool? = nil) {
        self.depth = depth.isEmpty ? ReviewCatalog.defaultDepthID() : depth
        self.target = target
        self.username = username
        self.me = me
        self.markReady = markReady
        self.leaveReviews = leaveReviews
        self.othersThreads = replyToReviews
        self.includeDrafts = includeDrafts
        self.includeReady = includeReady
        self.specificPR = specificPR
        self.finalPass = finalPass
        self.softApprove = softApprove
        self.specificAuthor = specificAuthor
        self.fastTrack = fastTrack
    }

    /// The @handle whose PRs we go through (empty in single-PR mode).
    public var authorHandle: String {
        switch target {
        case .mine:
            return me.isEmpty ? "me" : me
        case .someone:
            let u = username.trimmingCharacters(in: .whitespaces)
            return u.isEmpty ? "" : u
        case .specific:
            return ""
        }
    }

    /// The review disposition: mine (fix on branch) or theirs (review only). For a
    /// whose-PRs sweep it follows the target; for a specific PR it's the polled author.
    /// `.unknown` (specific, author still pending) offers every toggle, gated prompt.
    public var disposition: SpecificAuthor {
        switch target {
        case .mine: return .mine
        case .someone: return .theirs
        case .specific: return specificAuthor
        }
    }
    // Which action toggles apply. Mine-only toggles (mark-ready, reply-to-threads) hide
    // for theirs; theirs-only toggles (formal review, final verdict) hide for mine.
    // `.unknown` (author pending) leaves all four visible.
    public var canMarkReady: Bool { disposition != .theirs }
    public var canLeaveReviews: Bool { disposition != .mine }
    public var canReplyToReviews: Bool { disposition != .theirs }
    public var canFinalPass: Bool { disposition != .mine }
    // Soft-approve is a reviewer's courtesy on someone else's PR — never on my own work
    // (I don't thank myself for contributing), so it follows the same gate as the verdict.
    public var canSoftApprove: Bool { disposition != .mine }
    public var effMarkReady: Bool { markReady && canMarkReady }
    public var effLeaveReviews: Bool { leaveReviews && canLeaveReviews }
    public var effReplyToReviews: Bool { replyToReviews && canReplyToReviews }
    public var effFinalPass: Bool { finalPass && canFinalPass }
    public var effVerdict: Bool { (finalPass || automaticVerdict == true) && canFinalPass }
    // A real verdict (finalPass) outranks a soft approval — when we're submitting APPROVE /
    // request-changes there's no separate soft-approve review.
    public var effSoftApprove: Bool { softApprove && canSoftApprove && !effVerdict }

    /// Review exactly one PR by number/URL instead of a whose-PRs sweep.
    public var isSinglePR: Bool { target == .specific }

    /// Reviewing someone else's PRs: a hard look-don't-touch mode. We never
    /// commit or push to their branch, so the no-commit guard goes in and the
    /// commit-authoring guidance stays out. (A specific PR may be mine, so it is
    /// deliberately NOT review-only.)
    public var isReviewOnly: Bool { target == .someone }

    /// The repo this run works in: the listed checkout a single-item link named, else
    /// the home repo. A sweep never reads the single-item field, so text left in it
    /// can't retarget one.
    public var targetRepo: (owner: String, repo: String) {
        if isSinglePR, let local = prRef.repo { return (local.owner, local.repo) }
        return PRRef.LocalRepo.coordinates(home: home)
    }

    /// Where the agent works when that is not the default repo root: the listed checkout
    /// `targetRepo` came from, else the home's, or nil.
    public var checkout: String? { (isSinglePR ? prRef.repo?.path : nil) ?? home?.path }

    /// The repo `targetRepo` names, nil for `assets/config.json`'s.
    public var targetLocal: PRRef.LocalRepo? { (isSinglePR ? prRef.repo : nil) ?? home }

    /// The single-PR field parsed as a number / URL / `owner/repo#n` shorthand,
    /// checked against the home repo, then `localRepos`.
    public var prRef: PRRef {
        let (owner, repo) = PRRef.LocalRepo.coordinates(home: home)
        return PRRef.parse(specificPR, owner: owner, repo: repo,
                           host: PRRef.LocalRepo.host(home: home), also: localRepos ?? [])
    }

    public var isValid: Bool {
        if isSinglePR { return prRef.isValid }
        // A whose-PRs sweep needs a handle and at least one PR-state box ticked.
        return !authorHandle.isEmpty && (includeDrafts || includeReady)
    }

    /// The login whose open PRs this sweep expands into one queued review each, or ""
    /// when there is nothing to expand (a single PR, or my own PRs before the viewer
    /// login has resolved).
    ///
    /// Not `authorHandle`, which falls back to the literal "me" for the prompt to
    /// address: matched against real PR authors that would sweep whatever the account
    /// called "me" has open.
    public var sweepAuthor: String {
        switch target {
        case .mine: return me.trimmingCharacters(in: .whitespaces)
        case .someone: return username.trimmingCharacters(in: .whitespaces)
        case .specific: return ""
        }
    }

    /// This sweep, narrowed to one of the PRs it covers — the config behind one queued
    /// review.
    ///
    /// Same depth and same action toggles, because they are what the operator chose;
    /// only the scope changes. The disposition comes from the sweep's own target rather
    /// than a fresh `gh` poll: a sweep already knows whose PRs it asked for, and polling
    /// per PR would be one shell-out apiece to re-learn it.
    public func forPR(_ number: Int) -> ReviewConfig {
        var out = self
        out.specificAuthor = disposition
        out.target = .specific
        out.specificPR = String(number)
        return out
    }

    /// The attribution tag every posted comment opens with, naming the model the agent
    /// about to run this prompt is on. Exactly one of the four builders below emits it,
    /// so the detection behind it happens once per prompt.
    private func diplomatTag(_ blocks: [String: String]) -> String? {
        blocks["diplomatTag"].map { AgentModel.fillTag($0, model: AgentModel.detected()) }
    }

    /// The diff this run reviews - the whole PR for a verdict pass, else what changed
    /// since an earlier review - and where the next review starts. The ref names the repo,
    /// as one checkout serves every repo its remotes name, lowercased so every run on a PR
    /// names the same one.
    private func reviewRange(_ blocks: [String: String], final: Bool) -> String {
        let (owner, repo) = targetRepo
        let ref = "\(owner)/\(repo)/\(isSinglePR ? prRef.numberString : "<number>")".lowercased()
        return [blocks[final ? "finalVerification" : "incrementalReviewRange"], blocks["recordReview"]]
            .compactMap { $0?.replacingOccurrences(of: "{ref}", with: ref) }.joined(separator: " ")
    }

    /// How a review on someone else's PR is built, whenever this run may submit one, and
    /// whether its findings go in it — they do under the verdict pass, which posts them
    /// with its verdict. Nothing on my own PRs, which get no review.
    private func reviewBlocks(_ blocks: [String: String]) -> [String] {
        guard canLeaveReviews else { return [] }
        var out: [String] = []
        if effLeaveReviews || effSoftApprove || effVerdict, let b = blocks["reviewLifecycle"] {
            out.append(b)
        }
        if let b = blocks[effLeaveReviews || effVerdict ? "leaveReviews" : "noReviews"] {
            out.append(b)
        }
        return out
    }

    /// How a review of someone else's PR closes: the verdict (manual final pass or
    /// automatic policy), else the soft approval, else with `silent` the call left to me.
    private func verdictClose(_ blocks: [String: String], silent: Bool = false) -> String? {
        if effVerdict, let b = blocks["finalPass"] { return b }
        return effSoftApprove ? blocks["softApprove"] : silent ? blocks["noVerdict"].map(fill) : nil
    }

    /// The rule keeping this run off threads others started, unless it may answer them.
    private func ownThreadsOnly(_ blocks: [String: String]) -> String? {
        replyToReviews ? nil : blocks["ownThreadsOnly"].map(fill)
    }

    /// A single-PR block with its placeholders filled.
    private func fill(_ s: String) -> String {
        let (owner, repo) = targetRepo
        return s.replacingOccurrences(of: "{pr}", with: prRef.numberString)
            .replacingOccurrences(of: "{owner}", with: owner)
            .replacingOccurrences(of: "{repo}", with: repo)
            .replacingOccurrences(of: "{me}", with: me.isEmpty ? "me" : me)
    }

    private func prKind(_ scope: [String: String]) -> String {
        switch (includeDrafts, includeReady) {
        case (true, true):  return scope["prKindBoth"] ?? ""
        case (true, false): return scope["prKindDrafts"] ?? ""
        default:            return scope["prKindReady"] ?? ""
        }
    }

    public func buildPrompt() -> String {
        let review = try? CoreAssets.review()
        let scope = review?.scope ?? [:]
        let blocks = review?.blocks ?? [:]
        let (owner, repo) = targetRepo

        // A specific PR may be mine OR someone else's — which decides whether the agent
        // may touch the branch. When we know the author emit the mine-only / review-only
        // prompt directly; otherwise (author still pending) fall back to the author-gated
        // CASE A/B prompt.
        if isSinglePR {
            switch specificAuthor {
            case .mine:
                return buildKnownMinePrompt(review: review, scope: scope, blocks: blocks)
            case .theirs:
                return buildKnownTheirsPrompt(review: review, scope: scope, blocks: blocks)
            case .unknown:
                return buildSpecificPrompt(review: review, scope: scope, blocks: blocks)
            }
        }

        var out: [String] = []

        let tmpl = target == .mine ? (scope["scopeMine"] ?? "") : (scope["scopeOther"] ?? "")
        let scopeText = tmpl
            .replacingOccurrences(of: "{prKind}", with: prKind(scope))
            .replacingOccurrences(of: "{handle}", with: authorHandle)
        out.append((scope["multi"] ?? "")
            .replacingOccurrences(of: "{scope}", with: scopeText)
            .replacingOccurrences(of: "{owner}", with: owner)
            .replacingOccurrences(of: "{repo}", with: repo))
        if let n = PRRef.LocalRepo.gitlabNote(targetLocal) { out.append(n) }

        // For someone else's PRs, frame the whole task as look-don't-touch up front.
        if isReviewOnly, let b = blocks["reviewOnly"] { out.append(b) }
        out.append(reviewRange(blocks, final: effFinalPass))
        let chosen = ReviewCatalog.depth(id: depth)
        if let b = blocks["premise"] { out.append(b) }
        out.append(chosen.fragment)
        // The depth's on-branch fix step only when we may actually commit — never
        // for someone else's branch, which we don't touch.
        if !isReviewOnly, let ob = chosen.onBranch, !ob.isEmpty { out.append(ob) }
        if let bar = blocks["bar"] { out.append(bar) }
        if effMarkReady, let b = blocks["markReady"] { out.append(b) }
        out += reviewBlocks(blocks)
        if effReplyToReviews, let b = blocks["reply"] { out.append(b) }
        if !isReviewOnly, let b = blocks["lowsMine"] { out.append(b) }
        // Commit-authoring guidance only when we might actually commit — never
        // for someone else's branch, which we don't touch.
        if !isReviewOnly, let b = blocks["noAttribution"] { out.append(b) }
        if let b = verdictClose(blocks) { out.append(b) }
        if let b = ownThreadsOnly(blocks) { out.append(b) }
        // Every comment/review this run posts carries the Diplomat attribution tag.
        if let b = diplomatTag(blocks) { out.append(b) }

        return out.joined(separator: "\n\n")
    }

    /// The single-PR prompt for a PR we ALREADY know is mine: no author poll, no
    /// CASE A/B — just the mine-only disposition (review approach + bar + fix-on-branch,
    /// with reply/mark-ready gated by their toggles).
    private func buildKnownMinePrompt(review: CoreAssets.Review?, scope: [String: String],
                                      blocks: [String: String]) -> String {
        let specific = review?.specific ?? [:]
        let chosen = ReviewCatalog.depth(id: depth)
        var out: [String] = []
        out.append(fill(scope["single"] ?? ""))
        if let n = PRRef.LocalRepo.gitlabNote(targetLocal) { out.append(n) }
        out.append(fill(specific["mineOnly"] ?? ""))
        // First and foremost: screen + verify + fix/dismiss every reviewer finding
        // already on the PR, BEFORE the agent's own review.
        out.append(fill(specific["reviewerFindingsFirst"] ?? ""))
        out.append(reviewRange(blocks, final: false))
        if let b = blocks["premise"] { out.append(b) }
        out.append(chosen.fragment)
        if let bar = blocks["bar"] { out.append(bar) }
        if let ob = chosen.onBranch, !ob.isEmpty { out.append(ob) }
        if effMarkReady && fastTrack != true, let b = blocks["markReady"] { out.append(b) }
        if let b = blocks["noAttribution"] { out.append(b) }
        if let b = blocks["lowsMine"] { out.append(b) }
        if fastTrack == true, let pipeline = try? CoreAssets.pipeline(), let b = pipeline.blocks["fastTrack"] {
            let (owner, repo) = targetRepo
            out.append(CommsText.fill(b, ["owner": owner, "repo": repo, "pr": prRef.numberString,
                                          "cleanMarker": pipeline.cleanMarker]))
        }
        // No final verdict for my own PR — I don't approve my own work. The reviewer-
        // findings block above already covers others' threads (so the separate reply
        // block is redundant here).
        if let b = ownThreadsOnly(blocks) { out.append(b) }
        // Thread replies this run posts carry the Diplomat attribution tag.
        if let b = diplomatTag(blocks) { out.append(b) }
        return out.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// The single-PR prompt for a PR we ALREADY know is someone else's: no author poll,
    /// no CASE A/B — the review-only, hands-off disposition directly (a formal review
    /// whenever one is to be posted, never touching the branch).
    private func buildKnownTheirsPrompt(review: CoreAssets.Review?, scope: [String: String],
                                        blocks: [String: String]) -> String {
        let specific = review?.specific ?? [:]
        let chosen = ReviewCatalog.depth(id: depth)
        var out: [String] = []
        out.append(fill(scope["single"] ?? ""))
        if let n = PRRef.LocalRepo.gitlabNote(targetLocal) { out.append(n) }
        out.append(blocks["reviewOnly"] ?? "")
        out.append(reviewRange(blocks, final: effFinalPass))
        if let b = blocks["premise"] { out.append(b) }
        out.append(chosen.fragment)
        if let bar = blocks["bar"] { out.append(bar) }
        out += reviewBlocks(blocks)
        out.append(fill(specific["otherNoMarkReady"] ?? ""))
        if let b = verdictClose(blocks, silent: true) { out.append(b) }
        if let b = ownThreadsOnly(blocks) { out.append(b) }
        // Every review/comment this run posts carries the Diplomat attribution tag.
        if let b = diplomatTag(blocks) { out.append(b) }
        return out.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// The single-PR (Specific PR) prompt. Because the PR may be mine or someone
    /// else's — and that decides whether the branch may be touched — this prompt
    /// tells the agent to poll the author first, then split into two mutually
    /// exclusive cases: CASE A (mine → fix on the branch, mark clean ready, reply,
    /// no AI attribution) and CASE B (theirs → review only, never touch the branch,
    /// leave a formal review, and explicitly DO NOT mark it ready). The action
    /// sub-blocks are gated by the same toggles the wizard exposes.
    private func buildSpecificPrompt(review: CoreAssets.Review?, scope: [String: String],
                                     blocks: [String: String]) -> String {
        let specific = review?.specific ?? [:]
        let chosen = ReviewCatalog.depth(id: depth)

        var out: [String] = []
        out.append(fill(scope["single"] ?? ""))
        if let n = PRRef.LocalRepo.gitlabNote(targetLocal) { out.append(n) }
        out.append(fill(specific["determineAuthor"] ?? ""))
        // The review work itself is the same regardless of author; only the
        // disposition differs, so everything both cases share comes before the split
        // and CASE B is the last section: whatever follows its header is CASE B's alone.
        out.append(reviewRange(blocks, final: false))
        if let b = blocks["premise"] { out.append(b) }
        out.append(chosen.fragment)
        if let bar = blocks["bar"] { out.append(bar) }
        if let b = diplomatTag(blocks) { out.append(b) }
        if let b = ownThreadsOnly(blocks) { out.append(b) }

        // CASE A — it's mine: fix it on the branch.
        out.append(fill(specific["mineHeader"] ?? ""))
        if let ob = chosen.onBranch, !ob.isEmpty { out.append(ob) }
        if effMarkReady, let b = blocks["markReady"] { out.append(b) }
        if effReplyToReviews, let b = blocks["reply"] { out.append(b) }
        if let b = blocks["lowsMine"] { out.append(b) }
        if let b = blocks["noAttribution"] { out.append(b) }

        // CASE B — it's someone else's: review only, hands off the branch.
        out.append(fill(specific["otherHeader"] ?? ""))
        out.append(blocks["reviewOnly"] ?? "")
        // A verdict pass widens the shared range to the whole PR, which only CASE B takes.
        if effFinalPass { out.append(blocks["finalVerification"] ?? "") }
        out += reviewBlocks(blocks)
        out.append(fill(specific["otherNoMarkReady"] ?? ""))
        if let b = verdictClose(blocks) { out.append(b) }

        return out.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// Decides whether an auto-dispatched review of a review-requested PR may carry the
/// "final pass + verdict" escalation, or must stay comments-only. Pure & data-light so
/// it's unit-testable and shared verbatim with any front-end. Each flag independently
/// withholds the verdict for one class of PR; every flag defaults ON, matching the
/// intended policy: SKILL / installer / community PRs get comments only, all else a verdict.
public struct VerdictPolicy: Equatable {
    /// Withhold the verdict when the PR changes a SKILL file.
    public var withholdOnSkill: Bool
    /// Withhold the verdict when the PR changes the installer/CLI.
    public var withholdOnInstaller: Bool
    /// Withhold the verdict when the PR's author is outside the org (a community PR).
    public var withholdOnCommunity: Bool

    public init(withholdOnSkill: Bool = true, withholdOnInstaller: Bool = true,
                withholdOnCommunity: Bool = true) {
        self.withholdOnSkill = withholdOnSkill
        self.withholdOnInstaller = withholdOnInstaller
        self.withholdOnCommunity = withholdOnCommunity
    }

    /// Author associations trusted enough for an auto-verdict; anything else is "community".
    /// Data-driven from `assets/filters.json` (shared with every front-end, like the other
    /// filter constants); the fallback matches the long-standing gate (org members,
    /// maintainers, established contributors).
    public static let trustedAssociations: Set<String> = {
        if let list = (try? CoreAssets.filters())?.trustedAssociations, !list.isEmpty {
            return Set(list.map { $0.uppercased() })
        }
        return ["OWNER", "MEMBER", "COLLABORATOR", "CONTRIBUTOR"]
    }()

    public static func isCommunity(_ authorAssociation: String) -> Bool {
        !trustedAssociations.contains(authorAssociation.uppercased())
    }

    /// Human-readable reasons the verdict is withheld for this PR under this policy.
    /// Empty ⇒ the verdict is allowed.
    public func withholdReasons(files: [String], authorAssociation: String) -> [String] {
        var reasons: [String] = []
        if withholdOnSkill, files.contains(where: Filters.isSkillFile) {
            reasons.append("touches a SKILL")
        }
        if withholdOnInstaller, files.contains(where: Filters.isInstallerFile) {
            reasons.append("touches the installer")
        }
        if withholdOnCommunity, VerdictPolicy.isCommunity(authorAssociation) {
            reasons.append("community PR")
        }
        return reasons
    }

    /// The final-pass verdict is allowed only when no enabled suppressor matches.
    public func allowsVerdict(files: [String], authorAssociation: String) -> Bool {
        withholdReasons(files: files, authorAssociation: authorAssociation).isEmpty
    }
}

/// Which PR authors the review-requests monitor may act on at all.
///
/// The ban list answers "never this person"; this answers "only these people", and
/// the two are read in that order — a listed author who is also banned is still not
/// reviewed. It is stored as the raw line the operator typed rather than a parsed
/// list, so what they edit is what is kept and `parse` is the one reader.
///
/// **Empty means everyone.** The list narrows; an applet never told otherwise
/// auto-reviews exactly what it always did.
///
/// Python twin: `parse_author_allowlist` / `author_allowed` in `autofix.py`.
public enum AuthorAllowlist {
    /// The logins in one operator-typed line: comma- or whitespace-separated, a
    /// leading `@` optional. A login repeated in another case is kept once — GitHub
    /// logins are case-insensitive, so two spellings are one person.
    public static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for field in text.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            let login = field.drop(while: { $0 == "@" })
            guard !login.isEmpty, seen.insert(login.lowercased()).inserted else { continue }
            out.append(String(login))
        }
        return out
    }

    /// Whether this author's PR may be auto-reviewed. A non-empty list is closed, so
    /// an author GitHub could not name — a deleted account reaches the monitor as
    /// `""` — falls outside it.
    public static func allows(_ login: String, in list: [String]) -> Bool {
        guard !list.isEmpty else { return true }
        let l = login.lowercased()
        return list.contains { $0.lowercased() == l }
    }
}

/// One row of the auto-review depth table: PRs by `login` are reviewed at `depth`.
/// A `nil` login is me, whoever that is in the repo under review; `""` is a row
/// whose login is not typed yet, and names nobody. `id` tells rows apart in an editor;
/// it is neither stored nor compared.
public struct AutoReviewOverride: Codable, Equatable, Identifiable {
    public let id = UUID()
    public var login: String?
    public var depth: String

    public init(login: String?, depth: String) {
        self.login = login
        self.depth = depth
    }

    private enum CodingKeys: String, CodingKey { case login, depth }

    public static func == (a: Self, b: Self) -> Bool { a.login == b.login && a.depth == b.depth }
}

/// The depth an auto-review runs at: that of the first table row naming the PR's
/// author, else the operator's default. Logins compare case-insensitively, a
/// leading `@` off.
///
/// Python twin: `AutoReviewOverride` / `auto_review_depth` in `autofix.py`.
public enum AutoReviewDepth {
    public static let defaultDepth = "standard"
    public static let seed = [AutoReviewOverride(login: nil, depth: "max")]

    public static func resolve(author: String, me: String, overrides: [AutoReviewOverride],
                               otherwise: String) -> String {
        let who = author.lowercased()
        guard !who.isEmpty else { return otherwise }
        let row = overrides.first { row in
            let login = row.login.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "@" })
            }
            return (login.map(String.init) ?? me).lowercased() == who
        }
        return row?.depth ?? otherwise
    }
}
