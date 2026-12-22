import Foundation

// MARK: - The operator's !Diplomat comments

/// One comment a forge read returned, as both forges' reads hand it to `Commands.scan`.
/// Python twin: `commands.ForgeComment`.
public struct ForgeComment: Codable, Equatable, Sendable {
    /// GitHub's `node_id` (`IC_…`, `PRRC_…`), or a GitLab note's gid as `GitLab.commands`
    /// spells it.
    public var id: String
    /// The comment's own web link.
    public var url: String
    /// The PR / merge request / issue it is on.
    public var itemURL: String
    public var number: Int
    public var onPR: Bool
    public var author: String
    /// Who last edited it; "" for nobody, or for a REST row not yet verified.
    public var editor: String
    public var body: String
    /// ISO-8601 UTC with a `Z`, so it compares with a window start as a string.
    public var createdAt: String
    /// An inline comment's file and line; "" / 0 otherwise.
    public var path: String
    public var line: Int
    /// Whether the signed-in account put 👀 on it, the forge's record that an agent took it;
    /// false for a REST row not yet verified.
    public var reacted: Bool

    public init(id: String, url: String, itemURL: String, number: Int, onPR: Bool,
                author: String, editor: String = "", body: String, createdAt: String,
                path: String = "", line: Int = 0, reacted: Bool = false) {
        self.id = id
        self.url = url
        self.itemURL = itemURL
        self.number = number
        self.onPR = onPR
        self.author = author
        self.editor = editor
        self.body = body
        self.createdAt = createdAt
        self.path = path
        self.line = line
        self.reacted = reacted
    }
}

/// How far one root's comments have been read. Python twin: `commands.CommandMark`.
public struct CommandMark: Codable, Equatable, Sendable {
    /// Where the next read starts, less `Commands.overlap`: `Commands.iso`'s format.
    public var since: String
    /// The comments this machine queued, id -> `createdAt`, while a window can still return
    /// them, so one whose 👀 could not be added is not queued twice.
    public var seen: [String: String]

    public init(since: String, seen: [String: String] = [:]) {
        self.since = since
        self.seen = seen
    }

    /// The mark of a root not read yet: its first read goes back the whole lookback
    /// (`Commands.windowStart`).
    public static let unread = CommandMark(since: "")
}

/// Which of a root's comments are the operator's `!Diplomat` commands no agent took yet: the
/// ones without the 👀 a queued command gets. Only the forge's signed-in account commands the
/// agents, and only in a comment nobody else edited: a maintainer can edit anyone's comment
/// on both forges. Pure; Python twin: `diplomat_runtime/commands.py`.
public enum Commands {
    /// How far before `since` a read starts again: clock skew, and a comment written while
    /// the read before ran.
    public static let overlap: TimeInterval = 10 * 60
    /// The oldest a comment can be and still run, so how far back a root's first read goes,
    /// unless Settings sets another (`lookbackDays`).
    public static let lookback: TimeInterval = 30 * 24 * 60 * 60
    public static let lookbackDaysRange = 1...30

    /// The lookback in days for a Settings value, as `windowStart` takes it. Python twin:
    /// `commands.lookback_days`.
    public static func lookbackDays(_ setting: Int?) -> Int {
        guard let setting else { return Int(lookback / 86_400) }
        return min(max(setting, lookbackDaysRange.lowerBound), lookbackDaysRange.upperBound)
    }

    /// `yyyy-MM-dd'T'HH:mm:ss'Z'` in UTC, the format GitHub gives and `GitLab` converts
    /// to, so times compare as strings.
    public static func iso(_ date: Date) -> String { CommsLog.isoString(date) }

    /// Starts, past leading whitespace, with `!diplomat` in any case, not followed by a
    /// letter, digit, `_` or `-`: `!Diplomatic` is another word, and a quote of one
    /// (`> !Diplomat`) or an agent's tagged comment is no command. A letter or digit is a
    /// scalar of general category L* or Nd, as Python's `isalpha` / `isdecimal` read them.
    public static func isCommand(_ body: String) -> Bool {
        let rest = body.unicodeScalars.drop { " \t\n\r".unicodeScalars.contains($0) }
        let word = Array("!diplomat".unicodeScalars)
        let head = Array(rest.prefix(word.count))
        guard head.count == word.count,
              zip(head, word).allSatisfy({ $0.isASCII && Character($0).lowercased() == String($1) })
        else { return false }
        guard let next = rest.dropFirst(word.count).first else { return true }
        switch next.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber:
            return false
        default:
            return next != "_" && next != "-"
        }
    }

    /// The `since` the forge is asked with: `overlap` before the mark, but no further
    /// back than `days` (`lookbackDays`). An unreadable mark, `unread`'s included, reads
    /// as the lookback.
    public static func windowStart(_ mark: CommandMark, now: Date, days: Int? = nil) -> String {
        let floor = now.addingTimeInterval(-TimeInterval(lookbackDays(days)) * 86_400)
        let from = CommsLog.parseISO(mark.since).map { $0.addingTimeInterval(-overlap) } ?? floor
        return iso(max(from, floor))
    }

    /// The commands among `comments` to queue, oldest first (then by id), each once:
    /// authored by `me` and edited by nobody else, both case-insensitively, created in the
    /// window (an old comment edited into a command never counts), without 👀, and not
    /// `seen`.
    public static func scan(_ comments: [ForgeComment], me: String, mark: CommandMark,
                            now: Date, days: Int? = nil) -> [ForgeComment] {
        let start = windowStart(mark, now: now, days: days)
        var taken = Set<String>()
        return comments.filter { c in
            isCommand(c.body) && isMe(c.author, me) && (c.editor.isEmpty || isMe(c.editor, me))
                && c.createdAt >= start && !c.reacted && mark.seen[c.id] == nil
                && taken.insert(c.id).inserted
        }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// The mark after a read that began at `now` queued `taken`: `since` is `heldAt` for a
    /// read cut short by a full page, else `now`, but no later than the oldest of `deferred`,
    /// the commands left for a later read to offer again; `seen` keeps only what a later
    /// window can still return.
    public static func advance(_ mark: CommandMark, taken: [ForgeComment], now: Date,
                               heldAt: String?, deferred: [ForgeComment] = []) -> CommandMark {
        let since = ([heldAt ?? iso(now)] + deferred.map(\.createdAt)).min() ?? iso(now)
        var seen = mark.seen
        for c in taken { seen[c.id] = c.createdAt }
        let floor = CommsLog.parseISO(since).map { iso($0.addingTimeInterval(-overlap)) } ?? since
        return CommandMark(since: since, seen: seen.filter { $0.value >= floor })
    }

    /// An empty `me` is no one: a deleted account's comment has no author either.
    static func isMe(_ login: String, _ me: String) -> Bool {
        !me.isEmpty && login.lowercased() == me.lowercased()
    }
}

/// A forge's answer as `Commands.scan` reads it. Python twin: `commands.read_*`.
public enum CommandRead {
    /// One read of a root: its comments, and where the next read resumes when a page came
    /// back full (nil when none did). JSON: `{"comments": [ForgeComment], "heldAt": …}`,
    /// `GitLab.commands`' answer.
    public struct Page: Decodable, Equatable, Sendable {
        public var comments: [ForgeComment]
        public var heldAt: String?

        public init(comments: [ForgeComment], heldAt: String? = nil) {
            self.comments = comments
            self.heldAt = heldAt
        }
    }

    /// GitHub's REST page size, which the reads ask for: a page this long may have more.
    public static let githubPage = 100
    /// The most pages one read of a root follows on, each from the last one's `heldAt`; a
    /// read still held after them resumes there on the next poll.
    public static let maxPages = 25
    /// The most ids one `commands-verify` asks for: GraphQL's `nodes(ids:)` limit.
    public static let verifyBatch = 100

    /// The two REST pages of a GitHub root (`issues/comments` and `pulls/comments`, each
    /// sorted by update, oldest first) as candidates: `me`'s commands, their editor not yet
    /// known (`verified`).
    public static func github(issueComments: Data, reviewComments: Data, me: String) throws -> Page {
        let issues = try rows(issueComments), reviews = try rows(reviewComments)
        func comment(_ row: [String: Any], review: Bool) -> ForgeComment? {
            let author = (row["user"] as? [String: Any])?["login"] as? String ?? ""
            let body = row["body"] as? String ?? ""
            guard Commands.isMe(author, me), Commands.isCommand(body),
                  let id = row["node_id"] as? String, let url = row["html_url"] as? String else { return nil }
            let item = String(url.prefix { $0 != "#" })
            return ForgeComment(id: id, url: url, itemURL: item,
                                number: Int(item.split(separator: "/").last ?? "") ?? 0,
                                onPR: review || item.contains("/pull/"), author: author, body: body,
                                createdAt: row["created_at"] as? String ?? "",
                                path: review ? row["path"] as? String ?? "" : "",
                                line: review ? (row["line"] as? Int ?? row["original_line"] as? Int ?? 0) : 0)
        }
        let held = [issues, reviews].filter { $0.count >= githubPage }
            .compactMap { $0.last?["updated_at"] as? String }.min()
        return Page(comments: issues.compactMap { comment($0, review: false) }
                        + reviews.compactMap { comment($0, review: true) },
                    heldAt: held)
    }

    /// `candidates` with each one's `author`, `editor`, `body` and 👀 as `commands-verify`'s
    /// answer has them; one whose node is null or missing (deleted since) is dropped.
    public static func verified(_ candidates: [ForgeComment], nodes data: Data) throws -> [ForgeComment] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nodes = (obj["data"] as? [String: Any])?["nodes"] as? [Any] else {
            throw GHError.unanswered("the comments read again hold no nodes")
        }
        var byID: [String: [String: Any]] = [:]
        for case let node as [String: Any] in nodes {
            if let id = node["id"] as? String { byID[id] = node }
        }
        func login(_ user: Any?) -> String { (user as? [String: Any])?["login"] as? String ?? "" }
        return candidates.compactMap { c in
            guard let node = byID[c.id] else { return nil }
            var out = c
            out.author = login(node["author"])
            out.editor = login(node["editor"])
            out.body = node["body"] as? String ?? ""
            out.reacted = (node["reactionGroups"] as? [Any] ?? []).contains { group in
                let g = group as? [String: Any]
                return g?["content"] as? String == "EYES" && g?["viewerHasReacted"] as? Bool == true
            }
            return out
        }
    }

    /// The neutral JSON `GitLab.commands` writes.
    public static func decode(_ data: Data) throws -> Page {
        try JSONDecoder().decode(Page.self, from: data)
    }

    /// Why `gitlab-commands-react` added no 👀, from its payload's `errors`; "" when it did.
    public static func refusal(_ data: Data) -> String {
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let award = (obj?["data"] as? [String: Any])?["awardEmojiAdd"] as? [String: Any]
        guard let award else { return "GitLab answered no award" }
        return (award["errors"] as? [Any] ?? []).map { "\($0)" }.joined(separator: "; ")
    }

    private static func rows(_ data: Data) throws -> [[String: Any]] {
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw GHError.unanswered("a comment list was expected")
        }
        return rows.compactMap { $0 as? [String: Any] }
    }
}

// MARK: - The queued ask

/// One comment of a `CommandConfig`.
public struct CommandComment: Codable, Equatable, Sendable {
    public var url: String
    public var body: String
    public var path: String
    public var line: Int
    public var createdAt: String

    public init(url: String, body: String, path: String = "", line: Int = 0, createdAt: String) {
        self.url = url
        self.body = body
        self.path = path
        self.line = line
        self.createdAt = createdAt
    }

    public init(_ c: ForgeComment) {
        self.init(url: c.url, body: c.body, path: c.path, line: c.line, createdAt: c.createdAt)
    }
}

/// The ask the operator's `!Diplomat` comments on one PR or issue queue, and its agent's
/// prompt. Pure value type - the prompt text comes from `assets/command.json`, plus
/// `gitlab.json` for a GitLab root; the Linux front-end reaches it through the
/// `diplomat-core` CLI.
///
/// JSON carries `"kind"`, the queue verb, so the same object is a `build-prompt` payload
/// and the Linux queue's `RequestedWork.config` as it stands.
public struct CommandConfig: Codable, Equatable {
    /// The verbs, two so that a GitLab merge request and an issue of one number, which
    /// share an item key, are two asks.
    public static let prKind = "command"
    public static let issueKind = "command-issue"

    public var number: Int
    public var onPR: Bool
    /// The PR / merge request / issue.
    public var url: String
    /// Oldest first: one agent handles every comment waiting on the item.
    public var comments: [CommandComment]
    /// The root the item is in; nil for `assets/config.json`'s. Never encoded: the
    /// front-end sets it to the root when it builds the prompt, as the CLI does from the
    /// payload's `home`.
    public var home: PRRef.LocalRepo?
    /// May post on, and resolve, threads others started (the root's switch); off, the
    /// prompt forbids it. Never encoded, like `home`: set when the prompt is built.
    public var othersThreads = false

    /// The most of a comment's body the prompt quotes.
    public static let maxQuoted = 4000

    public init(number: Int, onPR: Bool, url: String, comments: [CommandComment],
                home: PRRef.LocalRepo? = nil) {
        self.number = number
        self.onPR = onPR
        self.url = url
        self.comments = comments
        self.home = home
    }

    /// The ask of one comment.
    public init(comment c: ForgeComment) {
        self.init(number: c.number, onPR: c.onPR, url: c.itemURL, comments: [CommandComment(c)])
    }

    public var verb: String { onPR ? Self.prKind : Self.issueKind }

    /// This ask with `c` after its comments, unless it holds it already.
    public func adding(_ c: ForgeComment) -> CommandConfig {
        guard !comments.contains(where: { $0.url == c.url }) else { return self }
        var out = self
        out.comments.append(CommandComment(c))
        return out
    }

    private enum CodingKeys: String, CodingKey { case kind, number, url, comments }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        guard kind == Self.prKind || kind == Self.issueKind else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c,
                                                   debugDescription: "not a command: \(kind)")
        }
        self.init(number: try c.decode(Int.self, forKey: .number), onPR: kind == Self.prKind,
                  url: try c.decode(String.self, forKey: .url),
                  comments: try c.decodeIfPresent([CommandComment].self, forKey: .comments) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(verb, forKey: .kind)
        try c.encode(number, forKey: .number)
        try c.encode(url, forKey: .url)
        try c.encode(comments, forKey: .comments)
    }

    /// A comment's body as the prompt quotes it: cut to `maxQuoted` characters, each line
    /// behind `> `.
    public static func quote(_ body: String) -> String {
        // By scalar: `"\r\n"` is one Character.
        var text = body
        text.unicodeScalars.removeAll { $0 == "\r" }
        let cut = text.count > maxQuoted ? String(text.prefix(maxQuoted)) + "…" : text
        return cut.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> " + $0 }.joined(separator: "\n")
    }

    public func buildPrompt() -> String {
        let model = try? CoreAssets.command()
        let blocks = model?.blocks ?? [:]
        let (owner, repo) = PRRef.LocalRepo.coordinates(home: home)
        var out = [CommsText.fill(model?.scope[onPR ? "pr" : "issue"] ?? "",
                                  ["number": String(number), "owner": owner, "repo": repo])]
        if let note = PRRef.LocalRepo.gitlabNote(home) { out.append(note) }
        if let b = blocks["asked"] { out.append(b) }
        if let b = blocks["comment"] {
            out += comments.map { c in
                var whereText = ""
                if !c.path.isEmpty {
                    whereText = CommsText.fill(blocks["where"] ?? "", ["path": c.path])
                    if c.line > 0 {
                        whereText += CommsText.fill(blocks["whereLine"] ?? "", ["line": String(c.line)])
                    }
                }
                return CommsText.fill(b, ["url": c.url, "where": whereText, "quote": Self.quote(c.body)])
            }
        }
        let rating = ["url": url, "folder": PipelineSetRating.folder(PipelineLog.dir).path]
        let names = [onPR ? "pr" : "issue", "rating", "reply"] + (othersThreads ? [] : ["ownThreadsOnly"])
            + ["bar", "summary", "trailer"]
        for name in names {
            if let b = blocks[name] { out.append(name == "rating" ? CommsText.fill(b, rating) : b) }
        }
        if let b = blocks["diplomatTag"] { out.append(AgentModel.fillTag(b, model: AgentModel.detected())) }
        return out.joined(separator: "\n\n")
    }
}
