import SwiftUI
import AppKit
import DiplomatCore

/// The Comms screen: what Diplomat saw in Slack and what it did about it.
///
/// Draws `store.commsItems`, the same `CommsLog.fold` the Linux twin draws, one row per
/// Slack channel (`CommsConversation`) that unfolds into a replica of its chat. Read-only
/// apart from links out: the switches are in Settings, and the queued work is managed
/// from the Agent-tasks list like any other ask. Its fonts and colours are `CommsStyle`.
struct CommsView: View {
    @EnvironmentObject var store: Store
    @Binding var isPresented: Bool

    /// The seen mark as of opening, which moves the Store's to now: highlighting against
    /// this keeps what was new on arrival drawn as new for the visit.
    @State private var openedSeenAt: Date?
    /// Conversations drawn as chats, by channel id.
    @State private var expanded: Set<String>

    /// Seeded only by the headless renders.
    init(isPresented: Binding<Bool>, seedExpanded: Set<String> = []) {
        _isPresented = isPresented
        _expanded = State(initialValue: seedExpanded)
    }

    var body: some View {
        let items = store.commsItems
        let jobs = items.filter { $0.queueKey != nil }
        let senders = store.bannedAuthors.filter(\.isSlack)
        return VStack(alignment: .leading, spacing: 8) {
            header
            statusLine
            if let error = store.commsError {
                errorBanner(error)
            }
            if !senders.isEmpty { bannedStrip(senders) }
            if !items.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    conversationsColumn(items)
                        .frame(width: MainRoot.columnWidth, alignment: .topLeading)
                    jobsColumn(jobs)
                        .frame(width: MainRoot.columnWidth, alignment: .topLeading)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onAppear {
            if openedSeenAt == nil { openedSeenAt = store.commsSeenAt }
            store.markCommsSeen()
        }
        .onChange(of: store.commsItems) { store.markCommsSeen() }
    }

    // MARK: - Header and status

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "bubble.left.and.bubble.right.fill").foregroundStyle(.secondary)
            Text("Comms").font(.subheadline.bold())
            Spacer()
            Button { withAnimation(.easeInOut(duration: 0.15)) { isPresented = false } } label: {
                Text("Done").bold()
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
        }
    }

    private var statusLine: some View {
        let text = statusText
        let tint: Color = !store.commsEnabled ? .secondary
            : (store.commsError == nil ? .green : .orange)
        return HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
        }
    }

    private var statusText: String {
        guard store.commsEnabled else { return "Off: switch Comms on in Settings to watch Slack." }
        let secs = Store.commsPollInterval
        var parts: [String] = []
        if let me = store.commsIdentity {
            parts.append("Watching Slack as " + Store.commsWho(me))
        } else {
            parts.append("Watching Slack")
        }
        parts.append("last poll \(Fmt.clock(store.commsLastPoll))")
        // `Fmt.duration` reads anything under a minute as "just now".
        parts.append("every " + (secs < 60 ? "\(Int(secs))s" : Fmt.duration(secs)))
        return parts.joined(separator: " · ")
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10)).foregroundStyle(.orange)
            Text(message).font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .cardChrome(fill: Color.orange.opacity(0.14))
    }

    // MARK: - Banned senders

    private func bannedStrip(_ bans: [BannedAuthor]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "hand.raised.fill").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.red)
                Text("BANNED SENDERS").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.red).kerning(0.5)
                Text("\(bans.count)").font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.red)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.red.opacity(0.15)))
                Text("prompt injection · their messages are not triaged · un-ban in the panel's Banned list")
                    .font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
            }
            ForEach(bans) { ban in
                BannedSenderRow(ban: ban, place: store.commsPlace(of: ban))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardChrome(fill: Color.red.opacity(0.08), padding: 6)
    }

    // MARK: - Conversations

    private func conversationsColumn(_ items: [CommsItem]) -> some View {
        let all = CommsConversation.list(items, unreadSince: openedSeenAt ?? store.commsSeenAt)
        let new = all.map(\.unread).reduce(0, +)
        return VStack(alignment: .leading, spacing: 3) {
            columnTitle("CONVERSATIONS", count: all.count, caption: new == 0 ? nil : "\(new) new")
            ForEach(all.prefix(CommsConversation.maxRows)) { c in
                ConversationRow(conversation: c, me: store.commsIdentity,
                                expanded: expanded.contains(c.id)) {
                    if expanded.contains(c.id) { expanded.remove(c.id) } else { expanded.insert(c.id) }
                }
            }
        }
    }

    // MARK: - Jobs

    private func jobsColumn(_ jobs: [CommsItem]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            columnTitle("JOBS", count: jobs.count, caption: nil)
            if jobs.isEmpty {
                Text("Nothing a ping asked for is queued yet.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .cardChrome(padding: 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(jobs, id: \.message.id) { item in
                JobRow(item: item, status: jobStatus(item))
            }
        }
    }

    /// The log has no line for a queued ask until it spawns, so the queue is asked too.
    private func jobStatus(_ item: CommsItem) -> JobRow.Status {
        if item.finishedAt != nil { return .done }
        let key = item.queueKey ?? ""
        if store.startingTasks.contains(where: { $0.id == key }) { return .running }
        if item.startedAt != nil, !Store.commsNeverStarted(item) { return .running }
        if store.queuedTasks.contains(where: { $0.id == key }) { return .queued }
        return .notQueued
    }

    private func columnTitle(_ title: String, count: Int, caption: String?) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary).kerning(0.5)
            Text("\(count)").font(.system(size: 9).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(Color.gray.opacity(0.15)))
            if let caption {
                Text(caption).font(.system(size: 9, weight: .bold)).foregroundStyle(CommsStyle.unread)
            }
            Spacer()
        }
    }
}

/// The Comms screen's fonts, fills and tints, so restyling it is an edit here.
enum CommsStyle {
    static let text = Font.system(size: 11)
    static let name = Font.system(size: 11, weight: .semibold)
    static let small = Font.system(size: 10)
    static let caption = Font.system(size: 9)
    static let time = Font.system(size: 9).monospacedDigit()

    static let unread = Color.blue
    static let rowFill = Color.gray.opacity(0.07)
    static let unreadFill = Color.blue.opacity(0.13)
    static let bannedFill = Color.red.opacity(0.10)
    static let muted = Color.secondary

    /// The chat's time column.
    static let gutter: CGFloat = 30
    /// The width of a triage line's rule.
    static let rule: CGFloat = 2

    static func tint(_ action: CommsAction?, bannedSender: Bool = false) -> Color {
        if bannedSender { return .red }
        switch action {
        case .bump?:        return .orange
        case .review?:      return .purple
        case .fixIssue?:    return .green
        case .investigate?: return .teal
        case .injection?:   return .red
        case .none?, nil:   return .secondary
        }
    }
}

/// One Slack channel's pings, as the Comms screen draws them: a DM, a group DM or a
/// channel, the replies in its threads included.
struct CommsConversation: Identifiable {
    static let maxRows = 30
    static let maxMessages = 50

    /// The channel id.
    let id: String
    /// Oldest first; a row for a target past the first (`CommsMessage.isExtraTarget`) is in
    /// `extraTargets` instead.
    let pings: [CommsItem]
    /// Those rows, by the id of the message they repeat.
    let extraTargets: [String: [CommsItem]]
    /// How many of `pings` were recorded after the seen mark.
    let unread: Int

    /// The newest conversation first.
    static func list(_ items: [CommsItem], unreadSince: Date) -> [CommsConversation] {
        var order: [String] = []
        var by: [String: [CommsItem]] = [:]
        for item in items {
            if by[item.message.channelID] == nil { order.append(item.message.channelID) }
            by[item.message.channelID, default: []].append(item)
        }
        return order.compactMap { id -> CommsConversation? in
            let rows = by[id] ?? []
            let pings = rows.filter { !$0.message.isExtraTarget }
                .sorted { (sent($0), $0.message.id) < (sent($1), $1.message.id) }
            guard !pings.isEmpty else { return nil }
            return CommsConversation(
                id: id, pings: pings,
                extraTargets: Dictionary(grouping: rows.filter(\.message.isExtraTarget)) {
                    CommsMessage.messageID(of: $0.message.id)
                },
                unread: pings.filter { $0.at > unreadSince }.count)
        }
        .sorted { (sent($0.newest), $0.id) > (sent($1.newest), $1.id) }
    }

    private static func sent(_ item: CommsItem) -> Int { CommsTS.number(item.message.ts) ?? 0 }

    var newest: CommsItem { pings[pings.count - 1] }

    var isChannel: Bool { !newest.message.isDM }

    /// Who wrote its pings, in the order they first did.
    var senders: [String] {
        var out: [String] = []
        for p in pings where !out.contains(p.message.sender) { out.append(p.message.sender) }
        return out
    }

    /// A channel's name; a DM's person, a group DM's people.
    var title: String {
        guard !isChannel else { return newest.message.place }
        let people = senders
        return people.prefix(3).joined(separator: ", ")
            + (people.count > 3 ? " +\(people.count - 3)" : "")
    }

    /// Whether the collapsed row names who wrote its newest message.
    var namesSender: Bool { isChannel || senders.count > 1 }

    /// The ping whose triage the row's pill shows: the newest ping, or the one it was
    /// triaged with. Nil while the newest ping waits for triage.
    var triage: CommsItem? {
        if newest.decision != nil { return newest }
        return newest.triagedWith.flatMap { held in pings.first { $0.message.id == held } }
    }

    var banned: Bool {
        (pings + extraTargets.values.joined()).contains(where: CommsTriage.banned)
    }

    /// Neither triaged nor answered with another ping.
    static func waiting(_ item: CommsItem) -> Bool {
        item.decision == nil && item.triagedWith == nil
    }

    /// What the unfolded row draws, top to bottom.
    enum Line: Identifiable {
        /// Before the first message of a day other than today's, and of each day after it.
        case day(Date)
        case message(CommsItem, showsSender: Bool)
        /// After a message holding a decision: it, and its targets past the first.
        case triage(CommsItem, extras: [CommsItem])
        /// After each run of pings no triage has answered yet: the id of its last.
        case waiting(String)

        var id: String {
            switch self {
            case .day(let d):            return "day:\(Int(d.timeIntervalSince1970))"
            case .message(let i, _):     return "message:" + i.message.id
            case .triage(let i, _):      return "triage:" + i.message.id
            case .waiting(let id):       return "waiting:" + id
            }
        }
    }

    /// The newest `maxMessages` pings as a chat. A ping triaged with another
    /// (`triagedWith`) has no triage line of its own: the one after the ping holding its
    /// decision covers it.
    func chat(now: Date = Date()) -> [Line] {
        let cal = Calendar.current
        var lines: [Line] = []
        var previous: CommsItem?
        let shown = Array(pings.suffix(Self.maxMessages))
        for (i, item) in shown.enumerated() {
            let day = cal.startOfDay(for: Self.sentDate(item))
            let newDay = previous.map { cal.startOfDay(for: Self.sentDate($0)) != day }
                ?? !cal.isDate(day, inSameDayAs: now)
            if newDay { lines.append(.day(day)) }
            lines.append(.message(item, showsSender: newDay
                                    || previous?.message.sender != item.message.sender))
            if item.decision != nil {
                lines.append(.triage(item, extras: extraTargets[item.message.id] ?? []))
            }
            if Self.waiting(item), i + 1 == shown.count || !Self.waiting(shown[i + 1]) {
                lines.append(.waiting(item.message.id))
            }
            previous = item
        }
        return lines
    }

    /// When Slack says it was sent; when it was recorded, for a ts that is no number.
    static func sentDate(_ item: CommsItem) -> Date {
        CommsTS.number(item.message.ts).map { Date(timeIntervalSince1970: Double($0) / 1_000_000) }
            ?? item.at
    }

    /// Its text with the operator's own `<@id>` mentions as `@handle`.
    static func readable(_ m: CommsMessage, me: CommsIdentity?) -> String {
        guard let me, !me.userID.isEmpty else { return m.text }
        return m.text.replacingOccurrences(of: "<@\(me.userID)>", with: "@\(me.handle)")
    }
}

/// What the screen says about one ping's triage: its pill, its words, whether it is
/// marked banned.
enum CommsTriage {
    /// Unless the tick caught the sender and their ban failed (`Store.commsUnbannedOutcome`).
    static func fromBannedSender(_ item: CommsItem) -> Bool {
        guard let d = item.decision, d.reason.hasPrefix(CommsWatch.bannedPrefix) else { return false }
        return Store.commsUnbannedOutcome(d).map { item.outcome != $0 } ?? true
    }

    /// The ping that got its sender banned, one a banned sender sent, or an ask whose
    /// run a ban stopped.
    static func banned(_ item: CommsItem) -> Bool {
        let outcome = item.outcome ?? ""
        return fromBannedSender(item) || outcome == Store.commsSenderBannedOutcome
            || (item.decision?.action == .injection
                && (outcome.hasPrefix(Store.commsBannedOutcomePrefix)
                    || outcome.hasSuffix(Store.commsAlreadyBannedSuffix)))
            || Store.commsStoppedByBan(item)
    }

    /// "triaging" for a ping with no decision.
    static func word(_ item: CommsItem?) -> String {
        guard let item, let d = item.decision else { return "triaging" }
        if fromBannedSender(item) { return "banned sender" }
        let ref = CommsSettings.ref(d.number, repo: d.targets.first?.repo ?? "")
        switch d.action {
        case .none:        return "none"
        case .bump:        return "bump \(ref)"
        case .review:      return "review \(ref)"
        case .fixIssue:    return "fix \(ref)"
        case .investigate: return "investigate"
        case .injection:   return "injection"
        }
    }

    static func pill(_ item: CommsItem?) -> StatusPill {
        StatusPill(text: word(item),
                   tint: CommsStyle.tint(item?.decision?.action,
                                         bannedSender: item.map(fromBannedSender) ?? false))
    }

    /// A `none` usually has only a reason; an injection shows the words it quoted. A ping
    /// left untriaged for a sender the tick caught, whose ban failed, has none: its outcome
    /// says why.
    static func detail(_ item: CommsItem) -> String {
        guard let d = item.decision else { return "" }
        if d.action == .injection { return "\"\(d.evidence)\" - \(d.reason)" }
        if fromBannedSender(item) { return d.reason }
        if Store.commsUnbannedOutcome(d) != nil { return "" }
        return d.summary.isEmpty ? d.reason : d.summary
    }

    static func outcome(_ item: CommsItem) -> String { item.outcome ?? "not acted on yet" }
}

/// One conversation: a line saying who, what its newest triage made of it, its newest
/// message and when; tapped, it unfolds into the chat (`ChatReplica`).
private struct ConversationRow: View {
    let conversation: CommsConversation
    let me: CommsIdentity?
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        let c = conversation
        let fill = c.banned ? CommsStyle.bannedFill
            : (c.unread > 0 ? CommsStyle.unreadFill : CommsStyle.rowFill)
        return VStack(alignment: .leading, spacing: 5) {
            line
            if expanded {
                Divider()
                ChatReplica(conversation: c, me: me)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardChrome(fill: fill, padding: 5)
    }

    private var line: some View {
        let c = conversation
        let m = c.newest.message
        let text = Store.snippet(CommsConversation.readable(m, me: me), max: 400)
        return HStack(spacing: 5) {
            Circle().fill(c.unread > 0 ? CommsStyle.unread : Color.clear).frame(width: 6, height: 6)
            Text(c.title).font(CommsStyle.name).lineLimit(1).fixedSize()
            if c.unread > 0 { UnreadBadge(count: c.unread) }
            CommsTriage.pill(c.triage).fixedSize()
            if c.banned, !(c.triage.map(CommsTriage.fromBannedSender) ?? false) {
                StatusPill(text: "BANNED", tint: .red, symbol: "hand.raised.fill").fixedSize()
            }
            Text(c.namesSender ? "\(m.sender): \(text)" : text)
                .font(CommsStyle.text).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(-1)
            Text(CommsClock.short(CommsConversation.sentDate(c.newest)))
                .font(CommsStyle.time).foregroundStyle(CommsStyle.muted).fixedSize()
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .bold)).foregroundStyle(CommsStyle.muted)
                .frame(width: 8)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .accessibilityAddTraits(.isButton)
    }
}

private struct UnreadBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)").font(.system(size: 9, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(CommsStyle.unread))
            .fixedSize()
    }
}

/// A conversation's pings drawn as its chat (`CommsConversation.chat`).
private struct ChatReplica: View {
    let conversation: CommsConversation
    let me: CommsIdentity?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(conversation.chat()) { line in
                switch line {
                case .day(let d):
                    DayLine(day: d)
                case .message(let item, let showsSender):
                    ChatMessage(item: item, showsSender: showsSender, me: me)
                case .triage(let item, let extras):
                    TriageLine(item: item, extras: extras)
                        .padding(.leading, CommsStyle.gutter + 6)
                case .waiting:
                    Text("waiting for the next poll's triage")
                        .font(CommsStyle.small).italic().foregroundStyle(CommsStyle.muted)
                        .padding(.leading, CommsStyle.gutter + 6)
                }
            }
        }
        .padding(.leading, 11)
    }
}

private struct DayLine: View {
    let day: Date

    var body: some View {
        HStack(spacing: 6) {
            Text(CommsClock.day(day)).font(CommsStyle.caption.bold())
                .foregroundStyle(CommsStyle.muted).fixedSize()
            Rectangle().fill(Color.gray.opacity(0.25)).frame(height: 1)
        }
        .padding(.top, 2)
    }
}

private struct ChatMessage: View {
    let item: CommsItem
    let showsSender: Bool
    let me: CommsIdentity?

    var body: some View {
        let m = item.message
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(Fmt.clock(CommsConversation.sentDate(item)))
                .font(CommsStyle.time).foregroundStyle(CommsStyle.muted)
                .frame(width: CommsStyle.gutter, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                if showsSender {
                    Text(m.sender).font(CommsStyle.name)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if !m.threadTS.isEmpty { ThreadMark() }
                    Text(CommsConversation.readable(m, me: me)).font(CommsStyle.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

private struct ThreadMark: View {
    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "arrow.turn.down.right").font(.system(size: 7, weight: .bold))
            Text("thread").font(CommsStyle.caption)
        }
        .foregroundStyle(CommsStyle.muted)
        .fixedSize()
    }
}

/// A decision under the message holding it: its pill, what it read, what came of it, and
/// each further target's pill and outcome below.
private struct TriageLine: View {
    let item: CommsItem
    let extras: [CommsItem]

    var body: some View {
        let tint = CommsStyle.tint(item.decision?.action,
                                   bannedSender: CommsTriage.fromBannedSender(item))
        return HStack(alignment: .top, spacing: 6) {
            Rectangle().fill(tint.opacity(0.6)).frame(width: CommsStyle.rule)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    CommsTriage.pill(item).fixedSize()
                    Text(CommsTriage.detail(item)).font(CommsStyle.small)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let url = URL(string: item.message.permalink), !item.message.permalink.isEmpty {
                        Button("Open in Slack") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.link).font(CommsStyle.small)
                            .fixedSize()
                    }
                }
                Text(CommsTriage.outcome(item)).font(CommsStyle.small)
                    .foregroundStyle(CommsStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(extras, id: \.message.id) { extra in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        CommsTriage.pill(extra).fixedSize()
                        Text(CommsTriage.outcome(extra)).font(CommsStyle.small)
                            .foregroundStyle(CommsStyle.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The screen's times: a clock today, the day before.
enum CommsClock {
    static func short(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? Fmt.clock(date) : day(date, now: now)
    }

    /// "Today", "Yesterday", "Mon 7 Dec".
    static func day(_ date: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        if cal.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now),
           cal.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        let f = DateFormatter()
        f.dateFormat = "EEE d MMM"
        return f.string(from: date)
    }
}

/// One Slack sender on the ban list: who, when, where and the words that got them banned.
private struct BannedSenderRow: View {
    let ban: BannedAuthor
    let place: String?

    var body: some View {
        let id = ban.slackUserID ?? ""
        let when = ban.ago()
        let absolute = ban.atDate.map(BannedAuthor.absolute) ?? "unknown time"
        let evidence = (ban.evidence ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = evidence.isEmpty ? "" : "\"" + Store.snippet(evidence, max: 300) + "\""
        let link = ban.whereURL
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(ban.displayName).font(.system(size: 11, weight: .semibold)).fixedSize()
            Text(id).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                .fixedSize()
            if let place {
                Text(place).font(.system(size: 10)).foregroundStyle(.secondary).fixedSize()
            }
            Text("banned \(when)").font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.red)
                .fixedSize()
                .tooltip("Banned \(absolute)")
            Text(quoted).font(.system(size: 10)).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(-1)
                .tooltip(evidence)
            if let link {
                Button("Open in Slack") { NSWorkspace.shared.open(link) }
                    .buttonStyle(.link).font(.system(size: 10))
                    .fixedSize()
            }
        }
    }
}

private struct JobRow: View {
    enum Status {
        case queued, running, done, notQueued

        var word: String {
            switch self {
            case .queued:    return "queued"
            case .running:   return "running"
            case .done:      return "done"
            case .notQueued: return "not queued"
            }
        }

        var tint: Color {
            switch self {
            case .queued:    return .orange
            case .running:   return .blue
            case .done:      return .green
            case .notQueued: return .secondary
            }
        }
    }

    let item: CommsItem
    let status: Status

    var body: some View {
        let report = reportURL
        let times = timesText
        return HStack(spacing: 6) {
            Text(item.label ?? item.queueKey ?? "").font(.system(size: 11, weight: .semibold))
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            StatusPill(text: status.word, tint: status.tint).fixedSize()
            if let report {
                Button("Report") { NSWorkspace.shared.open(report) }
                    .buttonStyle(.link).font(.system(size: 10))
                    .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardChrome(padding: 5)
        .tooltip(times)
    }

    private var timesText: String {
        var parts = ["asked \(Fmt.clock(item.at))"]
        if let s = item.startedAt { parts.append("started \(Fmt.clock(s))") }
        if let f = item.finishedAt { parts.append("finished \(Fmt.clock(f))") }
        return parts.joined(separator: " · ")
    }

    /// Must match the report path `InvestigateConfig` hands the agent.
    private var reportURL: URL? {
        guard item.queueKey?.hasPrefix(AgentTaskQueue.investigateAction + ":") == true,
              let n = CommsTS.number(item.message.ts) else { return nil }
        let url = CommsLog.reportsDir().appendingPathComponent("\(n).md")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
