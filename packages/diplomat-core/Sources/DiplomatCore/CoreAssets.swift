import Foundation

/// Loader for the shared, language-neutral files in this package's `assets/` — the
/// single source of truth shared verbatim with the Linux (Qt6/PySide6) front-end.
/// Nothing here is UI- or platform-specific; it just resolves the `assets/`
/// directory and decodes the JSON / GraphQL files.
public enum CoreAssets {

    public struct CoreError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    // MARK: - Decoded shapes

    public struct Config: Decodable {
        public let owner: String
        public let repo: String
        /// See `DiskFloor`. Nil when absent or not a number: a bad floor drops only the
        /// floor, as it does in `diskfloor.floor`, and leaves the repo coordinates read.
        public let minFreeDiskGiB: Double?
        /// See `MemoryFloor`; read as `minFreeDiskGiB` is.
        public let minFreeMemoryPct: Double?
        public let memoryStopPct: Double?

        private enum CodingKeys: String, CodingKey {
            case owner, repo, minFreeDiskGiB, minFreeMemoryPct, memoryStopPct
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            owner = try c.decode(String.self, forKey: .owner)
            repo = try c.decode(String.self, forKey: .repo)
            minFreeDiskGiB = try? c.decodeIfPresent(Double.self, forKey: .minFreeDiskGiB)
            minFreeMemoryPct = try? c.decodeIfPresent(Double.self, forKey: .minFreeMemoryPct)
            memoryStopPct = try? c.decodeIfPresent(Double.self, forKey: .memoryStopPct)
        }
    }

    public struct CatalogFile: Decodable {
        public let tools: [CatalogEntry]
    }

    public struct CatalogEntry: Decodable {
        public let id: String
        public let title: String
        public let subtitle: String
        public let sfSymbol: String
        public let emoji: String
        public let color: String
        public let colorHex: String
    }

    public struct Filters: Decodable {
        public let skillSuffix: String
        public let installerPrefixes: [String]
        public let team: [String]
        public let orgAssociations: [String]
        public let staleReadyDays: Int
        public let approvedDecision: String
        /// Author associations trusted enough for an auto-review verdict; absent in
        /// older files (optional so they still decode) — `VerdictPolicy` falls back.
        public let trustedAssociations: [String]?
    }

    /// One entry of a `depths` ladder, in whichever prompt model carries one.
    public struct DepthEntry: Decodable {
        public let id: String
        public let title: String
        public let blurb: String
        public let fragment: String
        // What this depth adds on a branch we fix. Only emitted when we may
        // actually commit (our own PRs / a specific PR); never used for
        // someone else's PRs.
        public let onBranch: String?
        // An earlier level of the same ladder whose fragment and onBranch this
        // one's own text extends.
        public let extends: String?
    }

    public struct Review: Decodable {
        public let defaultDepth: String
        public let depths: [DepthEntry]
        public let scope: [String: String]
        public let blocks: [String: String]
        /// The author-conditional sub-blocks used only by the single-PR (Specific
        /// PR) path, where the PR may be mine or someone else's. See `_specificComment`.
        public let specific: [String: String]
    }

    public struct Conflicts: Decodable {
        public let scope: [String: String]
        public let blocks: [String: String]
    }

    /// `ci.json`: the Fix-CI prompt.
    public struct CI: Decodable {
        public let scope: [String: String]
        public let blocks: [String: String]
        public let sharedComment: SharedComment
        /// `CIRead.sharedComment`'s text, naming one check or several.
        public struct SharedComment: Decodable {
            public let one: String
            public let many: String
        }
    }

    /// `command.json`: the prompt of the agent the operator's `!Diplomat` comments queue.
    public struct Command: Decodable {
        public let scope: [String: String]
        public let blocks: [String: String]
    }

    public struct SlackAsksModel: Decodable {
        public struct Queries: Decodable {
            public let phrase: CommsModel.Query
            public let emoji: CommsModel.Query
        }
        public struct Prompt: Decodable {
            public let intro, mine, context, part, injection, work, slack, rules, summary,
                       trailer, diplomatTag: String
        }
        public let phrase: String
        public let emoji: String
        public let takenReaction: String
        public let lookbackDays: Int
        public let maxSearchPages: Int
        public let maxReactionReads: Int
        public let contextMessages: Int
        public let maxQuoted: Int
        public let labelPrefix: String
        public let queries: Queries
        public let prompt: Prompt
    }

    public struct Issues: Decodable {
        public let defaultDepth: String
        public let depths: [DepthEntry]
        public let scope: [String: String]
        public let blocks: [String: String]
    }

    public struct Audit: Decodable {
        public let blocks: [String: String]
    }

    /// `gitlab.json`: what a prompt about a GitLab repository adds.
    public struct GitLabModel: Decodable {
        /// The paragraph after the opening task line; `{host}`, `{owner}`, `{repo}`.
        public let promptNote: String
    }

    /// The exception lists `AgentModel.displayName` consults when it turns a model id
    /// into the name the attribution tag wears. The rules themselves are in
    /// `AgentModel`; these are the parts no rule can derive.
    public struct Models: Decodable {
        /// Ids the rules cannot arrive at a name for, mapped to the name the tag wears.
        /// Optional so an assets dir older than the map — what a relocated
        /// `diplomat-core` may be pointed at — still decodes the three lists below.
        public let displayNames: [String: String]?
        /// Ids that name no single model, and so leave the tag with no model at all.
        public let ignore: [String]
        /// Leading id segments that name the vendor rather than the model.
        public let stripPrefixes: [String]
        /// Whole segments that are initialisms, which title-casing would mangle.
        public let acronyms: [String]
    }

    /// The Telemetry screen's model — the lookback ranges, the chart resolutions,
    /// the confidence level, and one entry per figure (title, blurb, glyph, tint).
    /// The arithmetic is `Telemetry`; this is only how it is presented, kept here so
    /// the two screens describe the same number the same way.
    public struct TelemetryModel: Decodable {
        public struct Range: Decodable {
            public let days: Int
            public let title: String
            /// How wide one bar of the finished-work chart is over this lookback.
            public let bucketHours: Double
        }
        public struct Series: Decodable {
            public let steps: Int
            public let bins: Int
        }
        public struct Confidence: Decodable {
            public let level: Double
            public let z: Double
            public let title: String
        }
        public struct Metric: Decodable {
            public let id: String
            public let title: String
            public let blurb: String
            public let unit: String
            public let emoji: String
            public let linuxGlyph: String
            public let sfSymbol: String
            public let colorHex: String
        }
        public let ledgerFile: String
        public let cursorFile: String
        public let sampleIntervalSecs: Double
        public let quotaFreshSamples: Double
        /// Line colours for the second Claude Code account on.
        public let accountColors: [String]
        public let retainDays: Double
        public let maxLedgerBytes: Int
        public let ranges: [Range]
        public let defaultRangeDays: Int
        public let series: Series
        public let confidence: Confidence
        public let minSample: Int
        public let metrics: [Metric]

        public func metric(_ id: String) -> Metric? { metrics.first { $0.id == id } }

        /// The bar width the finished-work chart uses over a `days` lookback. The
        /// screen only ever selects a range out of `ranges`, so the fallback is for a
        /// hand-edited asset alone. Twin of `telemetry.bucket_hours`.
        public func bucketHours(days: Int) -> Double {
            ranges.first { $0.days == days }?.bucketHours ?? 24
        }
    }

    /// The Comms (Slack watcher) model, `comms.json`.
    public struct CommsModel: Decodable {
        /// The arguments of one `slack_search_public_and_private` call, before filling.
        public struct Query: Decodable, Equatable, Sendable {
            public var keywords: [String]
            public var filters: String

            public init(keywords: [String] = [], filters: String = "") {
                self.keywords = keywords
                self.filters = filters
            }

            private enum CodingKeys: String, CodingKey { case keywords, filters }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                self.init(keywords: try c.decodeIfPresent([String].self, forKey: .keywords) ?? [],
                          filters: try c.decodeIfPresent(String.self, forKey: .filters) ?? "")
            }

            public func filled(_ values: [String: String]) -> Query {
                Query(keywords: keywords.map { CommsText.fill($0, values) },
                      filters: CommsText.fill(filters, values))
            }
        }
        public struct Queries: Decodable {
            public let dm: Query
            public let mention: Query
            public let thread: Query
            public let keyword: Query
            public let wildcard: Query
        }
        public struct Classifier: Decodable {
            /// The instructions' repository wording: `one` for a single watched
            /// repository, `many` for several, each value filled into `instructions`;
            /// `gitlab`'s replace some of them once a watched repository is on GitLab.
            public struct Repos: Decodable {
                /// Overrides of `one` for a GitLab project and of `many` when any watched
                /// repository is; `hostedGitHub`/`hostedGitLab` say where each of several is.
                public struct GitLab: Decodable {
                    public let one: [String: String]
                    public let many: [String: String]
                    public let hostedGitHub: String
                    public let hostedGitLab: String
                }
                public let one: [String: String]
                public let many: [String: String]
                public let gitlab: GitLab
            }
            public let instructions: String
            public let input: String
            public let contextLabel: String
            public let untriagedLabel: String
            public let messageLabel: String
            public let repos: Repos
        }
        public struct Investigate: Decodable {
            public let intro: String
            public let message: String
            /// One message of the conversation, after `message`.
            public let part: String
            public let work: String
            public let injection: String
            public let rules: String
            public let report: String
        }
        public let pollSecs: Int
        public let minPollSecs: Int
        public let maxPerTick: Int
        public let triageMaxChars: Int
        public let triageBudgetSecs: Double
        public let maxTargets: Int
        public let contextMessages: Int
        public let contextHours: Int
        public let indexLagSecs: Int
        public let seenLimit: Int
        public let searchCount: Int
        public let maxSearchPages: Int
        public let catchUpHours: Int
        public let httpTimeoutSecs: Double
        public let loginRefreshSecs: Int
        public let loginRefreshTimeoutSecs: Double
        public let slackBudgetSecs: Int
        public let maxProfileReads: Int
        public let model: String
        public let classifierTimeoutSecs: Double
        public let injectionSuspects: Int
        public let classifierRetrySecs: Double
        public let classifierRetryMaxSecs: Double
        public let classifierGiveUpSecs: Double
        public let maxLogBytes: Int
        public let labelSummaryMax: Int
        public let queries: Queries
        public let classifier: Classifier
        public let investigate: Investigate
        /// `classifier.schema` serialized with sorted keys, the exact `--json-schema`
        /// argument. Not decoded: it is free-form JSON.
        public internal(set) var schema: String = ""

        private enum CodingKeys: String, CodingKey {
            case pollSecs, minPollSecs, maxPerTick, triageMaxChars, triageBudgetSecs,
                 maxTargets, contextMessages, contextHours,
                 indexLagSecs, seenLimit, searchCount,
                 maxSearchPages, catchUpHours, httpTimeoutSecs, loginRefreshSecs,
                 loginRefreshTimeoutSecs, slackBudgetSecs, maxProfileReads, model, classifierTimeoutSecs,
                 injectionSuspects, classifierRetrySecs, classifierRetryMaxSecs,
                 classifierGiveUpSecs, maxLogBytes, labelSummaryMax, queries, classifier, investigate
        }
    }

    public struct PipelineModel: Decodable {
        public struct PerLevel: Decodable {
            public let low: String
            public let medium: String
            public let high: String

            public subscript(_ level: PipelineLevel) -> String {
                switch level {
                case .low: return low
                case .medium: return medium
                case .high: return high
                }
            }
        }
        public struct Labels: Decodable {
            public let risk: PerLevel
            public let complexity: PerLevel
            public let fastTrack: String
            public let cleared: String
            public let fractured: String
            /// The prefix of Diplomat's internal labels, kept in ratings.json, never on a tracker.
            public let meta: String
            /// Hex digits, for the labels Diplomat creates.
            public let color: String
            /// The most kept ratings a sync mirrors as labels, past the ones it rates.
            public let mirrorPerSync: Int
            /// The most PRs a sync reads again to put the fast-track label on.
            public let fastTrackPerSync: Int
        }
        /// Each level's definition.
        public struct Levels: Decodable {
            public let complexity: PerLevel
            public let risk: PerLevel
        }
        public struct Floor: Decodable {
            public internal(set) var maxFiles: Int
            public internal(set) var maxSourceFiles: Int
            public internal(set) var maxSourceLines: Int
            public internal(set) var maxTestLines: Int
            public let deniedDirs: [String]
            public let deniedFiles: [String]
            public let testDirs: [String]
            public let testFiles: [String]
        }
        public struct Rater: Decodable {
            public internal(set) var model: String
            public internal(set) var prModel: String
            public let timeoutSecs: Double
            public let asks: Int
            public let bodyChars: Int
            public let diffChars: Int
            public let wholeDiff: String
            public let instructions: [String]
        }
        public struct Fracture: Decodable {
            public let maxChildren: Int
            public let instructions: [String]
        }
        /// Linear's MCP server, which `LinearLogin` signs in to and `LinearMCP` calls.
        public struct LinearMCP: Decodable {
            public let url: String
            public let authorize: String
            public let token: String
            public let register: String
            public let revoke: String
            public let scope: String
            /// `{port}` stands for whichever of `ports` was free.
            public let redirect: String
            public let ports: [Int]
            public let signInSecs: Double
            public let refreshMarginSecs: Double
        }
        /// Page sizes of a root's read; `least` is the floor timeouts halve them down to.
        public struct GitHubPage: Decodable {
            public let issues: Int
            public let prs: Int
            public let least: Int
        }
        public let syncSecs: Int
        public let minSyncSecs: Int
        public let maxItems: Int
        public let maxEvents: Int
        public let maxLogBytes: Int
        public let httpTimeoutSecs: Double
        public let linearAPI: String
        public let linearMCP: LinearMCP
        public let linearMaxIssues: Int
        public let githubMaxItems: Int
        public let githubPage: GitHubPage
        public let labels: Labels
        /// Labels keeping an issue off the fast track, matched by `PipelineSync.triageForms`.
        public internal(set) var triageLabels: [String]
        /// Labels holding the item they are on, matched the same way.
        public internal(set) var stopLabels: [String]
        public let levels: Levels
        public internal(set) var floor: Floor
        /// The version of how ratings are made, kept with each one.
        public let scoring: Int
        public internal(set) var rater: Rater
        /// Each limit's inclusive `[least, most]` for a Settings override, keyed as in
        /// `PipelineSettings.Policy.limits`.
        public let settingsRanges: [String: [Int]]
        public let fracture: Fracture
        public struct MergeComment: Decodable {
            public let rated: String
            public let takenOver: String
        }
        public let blocks: [String: String]
        public let cleanMarker: String
        public let mergeComment: MergeComment
        /// How long a repo's update queue waits on the PR it last started the checks of.
        public let updateWaitSecs: Double
        /// The `--json-schema` arguments, filled by `loadPipeline`: free-form JSON, not decoded.
        public internal(set) var raterSchema: String = ""
        public internal(set) var fractureSchema: String = ""

        private enum CodingKeys: String, CodingKey {
            case syncSecs, minSyncSecs, maxItems, maxEvents, maxLogBytes, httpTimeoutSecs,
                 linearAPI, linearMCP, linearMaxIssues, githubMaxItems, githubPage, labels, triageLabels, stopLabels, levels, floor,
                 scoring, rater, settingsRanges, fracture, blocks, cleanMarker, mergeComment, updateWaitSecs
        }

        /// The labels that put a merged or closed item on the graph.
        public var all: Set<String> {
            Set(PipelineLevel.allCases.flatMap { [labels.risk[$0], labels.complexity[$0]] })
                .union([labels.fastTrack, labels.cleared, labels.fractured])
        }
    }

    // MARK: - Directory resolution

    /// Candidate locations for `assets/`, in priority order: an explicit override,
    /// the app bundle's Resources (the packaged `.app`), the working directory —
    /// both the package root and a checkout root — and last the package layout
    /// relative to this source file.
    ///
    /// The two working-directory candidates are what a *relocated* binary has:
    /// `diplomat-core` is built to be copied off the machine that compiled it (CI
    /// builds it once, statically, and hands it to another job), and for such a
    /// copy `#filePath` names a build tree that no longer exists. Without a cwd
    /// candidate matching how it is actually invoked, it finds nothing and every
    /// loader quietly falls back to its defaults — which is a wrong answer, not an
    /// error. Twin of `core._candidate_dirs` on the Python side.
    private static func candidateDirs() -> [URL] {
        var dirs: [URL] = []
        if let env = ProcessInfo.processInfo.environment["DIPLOMAT_CORE"] {
            dirs.append(URL(fileURLWithPath: PrivateFiles.expandingTilde(env)))
        }
        if let res = Bundle.main.resourceURL {
            dirs.append(res.appendingPathComponent("assets"))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        dirs.append(cwd.appendingPathComponent("assets"))
        dirs.append(cwd.appendingPathComponent("packages/diplomat-core/assets"))
        // diplomat-core/Sources/DiplomatCore/CoreAssets.swift -> the package root is three levels up.
        let here = URL(fileURLWithPath: #filePath)
        dirs.append(here.deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("assets"))
        return dirs
    }

    private static let resolvedDir: URL? = {
        let fm = FileManager.default
        for dir in candidateDirs() {
            if fm.fileExists(atPath: dir.appendingPathComponent("catalog.json").path) {
                return dir
            }
        }
        return nil
    }()

    public static func assetsDir() throws -> URL {
        guard let dir = resolvedDir else {
            let tried = candidateDirs().map { $0.path }.joined(separator: ", ")
            throw failed("could not locate the shared assets/ directory (tried: \(tried))")
        }
        return dir
    }

    // MARK: - Loaders (decoded once, cached)

    private static let failureLock = NSLock()
    private static var _firstFailure: String?

    /// The first asset load that failed in this process: most readers take assets with
    /// `try?`, so this is where that failure still shows.
    public static var firstFailure: String? {
        failureLock.lock(); defer { failureLock.unlock() }
        return _firstFailure
    }

    private final class Failures: @unchecked Sendable { var first: String? }
    @TaskLocal private static var buildFailures: Failures?

    /// `build`'s value, and the first asset load that failed while it ran: `firstFailure`
    /// for one build, in a process that loads assets for more than it.
    public static func firstFailure<T>(during build: () -> T) -> (value: T, failure: String?) {
        let failures = Failures()
        let value = $buildFailures.withValue(failures, operation: build)
        failureLock.lock(); defer { failureLock.unlock() }
        return (value, failures.first)
    }

    private static func failed(_ message: String) -> CoreError {
        failureLock.lock(); defer { failureLock.unlock() }
        if _firstFailure == nil { _firstFailure = message }
        if let failures = buildFailures, failures.first == nil { failures.first = message }
        return CoreError(message: message)
    }

    private static func loadJSON<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let url = try assetsDir().appendingPathComponent(name)
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(T.self, from: data)
        } catch let e as CoreError {
            throw e
        } catch {
            throw failed("failed to read \(url.path): \(error)")
        }
    }

    private static let _config = try? loadJSON("config.json", as: Config.self)
    private static let _catalog = try? loadJSON("catalog.json", as: CatalogFile.self)
    private static let _filters = try? loadJSON("filters.json", as: Filters.self)
    private static let _review = try? loadJSON("review.json", as: Review.self)
    private static let _conflicts = try? loadJSON("conflicts.json", as: Conflicts.self)
    private static let _ci = try? loadJSON("ci.json", as: CI.self)
    private static let _command = try? loadJSON("command.json", as: Command.self)
    private static let _slackAsks = try? loadJSON("slack-asks.json", as: SlackAsksModel.self)
    private static let _audit = try? loadJSON("audit.json", as: Audit.self)
    private static let _gitlab = try? loadJSON("gitlab.json", as: GitLabModel.self)
    private static let _issues = try? loadJSON("issues.json", as: Issues.self)
    private static let _models = try? loadJSON("models.json", as: Models.self)
    private static let _telemetry = try? loadJSON("telemetry.json", as: TelemetryModel.self)
    private static let _comms = try? loadComms()
    private static let _pipeline = try? loadPipeline()
    private static let _settings = try? loadJSON("settings.json", as: SettingsModel.self)

    private static func loadPipeline() throws -> PipelineModel {
        var model = try loadJSON("pipeline.json", as: PipelineModel.self)
        let url = try assetsDir().appendingPathComponent("pipeline.json")
        let root = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any]
        func schema(_ section: String) throws -> String {
            guard let schema = (root?[section] as? [String: Any])?["schema"] as? [String: Any],
                  JSONSerialization.isValidJSONObject(schema),
                  let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])
            else { throw failed("pipeline.json has no \(section).schema object") }
            return String(decoding: data, as: UTF8.self)
        }
        model.raterSchema = try schema("rater")
        model.fractureSchema = try schema("fracture")
        return model
    }

    private static func loadComms() throws -> CommsModel {
        var model = try loadJSON("comms.json", as: CommsModel.self)
        let url = try assetsDir().appendingPathComponent("comms.json")
        guard let root = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url)))
                  as? [String: Any],
              let schema = (root["classifier"] as? [String: Any])?["schema"] as? [String: Any],
              JSONSerialization.isValidJSONObject(schema),
              let data = try? JSONSerialization.data(withJSONObject: schema,
                                                     options: [.sortedKeys])
        else { throw failed("comms.json has no classifier.schema object") }
        model.schema = String(decoding: data, as: UTF8.self)
        return model
    }

    public static func config() throws -> Config {
        guard let c = _config else { return try loadJSON("config.json", as: Config.self) }
        return c
    }

    /// Repo coordinates from `config.json`, with the ONE hardcoded fallback the whole
    /// codebase shares. Every consumer must come through here — six call sites used to
    /// each carry their own copy of the fallback pair, so a retarget could half-apply.
    public static func repoCoordinates() -> (owner: String, repo: String) {
        let cfg = try? config()
        return (cfg?.owner ?? "software-mansion", cfg?.repo ?? "argent")
    }

    public static func catalog() throws -> [CatalogEntry] {
        guard let c = _catalog else { return try loadJSON("catalog.json", as: CatalogFile.self).tools }
        return c.tools
    }

    public static func filters() throws -> Filters {
        guard let f = _filters else { return try loadJSON("filters.json", as: Filters.self) }
        return f
    }

    public static func review() throws -> Review {
        guard let r = _review else { return try loadJSON("review.json", as: Review.self) }
        return r
    }

    public static func conflicts() throws -> Conflicts {
        guard let c = _conflicts else { return try loadJSON("conflicts.json", as: Conflicts.self) }
        return c
    }

    public static func ci() throws -> CI {
        guard let c = _ci else { return try loadJSON("ci.json", as: CI.self) }
        return c
    }

    public static func command() throws -> Command {
        guard let c = _command else { return try loadJSON("command.json", as: Command.self) }
        return c
    }

    public static func slackAsks() throws -> SlackAsksModel {
        guard let s = _slackAsks else { return try loadJSON("slack-asks.json", as: SlackAsksModel.self) }
        return s
    }

    public static func audit() throws -> Audit {
        guard let a = _audit else { return try loadJSON("audit.json", as: Audit.self) }
        return a
    }

    public static func gitlab() throws -> GitLabModel {
        guard let g = _gitlab else { return try loadJSON("gitlab.json", as: GitLabModel.self) }
        return g
    }

    public static func issues() throws -> Issues {
        guard let i = _issues else { return try loadJSON("issues.json", as: Issues.self) }
        return i
    }

    /// The model-naming exception lists from `models.json`, used to spell the model in
    /// the attribution tag every posted comment carries.
    public static func models() throws -> Models {
        guard let m = _models else { return try loadJSON("models.json", as: Models.self) }
        return m
    }

    /// The Telemetry screen's model from `telemetry.json`, shared verbatim with the
    /// Linux front-end.
    public static func telemetry() throws -> TelemetryModel {
        guard let t = _telemetry else { return try loadJSON("telemetry.json", as: TelemetryModel.self) }
        return t
    }

    public static func comms() throws -> CommsModel {
        guard let c = _comms else { return try loadComms() }
        return c
    }

    public static func pipeline() throws -> PipelineModel {
        guard let p = _pipeline else { return try loadPipeline() }
        return p
    }

    /// The Settings screen from `settings.json`, which the Linux front-end reads too.
    public static func settings() throws -> SettingsModel {
        guard let s = _settings else { return try loadJSON("settings.json", as: SettingsModel.self) }
        return s
    }

    public static func graphql(_ name: String) throws -> String {
        let url = try assetsDir().appendingPathComponent("graphql").appendingPathComponent("\(name).graphql")
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw failed("failed to read \(url.path): \(error)")
        }
    }
}
