import SwiftUI
import AppKit
import DiplomatCore

/// The live parts of the Settings screen: what a row's status line, a page's state line
/// and a search result's value say, read off the Store.
@MainActor
enum SettingsStatuses {
    private static func plain(_ text: String) -> [SettingsStatus] { [SettingsStatus(text: text)] }

    /// A ⚠-led message from the shared helpers, without the glyph: tone carries it here.
    private static func unmarked(_ text: String) -> String {
        text.hasPrefix("⚠ ") ? String(text.dropFirst(2)) : text
    }

    static func username(_ s: Store) -> [SettingsStatus] {
        s.usernameOverride.trimmingCharacters(in: .whitespaces).isEmpty && s.me.isEmpty
            ? plain("gh is not signed in") : []
    }

    static func startup(_ s: Store, _ script: String) -> [SettingsStatus] {
        s.startupError.split(separator: "\n").filter { $0.contains(script) }
            .map { SettingsStatus(text: String($0), tone: .bad) }
    }

    static func update(_ s: Store) -> [SettingsStatus] {
        switch s.updateState ?? .checking {
        case .checking:
            return plain("Checking for updates…")
        case .updating(let step):
            return plain(step)
        case .restarting(let commit):
            return plain("Relaunched at \(commit); this instance is handing over")
        case .failed(let error):
            return [SettingsStatus(text: "Update failed: \(error)", tone: .bad)]
        case .idle(let r):
            if let error = r.error { return [SettingsStatus(text: "Couldn't check: \(error)", tone: .warn)] }
            let head = "\(r.commit ?? "?") on \(r.branch ?? "?")"
            let behind = r.behind ?? 0, ahead = r.ahead ?? 0
            let local = ahead > 0 ? " · \(ahead) local ahead\(behind > 0 ? ", which an update merges" : "")" : ""
            guard behind > 0 else { return plain("Up to date · \(head)\(local)") }
            return plain("\(behind) behind \(r.upstream ?? "?") · \(head)\(local)")
        }
    }

    static func headless(_ s: Store) -> [SettingsStatus] {
        s.agentHeadless && !TerminalFocus.tmuxAvailable
            ? [SettingsStatus(text: "Headless needs tmux: brew install tmux. Until then agents open in windows.",
                              tone: .warn)] : []
    }

    static func terminal(_ s: Store) -> [SettingsStatus] {
        SpawnTerminal.ghostty.isInstalled && !SpawnTerminal.ghostty.isUsable
            ? [SettingsStatus(text: "Ghostty needs tmux to read its agents' screens: brew install tmux.",
                              tone: .warn)] : []
    }

    static func apiWatch(_ s: Store) -> [SettingsStatus] {
        let n = s.apiWatchContinues
        return n > 0 ? plain("Continued \(n) stalled agent\(n == 1 ? "" : "s") so far") : []
    }

    static func repoRoots(_ s: Store) -> [SettingsStatus] {
        if let env = RepoPaths.agentRepoEnvOverride {
            return [SettingsStatus(text: "DIPLOMAT_REPO is set in this app's environment: agents run in \(env), "
                                       + "whatever this list says. Unset it to use the list again.", tone: .warn)]
        }
        guard s.repoRootPaths.isEmpty else { return [] }
        let path = RepoPaths.defaultAgentRepo
        guard RepoPaths.rootState(path) == .ok else {
            let c = CoreAssets.repoCoordinates()
            return [SettingsStatus(text: "None listed, and no git checkout at \(path), so an agent would start "
                                       + "in your home directory. Add the clone of \(c.owner)/\(c.repo).", tone: .warn)]
        }
        return plain("None listed: agents work in \(path)")
    }

    static func autofixPoll(_ s: Store) -> [SettingsStatus] {
        guard let error = s.autofixPollError else { return [] }
        return [SettingsStatus(text: "Polls failing since \(Fmt.clock(s.autofixPollErrorAt)): \(error)", tone: .bad)]
    }

    static func reviewCounts(_ s: Store) -> [SettingsStatus] {
        let owed = s.unaddressedReviews, done = s.reviewRequestsHandled
        if owed > 0 {
            return [SettingsStatus(text: "\(owed) review\(owed == 1 ? "" : "s") owed, retrying", tone: .warn)]
        }
        return done > 0 ? plain("\(done) delivered so far") : []
    }

    static func linearTeams(_ s: Store) -> [SettingsStatus] {
        let parsed = PipelineSettings.LinearTeam.parse(s.pipelineLinearTeamsRaw)
        return [SettingsStatus(text: SettingsView.linearTeamsSummary(parsed), tone: parsed.bad.isEmpty ? .normal : .bad)]
    }

    static func linearLogin(_ s: Store) -> [SettingsStatus] {
        [SettingsStatus(text: SettingsView.linearLoginSummary(s), tone: s.linearLoginNote == nil ? .normal : .warn)]
    }

    static func comms(_ s: Store) -> [SettingsStatus] {
        guard s.commsEnabled, let error = s.commsError else { return [] }
        return [SettingsStatus(text: "Failing: \(error)", tone: .bad)]
    }

    static func slackTest(_ s: Store) -> [SettingsStatus] {
        s.commsTestResult.map(plain) ?? []
    }

    static func allocator(_ s: Store) -> [SettingsStatus] {
        guard AllocatorUI.ready else { return [SettingsStatus(text: unmarked(AllocatorUI.summary), tone: .warn)] }
        guard let a = s.allocatorInstall else { return plain("Checking…") }
        var lines: [SettingsStatus] = []
        let version = a.version.map { "version \($0)" } ?? "a version it could not read"
        if a.outdated {
            let what = a.drift.isEmpty ? "" : ": \(a.drift.joined(separator: ", ")) changed since"
            lines.append(SettingsStatus(text: "Out of date, \(version) installed\(what)", tone: .warn))
        } else if a.installed {
            lines.append(SettingsStatus(text: "Installed, \(version)"))
        } else {
            lines.append(SettingsStatus(text: "Not installed"))
        }
        if a.installed {
            let parts = [("MCP server", a.mcpRegistered), ("skill", a.skillInstalled), ("rule", a.ruleInstalled),
                         ("CLAUDE.md block", a.claudeMdInjected)]
            let missing = parts.filter { !$0.1 }.map(\.0)
            lines.append(missing.isEmpty
                ? SettingsStatus(text: "MCP server, skill, rule and CLAUDE.md block in place"
                                     + (a.daemonRunning ? "; daemon running" : ""))
                : SettingsStatus(text: "Missing: \(missing.joined(separator: ", "))", tone: .bad))
        }
        if let error = a.error { lines.append(SettingsStatus(text: error, tone: .bad)) }
        return lines
    }

    static func deviceLimit(_ s: Store) -> [SettingsStatus] {
        s.deviceLimitSaveFailed ? [SettingsStatus(text: unmarked(AllocatorUI.saveError), tone: .bad)] : []
    }

    static func deviceLoad(_ s: Store) -> [SettingsStatus] {
        let now = s.deviceState?.limits.map {
            SettingsStatus(text: $0.text, tone: $0.held == nil ? .normal : .warn)
        }
        return deviceLimit(s) + (now.map { [$0] } ?? [])
    }

    static func network(_ s: Store) -> [SettingsStatus] {
        s.networkSettingsUnknown.isEmpty ? [] : [SettingsStatus(text: s.networkSettingsUnknown, tone: .warn)]
    }

    static func networkHours(_ s: Store) -> [SettingsStatus] {
        NetworkText.hoursNote(required: s.networkRequiredMinimumH, accepted: s.networkMaximumAcceptedH)
            .map { [SettingsStatus(text: $0, tone: .warn)] } ?? []
    }

    // MARK: pages

    static func agentsPage(_ s: Store) -> SettingsStatus? {
        guard s.agentRunner == .claude else {
            let model = s.agentModel.trimmingCharacters(in: .whitespaces)
            return SettingsStatus(text: s.agentRunner.label + (model.isEmpty ? "" : " · \(model)"))
        }
        let n = s.claudeAccounts.count
        return SettingsStatus(text: "Claude Code · " + (n == 0 ? "~/.claude" : "\(n) account\(n == 1 ? "" : "s")"))
    }

    static func reposPage(_ s: Store) -> SettingsStatus? {
        if RepoPaths.agentRepoEnvOverride != nil {
            return SettingsStatus(text: "DIPLOMAT_REPO overrides the list", tone: .warn)
        }
        let broken = s.repoRootPaths.enumerated().contains {
            SettingsView.rootStatus($0.offset, $0.element, roots: s.roots, guessed: s.rootsGuessed).warn
        }
        if broken { return SettingsStatus(text: "A repo needs attention", tone: .warn) }
        let n = s.roots.count
        return SettingsStatus(text: "\(n) repo\(n == 1 ? "" : "s")")
    }

    static func workPage(_ s: Store) -> SettingsStatus? {
        guard s.prAutofixEnabled || s.reviewRequestsEnabled || s.diplomatCommentsEnabled else {
            return SettingsStatus(text: "No monitor is on: only what you start runs")
        }
        if s.autofixPollError != nil { return SettingsStatus(text: "GitHub polls are failing", tone: .bad) }
        guard s.autofixStatus?.isLive == true else { return SettingsStatus(text: "No monitor running yet", tone: .warn) }
        let n = s.autofixStatus?.watching ?? 0
        return SettingsStatus(text: "Watching \(n) PR\(n == 1 ? "" : "s")")
    }

    static func pipelinePage(_ s: Store) -> SettingsStatus? {
        guard s.pipelineEnabled else { return SettingsStatus(text: "Off") }
        if let error = s.pipelineError { return SettingsStatus(text: error, tone: .bad) }
        if s.pipelineSyncing { return SettingsStatus(text: "Syncing…") }
        return SettingsStatus(text: PipelineView.statusText(s.pipelineResult, store: s))
    }

    static func slackPage(_ s: Store) -> SettingsStatus? {
        guard s.commsEnabled else { return SettingsStatus(text: "Off") }
        if s.commsError != nil { return SettingsStatus(text: "Checks are failing", tone: .bad) }
        let who = s.commsIdentity.map { "Watching as @\($0.handle)" } ?? "Watching"
        return SettingsStatus(text: "\(who) · last check \(Fmt.clock(s.commsLastPoll))")
    }

    static func devicesPage(_ s: Store) -> SettingsStatus? {
        guard let a = s.allocatorInstall else { return nil }
        if a.outdated { return SettingsStatus(text: "Allocator out of date", tone: .warn) }
        return SettingsStatus(text: a.installed ? "Allocator installed" : "Allocator not installed")
    }

    static func networkPage(_ s: Store) -> SettingsStatus? {
        SettingsStatus(text: s.networkEnabled ? "On" : NetworkText.offNote)
    }

    static func panelPage(_ s: Store) -> SettingsStatus? {
        let all = ToolKind.allCases.count
        return SettingsStatus(text: "\(all - s.hiddenTools.count) of \(all) tool cards shown")
    }

    // MARK: search values

    static func summary(_ kind: SettingsCustom, _ s: Store) -> String? {
        switch kind {
        case .updateTime:
            return s.autoUpdate ? String(format: "%02d:%02d", s.autoUpdateHour, s.autoUpdateMinute) : "Off"
        case .update:
            if case .idle(let r)? = s.updateState, r.error == nil {
                return (r.behind ?? 0) > 0 ? "\(r.behind ?? 0) behind" : "Up to date"
            }
            return nil
        case .claudeAccounts:
            let n = s.claudeAccounts.count
            return n == 0 ? "~/.claude" : "\(n) account\(n == 1 ? "" : "s")"
        case .agentToken:
            return s.agentTokenKeychainItem.isEmpty ? SettingsEditorText.ghLogin : s.agentTokenKeychainItem
        case .repoRoots:
            let n = s.repoRootPaths.count
            return n == 0 ? RepoPaths.defaultAgentRepo : "\(n) repo\(n == 1 ? "" : "s")"
        case .otherRepos:
            let n = s.localRepoPaths.count
            return "\(n) checkout\(n == 1 ? "" : "s")"
        case .perAuthorDepth:
            let n = s.autoReviewOverrides.count
            return "\(n) author\(n == 1 ? "" : "s")"
        case .pipelineRepos:
            return "\(s.roots.filter(s.pipelineOn).count) of \(s.roots.count) on"
        case .othersThreadsRepos:
            return "\(s.roots.filter(s.othersThreadsOn).count) of \(s.roots.count) on"
        case .pipelineLimits, .slackLogin:
            return nil
        case .linearLogin:
            return s.linearLogin == nil ? "Not signed in" : "Signed in"
        case .allocator:
            return s.allocatorInstall.map { $0.installed ? "Installed" : "Not installed" }
        case .tools:
            let all = ToolKind.allCases.count
            return "\(all - s.hiddenTools.count) of \(all) shown"
        }
    }
}