import SwiftUI
import AppKit
import DiplomatCore

/// A live line under a row or a page's title: secondary text, orange for a warning, red
/// for a fault.
struct SettingsStatus: Equatable {
    enum Tone { case normal, warn, bad }
    let text: String
    var tone: Tone = .normal
}

/// How a row reads and writes its setting on the Store, in the values `settings.json`
/// spells. Writing goes through the property, so its observer's side effects run.
@MainActor
struct SettingAccess {
    let get: (Store) -> SettingsModel.Value
    let set: (Store, SettingsModel.Value) -> Void

    static func bool(_ kp: ReferenceWritableKeyPath<Store, Bool>) -> SettingAccess {
        SettingAccess(get: { .bool($0[keyPath: kp]) },
                      set: { s, v in if case .bool(let b) = v { s[keyPath: kp] = b } })
    }

    static func int(_ kp: ReferenceWritableKeyPath<Store, Int>) -> SettingAccess {
        SettingAccess(get: { .number(Double($0[keyPath: kp])) },
                      set: { s, v in if case .number(let n) = v { s[keyPath: kp] = Int(n.rounded()) } })
    }

    static func double(_ kp: ReferenceWritableKeyPath<Store, Double>) -> SettingAccess {
        SettingAccess(get: { .number($0[keyPath: kp]) },
                      set: { s, v in if case .number(let n) = v { s[keyPath: kp] = n } })
    }

    static func string(_ kp: ReferenceWritableKeyPath<Store, String>) -> SettingAccess {
        SettingAccess(get: { .string($0[keyPath: kp]) },
                      set: { s, v in if case .string(let t) = v { s[keyPath: kp] = t } })
    }

    static func raw<E: RawRepresentable>(_ kp: ReferenceWritableKeyPath<Store, E>) -> SettingAccess
        where E.RawValue == String {
        SettingAccess(get: { .string($0[keyPath: kp].rawValue) },
                      set: { s, v in if case .string(let t) = v, let e = E(rawValue: t) { s[keyPath: kp] = e } })
    }

    func bool(_ s: Store) -> Bool { if case .bool(let b) = get(s) { return b }; return false }
    func number(_ s: Store) -> Double { if case .number(let n) = get(s) { return n }; return 0 }
    func text(_ s: Store) -> String { if case .string(let t) = get(s) { return t }; return "" }
}

/// The bespoke editors `settings.json` names in a row's `custom`.
enum SettingsCustom: String, CaseIterable {
    case updateTime, update, claudeAccounts, agentToken, repoRoots, otherRepos, perAuthorDepth,
         pipelineRepos, pipelineLimits, linearLogin, slackLogin, allocator, tools

    /// Lists and tables, drawn under the row's title rather than beside it.
    var spans: Bool {
        switch self {
        case .claudeAccounts, .agentToken, .repoRoots, .otherRepos, .perAuthorDepth, .pipelineRepos,
             .pipelineLimits, .tools: return true
        case .updateTime, .update, .linearLogin, .slackLogin, .allocator: return false
        }
    }
}

/// The option lists a row's `optionsFrom` names.
enum SettingsOptions: String, CaseIterable {
    case reviewDepths, terminals, budgetConfidence

    @MainActor
    var options: [SettingsModel.Option] {
        switch self {
        case .reviewDepths:
            return ReviewCatalog.depths().map { .init(value: .string($0.id), label: $0.id.capitalized) }
        case .terminals:
            return SpawnTerminal.allCases.map { .init(value: .string($0.rawValue), label: SettingsRegistry.terminalLabel($0)) }
        case .budgetConfidence:
            return AgentDispatchGate.budgetConfidenceZ.keys.sorted().map { .init(value: .number(Double($0)), label: "\($0)%") }
        }
    }
}

/// The `{tokens}` of placeholders and long text.
enum SettingsToken: String, CaseIterable {
    case me, runner, nudge, defaultRepo, pipelineIssueModel, pipelinePRModel, pipelineSkipLabels,
         pipelineStopLabels, commsModel

    @MainActor
    func value(_ s: Store) -> String {
        switch self {
        case .me: return s.me.isEmpty ? "GitHub username" : s.me
        case .runner: return s.agentRunner.label
        case .nudge: return ApiErrorWatcher.continueMessage
        case .defaultRepo: return RepoPaths.defaultAgentRepo
        case .pipelineIssueModel: return (try? CoreAssets.pipeline())?.rater.model ?? ""
        case .pipelinePRModel: return (try? CoreAssets.pipeline())?.rater.prModel ?? ""
        case .pipelineSkipLabels: return (try? CoreAssets.pipeline())?.triageLabels.joined(separator: ", ") ?? ""
        case .pipelineStopLabels: return (try? CoreAssets.pipeline())?.stopLabels.joined(separator: ", ") ?? ""
        case .commsModel: return (try? CoreAssets.comms())?.model ?? ""
        }
    }
}

/// The named formats of a slider's value.
enum SettingsFormat: String, CaseIterable {
    case percentFree, usd, minutes, hours

    /// Formats whose 0 turns the setting off, read as the row's `minLabel`.
    var zeroIsOff: Bool { self == .percentFree || self == .minutes }

    func text(_ v: Double) -> String {
        let n = SettingsRegistry.number(v)
        switch self {
        case .percentFree: return "\(n)% free"
        case .usd: return "$\(n)"
        case .minutes: return v >= 60 && v.truncatingRemainder(dividingBy: 60) == 0
            ? "\(SettingsRegistry.number(v / 60)) h" : "\(n) min"
        case .hours: return v >= 48 && v.truncatingRemainder(dividingBy: 24) == 0
            ? "\(SettingsRegistry.number(v / 24)) d" : "\(n) h"
        }
    }
}

/// The buttons a row's `actions` names.
enum SettingsAction: String, CaseIterable {
    case connectProvider

    /// Opens the runner's own provider wizard in the terminal agents use: it is interactive.
    @MainActor
    func run(_ s: Store) {
        switch self {
        case .connectProvider:
            AgentSpawner.openTerminal(command: s.agentRunner.setupCommand, terminal: s.terminal)
        }
    }
}

/// What binds `settings.json` to this front-end. `DIPLOMAT_SETTINGS_TEST` pins every name
/// here to the file, both ways.
@MainActor
enum SettingsRegistry {
    static let platform = SettingsModel.macOS

    /// The file's pages as this platform draws them; none when it cannot be read.
    static let pages: [SettingsModel.Page] = (try? CoreAssets.settings())?.pages(on: platform) ?? []

    /// Every setting a row or a checkbox binds, by its id.
    static let access: [String: SettingAccess] = [
        "usernameOverride": .string(\.usernameOverride),
        "openAtLogin": .bool(\.openAtLogin),
        "reopenAfterCrash": .bool(\.reopenAfterCrash),
        "autoUpdate": .bool(\.autoUpdate),
        "notifyBans": .bool(\.notifyBans),
        "commsNotify": .bool(\.commsNotify),
        "agentRunner": .raw(\.agentRunner),
        "claudeModel": .string(\.claudeModel),
        "agentModel": .string(\.agentModel),
        "claudeAccountStrategy": .raw(\.claudeAccountStrategy),
        "agentHeadless": .bool(\.agentHeadless),
        "terminalChoice": .string(\.terminalChoice),
        "apiWatchEnabled": .bool(\.apiWatchEnabled),
        "apiWatchMessage": .string(\.apiWatchMessage),
        "agentQuietMinutes": .int(\.agentQuietMinutes),
        "runDeadlineEnabled": .bool(\.runDeadlineEnabled),
        "runDeadlineHours": .int(\.runDeadlineHours),
        "queueAutoRun": .bool(\.queueAutoRun),
        "autoTaskLimit": .int(\.autoTaskLimit),
        "githubPollMinutes": .int(\.githubPollMinutes),
        "prAutofixEnabled": .bool(\.prAutofixEnabled),
        "prAutofixConflicts": .bool(\.prAutofixConflicts),
        "prAutofixCI": .bool(\.prAutofixCI),
        "prAutofixThreads": .bool(\.prAutofixThreads),
        "autofixThreadsDepth": .string(\.autofixThreadsDepth),
        "conflictAttempts": .int(\.conflictAttempts),
        "diplomatCommentsEnabled": .bool(\.diplomatCommentsEnabled),
        "diplomatCommentsLookbackDays": .int(\.diplomatCommentsLookbackDays),
        "reviewRequestsEnabled": .bool(\.reviewRequestsEnabled),
        "reviewAllowlistRaw": .string(\.reviewAllowlistRaw),
        "autoReviewDefaultDepth": .string(\.autoReviewDefaultDepth),
        "autoApproveEnabled": .bool(\.autoApproveEnabled),
        "verdictWithholdSkill": .bool(\.verdictWithholdSkill),
        "verdictWithholdInstaller": .bool(\.verdictWithholdInstaller),
        "verdictWithholdCommunity": .bool(\.verdictWithholdCommunity),
        "softApproveEnabled": .bool(\.softApproveEnabled),
        "autoBudgetGate": .bool(\.autoBudgetGate),
        "autoBudgetConfidence": .int(\.autoBudgetConfidence),
        "autoBudgetFloorPct": .double(\.autoBudgetFloorPct),
        "autoBudgetReserveUsd": .double(\.autoBudgetReserveUsd),
        "minFreeMemoryPct": .int(\.minFreeMemoryPct),
        "memoryStopPct": .int(\.memoryStopPct),
        "minFreeDiskGiB": .double(\.minFreeDiskGiB),
        "pipelineEnabled": .bool(\.pipelineEnabled),
        "pipelineSyncMinutes": .int(\.pipelineSyncMinutes),
        "pipelineRate": .bool(\.pipelineRate),
        "pipelineIssueModel": .string(\.pipelineIssueModel),
        "pipelinePRModel": .string(\.pipelinePRModel),
        "pipelineMirrorGitHub": .bool(\.pipelineMirrorGitHub),
        "pipelineMirrorGitLab": .bool(\.pipelineMirrorGitLab),
        "pipelineMirrorLinear": .bool(\.pipelineMirrorLinear),
        "pipelineMirrorScope": .raw(\.pipelineMirrorScope),
        "pipelineFix": .bool(\.pipelineFix),
        "pipelineFastTrack": .bool(\.pipelineFastTrack),
        "pipelineMerge": .bool(\.pipelineMerge),
        "pipelineFracture": .bool(\.pipelineFracture),
        "pipelineFloorFiles": .int(\.pipelineFloorFiles),
        "pipelineFloorSourceFiles": .int(\.pipelineFloorSourceFiles),
        "pipelineFloorSourceLines": .int(\.pipelineFloorSourceLines),
        "pipelineFloorTestLines": .int(\.pipelineFloorTestLines),
        "pipelineDiffChars": .int(\.pipelineDiffChars),
        "pipelineSkipLabels": .string(\.pipelineSkipLabels),
        "pipelineStopLabels": .string(\.pipelineStopLabels),
        "pipelineLinearTeamsRaw": .string(\.pipelineLinearTeamsRaw),
        "commsEnabled": .bool(\.commsEnabled),
        "commsPollMinutes": .int(\.commsPollMinutes),
        "commsKeywordsRaw": .string(\.commsKeywordsRaw),
        "commsSenderAllowlistRaw": .string(\.commsSenderAllowlistRaw),
        "commsActRequests": .bool(\.commsActRequests),
        "commsActBumps": .bool(\.commsActBumps),
        "commsActInvestigations": .bool(\.commsActInvestigations),
        "commsDepth": .string(\.commsDepth),
        "commsSlackAsks": .bool(\.commsSlackAsks),
        "commsModel": .string(\.commsModel),
        "deviceIdleFreeMinutes": .int(\.deviceIdleFreeMinutes),
        "deviceIdleLeasedMinutes": .int(\.deviceIdleLeasedMinutes),
        "networkEnabled": .bool(\.networkEnabled),
        "networkRequiredMinimumH": .int(\.networkRequiredMinimumH),
        "networkMaximumAcceptedH": .int(\.networkMaximumAcceptedH),
        "networkDevices": .bool(\.networkDevices),
    ]

    /// Live lines under a row, by its id.
    static let statuses: [String: (Store) -> [SettingsStatus]] = [
        "usernameOverride": SettingsStatuses.username,
        "openAtLogin": { SettingsStatuses.startup($0, "login-entry") },
        "reopenAfterCrash": { SettingsStatuses.startup($0, "watchdog") },
        "autoUpdate": { SettingsStatuses.startup($0, "autoupdate") },
        "update": SettingsStatuses.update,
        "agentHeadless": SettingsStatuses.headless,
        "terminalChoice": SettingsStatuses.terminal,
        "apiWatchEnabled": SettingsStatuses.apiWatch,
        "repoRoots": SettingsStatuses.repoRoots,
        "prAutofixEnabled": SettingsStatuses.autofixPoll,
        "reviewRequestsEnabled": SettingsStatuses.reviewCounts,
        "pipelineLinearTeamsRaw": SettingsStatuses.linearTeams,
        "linearLogin": SettingsStatuses.linearLogin,
        "commsEnabled": SettingsStatuses.comms,
        "slackLogin": SettingsStatuses.slackTest,
        "allocator": SettingsStatuses.allocator,
        "deviceIdleFreeMinutes": SettingsStatuses.deviceIdle,
        "deviceIdleLeasedMinutes": SettingsStatuses.deviceIdle,
        "networkEnabled": SettingsStatuses.network,
        "networkMaximumAcceptedH": SettingsStatuses.networkHours,
    ]

    /// The line under a page's title, by page id.
    static let pageStates: [String: (Store) -> SettingsStatus?] = [
        "agents": SettingsStatuses.agentsPage,
        "repos": SettingsStatuses.reposPage,
        "work": SettingsStatuses.workPage,
        "pipeline": SettingsStatuses.pipelinePage,
        "slack": SettingsStatuses.slackPage,
        "devices": SettingsStatuses.devicesPage,
        "network": SettingsStatuses.networkPage,
        "panel": SettingsStatuses.panelPage,
    ]

    // MARK: rows

    static func page(_ id: String) -> SettingsModel.Page? { pages.first { $0.id == id } }

    static func page(holding rowId: String) -> SettingsModel.Page? {
        pages.first { $0.blocks.contains { $0.rows.contains { $0.id == rowId } } }
    }

    static func row(_ id: String) -> SettingsModel.Row? {
        for page in pages { for block in page.blocks { if let r = block.rows.first(where: { $0.id == id }) { return r } } }
        return nil
    }

    /// Whether the row is drawn: its `showIf` holds.
    static func visible(_ row: SettingsModel.Row, _ s: Store) -> Bool {
        guard let c = row.showIf, let a = access[c.id] else { return true }
        return c.holds(a.get(s))
    }

    /// Whether the row is live: every switch its `enableIf` names is on.
    static func enabled(_ row: SettingsModel.Row, _ s: Store) -> Bool {
        row.enableIf.allSatisfy { access[$0]?.bool(s) ?? true }
    }

    static func options(_ row: SettingsModel.Row) -> [SettingsModel.Option] {
        let listed = row.options ?? row.optionsFrom.flatMap(SettingsOptions.init(rawValue:))?.options ?? []
        guard let empty = row.empty, let label = row.emptyLabel else { return listed }
        return [SettingsModel.Option(value: empty, label: label)] + listed
    }

    static func filled(_ text: String?, _ s: Store) -> String? {
        text.map { SettingsModel.fill($0) { SettingsToken(rawValue: $0)?.value(s) } }
    }

    static func statuses(_ row: SettingsModel.Row, _ s: Store) -> [SettingsStatus] {
        statuses[row.id]?(s) ?? []
    }

    /// Whether the control goes under the title: a list, or one that would leave the title
    /// too little room beside it.
    static func spans(_ row: SettingsModel.Row, _ s: Store) -> Bool {
        let width: CGFloat
        switch row.control {
        case .custom:
            if row.custom == SettingsCustom.linearLogin.rawValue { return s.linearKey != nil && s.linearLogin == nil }
            return row.custom.flatMap(SettingsCustom.init(rawValue:))?.spans ?? true
        case .segmented:
            // Every segment is as wide as the widest.
            let options = options(row)
            width = CGFloat(options.count) * ((options.map { textWidth($0.label) }.max() ?? 0) + 18)
        case .checks:
            width = row.items.reduce(0) { $0 + textWidth($1.label) + 38 }
        case .text:
            let shown = access[row.id]?.text(s) ?? ""
            if textWidth(shown.isEmpty ? filled(row.placeholder, s) ?? "" : shown) > SettingsMetrics.fieldWidth - 16 {
                return true
            }
            width = SettingsMetrics.fieldWidth
        case .toggle, .menu, .slider, .number:
            return false
        }
        let label = max(textWidth(row.title) + (row.more == nil ? 0 : 24), SettingsMetrics.labelWidth)
        return (row.nested ? SettingsMetrics.row - SettingsMetrics.indent : SettingsMetrics.row) - 20 - width < label
    }

    static func textWidth(_ s: String) -> CGFloat {
        (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
    }

    /// `v` without a fraction when it has none.
    nonisolated static func number(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }

    /// A slider's or field's value as its row's `format` reads it.
    static func formatted(_ row: SettingsModel.Row, _ v: Double) -> String {
        guard let format = row.format else { return number(v) }
        if let named = SettingsFormat(rawValue: format) {
            if named.zeroIsOff, v == 0, let off = row.minLabel { return off }
            return named.text(v)
        }
        return SettingsModel.fill(format) { $0 == "n" ? number(v) : nil }
    }

    /// The row's value in a few words, for a search result.
    static func summary(_ row: SettingsModel.Row, _ s: Store) -> String? {
        let a = access[row.id]
        switch row.control {
        case .toggle:
            return a.map { $0.bool(s) ? "On" : "Off" }
        case .segmented, .menu:
            guard let v = a?.get(s) else { return nil }
            return options(row).first { $0.value == v }?.label
        case .slider:
            return a.map { formatted(row, $0.number(s)) }
        case .number:
            return a.map { [number($0.number(s)), row.unit].compactMap { $0 }.joined(separator: " ") }
        case .text:
            let t = a?.text(s) ?? ""
            return t.isEmpty ? filled(row.placeholder, s) : t
        case .checks:
            let on = row.items.filter { access[$0.id]?.bool(s) ?? false }.count
            return "\(on) of \(row.items.count)"
        case .custom:
            return row.custom.flatMap(SettingsCustom.init(rawValue:)).flatMap { SettingsStatuses.summary($0, s) }
        }
    }

    /// A terminal's segment: its name, and why it cannot be picked when it can't.
    static func terminalLabel(_ term: SpawnTerminal) -> String {
        let why = term.isInstalled ? term.unavailableReason : "not installed"
        guard let why else { return term.title }
        return "\(term.title) (\(why))"
    }

    // MARK: search

    struct Hit: Identifiable {
        let page: SettingsModel.Page
        let rows: [SettingsModel.Row]
        var id: String { page.id }
    }

    /// The pages with a row matching `query`, each with those rows; a row hidden by its
    /// `showIf` is not offered.
    static func search(_ query: String, _ s: Store) -> [Hit] {
        pages.compactMap { page in
            let rows = page.blocks.flatMap(\.rows).filter { $0.matches(query) && visible($0, s) }
            return rows.isEmpty ? nil : Hit(page: page, rows: rows)
        }
    }
}

enum SettingsMetrics {
    /// The content column: a label and its control read badly far apart, so a page keeps
    /// to this width, centred in the pane.
    static let column: CGFloat = 680
    static let sidebar: CGFloat = 210
    /// What a row's content gets of the column, inside its section's insets.
    static let row: CGFloat = 540
    static let indent: CGFloat = 22
    /// The narrowest a title and its help may be beside a control.
    static let labelWidth: CGFloat = 200
    static let fieldWidth: CGFloat = 260
    static let sliderWidth: CGFloat = 200
}