import SwiftUI
import AppKit
import DiplomatCore

/// Words the editors say that settings.json does not hold: button titles and choices.
enum SettingsEditorText {
    static let ghLogin = "Your gh login"
    static let keychainItem = "A Keychain item"
}

/// The bespoke editor a row's `custom` names.
struct SettingsCustomView: View {
    let kind: SettingsCustom
    let row: SettingsModel.Row

    var body: some View {
        switch kind {
        case .updateTime: UpdateTimeEditor()
        case .update: UpdateEditor()
        case .claudeAccounts: ClaudeAccountsEditor()
        case .agentToken: AgentTokenEditor()
        case .repoRoots: RepoRootsEditor()
        case .otherRepos: OtherReposEditor()
        case .perAuthorDepth: AuthorDepthEditor()
        case .pipelineRepos: PipelineReposEditor()
        case .pipelineLimits: PipelineLimitsEditor()
        case .linearLogin: LinearLoginEditor()
        case .slackLogin: SlackLoginEditor()
        case .allocator: AllocatorButtons(status: nil).modifier(AllocatorStatus())
        case .tools: ToolsEditor()
        }
    }
}

/// Hands the allocator's buttons the Store's last read of the install.
private struct AllocatorStatus: ViewModifier {
    @EnvironmentObject var store: Store
    func body(content: Content) -> some View {
        AllocatorButtons(status: store.allocatorInstall)
    }
}

/// The daily update's time, kept while the update is off.
struct UpdateTimeEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        let time = Binding<Date>(
            get: {
                Calendar.current.date(bySettingHour: store.autoUpdateHour, minute: store.autoUpdateMinute,
                                      second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                if let h = c.hour, h != store.autoUpdateHour { store.autoUpdateHour = h }
                if let m = c.minute, m != store.autoUpdateMinute { store.autoUpdateMinute = m }
            })
        DatePicker("", selection: time, displayedComponents: .hourAndMinute)
            .labelsHidden()
            .datePickerStyle(.field)
    }
}

/// Update now, check again, and copy what a failed update or check said.
struct UpdateEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        let error: String? = {
            switch store.updateState {
            case .failed(let e): return e
            case .idle(let r): return r.error
            default: return nil
            }
        }()
        HStack(spacing: 8) {
            if let error {
                Button("Copy Error") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(error, forType: .string)
                }
            }
            Button { store.refreshUpdateStatus() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .disabled(store.updateState?.isBusy ?? true)
                .accessibilityLabel("Check for updates")
                .tooltip("Check for updates")
            Button("Update Now") { store.updateApp() }
                .disabled(!(store.updateState.map { !$0.isBusy } ?? false))
        }
    }
}

/// Agents on gh's own login, or on a token read from a login-Keychain item.
struct AgentTokenEditor: View {
    @EnvironmentObject var store: Store
    /// Picked before an item is named, which leaves the stored setting blank.
    @State private var keychain: Bool?

    var body: some View {
        let useKeychain = keychain ?? !store.agentTokenKeychainItem.isEmpty
        let choice = Binding<Bool>(get: { useKeychain }, set: { on in
            keychain = on
            if !on { store.agentTokenKeychainItem = "" }
        })
        HStack(spacing: 10) {
            Picker("Token agents use", selection: choice) {
                Text(SettingsEditorText.ghLogin).tag(false)
                Text(SettingsEditorText.keychainItem).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if useKeychain {
                TextField("Keychain item", text: $store.agentTokenKeychainItem, prompt: Text("Item name"))
                    .textFieldStyle(.roundedBorder).labelsHidden()
                    .frame(width: SettingsMetrics.fieldWidth)
            }
            Spacer(minLength: 0)
        }
    }
}

struct LinearLoginEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        if store.linearKey != nil && store.linearLogin == nil {
            HStack(spacing: 8) {
                SecureField("Linear API key", text: Binding(get: { store.linearKey ?? "" }, set: { store.linearKey = $0 }),
                            prompt: Text("lin_api_…"))
                    .textFieldStyle(.roundedBorder).labelsHidden()
                    .frame(width: SettingsMetrics.fieldWidth)
                    .onSubmit { Task { await store.signInToLinearWithKey() } }
                Button("Cancel") { store.linearKey = nil }
                Button { Task { await store.signInToLinearWithKey() } } label: {
                    if store.linearSavingKey { ProgressView().controlSize(.small) } else { Text("Save") }
                }
                Spacer(minLength: 0)
            }
            .disabled(store.linearSavingKey)
        } else if store.linearSigningIn {
            HStack(spacing: 8) {
                Button("Copy Link") { store.copyLinearPage() }
                    .disabled(store.linearSignInPage == nil || store.linearSignIn == nil)
                Button("Cancel") { store.cancelLinearSignIn() }.disabled(store.linearSignIn == nil)
            }
        } else if store.linearLogin != nil {
            Button { Task { await store.signOutOfLinear() } } label: {
                if store.linearSigningOut { ProgressView().controlSize(.small) } else { Text("Sign Out") }
            }
            .disabled(store.linearSigningOut)
        } else {
            HStack(spacing: 8) {
                Button("Use API Key…") { store.linearKey = "" }
                    .tooltip("A personal API key from Linear's settings")
                Button("Sign In…") { Task { await store.signInToLinear() } }
                    .tooltip("Through Linear's MCP server, in the browser")
            }
        }
    }
}

struct SlackLoginEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Button { Task { await store.testSlackLogin() } } label: {
            if store.commsTesting { ProgressView().controlSize(.small) } else { Text("Test") }
        }
        .disabled(store.commsTesting)
        .tooltip("Ask Slack who Claude Code's Slack login is")
    }
}

// MARK: lines the editors draw, and the self-tests pin

extension SettingsView {
    /// The line under an account: what the probe last read of it. Twin of
    /// `settingsview.claude_account_status`.
    nonisolated static func claudeAccountStatus(_ reading: ClaudeAccounts.Reading?, signedIn: Bool,
                                                setUp: Bool, now: TimeInterval) -> String {
        guard signedIn else { return "not signed in" }
        guard setUp else { return "not set up - run claude with it once" }
        guard let reading else { return "no reading" }
        // %.0f rounds a tie to even, as the Linux twin's format does.
        let left = String(format: "%.0f%% left", 100 * reading.weekLeft)
        guard let resetsAt = reading.resetsAt else { return left }
        let hours = max(1, Int(((resetsAt - now) / 3600).rounded(.up)))
        return left + " · resets in " + (hours <= 48 ? "\(hours)h" : "\(Int((Double(hours) / 24).rounded(.toNearestOrEven)))d")
    }

    /// `entries` with the directories `dirs` not already listed, or nil when that is
    /// none. None listed stands for the default directory, which the first pick joins.
    /// Twin of `settingsview._add_account`.
    nonisolated static func addingClaudeAccounts(_ dirs: [String],
                                                 to entries: [AppConfig.ClaudeAccountEntry])
        -> [AppConfig.ClaudeAccountEntry]? {
        func id(_ dir: String) -> String? { ClaudeAccounts.parse([["dir": dir]]).first?.id }
        var out = entries.isEmpty ? [AppConfig.ClaudeAccountEntry(name: "", dir: "~/.claude")] : entries
        var added = false
        for dir in dirs where !out.map({ id($0.dir) }).contains(id(dir)) {
            out.append(AppConfig.ClaudeAccountEntry(name: "", dir: dir))
            added = true
        }
        return added ? out : nil
    }

    /// The line under the `i`th root, `roots` being the resolved ones and `guessed`
    /// whether they are a guess (`RepoRoots.guessed`). A relative path and a missing
    /// checkout are judged before the resolved list is asked, since the list stands the
    /// configured repo in for a lone root that has no remote, and for the first of
    /// several none of which resolved. Mirrors `settingsview._refresh_repo_ui`.
    nonisolated static func rootStatus(_ i: Int, _ raw: String, roots: [PRRef.LocalRepo],
                                       guessed: Bool) -> (text: String, warn: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return ("Blank - skipped", true) }
        switch RepoPaths.rootState(trimmed) {
        case .notAbsolute:
            return ("Use an absolute path - a relative one resolves against whatever "
                    + "directory the spawned terminal starts in, not this app's.", true)
        case .notACheckout:
            return ("No git checkout here - the spawn's `cd` is best-effort, so an agent "
                    + "would start in your home directory instead.", true)
        case .ok:
            break
        }
        let path = RepoRoots.expand(trimmed)
        guard !guessed, let root = roots.first(where: { $0.path == path }) else {
            return ("No GitHub or GitLab remote, or a repo an earlier root already names - skipped", true)
        }
        let name = PRRef.rootLabel(root, roots: roots)
        return (i == 0 ? "\(name) - primary" : name, false)
    }

    static func linearTeamsSummary(_ parsed: (teams: [PipelineSettings.LinearTeam], bad: [String])) -> String {
        if !parsed.bad.isEmpty { return "Not KEY=owner/repo, so not tracked: " + parsed.bad.joined(separator: ", ") }
        if parsed.teams.isEmpty { return "None: repo roots only" }
        return parsed.teams.map { "\($0.key) → \($0.repo)" }.joined(separator: " · ")
    }

    static func linearLoginSummary(_ store: Store) -> String {
        if store.linearSigningIn {
            return store.linearSignInPage?.opened == false ? "No browser opened: Copy link and paste it into one"
                : "Waiting for the browser…"
        }
        if store.linearSavingKey { return "Checking the key with Linear…" }
        if let note = store.linearLoginNote { return note }
        if ProcessInfo.processInfo.environment[LinearAPI.envVar]?.isEmpty == false {
            return "$\(LinearAPI.envVar), which wins over the login"
        }
        guard let login = store.linearLogin else { return "Not signed in" }
        return "Signed in as \(login.user) (\(login.organization)) "
            + (login.method == .key ? "with an API key" : "through Linear's MCP server")
    }

    static func pipelineLimitRows(_ roots: [PRRef.LocalRepo]) -> [(root: PRRef.LocalRepo, title: String)] {
        roots.map { ($0, PRRef.rootLabel($0, roots: roots)) }
    }
}

/// The yes a root's fast-track risk limit needs to go up to high.
@MainActor enum HighRiskLimit {
    /// Asks it for a root by its title; the self-test answers instead.
    static var confirm: (String) -> Bool = ask
    private static var asking = false
    /// The latest change asked for high.
    private static var wanted = false

    /// Writes `limit` as `root`'s, its risk raised to high only once confirmed. The question
    /// waits for the control's own tracking to end: a modal alert inside a menu's or a
    /// slider's tracking loop leaves that control following the mouse.
    static func set(_ store: Store, _ root: PRRef.LocalRepo, _ limit: PipelineRating, title: String) {
        wanted = limit.risk == .high && store.pipelineLimit(root).risk != .high
        guard wanted else {
            store.pipelineLimits[root.key] = limit
            return
        }
        guard !asking else { return }
        asking = true
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                defer { (asking, wanted) = (false, false) }
                guard wanted, confirm(title) else { return }
                var raised = store.pipelineLimit(root)
                raised.risk = .high
                store.pipelineLimits[root.key] = raised
            }
        }
    }

    static func ask(_ title: String) -> Bool { alert(title).runModal() == .alertSecondButtonReturn }

    static func alert(_ title: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Are you sure?"
        alert.informativeText = "\(title)'s fast track will take high-risk items and merge them with no "
            + "human review. A PR its diff floor holds at high risk, such as one touching CI, "
            + "dependencies or secrets, still needs a takeover."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")   // default: Return cancels
        alert.addButton(withTitle: "Allow high risk")
        return alert
    }
}