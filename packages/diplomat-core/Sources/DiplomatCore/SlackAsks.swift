import Foundation

// MARK: - The operator's own Slack asks

/// The operator's Slack messages that ask Diplomat for something, one conversation's
/// worth, and their agent's prompt. The JSON carries `"kind"`, the queue verb, so the same
/// object is a `build-prompt` payload, a `comms-react` one, and the Linux queue's
/// `RequestedWork.config`.
public struct SlackAsk: Codable, Equatable, Sendable {
    /// One of the operator's messages: an instruction.
    public struct Message: Codable, Equatable, Sendable {
        public var ts: String
        public var text: String
        public var permalink: String

        public init(ts: String, text: String, permalink: String) {
            self.ts = ts
            self.text = text
            self.permalink = permalink
        }
    }

    /// One message of the conversation around them, quoted to the agent as untrusted data.
    public struct Part: Codable, Equatable, Sendable {
        public var sender: String
        public var senderID: String
        public var ts: String
        public var text: String

        public init(sender: String, senderID: String, ts: String, text: String) {
            self.sender = sender
            self.senderID = senderID
            self.ts = ts
            self.text = text
        }
    }

    public static let kind = "slack"

    public var channelID: String
    /// Without the `#`; "" for a DM.
    public var channelName: String
    public var isDM: Bool
    /// The ts of the thread the messages are in, or of the first one when it is in none.
    public var rootTS: String
    /// The first is the one the ask was queued for, the rest in the order they joined it.
    public var messages: [Message]
    /// Oldest first.
    public var context: [Part]
    /// The repository picked (`SlackAsks.repo`), split from its key, so a GitLab one's owner
    /// starts with its host.
    public var owner: String
    public var repo: String
    public var reportPath: String
    /// That repository's checkout; nil for the primary repo root. Set by the front-end.
    public var checkout: String?

    public init(channelID: String, channelName: String = "", isDM: Bool = false, rootTS: String,
                messages: [Message], context: [Part] = [], owner: String, repo: String,
                reportPath: String, checkout: String? = nil) {
        self.channelID = channelID
        self.channelName = channelName
        self.isDM = isDM
        self.rootTS = rootTS
        self.messages = messages
        self.context = context
        self.owner = owner
        self.repo = repo
        self.reportPath = reportPath
        self.checkout = checkout
    }

    /// The queue's item: the channel and the first message, so a message joining no
    /// waiting ask is an ask of its own, even in a conversation whose agent already started.
    public var item: String { "\(channelID)/\(messages.first?.ts ?? rootTS)" }

    /// The conversation: asks with the same one join while one waits (`adding`).
    public var conversation: String { "\(channelID)/\(rootTS)" }

    public var number: Int { CommsTS.number(messages.first?.ts ?? rootTS) ?? 0 }

    /// Ids as `SlackMatch.id` spells them.
    public var messageIDs: [String] { messages.map { "\(channelID):\($0.ts)" } }

    public var place: String { isDM || channelName.isEmpty ? "DM" : "#\(channelName)" }

    /// The queue row and activity-feed label. Both front-ends tell runs apart by label, so
    /// it ends in the first message's local time.
    public var label: String {
        let prefix = (try? CoreAssets.slackAsks())?.labelPrefix ?? "Slack"
        let sent = Date(timeIntervalSince1970: TimeInterval(number) / 1_000_000)
        return "\(prefix) · \(place) · \(Self.clock.string(from: sent))"
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// This ask with `other`'s messages it lacks after its own, and the context of both
    /// less those messages, the newest `contextMessages` kept.
    public func adding(_ other: SlackAsk) -> SlackAsk {
        var out = self
        for m in other.messages where !out.messages.contains(where: { $0.ts == m.ts }) {
            out.messages.append(m)
        }
        let mine = Set(out.messages.map(\.ts))
        var parts: [String: Part] = [:]
        for p in context + other.context where !mine.contains(p.ts) { parts[p.ts] = p }
        let keep = (try? CoreAssets.slackAsks())?.contextMessages ?? 20
        out.context = Array(parts.values.sorted {
            (CommsTS.number($0.ts) ?? 0, $0.ts) < (CommsTS.number($1.ts) ?? 0, $1.ts)
        }.suffix(keep))
        return out
    }

    private enum CodingKeys: String, CodingKey {
        case kind, channelID, channelName, isDM, rootTS, messages, context, owner, repo,
             reportPath, checkout, label
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func s(_ k: CodingKeys) throws -> String { try c.decodeIfPresent(String.self, forKey: k) ?? "" }
        self.init(channelID: try s(.channelID), channelName: try s(.channelName),
                  isDM: try c.decodeIfPresent(Bool.self, forKey: .isDM) ?? false,
                  rootTS: try s(.rootTS),
                  messages: try c.decode([Message].self, forKey: .messages),
                  context: try c.decodeIfPresent([Part].self, forKey: .context) ?? [],
                  owner: try c.decodeIfPresent(String.self, forKey: .owner)
                      ?? CoreAssets.repoCoordinates().owner,
                  repo: try c.decodeIfPresent(String.self, forKey: .repo)
                      ?? CoreAssets.repoCoordinates().repo,
                  reportPath: try s(.reportPath),
                  checkout: try c.decodeIfPresent(String.self, forKey: .checkout))
    }

    /// `kind` and `label` are written for readers and never decoded.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.kind, forKey: .kind)
        try c.encode(channelID, forKey: .channelID)
        try c.encode(channelName, forKey: .channelName)
        try c.encode(isDM, forKey: .isDM)
        try c.encode(rootTS, forKey: .rootTS)
        try c.encode(messages, forKey: .messages)
        try c.encode(context, forKey: .context)
        try c.encode(owner, forKey: .owner)
        try c.encode(repo, forKey: .repo)
        try c.encode(reportPath, forKey: .reportPath)
        try c.encodeIfPresent(checkout, forKey: .checkout)
        try c.encode(label, forKey: .label)
    }

    public func buildPrompt() -> String {
        guard let model = try? CoreAssets.slackAsks() else { return "" }
        let b = model.prompt
        // Everything set outside a fence must stay on one line.
        func line(_ s: String) -> String { CommsText.oneLine(CommsText.defang(s)) }
        func sent(_ ts: String) -> String {
            CommsTS.number(ts).map {
                CommsLog.isoString(Date(timeIntervalSince1970: Double($0 / 1_000_000)))
            } ?? line(ts)
        }
        let values = ["owner": owner, "repo": repo, "channel": line(place),
                      "permalink": line(messages.first?.permalink ?? ""), "reportPath": reportPath]
        var out = [CommsText.fill(b.intro, values)]
        out += messages.map { m in
            CommsText.fill(b.mine, ["sent": sent(m.ts), "permalink": line(m.permalink),
                                    "quote": SlackAsks.quote(m.text, max: model.maxQuoted)])
        }
        if !context.isEmpty {
            out.append(b.context)
            out += context.map { p in
                CommsText.fillFenced(b.part, ["sender": line(p.sender), "senderID": line(p.senderID),
                                              "sent": sent(p.ts), "text": CommsText.defang(p.text)])
            }
            out.append(CommsText.fill(b.injection, values))
        }
        out += [CommsText.fill(b.work, values), b.slack, b.rules, b.summary, b.trailer,
                AgentModel.fillTag(b.diplomatTag, model: AgentModel.detected())]
        return out.joined(separator: "\n\n")
    }
}

/// Which of the operator's Slack messages are asks no agent took yet, read off Slack: their
/// own messages naming `phrase` or carrying `:emoji:`, without their `takenReaction`. Comms'
/// tick runs the scan (`CommsWatch.tick`) under its login; the front-ends add the reaction
/// when the ask's agent starts (`markTaken`).
public enum SlackAsks {
    /// A line of `text`, not quoted (`>`), names `phrase` as words (`CommsMatch.containsWord`,
    /// any case) or holds `:emoji:` as Slack spells an emoji in a message's text.
    public static func isAsk(_ text: String, phrase: String, emoji: String) -> Bool {
        text.components(separatedBy: "\n").contains { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix(">"), !line.hasPrefix("&gt;") else { return false }
            return CommsMatch.containsWord(line, phrase) || line.contains(":\(emoji):")
        }
    }

    public static func isAsk(_ text: String) -> Bool {
        guard let m = try? CoreAssets.slackAsks() else { return false }
        return isAsk(text, phrase: m.phrase, emoji: m.emoji)
    }

    /// Whether `slack_get_reactions`' `text` lists `user` among those who reacted `emoji`.
    public static func taken(reactions text: String, emoji: String, user: String) -> Bool {
        guard !user.isEmpty else { return false }
        return text.components(separatedBy: "\n").contains { line in
            line.hasPrefix(":\(emoji): ") && line.contains("(\(user))")
        }
    }

    /// The messages of `slack_read_thread` / `slack_read_channel` text. The server writes
    /// each message's fields (a `=== Message from` heading, or `From:`) and its `Message TS:`
    /// on lines of their own, and every line of its text after `>`, so a message cannot
    /// forge another's. The server's own trailer (`Reactions:`, `Thread: n replies`) is
    /// left out.
    public static func history(_ text: String) -> [SlackAsk.Part] {
        var out: [SlackAsk.Part] = []
        var who = (name: "", id: "")
        var current: SlackAsk.Part?
        var lines: [String] = []
        func flush() {
            guard var p = current else { return }
            while let last = lines.last,
                  last.hasPrefix("Reactions: ")
                    || last.range(of: #"^Thread: \d+ repl"#, options: .regularExpression) != nil {
                lines.removeLast()
            }
            p.text = lines.joined(separator: "\n")
            out.append(p)
            current = nil
            lines = []
        }
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix(">") {
                if current != nil {
                    lines.append(line.hasPrefix("> ") ? String(line.dropFirst(2)) : String(line.dropFirst()))
                }
            } else if line.hasPrefix("=== Message from ") {
                flush()
                who = sender(String(line.dropFirst("=== Message from ".count)))
            } else if line.hasPrefix("From: ") {
                flush()
                who = sender(String(line.dropFirst("From: ".count)))
            } else if line.hasPrefix("Message TS: ") {
                flush()
                current = SlackAsk.Part(sender: who.name, senderID: who.id,
                                        ts: line.dropFirst("Message TS: ".count)
                                            .trimmingCharacters(in: .whitespaces), text: "")
            } else if line.hasPrefix("=== ") || line.hasPrefix("--- ") {
                flush()
                who = ("", "")
            }
        }
        flush()
        return out
    }

    /// `Name <email> (U123) at …`: the name, and the last parenthesised id.
    private static func sender(_ s: String) -> (name: String, id: String) {
        let cut = [s.range(of: " <"), s.range(of: " (")].compactMap { $0?.lowerBound }.min() ?? s.endIndex
        var id = ""
        if let r = s.range(of: #"\(([A-Z][A-Z0-9]+)\)"#, options: [.regularExpression, .backwards]) {
            id = String(s[r].dropFirst().dropLast())
        }
        return (String(s[..<cut]).trimmingCharacters(in: .whitespaces), id)
    }

    /// The watched repository `texts` name, the trigger left out (a repository may share
    /// its name): the first of `settings.repos`, primary first, whose key or project name
    /// one of them holds as words, else the primary.
    public static func repo(_ texts: [String], settings: CommsSettings) -> String {
        var text = texts.joined(separator: "\n")
        if let model = try? CoreAssets.slackAsks() {
            text = text.replacingOccurrences(of: model.phrase, with: " ", options: .caseInsensitive)
                .replacingOccurrences(of: ":\(model.emoji):", with: " ")
        }
        return settings.repos.first { key in
            CommsMatch.containsWord(text, key)
                || CommsMatch.containsWord(text, String(key.split(separator: "/").last ?? ""))
        } ?? settings.repos[0]
    }

    /// `text` cut to `max` characters, each line behind `> `.
    static func quote(_ text: String, max: Int) -> String {
        var t = text
        t.unicodeScalars.removeAll { $0 == "\r" }
        let cut = t.count > max ? String(t.prefix(max)) + "…" : t
        return cut.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> " + $0 }.joined(separator: "\n")
    }

    /// The asks pending in the last `lookbackDays`: `me`'s own messages the two queries
    /// find whose text `isAsk` holds, not `asked` on this machine, without `me`'s
    /// `takenReaction` (read for the newest `maxReactionReads`; the rest wait for a later
    /// scan), one ask per conversation, oldest first, each with its conversation as context:
    /// its thread, or the channel's messages up to it when it opens none, less what
    /// `settings.bannedSenders` wrote. A message gone
    /// before its reactions are read is skipped; a context Slack refuses to read is left
    /// out, and said in `notices`.
    public static func scan(api: SlackAPI, me: CommsIdentity, settings: CommsSettings,
                            asked: [String: String], now: Date,
                            reportDir: URL) throws -> (asks: [SlackAsk], notices: [String]) {
        let model = try CoreAssets.slackAsks()
        let count = (try? CoreAssets.comms())?.searchCount ?? 20
        let after = Int(now.timeIntervalSince1970) - model.lookbackDays * 86_400
        var notices: [String] = []
        var found: [String: SlackMatch] = [:]
        for query in [model.queries.phrase, model.queries.emoji] {
            let q = query.filled(["user": me.userID])
            for page in 1...max(1, model.maxSearchPages) {
                let matches = try api.search(q, after: after, page: page, count: count)
                for m in matches where found[m.id] == nil { found[m.id] = m }
                guard matches.count >= count else { break }
                if page == model.maxSearchPages {
                    notices.append("More of your Slack asks than one poll reads "
                                   + "(\(model.maxSearchPages) pages of \(count)); the oldest wait")
                }
            }
        }
        let floor = after * 1_000_000
        let candidates = found.values.filter { m in
            !me.userID.isEmpty && m.user == me.userID && !m.isBot && !m.channel.id.isEmpty
                && (CommsTS.number(m.ts) ?? 0) >= floor && asked[m.id] == nil
                && isAsk(m.text, phrase: model.phrase, emoji: model.emoji)
        }.sorted { (CommsTS.number($0.ts) ?? 0, $0.id) > (CommsTS.number($1.ts) ?? 0, $1.id) }
        var pending: [SlackMatch] = []
        for m in candidates.prefix(model.maxReactionReads) {
            let text: String
            do {
                text = try api.reactions(channel: m.channel.id, ts: m.ts)
            } catch SlackError.api {
                continue
            }
            if !taken(reactions: text, emoji: model.takenReaction, user: me.userID) { pending.append(m) }
        }
        var order: [String] = []
        var byConversation: [String: [SlackMatch]] = [:]
        for m in pending.reversed() {
            let key = "\(m.channel.id)/\(m.threadTS.isEmpty ? m.ts : m.threadTS)"
            if byConversation[key] == nil { order.append(key) }
            byConversation[key, default: []].append(m)
        }
        var asks: [SlackAsk] = []
        for key in order {
            guard let group = byConversation[key], let first = group.first else { continue }
            let root = first.threadTS.isEmpty ? first.ts : first.threadTS
            let (owner, repo) = PRRef.splitSlug(repo(group.map(\.text), settings: settings)) ?? ("", "")
            var ask = SlackAsk(channelID: first.channel.id, channelName: first.channel.name,
                               isDM: first.channel.isDM, rootTS: root,
                               messages: group.map { .init(ts: $0.ts, text: $0.text, permalink: $0.permalink) },
                               owner: owner, repo: repo, reportPath: "")
            ask.reportPath = reportDir.appendingPathComponent("cc-\(ask.number).md").path
            do {
                var parts = history(try api.thread(channel: ask.channelID, ts: root, limit: 100))
                if parts.count <= 1 {
                    parts = history(try api.history(channel: ask.channelID, latest: root,
                                                    limit: model.contextMessages + 1))
                }
                ask = ask.adding(SlackAsk(channelID: ask.channelID, rootTS: root, messages: [],
                                          context: parts.filter { !settings.bannedSenders.contains($0.senderID) },
                                          owner: owner, repo: repo, reportPath: ""))
            } catch SlackError.api(let why) {
                notices.append("The conversation around your Slack ask in \(ask.place) could not "
                               + "be read, so its agent has your message alone: \(why)")
            }
            asks.append(ask)
        }
        return (asks, notices)
    }

    /// Puts the operator's `takenReaction` on each of `ask`'s messages, under Claude Code's
    /// Slack login unless `api` is given: the mark every machine's scan reads as taken.
    /// One line per message it could not mark; empty when all were.
    public static func markTaken(_ ask: SlackAsk, api given: SlackAPI? = nil) -> [String] {
        guard let model = try? CoreAssets.slackAsks() else {
            return ["assets/slack-asks.json could not be read"]
        }
        let comms = try? CoreAssets.comms()
        let api: SlackAPI
        do {
            api = try given ?? SlackAPI.signIn(refresh: {
                SlackToken.refresh(timeout: comms?.loginRefreshTimeoutSecs ?? 60)
            }).api
        } catch {
            return [error.localizedDescription]
        }
        api.deadline = Date().addingTimeInterval(Double(comms?.slackBudgetSecs ?? 60))
        return ask.messages.compactMap { m in
            do {
                try api.addReaction(channel: ask.channelID, ts: m.ts, emoji: model.takenReaction)
                return nil
            } catch {
                return ":\(model.takenReaction): could not be added to \(m.permalink): "
                    + error.localizedDescription
            }
        }
    }
}