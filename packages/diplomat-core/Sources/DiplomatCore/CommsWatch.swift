import Foundation

/// One triage call's messages: `messages`, new pings of one conversation, oldest first,
/// answered together, and `context`, earlier pings of it, already triaged, shown to the
/// classifier but never answered, each with what its triage answered in `triaged`.
public struct CommsBatch: Equatable, Sendable {
    public var messages: [CommsMessage]
    public var context: [CommsMessage]
    /// By message id; one missing is a message of the conversation being checked for an
    /// injection, not triaged yet.
    public var triaged: [String: CommsAction]

    public init(messages: [CommsMessage], context: [CommsMessage] = [],
                triaged: [String: CommsAction] = [:]) {
        self.messages = messages
        self.context = context
        self.triaged = triaged
    }
}

/// The triage call: one sandboxed `claude -p` per conversation, answering a fixed schema.
///
/// The messages are untrusted, so the call gets nothing it could be talked into using.
/// `--tools ""` alone still loads the operator's MCP servers (a Slack one can post), hence
/// `--strict-mcp-config` with no config; `--disable-slash-commands`, `--setting-sources ""`
/// (no hooks or permissions added back) and `--no-session-persistence` close the rest. The
/// binary runs directly (no alias) in the temp directory, so no CLAUDE.md is read.
///
/// The instructions (`prompt`) are the argument; everything from the message (`input`)
/// arrives on stdin, fenced and quoted.
public enum CommsClassifier {
    /// Starts the reason of a decision no answer came back for (no `claude`, a timeout, a
    /// crash, an error result). `CommsWatch.tick` tries those messages again (`CommsRetry`)
    /// and reports the failure as the tick's error.
    public static let failurePrefix = "classifier failed: "

    /// `classifier.instructions`, its repository wording `classifier.repos.one`'s for one
    /// watched repository and `many`'s for several, overlaid by `repos.gitlab`'s once one
    /// is on GitLab. Several are named by key (the schema's `repo` values), `{owner}/{repo}`
    /// too; one by its project path.
    public static func prompt(settings: CommsSettings) -> String {
        guard let c = (try? CoreAssets.comms())?.classifier else { return "" }
        let names = settings.repos.map { String($0.split(separator: "/").last ?? "") }
        let hosted = settings.repos.map { key -> String in
            let host = settings.gitlabHost(key)
            return CommsText.fill(host == nil ? c.repos.gitlab.hostedGitHub : c.repos.gitlab.hostedGitLab,
                                  ["slug": key, "host": host ?? ""])
        }
        let many = settings.repos.count > 1
        let primary = many ? PRRef.splitSlug(settings.repos[0]) ?? ("", "")
            : (settings.owner, settings.repo)
        let base = ["owner": primary.0, "repo": primary.1,
                    "list": CommsText.list(settings.repos),
                    "example": names.dropFirst().first ?? "",
                    "host": settings.gitlabHost("") ?? "",
                    "hosted": CommsText.list(hosted)]
        var wording = many ? c.repos.many : c.repos.one
        if settings.repos.contains(where: { settings.gitlabHost($0) != nil }) {
            wording.merge(many ? c.repos.gitlab.many : c.repos.gitlab.one) { $1 }
        }
        var values = wording.mapValues { CommsText.fill($0, base) }
        values["login"] = settings.login.isEmpty ? "the operator" : settings.login
        values["owner"] = settings.owner
        values["repo"] = settings.repo
        return CommsText.fill(c.instructions, values)
    }

    /// The stdin: one block per message, context first, each its label line and the
    /// message quoted between fence lines. The quoting holds each fence, so no message can
    /// write a label or another message's header; `defang` only removes the marker
    /// spellings it knows. A DM's `Where` carries its conversation id: every DM would
    /// otherwise read the same.
    public static func input(for batch: CommsBatch, settings: CommsSettings) -> String {
        guard let c = (try? CoreAssets.comms())?.classifier else { return "" }
        let blocks = batch.context.map { m in
            block(c, batch.triaged[m.id].map { CommsText.fill(c.contextLabel, ["action": $0.rawValue]) }
                ?? c.untriagedLabel, m, settings)
        }
            + batch.messages.enumerated().map { i, m in
                block(c, CommsText.fill(c.messageLabel, ["n": String(i + 1)]), m, settings)
            }
        return blocks.joined(separator: "\n\n")
    }

    private static func block(_ c: CoreAssets.CommsModel.Classifier, _ label: String,
                              _ message: CommsMessage, _ settings: CommsSettings) -> String {
        let reasons = message.reasons.map { r -> String in
            switch r {
            case .dm:      return "DM"
            case .mention: return "@mention"
            case .keyword: return "keyword \"\(message.keyword ?? "")\""
            case .thread:  return "reply in a thread they posted in"
            }
        }.joined(separator: ", ")
        let sent = CommsTS.number(message.ts).map {
            CommsLog.isoString(Date(timeIntervalSince1970: Double($0 / 1_000_000)))
        } ?? message.ts
        return CommsText.fillFenced(c.input, [
            "label": label,
            "login": settings.login.isEmpty ? "the operator" : settings.login,
            "sender": CommsText.defang(message.sender),
            "channel": CommsText.defang((message.isDM ? "DM \(message.channelID)" : message.place)
                                        + (message.threadTS.isEmpty ? "" : ", in a thread")),
            "sent": sent,
            "reasons": CommsText.defang(reasons),
            "text": CommsText.defang(message.text),
        ])
    }

    /// `classifier.schema`; with several watched repositories, the decision and each of
    /// its targets also names one of them as `repo`.
    public static func schema(settings: CommsSettings) -> String {
        let fixed = (try? CoreAssets.comms())?.schema ?? ""
        guard settings.repos.count > 1,
              var root = (try? JSONSerialization.jsonObject(with: Data(fixed.utf8))) as? [String: Any],
              var fields = root["properties"] as? [String: Any],
              var targets = fields["targets"] as? [String: Any],
              var target = targets["items"] as? [String: Any],
              var targetFields = target["properties"] as? [String: Any] else { return fixed }
        let repo: [String: Any] = ["type": "string", "enum": settings.repos]
        func requiring(_ object: [String: Any]) -> [String] {
            ((object["required"] as? [String]) ?? []) + ["repo"]
        }
        targetFields["repo"] = repo
        target["properties"] = targetFields
        target["required"] = requiring(target)
        targets["items"] = target
        fields["targets"] = targets
        fields["repo"] = repo
        root["properties"] = fields
        root["required"] = requiring(root)
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        else { return fixed }
        return String(decoding: data, as: UTF8.self)
    }

    public static func arguments(settings: CommsSettings) -> [String] {
        ["-p", "--model", settings.model,
         "--tools", "",
         "--strict-mcp-config",
         "--disable-slash-commands",
         "--setting-sources", "",
         "--no-session-persistence",
         "--output-format", "json",
         "--json-schema", schema(settings: settings),
         prompt(settings: settings)]
    }

    // Only hits are cached, so an install made after a miss is seen.
    private static let lock = NSLock()
    private static var cached: (path: String, at: Date)?
    private static let resolveTTL: TimeInterval = 60

    public static func binary(now: Date = Date()) -> String? {
        if let env = ProcessInfo.processInfo.environment["DIPLOMAT_CLAUDE"], !env.isEmpty {
            return env
        }
        lock.lock()
        defer { lock.unlock() }
        if let c = cached, now.timeIntervalSince(c.at) < resolveTTL,
           LoginShell.isExecutable(c.path) {
            return c.path
        }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let found = LoginShell.locate("claude", shell: shell, environment: childEnvironment)
            ?? LoginShell.onPath("claude")
        cached = found.map { ($0, now) }
        return found
    }

    /// The one decision for all of `batch.messages`. Never hangs past `timeout`
    /// (`classifierTimeoutSecs` unless given); a call that fails is a `none` whose reason
    /// starts with `failurePrefix`.
    public static func run(_ batch: CommsBatch, settings: CommsSettings,
                           binary: String? = nil, timeout: TimeInterval? = nil) -> CommsDecision {
        func failed(_ why: String) -> CommsDecision { .none(failurePrefix + why) }
        guard let model = try? CoreAssets.comms() else {
            return failed("assets/comms.json could not be read")
        }
        guard let exe = binary ?? self.binary() else {
            return failed("the claude CLI was not found (set DIPLOMAT_CLAUDE to its path)")
        }
        let budget = timeout ?? model.classifierTimeoutSecs
        switch execute(exe, arguments(settings: settings),
                       input: Data(input(for: batch, settings: settings).utf8),
                       timeout: budget) {
        case .failedToStart(let why):
            return failed("claude could not be started: \(why)")
        case .timedOut:
            return failed("claude did not answer within \(Int(budget))s")
        case .exited(let code, let out, let err):
            if let decision = CommsDecision.answer(in: out, settings: settings) {
                return decision
            }
            let tail = String(String(decoding: err, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines).suffix(200))
            return failed("claude exited \(code) with no answer" + (tail.isEmpty ? "" : ": \(tail)"))
        }
    }

    enum Outcome {
        case failedToStart(String)
        case timedOut
        case exited(Int32, Data, Data)
    }

    /// Every child Comms and the pipeline start gets this; curl is handed a token on stdin
    /// instead. Its `claude -p` signs in as the Claude Code account in use.
    static var childEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env[SlackToken.envVar] = nil
        env[LinearAPI.envVar] = nil
        return ClaudeAccounts.apply(ClaudeAccounts.current(), to: env)
    }

    /// Run `exe` for at most `timeout`, then stop it as `GH.run` does. All three streams
    /// are files, since a pipe the child fills blocks it; the wait is a semaphore the
    /// termination handler signals, since corelibs' `waitUntilExit` lasts until every
    /// holder of the launch socketpair has gone.
    ///
    /// The files hold a token (curl's config) and DM or issue text, and off macOS the temp
    /// dir is usually the shared /tmp: a fresh 0700 directory, each file 0600 from creation.
    static func execute(_ exe: String, _ args: [String], input: Data,
                        timeout: TimeInterval, cwd: String? = nil,
                        environment: [String: String]? = nil) -> Outcome {
        let fm = FileManager.default
        var template = Array(fm.temporaryDirectory
            .appendingPathComponent("diplomat-comms-XXXXXX").path.utf8CString)
        let made = template.withUnsafeMutableBufferPointer { buf in
            buf.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
        }
        guard let dir = made else { return .failedToStart("could not stage its stdin") }
        let stdin = privateFile(dir + "/in", input), stdout = privateFile(dir + "/out", Data()),
            stderr = privateFile(dir + "/err", Data())
        // Gone before the child starts, which needs only the handles, so no kill leaves them.
        try? fm.removeItem(atPath: dir)
        guard let stdin, let stdout, let stderr else {
            return .failedToStart("could not stage its stdin")
        }
        defer {
            try? stdin.close()
            try? stdout.close()
            try? stderr.close()
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        proc.environment = environment ?? childEnvironment
        proc.currentDirectoryURL = cwd.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? fm.temporaryDirectory
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = stderr
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }
        do { try proc.run() } catch {
            proc.terminationHandler = nil
            return .failedToStart(error.localizedDescription)
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            GH.stop(proc)
            return .timedOut
        }
        try? stdout.seek(toOffset: 0)
        try? stderr.seek(toOffset: 0)
        return .exited(proc.terminationStatus, (try? stdout.readToEnd()) ?? Data(),
                       (try? stderr.readToEnd()) ?? Data())
    }

    private static func privateFile(_ path: String, _ contents: Data) -> FileHandle? {
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: contents)
            try handle.seek(toOffset: 0)
        } catch {
            return nil
        }
        return handle
    }
}

/// Messages whose triage call failed, waiting for another one.
public struct CommsRetry: Codable, Equatable, Sendable {
    public var messages: [CommsMessage]
    public var failures: Int
    /// The first failure and the next call, Unix seconds.
    public var since: Double
    public var nextAt: Double
    /// The newest failure: their decisions' reason once given up.
    public var reason: String

    public init(messages: [CommsMessage], failures: Int, since: Double, nextAt: Double,
                reason: String) {
        self.messages = messages
        self.failures = failures
        self.since = since
        self.nextAt = nextAt
        self.reason = reason
    }

    public static func delay(failures: Int, assets: CoreAssets.CommsModel) -> Double {
        min(assets.classifierRetryMaxSecs,
            assets.classifierRetrySecs * pow(2, Double(failures - 1)))
    }
}

public struct CommsState: Codable, Equatable, Sendable {
    /// The Slack ts at or below which nothing is looked at again; nil before the first tick.
    public var watermark: String?
    /// Ids already turned into pings above the watermark, newest last.
    public var seen: [String]
    public var me: CommsIdentity?
    /// The last tick's failure, so an `error` event fires on the transition only.
    public var error: String?
    /// Taken, but not yet handed to a front-end as pings; the next tick hands them over
    /// first.
    public var unannounced: [CommsMessage]
    /// Pinged and waiting for triage, oldest first.
    public var queue: [CommsMessage]
    /// Taken from the queue by a triage call that failed, the newest failure last.
    public var retries: [CommsRetry]
    /// Triaged (or taken for triage) but not yet handed to a front-end; the next tick
    /// hands them over first.
    public var undelivered: [CommsTickResult.Item]
    /// Per query that overflowed `maxSearchPages`, the oldest ts already reported, so one
    /// shortfall logs one `error` event.
    public var gaps: [String: String]
    /// When a tick last had Claude Code refresh its Slack login (Unix seconds), so a login
    /// that stays dead costs one `claude mcp list` per `loginRefreshSecs`, not per tick.
    public var loginRefreshedAt: Double?
    /// The operator's Slack asks (`SlackAsks`) this machine queued, by message id, each
    /// message's ts, while a scan can still return them: Slack's mark that one was taken
    /// lands only when its agent starts, or not at all.
    public var asked: [String: String]
    /// Asks scanned but not yet handed to a front-end; the next tick hands them over first.
    public var unannouncedAsks: [SlackAsk]

    public init(watermark: String? = nil, seen: [String] = [], me: CommsIdentity? = nil,
                error: String? = nil,
                unannounced: [CommsMessage] = [], queue: [CommsMessage] = [],
                retries: [CommsRetry] = [],
                undelivered: [CommsTickResult.Item] = [], gaps: [String: String] = [:],
                loginRefreshedAt: Double? = nil, asked: [String: String] = [:],
                unannouncedAsks: [SlackAsk] = []) {
        self.watermark = watermark
        self.seen = seen
        self.me = me
        self.error = error
        self.unannounced = unannounced
        self.queue = queue
        self.retries = retries
        self.undelivered = undelivered
        self.gaps = gaps
        self.loginRefreshedAt = loginRefreshedAt
        self.asked = asked
        self.unannouncedAsks = unannouncedAsks
    }

    private enum CodingKeys: String, CodingKey {
        case watermark, seen, me, error, unannounced, queue, retries, undelivered, gaps,
             loginRefreshedAt, asked, unannouncedAsks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(watermark: try? c.decodeIfPresent(String.self, forKey: .watermark),
                  seen: (try? c.decodeIfPresent([String].self, forKey: .seen)) ?? [],
                  me: try? c.decodeIfPresent(CommsIdentity.self, forKey: .me),
                  error: try? c.decodeIfPresent(String.self, forKey: .error),
                  unannounced: (try? c.decodeIfPresent([CommsMessage].self,
                                                       forKey: .unannounced)) ?? [],
                  queue: (try? c.decodeIfPresent([CommsMessage].self, forKey: .queue)) ?? [],
                  retries: (try? c.decodeIfPresent([CommsRetry].self, forKey: .retries)) ?? [],
                  undelivered: (try? c.decodeIfPresent([CommsTickResult.Item].self,
                                                       forKey: .undelivered)) ?? [],
                  gaps: (try? c.decodeIfPresent([String: String].self, forKey: .gaps)) ?? [:],
                  loginRefreshedAt: try? c.decodeIfPresent(Double.self, forKey: .loginRefreshedAt),
                  asked: (try? c.decodeIfPresent([String: String].self, forKey: .asked)) ?? [:],
                  unannouncedAsks: (try? c.decodeIfPresent([SlackAsk].self,
                                                           forKey: .unannouncedAsks)) ?? [])
    }

    public static func url(in dir: URL = CommsLog.dir) -> URL {
        dir.appendingPathComponent("state.json")
    }

    /// A missing or unreadable file reads as a first tick.
    public static func load(in dir: URL = CommsLog.dir) -> CommsState {
        guard let data = try? Data(contentsOf: url(in: dir)),
              let state = try? JSONDecoder().decode(CommsState.self, from: data) else {
            return CommsState()
        }
        return state
    }

    /// Atomic, so a crash mid-write leaves the previous state; 0600, since the queue, the
    /// retries and what is undelivered hold message text.
    public func save(in dir: URL = CommsLog.dir) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(self) else { return }
        CommsLog.prepare(dir)
        PrivateFiles.writeWhole(data, to: Self.url(in: dir))
    }
}

public struct CommsTickResult: Codable, Equatable, Sendable {
    /// `message` is the newest of the messages `decision` answers, `group` the others,
    /// oldest first; an `injection`'s `message` is the one caught, `group` its sender's
    /// others its triage read, newer ones too.
    public struct Item: Codable, Equatable, Sendable {
        public var message: CommsMessage
        public var decision: CommsDecision
        public var group: [CommsMessage]

        public init(message: CommsMessage, decision: CommsDecision, group: [CommsMessage] = []) {
            self.message = message
            self.decision = decision
            self.group = group
        }

        private enum CodingKeys: String, CodingKey { case message, decision, group }

        /// An item saved before conversations were triaged together has no `group`.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(message: try c.decode(CommsMessage.self, forKey: .message),
                      decision: try c.decode(CommsDecision.self, forKey: .decision),
                      group: try c.decodeIfPresent([CommsMessage].self, forKey: .group) ?? [])
        }

        /// One item per target of `decision`, at most `maxTargets` of them, so each has its
        /// own action, row in the log and queue entry; last first, as each goes to the
        /// front of its band and the first asked for should run first. A decision with one
        /// target or none is one item, as it stands. A row past the first is
        /// `<id>#<number>`, or `<id>#<repo key>#<number>` outside the primary repository,
        /// then `#<action>` when an earlier target shares its repository and number (GitLab's
        /// merge request and issue). The first row carries `group`.
        public static func targets(_ message: CommsMessage, _ decision: CommsDecision,
                                   maxTargets: Int, group: [CommsMessage] = []) -> [Item] {
            guard decision.numbers.count > 1 else {
                return [Item(message: message, decision: decision, group: group)]
            }
            let kept = Array(decision.targets.prefix(max(1, maxTargets)))
            return kept.enumerated().reversed().map { i, t in
                var row = message
                if i > 0 {
                    let mark = String(CommsMessage.targetSeparator)
                    row.id += mark + (t.repo.isEmpty ? "" : t.repo + mark) + String(t.number)
                    if kept[..<i].contains(where: { $0.repo == t.repo && $0.number == t.number }) {
                        row.id += mark + t.action.rawValue
                    }
                }
                return Item(message: row, decision: decision.targeting(t), group: i == 0 ? group : [])
            }
        }
    }

    public var me: CommsIdentity?
    /// New pings, oldest first: each is triaged later, in `items` of this tick or a later one.
    public var pings: [CommsMessage]
    /// The operator's own Slack asks to queue (`SlackAsks.scan`), oldest first.
    public var asks: [SlackAsk]
    /// Triage answers.
    public var items: [Item]
    public var error: String?
    /// What this tick could not read (a catch-up past the horizon, a query paged out). Not
    /// a failure, so these go to the activity feed, not `error`.
    public var notices: [String]

    public init(me: CommsIdentity?, pings: [CommsMessage] = [], items: [Item], error: String?,
                notices: [String] = [], asks: [SlackAsk] = []) {
        self.me = me
        self.pings = pings
        self.asks = asks
        self.items = items
        self.error = error
        self.notices = notices
    }

    private enum CodingKeys: String, CodingKey { case me, pings, items, error, notices, asks }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        me = try c.decodeIfPresent(CommsIdentity.self, forKey: .me)
        pings = try c.decodeIfPresent([CommsMessage].self, forKey: .pings) ?? []
        asks = try c.decodeIfPresent([SlackAsk].self, forKey: .asks) ?? []
        items = try c.decode([Item].self, forKey: .items)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        notices = try c.decodeIfPresent([String].self, forKey: .notices) ?? []
    }

    /// An absent `me` or `error` is written as `null`, so a reader can tell a clean tick
    /// from a truncated answer.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(me, forKey: .me)
        try c.encode(pings, forKey: .pings)
        try c.encode(asks, forKey: .asks)
        try c.encode(items, forKey: .items)
        try c.encode(error, forKey: .error)
        try c.encode(notices, forKey: .notices)
    }
}

public enum CommsWatch {
    static let interrupted = "the tick ended before its triage answered, so it was not triaged"

    /// Starts the reason of the `none` a banned sender's message gets in place of a
    /// triage: its text never reaches a model.
    public static let bannedPrefix = "sender banned: "

    static func bannedReason(_ message: CommsMessage) -> String {
        bannedPrefix + "\(message.sender) is on the prompt-injection ban list, so this was "
            + "not triaged"
    }

    /// Ends that reason when the sender was caught in the same tick, not on the list.
    public static let caughtSuffix = " was caught injecting in this poll, so this was not triaged"

    static func caughtReason(_ message: CommsMessage) -> String {
        bannedPrefix + message.sender + caughtSuffix
    }

    /// The first tick only learns who the login is and sets the watermark to `now`, so
    /// turning Comms on triages no backlog; a watermark older than `catchUpHours` likewise
    /// moves up to `now` less `indexLagSecs`, and one `error` event names the skipped
    /// stretch. Otherwise the `comms.json` queries run (DMs, mentions, replies in threads the
    /// operator posted in, keywords), matches at or below the watermark or already `seen`
    /// drop, and the oldest `maxPerTick` whose senders' profiles admit them are taken: each
    /// is a ping at once, and joins the queue for triage. All Slack calls past signing in
    /// share `slackBudgetSecs`. A query overflowing `maxSearchPages` is read newest first,
    /// and one `error` event names what went unread.
    ///
    /// Then each conversation with pings queued is triaged, its pings answered together
    /// (`flush`), so the poll period is what groups them. A tick whose Slack calls fail
    /// triages nothing: offline, the classifier would fail too. An answer naming several
    /// PRs or issues is handed over as one item per target (`CommsTickResult.Item.targets`).
    ///
    /// A conversation whose call failed (`CommsClassifier.failurePrefix`) gets no decision:
    /// the call is made again, `CommsRetry.delay` after each failure, the conversation's
    /// newer pings waiting with it. `classifierGiveUpSecs` after the first failure its pings
    /// are handed over as a `none` with the newest failure's reason.
    ///
    /// A waiting message from one of `settings.bannedSenders` is never triaged: its decision
    /// is a `none` whose reason starts with `bannedPrefix`, on the tick it is taken or the
    /// first after the ban. So is one from a sender an `injection` item of this tick names,
    /// once that item is answered (its reason ending `caughtSuffix`); an answer handed over
    /// with that item that covers one of that sender's messages is a `none`.
    ///
    /// Each conversation is saved as taken before its triage runs, so a tick that never returns
    /// hands it over on the next one (triaged, or as an interrupted `none`) and never
    /// triages it twice. `deliver` sees the result before anything is logged or let go; a
    /// front-end in another process (`comms-tick`) answers false when the result did not
    /// reach it, and the pings and answers wait for the next tick the same way.
    ///
    /// The watermark trails `now` by `indexLagSecs` because Slack's search index can return
    /// a message well after it was posted; `seen` stops one in that window being triaged
    /// twice. With pings left over past `maxPerTick`, it stops short of the first one.
    ///
    /// With `settings.slackAsks`, every tick past signing in, the first included, also scans
    /// for the operator's own asks (`scanAsks`), handed over in `asks` as pings are.
    ///
    /// Slack is reached under Claude Code's own Slack login (`SlackAPI.signIn`), unless
    /// `api` is given; an expired or refused login has Claude Code refresh it, at most
    /// once per `loginRefreshSecs`.
    ///
    /// A Slack failure leaves the watermark in place and is the result's `error`; so is the
    /// newest triage failure whose messages still wait. An `error` event is logged only on
    /// the tick that goes from working to failing.
    public static func tick(settings: CommsSettings, now: Date = Date(),
                            dir: URL = CommsLog.dir, api: SlackAPI? = nil,
                            deliver: (CommsTickResult) -> Bool = { _ in true },
                            classify: (CommsBatch) -> CommsDecision) -> CommsTickResult {
        var state = CommsState.load(in: dir)

        var notices: [String] = []
        func notice(_ text: String) {
            CommsLog.append(CommsEvent(kind: .error, id: "", detail: text), in: dir)
            notices.append(text)
        }
        func finish(error: String?) -> CommsTickResult {
            let error = error ?? state.retries.last?.reason
            let result = CommsTickResult(me: state.me, pings: state.unannounced,
                                         items: state.undelivered, error: error, notices: notices,
                                         asks: state.unannouncedAsks)
            if deliver(result) {
                state.unannouncedAsks = []
                for message in result.pings {
                    CommsLog.append(CommsEvent(kind: .ping, id: message.id, message: message), in: dir)
                }
                for item in result.items {
                    CommsLog.append(CommsEvent(kind: .decision, id: item.message.id,
                                               decision: item.decision,
                                               group: item.group.isEmpty ? nil : item.group.map(\.id)),
                                    in: dir)
                }
                state.unannounced = []
                state.undelivered = []
            }
            if let error, state.error == nil {
                CommsLog.append(CommsEvent(kind: .error, id: "", detail: error), in: dir)
            }
            state.error = error
            state.save(in: dir)
            return result
        }

        guard let assets = try? CoreAssets.comms() else {
            return finish(error: "assets/comms.json could not be read")
        }
        let injected = api
        let api: SlackAPI
        let me: CommsIdentity
        do {
            // Not cached: a swapped login must not leave the previous owner's id deciding
            // which messages are "my own".
            if let given = injected {
                (api, me) = (given, try given.authTest())
            } else {
                let due = state.loginRefreshedAt.map {
                    now.timeIntervalSince1970 - $0 >= Double(assets.loginRefreshSecs)
                } ?? true
                let signedIn = try SlackAPI.signIn(refresh: due ? {
                    state.loginRefreshedAt = now.timeIntervalSince1970
                    SlackToken.refresh(timeout: Double(assets.loginRefreshTimeoutSecs))
                } : nil)
                (api, me) = (signedIn.api, signedIn.me.identity)
            }
            api.deadline = Date().addingTimeInterval(Double(assets.slackBudgetSecs))
            state.me = me
        } catch {
            return finish(error: error.localizedDescription)
        }
        if settings.slackAsks {
            do {
                try scanAsks(&state, api: api, me: me, settings: settings, now: now, dir: dir,
                             notice: notice)
            } catch {
                return finish(error: error.localizedDescription)
            }
        }
        guard var watermark = state.watermark.flatMap(CommsTS.number) else {
            state.watermark = CommsTS.string(CommsTS.number(now))
            return finish(error: nil)
        }
        let lagged = CommsTS.number(now) - assets.indexLagSecs * 1_000_000
        if watermark < CommsTS.number(now) - assets.catchUpHours * 3_600 * 1_000_000 {
            notice("Comms had read Slack only up to \(iso(watermark)), more than "
                + "\(assets.catchUpHours) hours ago; messages before \(iso(lagged)) "
                + "were not triaged")
            watermark = max(watermark, lagged)
            state.watermark = CommsTS.string(watermark)
            state.gaps = [:]
        }
        let queries = assets.queries

        let threads = "replies in your threads"
        var searches = [
            ("DMs", queries.dm.filled([:])),
            ("mentions", queries.mention.filled(["user": me.userID])),
            (threads, queries.thread.filled(["user": me.userID])),
        ]
        for keyword in settings.keywords {
            let k = keyword.replacingOccurrences(of: "\"", with: "")
            // Slack expands a `*` only outside quotes, so a glob goes word by word.
            let query = k.contains("*")
                ? CoreAssets.CommsModel.Query(
                    keywords: k.split(separator: " ").flatMap {
                        queries.wildcard.filled(["keyword": String($0)]).keywords
                    },
                    filters: queries.wildcard.filters)
                : queries.keyword.filled(["keyword": k])
            searches.append(("matches of \"\(k)\"", query))
        }
        var found: [String: SlackMatch] = [:]
        var inThread: Set<String> = []
        var gaps: [String: Int] = [:]
        do {
            for (label, query) in searches {
                var matches: [String: SlackMatch] = [:]
                gaps[label] = try collect(query, above: watermark, into: &matches, api: api,
                                          assets: assets)
                if label == threads { inThread = Set(matches.keys) }
                found.merge(matches) { first, _ in first }
            }
        } catch {
            return finish(error: error.localizedDescription)
        }
        for (label, oldest) in gaps.sorted(by: { $0.key < $1.key })
        where state.gaps[label] != CommsTS.string(oldest) {
            notice("Slack holds more \(label) than one poll reads "
                + "(\(assets.maxSearchPages) pages of \(assets.searchCount)); those from "
                + "\(iso(watermark)) to \(iso(oldest)) were not triaged")
        }
        state.gaps = gaps.mapValues(CommsTS.string)

        let seen = Set(state.seen)
        let fresh = found.values
            .compactMap { m in CommsTS.number(m.ts).map { (n: $0, m: m) } }
            .filter { $0.n > watermark && !seen.contains($0.m.id) }
            .sorted { ($0.n, $0.m.id) < ($1.n, $1.m.id) }
        // Oldest first, reading senders' profiles only until one ping past `maxPerTick` is
        // found or `maxProfileReads` are spent; `unread` is where that walk stopped.
        var senders: [String: SlackProfile?] = [:]
        var pending: [(n: Int, m: CommsMessage)] = []
        var unread: Int?
        do {
            for (n, match) in fresh where pending.count <= settings.maxPerTick {
                let user = match.user
                if !user.isEmpty, !match.isBot, user != me.userID, senders[user] == nil {
                    guard senders.count < assets.maxProfileReads else {
                        unread = n
                        break
                    }
                    senders[user] = .some(try api.profile(user))
                }
                if let m = CommsMatch.message(from: match, sender: senders[user] ?? nil, me: me,
                                              settings: settings,
                                              inThread: inThread.contains(match.id)) {
                    pending.append((n, m))
                }
            }
        } catch {
            return finish(error: error.localizedDescription)
        }
        let take = pending.prefix(settings.maxPerTick)
        let rest = pending.dropFirst(settings.maxPerTick)

        for (_, message) in take {
            state.seen.append(message.id)
            state.unannounced.append(message)
            state.queue.append(message)
        }
        let next = [rest.first?.n, unread].compactMap { $0 }.min()
            .map { max(watermark, min(lagged, $0 - 1)) } ?? max(watermark, lagged)
        state.watermark = CommsTS.string(next)
        // An id at or below the watermark can never be offered again.
        state.seen = Array(state.seen.filter { id in
            CommsTS.number(String(id.split(separator: ":").last ?? "")).map { $0 > next } ?? false
        }.suffix(assets.seenLimit))
        state.save(in: dir)
        flush(&state, settings: settings, now: now, dir: dir, assets: assets, notice: notice, classify: classify)
        return finish(error: nil)
    }

    /// Adds the asks `SlackAsks.scan` finds to those waiting to be handed over, each
    /// message to `asked`, saved before the tick goes on; drops what `asked` holds past the
    /// lookback, where no scan reaches.
    private static func scanAsks(_ state: inout CommsState, api: SlackAPI, me: CommsIdentity,
                                 settings: CommsSettings, now: Date, dir: URL,
                                 notice: (String) -> Void) throws {
        let days = (try? CoreAssets.slackAsks())?.lookbackDays ?? 7
        let floor = CommsTS.number(now) - days * 86_400 * 1_000_000
        state.asked = state.asked.filter { (CommsTS.number($0.value) ?? 0) >= floor }
        let found = try SlackAsks.scan(api: api, me: me, settings: settings, asked: state.asked,
                                       now: now, reportDir: CommsLog.reportsDir(in: dir))
        for text in found.notices { notice(text) }
        for ask in found.asks {
            for (id, m) in zip(ask.messageIDs, ask.messages) { state.asked[id] = m.ts }
        }
        state.unannouncedAsks += found.asks
        state.save(in: dir)
    }

    /// Triages the conversations waiting (`conversations`): see `tick`. Each is one call
    /// per part (`parts`), oldest conversation first, none but a conversation's first part
    /// started past `triageBudgetSecs` into the flush; what is left over, and a conversation
    /// with a retry not yet due, waits.
    private static func flush(_ state: inout CommsState, settings: CommsSettings, now: Date,
                              dir: URL, assets: CoreAssets.CommsModel, notice: (String) -> Void,
                              classify: (CommsBatch) -> CommsDecision) {
        // A sender caught here is banned once the front-end applies the result: from then
        // on, as good as on the list.
        var settings = settings
        var caught: Set<String> = []
        func banned(_ m: CommsMessage) -> Bool { settings.bannedSenders.contains(m.userID) }
        let clock = now.timeIntervalSince1970
        for m in state.queue + state.retries.flatMap(\.messages) where banned(m) {
            state.undelivered.append(CommsTickResult.Item(message: m,
                                                          decision: .none(bannedReason(m))))
        }
        state.queue.removeAll(where: banned)
        for i in state.retries.indices { state.retries[i].messages.removeAll(where: banned) }
        let givenUp = state.retries.filter { clock - $0.since >= assets.classifierGiveUpSecs }
        for retry in givenUp {
            state.undelivered += retry.messages.map {
                CommsTickResult.Item(message: $0, decision: .none(retry.reason))
            }
        }
        state.retries.removeAll { $0.messages.isEmpty || givenUp.contains($0) }
        state.save(in: dir)
        // An injection a tick that never returned answered caught its sender for this one too.
        for item in state.undelivered where item.decision.action == .injection {
            if caught.insert(item.message.userID).inserted { settings.bannedSenders.append(item.message.userID) }
        }

        let waiting = Set(state.retries.filter { $0.nextAt > clock }.flatMap(\.messages).map(\.id))
        let log = CommsLog.fold(CommsLog.read(in: dir))
        let start = Date()
        for group in conversations(state.queue + state.retries.flatMap(\.messages)) {
            guard !group.contains(where: { waiting.contains($0.id) }),
                  Date().timeIntervalSince(start) < assets.triageBudgetSecs else { continue }
            let ids = Set(group.map(\.id))
            let prior = state.retries.filter { $0.messages.contains { ids.contains($0.id) } }
            state.queue.removeAll { ids.contains($0.id) }
            for i in state.retries.indices { state.retries[i].messages.removeAll { ids.contains($0.id) } }
            state.retries.removeAll { $0.messages.isEmpty }
            let at = state.undelivered.count
            state.undelivered.append(CommsTickResult.Item(message: group[group.count - 1],
                                                          decision: .none(interrupted),
                                                          group: Array(group.dropLast())))
            state.save(in: dir)

            var items: [CommsTickResult.Item] = []
            var done: [(message: CommsMessage, action: CommsAction)] = []
            var failure: String?
            let pieces = parts(group, maxChars: assets.triageMaxChars)
            var next = 0
            while next < pieces.count, failure == nil,
                  next == 0 || Date().timeIntervalSince(start) < assets.triageBudgetSecs {
                items += pieces[next].filter(banned).map {
                    CommsTickResult.Item(message: $0, decision: .none(caughtReason($0)))
                }
                let piece = pieces[next].filter { !banned($0) }
                guard !piece.isEmpty else { next += 1; continue }
                let earlier = context(for: piece, in: dir, settings: settings,
                                      assets: assets, folded: log, adding: done)
                switch triage(piece, earlier, settings: settings, assets: assets,
                              notice: notice, classify) {
                case .failed(let reason):
                    failure = reason
                case .answered(let answered):
                    items += answered
                    for item in answered where !item.message.isExtraTarget {
                        done += ([item.message] + item.group).map { ($0, item.decision.action) }
                        if item.decision.action == .injection, caught.insert(item.message.userID).inserted {
                            settings.bannedSenders.append(item.message.userID)
                        }
                    }
                    next += 1
                }
            }
            let untriaged = Array(pieces[next...].joined())
            state.undelivered.replaceSubrange(at..<at + 1, with: items)
            if !caught.isEmpty { state.undelivered = unheard(state.undelivered, caught: caught) }
            if let failure {
                let failures = (prior.map(\.failures).max() ?? 0) + 1
                state.retries.append(CommsRetry(
                    messages: untriaged, failures: failures,
                    since: prior.map(\.since).min() ?? clock,
                    nextAt: clock + CommsRetry.delay(failures: failures, assets: assets),
                    reason: failure))
            } else {
                state.queue += untriaged
            }
            state.save(in: dir)
        }
    }

    /// `items`, each answer but an `injection` covering a message of a `caught` sender a
    /// `none`, its rows for targets past the first dropped: nothing their messages were
    /// answered with is acted on.
    static func unheard(_ items: [CommsTickResult.Item], caught: Set<String>) -> [CommsTickResult.Item] {
        func read(_ item: CommsTickResult.Item) -> [CommsMessage] {
            [.none, .injection].contains(item.decision.action) || item.message.isExtraTarget
                ? [] : ([item.message] + item.group).filter { caught.contains($0.userID) }
        }
        let steered = Set(items.filter { !read($0).isEmpty }.map(\.message.id))
        return items.compactMap { item in
            guard steered.contains(CommsMessage.messageID(of: item.message.id)) else { return item }
            guard !item.message.isExtraTarget else { return nil }
            let who = Set(read(item).map(\.sender)).sorted().joined(separator: ", ")
            var out = item
            out.decision = .none("\(who) wrote in this conversation and was caught injecting in "
                                 + "this poll, so nothing was done; \(item.decision.reason)")
            return out
        }
    }

    /// `messages` by conversation (`CommsMessage.conversation`), each oldest first, the
    /// conversations by their oldest message. A thread's first message joins its replies.
    public static func conversations(_ messages: [CommsMessage]) -> [[CommsMessage]] {
        let threads = Set(messages.filter { !$0.threadTS.isEmpty }.map(\.conversation))
        func key(_ m: CommsMessage) -> String {
            let opened = m.channelID + "/" + m.ts
            return m.threadTS.isEmpty && threads.contains(opened) ? opened : m.conversation
        }
        var order: [String] = []
        var by: [String: [CommsMessage]] = [:]
        for m in messages.sorted(by: { (CommsTS.number($0.ts) ?? 0, $0.id) < (CommsTS.number($1.ts) ?? 0, $1.id) }) {
            let k = key(m)
            if by[k] == nil { order.append(k) }
            by[k, default: []].append(m)
        }
        return order.compactMap { by[$0] }
    }

    /// `group` in consecutive parts of at most `maxChars` of text, each at least one message.
    static func parts(_ group: [CommsMessage], maxChars: Int) -> [[CommsMessage]] {
        var out: [[CommsMessage]] = []
        var size = 0
        for m in group {
            if let last = out.indices.last, size + m.text.count <= maxChars {
                out[last].append(m)
                size += m.text.count
            } else {
                out.append([m])
                size = m.text.count
            }
        }
        return out
    }

    private enum Triaged {
        case answered([CommsTickResult.Item])
        case failed(String)
    }

    /// One conversation's `part`, answered as one, the item holding its newest message.
    ///
    /// An `injection` answer for several messages is checked message by message: each of the
    /// first `injectionSuspects` quoting its evidence is triaged alone, with only what came
    /// before it, less the messages of a sender already caught. A sender whose own message alone
    /// answers `injection` gets that item, their other messages in its group; the rest of
    /// the part is triaged again without them, and a second `injection` there is a
    /// `none`. With no sender caught, the part is a `none`: nobody is banned, and nothing
    /// is asked, on the strength of words their own message does not bear out.
    private static func triage(_ part: [CommsMessage], _ context: CommsBatch,
                               settings: CommsSettings, assets: CoreAssets.CommsModel,
                               notice: (String) -> Void,
                               _ classify: (CommsBatch) -> CommsDecision) -> Triaged {
        func ts(_ m: CommsMessage) -> Int { CommsTS.number(m.ts) ?? 0 }
        func call(_ messages: [CommsMessage], _ earlier: [CommsMessage]) -> CommsDecision {
            answer(CommsBatch(messages: messages, context: earlier, triaged: context.triaged),
                   settings: settings, classify)
        }
        func items(_ messages: [CommsMessage], _ d: CommsDecision) -> [CommsTickResult.Item] {
            if d.numbers.count > assets.maxTargets {
                let left = d.targets.dropFirst(assets.maxTargets).map(\.ref)
                notice("A Slack conversation named more than the \(assets.maxTargets) a triage "
                       + "can act on, so nothing was done for \(left.joined(separator: ", ")).")
            }
            return CommsTickResult.Item.targets(messages[messages.count - 1], d,
                                                maxTargets: assets.maxTargets,
                                                group: Array(messages.dropLast()))
        }
        func failed(_ d: CommsDecision) -> Bool { d.reason.hasPrefix(CommsClassifier.failurePrefix) }

        let d = call(part, context.context)
        if failed(d) { return .failed(d.reason) }
        guard d.action == .injection, part.count > 1 else { return .answered(items(part, d)) }
        var caught: [String: CommsTickResult.Item] = [:]
        for suspect in part.filter({ CommsDecision.quotes($0.text, d.evidence) })
            .prefix(assets.injectionSuspects) where caught[suspect.userID] == nil {
            let before = (context.context + part).filter {
                ts($0) < ts(suspect) && caught[$0.userID] == nil
            }
            let alone = call([suspect], before)
            if failed(alone) { return .failed(alone.reason) }
            if alone.action == .injection {
                caught[suspect.userID] = CommsTickResult.Item(message: suspect, decision: alone)
            }
        }
        var out: [CommsTickResult.Item] = caught.values.sorted { ts($0.message) < ts($1.message) }
        for i in out.indices {
            let item = out[i]
            out[i].group = part.filter { $0.userID == item.message.userID && $0.id != item.message.id }
        }
        let rest = part.filter { caught[$0.userID] == nil }
        guard !rest.isEmpty else { return .answered(out) }
        guard !caught.isEmpty else {
            return .answered(items(rest, .none("answered injection, which no message of the "
                                               + "conversation bore out alone; \(d.reason)")))
        }
        let again = call(rest, context.context.filter { caught[$0.userID] == nil })
        if failed(again) { return .failed(again.reason) }
        return .answered(out + items(rest, again.action == .injection
            ? .none("answered injection again once the senders caught were left out; \(again.reason)")
            : again))
    }

    /// `classify`'s answer for `batch`, `checked` against all of its messages and its
    /// context.
    private static func answer(_ batch: CommsBatch, settings: CommsSettings,
                               _ classify: (CommsBatch) -> CommsDecision) -> CommsDecision {
        var all = batch.messages[batch.messages.count - 1]
        all.text = batch.messages.map(\.text).joined(separator: "\n\n")
        let decision = classify(batch).checked(against: all, earlier: batch.context,
                                               settings: settings)
        // The marker is the tick's alone: a reason the model wrote cannot claim it.
        guard decision.reason.hasPrefix(bannedPrefix) else { return decision }
        return CommsDecision(action: decision.action, targets: decision.targets,
                             summary: decision.summary, reason: "triage: " + decision.reason,
                             evidence: decision.evidence, settings: settings)
    }

    /// The earlier pings of `messages`' conversation, sent before the last of them, already
    /// triaged (in the log, or `adding`), at most `contextHours` older than the oldest of
    /// them: the newest `contextMessages`, oldest first, each with what its triage
    /// answered, for one triaged with others that conversation's answer. A banned sender's,
    /// or one an injection answer covered, is left out: its text reaches no model again.
    /// `folded` is the log's fold when the caller has it already.
    public static func context(for messages: [CommsMessage], in dir: URL, settings: CommsSettings,
                               assets: CoreAssets.CommsModel, folded: [CommsItem]? = nil,
                               adding: [(message: CommsMessage, action: CommsAction)] = []) -> CommsBatch {
        guard assets.contextMessages > 0, let last = messages.last,
              let oldest = messages.compactMap({ CommsTS.number($0.ts) }).min(),
              let newest = messages.compactMap({ CommsTS.number($0.ts) }).max() else {
            return CommsBatch(messages: messages)
        }
        let ids = Set(messages.map(\.id))
        let since = oldest - assets.contextHours * 3_600 * 1_000_000
        let folded = folded ?? CommsLog.fold(CommsLog.read(in: dir))
        var byID: [String: CommsItem] = [:]
        for item in folded where byID[item.message.id] == nil { byID[item.message.id] = item }
        let logged = folded.compactMap { item -> (message: CommsMessage, action: CommsAction)? in
            guard let d = item.decision ?? item.triagedWith.flatMap({ byID[$0]?.decision }),
                  !d.reason.hasPrefix(bannedPrefix) else { return nil }
            return (item.message, d.action)
        }
        var seen: Set<String> = []
        var earlier: [(message: CommsMessage, action: CommsAction)] = []
        for entry in adding + logged {
            let m = entry.message
            guard entry.action != .injection, !m.isExtraTarget, !ids.contains(m.id),
                  !settings.bannedSenders.contains(m.userID),
                  let n = CommsTS.number(m.ts), n >= since, n < newest,
                  last.shares(conversationWith: m), seen.insert(m.id).inserted else { continue }
            earlier.append(entry)
        }
        let kept = earlier.sorted { (CommsTS.number($0.message.ts) ?? 0, $0.message.id)
            < (CommsTS.number($1.message.ts) ?? 0, $1.message.id) }
        .suffix(assets.contextMessages)
        return CommsBatch(messages: messages, context: kept.map(\.message),
                          triaged: Dictionary(kept.map { ($0.message.id, $0.action) },
                                              uniquingKeysWith: { a, _ in a }))
    }

    private static func iso(_ ts: Int) -> String {
        CommsLog.isoString(Date(timeIntervalSince1970: TimeInterval(ts / 1_000_000)))
    }

    /// Pages until one reaches the watermark or comes back short. Stopped by
    /// `maxSearchPages`, it returns the oldest ts read: below it, to the watermark, went
    /// unread. Slack's `after` is whole seconds; the exact cut is the caller's.
    private static func collect(_ query: CoreAssets.CommsModel.Query, above watermark: Int,
                                into found: inout [String: SlackMatch], api: SlackAPI,
                                assets: CoreAssets.CommsModel) throws -> Int? {
        var page = 1
        while true {
            let matches = try api.search(query, after: watermark / 1_000_000, page: page,
                                         count: assets.searchCount)
            for m in matches where found[m.id] == nil { found[m.id] = m }
            let oldest = matches.compactMap { CommsTS.number($0.ts) }.min()
            guard matches.count >= assets.searchCount,
                  let oldest, oldest > watermark else { return nil }
            guard page < assets.maxSearchPages else { return oldest }
            page += 1
        }
    }
}
