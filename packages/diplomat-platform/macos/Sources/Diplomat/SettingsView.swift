import SwiftUI
import AppKit
import DiplomatCore

/// The settings screen — swapped in for the main panel body when the header gear
/// is tapped. Cards over two columns: identity, the agent runner and its repo root,
/// what the monitors are allowed to do on their own, the Slack watcher, and the
/// environment the spawns land in. Everything persists through the Store (UserDefaults,
/// or the shared `~/.diplomat/config.json` for the knobs another process also reads).
///
/// A row is its title and its control. What a setting does is drawn only while the
/// header's *Explain* switch is on; the line under a row is reserved for live state —
/// a problem, a test result, an update in progress.
struct SettingsView: View {
    @EnvironmentObject var store: Store
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            if store.configSaveFailed {
                Text(AllocatorUI.saveError).font(.system(size: 10)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            // Two columns, same layout as the main panel: who the agents are and what
            // they may do on the left; the panel, the watchers and the environment on
            // the right.
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    identitySection
                    runnerSection
                    repoSection
                    otherReposSection
                    autofixSection
                    limitsSection
                }
                .frame(width: MainRoot.columnWidth, alignment: .topLeading)

                VStack(alignment: .leading, spacing: 10) {
                    toolsSection
                    terminalSection
                    apiWatchSection
                    commsSection
                    pipelineSection
                    allocatorSection
                    networkSection
                    updateSection
                }
                .frame(width: MainRoot.columnWidth, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .environment(\.settingsExplain, store.settingsExplain)
        .task {
            // Freshen the allocator status only. This used to also fire a full GitHub
            // poll on EVERY Settings open — three GraphQL searches against the shared
            // 5000 pt/hr budget (and potential agent dispatch) from a view-appear
            // hook; the monitor's own cadence + wake trigger keep the rows fresh.
            await store.refreshAllocatorInstall()
            // Cheap local git fetch/compare — off the UI thread inside the Store.
            store.refreshUpdateStatus()
            store.refreshClaudeAccountReadings()
        }
    }

    // MARK: header

    private var headerRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "gearshape.fill").foregroundStyle(.secondary)
            Text("Settings").font(.subheadline.bold())
            Spacer()
            explainToggle
            Button { withAnimation(.easeInOut(duration: 0.15)) { isPresented = false } } label: {
                Text("Done").bold()
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
        }
    }

    /// Reveals every row's long-form paragraph at once. One switch for the screen, not
    /// a disclosure arrow per row: the paragraphs are read together, on the visit where
    /// the automation is being set up, and never again after it.
    private var explainToggle: some View {
        Toggle(isOn: Binding(
            get: { store.settingsExplain },
            set: { on in withAnimation(.easeInOut(duration: 0.15)) { store.settingsExplain = on } }
        )) {
            HStack(spacing: 4) {
                Image(systemName: "info.circle").font(.system(size: 10))
                Text("Explain").font(.caption)
            }
        }
        .toggleStyle(.switch).controlSize(.mini)
        .tooltip("Show what each setting does, in full")
    }

    // MARK: GitHub identity

    private var trimmedOverride: String {
        store.usernameOverride.trimmingCharacters(in: .whitespaces)
    }

    private var identitySection: some View {
        let override = trimmedOverride
        let effective = override.isEmpty ? store.me : override
        let pill = StatusPill(text: effective.isEmpty ? "not signed in" : "@\(effective)",
                              tint: override.isEmpty ? .secondary : .blue,
                              symbol: override.isEmpty ? "person" : "pencil")
        return SettingsCard(symbol: "person.crop.circle.fill", title: "IDENTITY",
                            tint: .blue, pill: pill) {
            SettingRow(title: "GitHub username",
                       detail: SettingsView.identityDetail,
                       stacked: true) {
                identityField
            }
        }
    }

    private static let identityDetail = """
        Blank = whoever `gh` is authenticated as. Scopes the “My …” tools and the \
        Review wizard: which PRs count as mine, and whose reviews the monitors owe. \
        The Pipeline always goes by `gh`'s account. In a GitLab repo root “me” is \
        `glab`'s user on its host, which this does not change.
        """

    private var identityField: some View {
        HStack(spacing: 6) {
            Image(systemName: "at").font(.caption).foregroundStyle(.secondary)
            TextField(store.me.isEmpty ? "your github handle" : store.me,
                      text: $store.usernameOverride)
                .textFieldStyle(.plain)
                .font(.callout)
            if !trimmedOverride.isEmpty {
                Button { store.usernameOverride = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .tooltip("Clear — fall back to the gh-authenticated user")
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12)))
    }

    // MARK: Agent runner (which CLI the agents are)

    private var runnerSection: some View {
        let foreign = store.agentRunner != .claude
        let name = store.agentRunner.label
        return SettingsCard(symbol: "terminal.fill", title: "AGENT RUNNER", tint: .purple,
                            pill: StatusPill(text: name, tint: .purple)) {
            SettingRow(title: "Which CLI a spawn runs",
                       detail: runnerDetail,
                       stacked: true) {
                Picker("Which CLI a spawn runs", selection: $store.agentRunner) {
                    ForEach(AgentRunner.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if foreign { modelRow(name) } else { claudeAccountsBlock }
            headlessRow
        }
    }

    // MARK: Claude Code accounts

    private var claudeAccountsBlock: some View {
        let entries = store.claudeAccounts
        return NestedSettings(tint: .purple) {
            SettingRow(title: "Claude Code accounts", detail: SettingsView.claudeAccountsDetail,
                       stacked: true) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { i, entry in
                        claudeAccountRow(i, entry)
                    }
                    Button("Add…") { chooseClaudeAccounts() }
                        .buttonStyle(.bordered).controlSize(.small)
                        .tooltip("Pick a Claude Code config directory you signed in under")
                }
            }
            if entries.count > 1 {
                SettingRow(title: "When an account runs out",
                           detail: SettingsView.claudeStrategyDetail, stacked: true) {
                    Picker("When an account runs out", selection: $store.claudeAccountStrategy) {
                        Text("Use the one that resets soonest").tag(ClaudeAccountStrategy.reset)
                        Text("Use them in order").tag(ClaudeAccountStrategy.ordered)
                    }
                    .pickerStyle(.radioGroup).labelsHidden()
                }
            }
        }
    }

    private static let claudeAccountsDetail = """
        Claude Code config directories (CLAUDE_CONFIG_DIR), each signed in beforehand: \
        `CLAUDE_CONFIG_DIR=~/.claude-work claude`, then /login (no trailing slash: Claude \
        Code keys the sign-in by the path as typed). A spawn exports the chosen one right \
        before the agent. None listed = ~/.claude alone.
        """

    private static let claudeStrategyDetail = """
        Soonest reset spends what an account has left before its 7-day window wipes it. \
        In order drains the first; the rest take over only while it is empty.
        """

    private func claudeAccountRow(_ i: Int, _ entry: AppConfig.ClaudeAccountEntry) -> some View {
        func field(_ path: WritableKeyPath<AppConfig.ClaudeAccountEntry, String>) -> Binding<String> {
            Binding(get: { i < store.claudeAccounts.count ? store.claudeAccounts[i][keyPath: path] : "" },
                    set: { if i < store.claudeAccounts.count { store.claudeAccounts[i][keyPath: path] = $0 } })
        }
        let account = ClaudeAccounts.parse([["name": entry.name, "dir": entry.dir]]).first
        var isDir: ObjCBool = false
        let found = account.map {
            FileManager.default.fileExists(atPath: $0.dir, isDirectory: &isDir) && isDir.boolValue
        } ?? false
        let signedIn = account.map { !store.claudeAccountsSignedOut.contains($0.id) } ?? false
        let setUp = account.map { !store.claudeAccountsNotSetUp.contains($0.id) } ?? false
        let status = !found ? "Folder not found" : account.map {
            SettingsView.claudeAccountStatus(store.claudeAccountReadings[$0.id], signedIn: signedIn,
                                             setUp: setUp, now: Date().timeIntervalSince1970)
        } ?? ""
        return HStack(spacing: 6) {
            Image(systemName: "person.crop.circle").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                TextField(account?.name ?? "name", text: field(\.name))
                    .textFieldStyle(.plain).font(.callout).lineLimit(1)
                TextField("~/.claude", text: field(\.dir))
                    .textFieldStyle(.plain).font(.caption).lineLimit(1)
                Text(status).font(.caption2)
                    .foregroundStyle(found && signedIn && setUp ? Color.secondary : Color.orange)
            }
            Spacer()
            Button { store.claudeAccounts.swapAt(i, i - 1) } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .disabled(i == 0)
            .tooltip("Move up - the order \"Use them in order\" drains them in")
            Button("Choose…") { chooseClaudeAccount(replacing: i) }
                .buttonStyle(.bordered).controlSize(.small)
                .tooltip("Pick another directory for this account")
            Button { store.claudeAccounts.remove(at: i) } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .tooltip("Stop using this account")
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12)))
    }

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

    private func claudeAccountPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        // Claude Code's config directories are dot-directories.
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        return panel
    }

    private func chooseClaudeAccounts() {
        let panel = claudeAccountPanel()
        panel.allowsMultipleSelection = true
        panel.message = "Choose Claude Code config directories you have signed in under"
        panel.prompt = "Add"
        guard panel.runModal() == .OK,
              let entries = SettingsView.addingClaudeAccounts(panel.urls.map(\.path),
                                                              to: store.claudeAccounts)
        else { return }
        store.claudeAccounts = entries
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

    private func chooseClaudeAccount(replacing i: Int) {
        let panel = claudeAccountPanel()
        panel.allowsMultipleSelection = false
        panel.message = "Choose the Claude Code config directory this account signs in under"
        panel.prompt = "Use"
        if i < store.claudeAccounts.count, !store.claudeAccounts[i].dir.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: RepoRoots.expand(store.claudeAccounts[i].dir))
        }
        if panel.runModal() == .OK, let url = panel.url, i < store.claudeAccounts.count {
            store.claudeAccounts[i].dir = url.path
        }
    }

    /// Without tmux, headless is still offered and stored, says so, and spawns windowed
    /// (`AgentSpawner.detaches`).
    private var headlessRow: some View {
        let tmux = TerminalFocus.tmuxAvailable
        let summary: String? = store.agentHeadless && !tmux
            ? "Headless needs tmux — `brew install tmux`. Until then agents open windowed." : nil
        return SettingRow(title: "How a spawn runs", summary: summary,
                          detail: SettingsView.headlessDetail, stacked: true) {
            Picker("How a spawn runs", selection: $store.agentHeadless) {
                Text("Windowed").tag(false)
                Text(tmux ? "Headless" : "Headless (needs tmux)").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
        }
    }

    private static let headlessDetail = """
        Windowed opens each agent in a SPAWN TERMINAL window. Headless opens none: the \
        agent runs in a tmux session of its own, which is read and nudged the same way, \
        and clicking its row opens a window on it.
        """

    private func modelRow(_ runnerName: String) -> some View {
        NestedSettings(tint: .purple) {
            HStack(spacing: 6) {
                Image(systemName: "cpu").font(.caption).foregroundStyle(.secondary)
                TextField("model — blank lets \(runnerName) choose", text: $store.agentModel)
                    .textFieldStyle(.plain).font(.callout).lineLimit(1)
                Button("Connect a provider…") { openProviderSetup() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .tooltip("Open \(runnerName)'s own login wizard: it knows every "
                             + "provider in its catalog and stores the credential "
                             + "itself. Diplomat never holds an API key.")
            }
            .padding(7)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12)))
        }
    }

    private var runnerDetail: String {
        let key = "Diplomat never holds an API key: \(store.agentRunner.label) stores its "
            + "own credential, and *Connect a provider* opens its login wizard, which knows "
            + "every provider in its catalog."
        switch store.agentRunner {
        case .claude:
            return "SPAWN AGENT runs `claude`, with whatever flags your shell alias for it "
                + "gives it."
        case .opencode:
            return "SPAWN AGENT runs `opencode`, on OpenCode's own model and provider. " + key
        case .hermes:
            return "SPAWN AGENT runs `hermes chat --tui`, on Hermes' own model and provider. "
                + key
        }
    }

    /// Hand the user to the runner's provider wizard, in a terminal window of the kind
    /// they already picked for agents — it is interactive, so it needs a real one.
    private func openProviderSetup() {
        AgentSpawner.openTerminal(command: store.agentRunner.setupCommand,
                                  terminal: store.terminal)
    }

    // MARK: Repo roots (where the agents work)

    private var repoSection: some View {
        let env = RepoPaths.agentRepoEnvOverride
        let paths = store.repoRootPaths
        let broken = env == nil && (paths.isEmpty
            ? RepoPaths.rootState(RepoPaths.defaultAgentRepo) != .ok
            : paths.enumerated().contains { rootStatus($0.offset, $0.element).warn })
        let count = store.roots.count
        let pill: StatusPill
        if env != nil {
            pill = StatusPill(text: "env override", tint: .orange, symbol: "exclamationmark.triangle.fill")
        } else if broken {
            pill = StatusPill(text: "check this", tint: .orange, symbol: "exclamationmark.triangle.fill")
        } else {
            pill = StatusPill(text: count == 1 ? "1 root" : "\(count) roots", tint: .green,
                              symbol: "checkmark.seal.fill")
        }
        let summary: String? = env.map {
            "DIPLOMAT_REPO is set in this app's environment - agents run in \($0), whatever "
                + "this list says. Unset it to use the list again."
        }
        return SettingsCard(symbol: "folder.fill", title: "REPO ROOTS", tint: .teal, pill: pill) {
            SettingRow(title: "Where the agents work", summary: summary,
                       detail: repoRootsDetail, stacked: true) {
                VStack(alignment: .leading, spacing: 4) {
                    if paths.isEmpty { defaultRootRow }
                    ForEach(Array(paths.enumerated()), id: \.offset) { i, path in
                        repoRootRow(i, path)
                    }
                    Button("Add…") { chooseRepoRoots() }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                // A remote added or renamed since the last read shows up without a relaunch.
                .onAppear {
                    RepoPaths.invalidateRoots()
                    Task { await store.refreshRoots() }
                }
            }
        }
    }

    private var repoRootsDetail: String {
        "The first is the primary: an agent whose job names no repo starts there. Every "
            + "automatic job runs across all of them, and the header picks the one the "
            + "lists, search and wizards work on. Each is known by one GitHub or GitLab repo from "
            + "its remotes: \(repoSlug) if its GitHub upstream or origin names it or a GitHub "
            + "repo of that name under another owner (a fork or a move), else its first GitHub "
            + "remote (upstream, then origin, then the rest). Only a checkout with no GitHub "
            + "remote is known by a GitLab one, in the same order, read through glab signed in "
            + "to its host. "
            + "None listed = "
            + "\(RepoPaths.defaultAgentRepo). DIPLOMAT_REPO in this app's environment "
            + "outranks the list."
    }

    private var repoSlug: String {
        let c = CoreAssets.repoCoordinates()
        return "\(c.owner)/\(c.repo)"
    }

    /// The fallback a blank list resolves to, shown in place of the rows.
    private var defaultRootRow: some View {
        let path = RepoPaths.defaultAgentRepo
        let ok = RepoPaths.rootState(path) == .ok
        let line = ok ? "None listed - agents work in \(path)"
            : "None listed - and no git checkout at \(path), so an agent would start in "
                + "your home directory. Add the clone of \(repoSlug)."
        return Text(line).font(.caption)
            .foregroundStyle(ok ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
            .padding(7)
    }

    /// One stored root: its path, and what it resolved to or why it does not count.
    private func repoRootRow(_ i: Int, _ path: String) -> some View {
        let status = rootStatus(i, path)
        let field = Binding<String>(
            get: { i < store.repoRootPaths.count ? store.repoRootPaths[i] : "" },
            set: { if i < store.repoRootPaths.count { store.repoRootPaths[i] = $0 } })
        return HStack(spacing: 6) {
            Image(systemName: i == 0 ? "folder.fill" : "folder")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                TextField(RepoPaths.defaultAgentRepo, text: field)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .lineLimit(1)
                Text(status.text).font(.caption2)
                    .foregroundStyle(status.warn ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button { store.repoRootPaths.swapAt(i, i - 1) } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .disabled(i == 0)
            .tooltip("Move up - the first root is the primary")
            Button("Choose…") { chooseRepoRoot(replacing: i) }
                .buttonStyle(.bordered).controlSize(.small)
            Button { store.repoRootPaths.remove(at: i) } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .tooltip("Stop working in this repo")
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12)))
    }

    private func rootStatus(_ i: Int, _ raw: String) -> (text: String, warn: Bool) {
        SettingsView.rootStatus(i, raw, roots: store.roots, guessed: store.rootsGuessed)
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

    private func chooseRepoRoots() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose local checkouts the agents should work in"
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        store.repoRootPaths = RepoPaths.rootPaths(adding: panel.urls.map(\.path),
                                                  to: store.repoRootPaths)
    }

    private func chooseRepoRoot(replacing i: Int) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the local checkout agents should work in"
        panel.prompt = "Use as repo root"
        if i < store.repoRootPaths.count {
            panel.directoryURL = URL(fileURLWithPath: RepoRoots.expand(store.repoRootPaths[i]))
        }
        if panel.runModal() == .OK, let url = panel.url, i < store.repoRootPaths.count {
            store.repoRootPaths[i] = url.path
        }
    }

    // MARK: Other repos (links the wizards accept)

    private var otherReposSection: some View {
        let checkouts = store.localRepoCheckouts
        let broken = checkouts.contains { $0.repos.isEmpty }
        let pill = checkouts.isEmpty ? nil
            : StatusPill(text: broken ? "check this" : "\(checkouts.count) listed",
                         tint: broken ? .orange : .green,
                         symbol: broken ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
        return SettingsCard(symbol: "folder.badge.plus", title: "OTHER REPOS", tint: .teal,
                            pill: pill) {
            SettingRow(title: "Checkouts the wizards take links to",
                       detail: SettingsView.otherReposDetail,
                       stacked: true) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(store.localRepoPaths.enumerated()), id: \.offset) { i, path in
                        otherRepoRow(path, checkout: checkouts.first { $0.path == path }) {
                            store.localRepoPaths.remove(at: i)
                        }
                    }
                    Button("Add…") { chooseOtherRepos() }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                // A remote added since the last read shows up without a relaunch.
                .onAppear { store.refreshLocalRepos() }
            }
        }
    }

    private static let otherReposDetail = """
        Paste a PR or issue link to one of these and its agent starts in that \
        checkout. Each is known by its GitHub or GitLab remotes \
        and named by the first, a GitHub one before GitLab and `upstream` first.
        """

    private func otherRepoRow(_ path: String, checkout: LocalRepos.Checkout?,
                              remove: @escaping () -> Void) -> some View {
        let slug = checkout?.repos.first?.slug
        return HStack(spacing: 6) {
            Image(systemName: "folder").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(slug ?? (checkout == nil ? "…" : "no GitHub or GitLab remote here"))
                    .font(.callout)
                    .foregroundStyle(slug == nil && checkout != nil ? .orange : .primary)
                Text(path).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button(action: remove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .tooltip("Stop accepting links to this repo")
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12)))
    }

    private func chooseOtherRepos() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose local checkouts whose PR and issue links the wizards accept"
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        let added = panel.urls.map(\.path).filter { !store.localRepoPaths.contains($0) }
        store.localRepoPaths.append(contentsOf: added)
    }

    // MARK: PR auto-fix monitor

    private var autofixSection: some View {
        SettingsCard(symbol: "bolt.fill", title: "AUTOMATIC WORK", tint: .orange,
                     pill: autofixPill) {
            conflictsRow
            pollErrorRow
            reviewRequestsRow
            reviewPolicyBlock
            diplomatCommentsRow
        }
    }

    /// How much automatic work this machine may run, and whether it can afford to. Its
    /// own card, beside the monitors rather than under them: both rows bound *every*
    /// automatic agent, whatever started it.
    private var limitsSection: some View {
        let n = store.autoTaskLimit
        return SettingsCard(symbol: "speedometer", title: "LIMITS", tint: .orange,
                            pill: StatusPill(text: "≤ \(n) at a time", tint: .secondary)) {
            autoTaskLimitRow
            autoBudgetBlock
        }
    }

    /// The monitors' own health, on the card so it is answered before any row is read.
    /// A failing poll used to be invisible: the switches said "on", the counts froze
    /// stale, and nothing dispatched.
    private var autofixPill: StatusPill {
        let on = store.prAutofixEnabled || store.reviewRequestsEnabled || store.diplomatCommentsEnabled
        if !on { return StatusPill(text: "manual", tint: .secondary, symbol: "hand.raised") }
        if store.autofixPollError != nil {
            return StatusPill(text: "polls failing", tint: .red,
                              symbol: "exclamationmark.triangle.fill")
        }
        guard store.autofixStatus?.isLive == true else {
            return StatusPill(text: "no monitor yet", tint: .orange, symbol: "bolt.slash.fill")
        }
        let n = store.autofixStatus?.watching ?? 0
        return StatusPill(text: "watching \(n) PR\(n == 1 ? "" : "s")", tint: .green,
                          symbol: "bolt.fill")
    }

    private var conflictsRow: some View {
        SettingRow(title: "Auto-queue fixes for my PRs",
                   detail: SettingsView.conflictsDetail) {
            switchControl("Auto-queue fixes for my PRs", $store.prAutofixEnabled)
        }
    }

    private static let conflictsDetail = """
        Merge conflicts, failing CI and new review threads. Off, the monitor still lists what it \
        finds under Agent tasks — queued, for “execute now” only.
        """

    /// Shown while the monitor's polls are failing (gh auth expired, network, GraphQL
    /// errors) — the card's pill flags it, this names the error.
    @ViewBuilder
    private var pollErrorRow: some View {
        if let err = store.autofixPollError {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9)).foregroundStyle(Color.red)
                Text("Failing since \(Fmt.clock(store.autofixPollErrorAt)) — \(err)")
                    .font(.caption2).foregroundStyle(Color.red)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var reviewRequestsRow: some View {
        SettingRow(title: "Auto-queue reviews that request me",
                   detail: SettingsView.reviewRequestsDetail) {
            HStack(spacing: 6) {
                reviewedPill
                switchControl("Auto-queue reviews that request me",
                              $store.reviewRequestsEnabled)
            }
        }
    }

    private var diplomatCommentsRow: some View {
        SettingRow(title: "Act on my !Diplomat comments",
                   detail: SettingsView.diplomatCommentsDetail) {
            switchControl("Act on my !Diplomat comments", $store.diplomatCommentsEnabled)
        }
    }

    private static let diplomatCommentsDetail = """
        A comment of yours from the last 30 days starting with !Diplomat, on a PR or issue in a \
        repo root and without your 👀, gets 👀 and an agent that does what it asks. Only your \
        own account's comments count, and only ones nobody else edited. Off, comments are not read.
        """

    private static let reviewRequestsDetail = """
        Inline comments — read-only, never their branch. \
        Re-reviews check new commits and open findings. \
        A review that never lands (agent died, window closed) is retried. Off, the \
        requests still list under Agent tasks, queued for “execute now” or a Comms ping.
        """

    /// Two counts that only exist once the monitor has run: how many reviews it has
    /// delivered, and how many it currently owes. Both were sentences buried mid-blurb.
    @ViewBuilder
    private var reviewedPill: some View {
        if store.unaddressedReviews > 0 {
            let n = store.unaddressedReviews
            StatusPill(text: "\(n) owed", tint: .orange, symbol: "arrow.triangle.2.circlepath")
                .tooltip("\(n) unaddressed review\(n == 1 ? "" : "s") — the reconciler is retrying")
        } else if store.reviewRequestsHandled > 0 {
            StatusPill(text: "\(store.reviewRequestsHandled) done", tint: .secondary)
                .tooltip("Reviews delivered so far")
        }
    }

    /// Who an auto-review may run for, how deep it goes, and what it is allowed to submit.
    ///
    /// Only the verdict rows follow the switch above, because nothing they govern
    /// happens until a review runs. The author list outlives it: a switched-off
    /// monitor still polls and still lists what it finds, and the list is what decides
    /// which requests those are — hidden while it is off, it would be filtering rows
    /// the operator has no way to reach. The depth rows outlive it too: the reviews it
    /// queues while off run at them on "execute now".
    private var reviewPolicyBlock: some View {
        NestedSettings(tint: .orange) {
            SettingRow(title: "Only these authors",
                       detail: SettingsView.reviewAllowlistDetail,
                       stacked: true) {
                reviewAllowlistField
            }
            autoReviewDepthRow
            autoReviewOverridesRow
            if store.reviewRequestsEnabled { reviewVerdictRows }
        }
    }

    private var autoReviewDepthRow: some View {
        let depth = ReviewCatalog.depth(id: store.autoReviewDefaultDepth)
        return SettingRow(title: "Review depth", detail: "\(depth.title) — \(depth.blurb)",
                          stacked: true) {
            depthPicker("Review depth", $store.autoReviewDefaultDepth)
                .pickerStyle(.segmented).controlSize(.small)
        }
    }

    private func depthPicker(_ title: String, _ selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            ForEach(ReviewCatalog.depths()) { Text($0.id.capitalized).tag($0.id) }
        }
        .labelsHidden()
    }

    private var autoReviewOverridesRow: some View {
        SettingRow(title: "Per-author depth",
                   detail: "Overrides the depth above for these authors' PRs; the first row "
                         + "naming one wins.",
                   stacked: true) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(store.autoReviewOverrides) { autoReviewOverrideRow($0) }
                HStack(spacing: 12) {
                    Button {
                        store.autoReviewOverrides.append(AutoReviewOverride(login: "", depth: "max"))
                    } label: {
                        Label("Add author", systemImage: "plus.circle")
                    }
                    if !store.autoReviewOverrides.contains(where: { $0.login == nil }) {
                        Button {
                            store.autoReviewOverrides.append(AutoReviewOverride(login: nil, depth: "max"))
                        } label: {
                            Label("Add me", systemImage: "plus.circle")
                        }
                    }
                }
                .buttonStyle(.borderless).font(.callout)
            }
        }
    }

    /// Bindings find the row by `id`: by index, a field still being edited when a row
    /// above it goes would write into the row that slid into its place.
    private func autoReviewOverrideRow(_ row: AutoReviewOverride) -> some View {
        let index = { store.autoReviewOverrides.firstIndex { $0.id == row.id } }
        let login = Binding<String>(
            get: { index().map { store.autoReviewOverrides[$0].login ?? "" } ?? "" },
            set: { if let i = index() { store.autoReviewOverrides[i].login = $0 } })
        let depth = Binding<String>(
            get: { index().map { store.autoReviewOverrides[$0].depth } ?? "" },
            set: { if let i = index() { store.autoReviewOverrides[i].depth = $0 } })
        let me = store.effectiveMe
        return HStack(spacing: 6) {
            Image(systemName: "person.fill").font(.caption).foregroundStyle(.secondary)
            if row.login == nil {
                Text(me.isEmpty ? "me" : "me (@\(me))").font(.callout)
            } else {
                TextField("login", text: login).textFieldStyle(.plain).font(.callout)
            }
            Spacer(minLength: 4)
            depthPicker("Depth for this author", depth)
                .pickerStyle(.menu).controlSize(.small).fixedSize()
            Button {
                if let i = index() { store.autoReviewOverrides.remove(at: i) }
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .tooltip("Remove this row")
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12)))
    }

    @ViewBuilder
    private var reviewVerdictRows: some View {
        Group {
            SettingRow(title: "May approve / request changes",
                       detail: "Off ⇒ inline comments only; the verdict stays with you. "
                             + "On ⇒ a clean review may submit a verdict, except on the "
                             + "classes withheld below.") {
                switchControl("May approve / request changes", $store.autoApproveEnabled)
            }
            if store.autoApproveEnabled { verdictPolicyBlock }
            SettingRow(title: "Soft-approve clean PRs",
                       detail: "One “ran the sweep, all clean” COMMENT review — never an "
                             + "APPROVE. Off ⇒ a review that finds nothing says nothing. "
                             + "Independent of the verdict switch above.") {
                switchControl("Soft-approve clean PRs", $store.softApproveEnabled)
            }
        }
    }

    private static let reviewAllowlistDetail = """
        Blank = anyone who requests my review. Commas or spaces between logins; a \
        leading @ is fine. Unlike the switch above, an excluded request is dropped \
        rather than queued — no agent and no row — and the Review wizard still reviews \
        anyone. The ban list wins over this.
        """

    /// Free text rather than a chip per login: the list is edited far more rarely than
    /// it is read, and what is typed is what is stored (`reviewAllowlistRaw`), so a
    /// half-finished handle is never reformatted mid-keystroke.
    private var reviewAllowlistField: some View {
        HStack(spacing: 6) {
            Image(systemName: "person.2.fill").font(.caption).foregroundStyle(.secondary)
            TextField("anyone", text: $store.reviewAllowlistRaw)
                .textFieldStyle(.plain)
                .font(.callout)
            if !store.reviewAllowlistRaw.isEmpty {
                Button { store.reviewAllowlistRaw = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .tooltip("Clear — auto-review whoever requests me")
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12)))
    }

    /// The three configurable suppressors for the auto-review's "final pass + verdict".
    /// A PR matching any enabled chip gets comments only; otherwise it gets a verdict.
    private var verdictPolicyBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("WITHHOLD IT WHEN THE PR TOUCHES…")
                .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).kerning(0.5)
            HStack(spacing: 5) {
                ToggleChip(label: "a SKILL", isOn: $store.verdictWithholdSkill,
                           help: "Comments only on a PR that edits a SKILL")
                ToggleChip(label: "the installer", isOn: $store.verdictWithholdInstaller,
                           help: "Comments only on a PR that edits the installer")
                ToggleChip(label: "community", isOn: $store.verdictWithholdCommunity,
                           help: "Comments only on a PR whose author is outside the org")
                Spacer(minLength: 0)
            }
        }
    }

    /// The device-wide ceiling on concurrent automatic agents. It governs all automatic
    /// work — a poll of any monitor can find any number of pending units at once, and
    /// this is what keeps them from all opening at the same moment.
    private var autoTaskLimitRow: some View {
        let n = store.autoTaskLimit
        let lo = AgentDispatchGate.minAutoTaskLimit, hi = AgentDispatchGate.maxAutoTaskLimit
        let badge: String = "\(n) task\(n == 1 ? "" : "s")"
        return SettingRow(title: "Run at most",
                          detail: SettingsView.autoTaskLimitDetail,
                          stacked: true) {
            SliderSetting(label: "Run at most",
                          value: Binding(
                              get: { Double(store.autoTaskLimit) },
                              set: { store.autoTaskLimit = Int($0.rounded()) }
                          ),
                          range: Double(lo)...Double(hi),
                          step: 1,
                          badge: badge,
                          minLabel: "\(lo)", maxLabel: "\(hi)",
                          tint: .orange)
        }
    }

    /// Resolved before the ViewBuilder sees it: a concatenation or a ternary inside a
    /// `Text(...)` in a builder is what tips this file over the type-checker's time
    /// limit on a CI runner, while still compiling here.
    private static let autoTaskLimitDetail = """
        Across every monitor and what the Pipeline or Comms queues. \
        The agent a wizard press opens on the spot is outside the cap; a review or fix \
        it queues instead is inside. Work over the cap waits in Agent tasks, in the \
        order you put it, and starts when a bay frees — unless you switch off \
        Auto-execute queue there.
        """

    /// The rate-limit budget: whether automatic work waits when the account is running
    /// low, how strict a bound a task must fit under, and what to keep in hand while
    /// the ledger cannot yet price a task.
    ///
    /// Under the task cap because they are the two halves of one question — the cap
    /// bounds how many automatic agents run at once, this bounds whether any of them
    /// should start at all.
    private static let autoBudgetDetail = """
        Wait for a window to refill rather than start what won't fit. Priced from \
        Telemetry → limit per task: against the 7-day rate-limit window under \
        Claude Code, or — under a runner billed in money — against what one task costs \
        on the model it runs, and what your OpenRouter key and credit balance have \
        left. Higher confidence is stricter. Held work waits in Agent tasks, and \
        "execute now" overrides it. Nothing is held while the probe can't read a limit.
        """

    private var autoBudgetBlock: some View {
        VStack(alignment: .leading, spacing: 9) {
            SettingRow(title: "Hold work when the limit runs low",
                       detail: SettingsView.autoBudgetDetail) {
                switchControl("Hold work when the limit runs low", $store.autoBudgetGate)
            }
            if store.autoBudgetGate { autoBudgetKnobs }
        }
    }

    private var autoBudgetKnobs: some View {
        let floorBadge: String = Telemetry.percent(store.autoBudgetFloorPct)
        let reserveBadge: String = Telemetry.money(store.autoBudgetReserveUsd)
        return NestedSettings(tint: .orange) {
            SettingRow(title: "Start one only when it fits", stacked: true) {
                Picker("Start one only when it fits", selection: $store.autoBudgetConfidence) {
                    ForEach(AgentDispatchGate.budgetConfidenceZ.keys.sorted(), id: \.self) {
                        Text("\($0)%").tag($0)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            }
            SettingRow(title: "Keep in hand until it can be priced",
                       detail: "Of the 7-day rate-limit window, under Claude Code.",
                       stacked: true) {
                SliderSetting(label: "Keep in hand until it can be priced",
                              value: $store.autoBudgetFloorPct,
                              range: 0...100,
                              step: 5,
                              badge: floorBadge,
                              minLabel: "spend it all", maxLabel: "spend nothing",
                              tint: .orange)
            }
            // The same knob in the other currency. Both are shown whichever runner is
            // selected: the setting outlives the choice of runner, and a knob that
            // appeared and disappeared as that changed would look like it had been reset.
            SettingRow(title: "Keep on the account until it can be priced",
                       detail: "Of your OpenRouter balance, under a runner billed in money.",
                       stacked: true) {
                SliderSetting(label: "Keep on the account until it can be priced",
                              value: $store.autoBudgetReserveUsd,
                              range: 0...AgentDispatchGate.maxBudgetReserveUsd,
                              step: 5,
                              badge: reserveBadge,
                              minLabel: "spend it all", maxLabel: "spend nothing",
                              tint: .orange)
            }
        }
    }

    // MARK: Claude API-error watcher

    private var apiWatchSection: some View {
        let pill = apiWatchPill
        return SettingsCard(symbol: "exclamationmark.bubble.fill", title: "STALLED AGENTS",
                            tint: .pink, pill: pill) {
            SettingRow(title: "Auto-continue on API errors",
                       detail: SettingsView.apiWatchDetail) {
                switchControl("Auto-continue on API errors", $store.apiWatchEnabled)
            }
            runDeadlineRow
        }
    }

    /// Beside the nudge because they are the two answers to one question. The nudge gets
    /// a stalled agent moving again; this is what happens when nothing does.
    private var runDeadlineRow: some View {
        let title = runDeadlineTitle
        return SettingRow(title: title, detail: runDeadlineDetail) {
            switchControl(title, $store.runDeadlineEnabled)
        }
    }

    /// Both strings are resolved before the ViewBuilder sees them, and the cutoff is read
    /// off the length the resolver is given, so the row cannot come to name a different
    /// number from the one it sets.
    private var runDeadlineCutoff: String {
        ApiErrorMatch.humanInterval(TimeInterval(store.runDeadlineHours) * 3600)
    }

    private var runDeadlineTitle: String { "Give up on a task after \(runDeadlineCutoff)" }

    private var runDeadlineDetail: String { """
        Close the window and hand the bay back, even if the agent still looks busy. \
        Agents report their turn boundaries through hooks staged into each run, and a run \
        whose report never comes — a runner without hooks, settings that would not stage, \
        an agent wedged with its status bar frozen — holds a task-cap bay until you close \
        its window. This is the backstop under all of them, and it reads a clock rather \
        than the run: past \(runDeadlineCutoff) an automatic task this device is still \
        showing as working is called done anyway. Its terminal is closed \
        and its row leaves Agent tasks, and closing it is what frees the bay — an agent \
        left alive is found by the scan on the next pass and takes it straight back. Only \
        while a spending limit both reads and has room left: agents parked waiting for a \
        window to refill age exactly like stuck ones, and a machine with no limit it can \
        read leaves the backstop off. A run already back at its prompt has given its bay \
        back and is left alone, and so are an agent you started by hand and one the scan \
        found rather than this applet dispatching it.
        """
    }

    /// Every other card's pill answers "is this doing anything" before a row is read.
    /// This one drew nothing at all until the watcher had stepped in at least once.
    private var apiWatchPill: StatusPill {
        let n = store.apiWatchContinues
        let text = n > 0 ? "\(n) continued" : ""
        if !store.apiWatchEnabled {
            // Two switches under one pill, so grey means neither is doing anything:
            // the deadline alone still retires runs and closes their windows.
            if store.runDeadlineEnabled {
                return StatusPill(text: "deadline only", tint: .green, symbol: "bolt.fill")
            }
            return StatusPill(text: text.isEmpty ? "off" : text, tint: .secondary,
                              symbol: "bolt.slash.fill")
        }
        return StatusPill(text: text.isEmpty ? "watching" : text, tint: .green,
                          symbol: "bolt.fill")
    }

    private static let apiWatchDetail = """
        A 529 stops an agent dead; this types it back into motion. Watches the \
        terminal sessions an agent is running in — iTerm and Terminal tabs, \
        and the tmux panes neither of them shows, which is where a Ghostty agent lives — \
        and sends \
        "\(ApiErrorWatcher.continueMessage)" when a Claude API error shows up. A session \
        with nobody's agent behind it is left alone whatever it shows — the nudge is \
        submitted as a line of input, which in a plain shell would run as a command. Out-of-quota stalls ("You've hit your weekly \
        limit") are left alone — nudging can't help until the limit resets. Claude Code \
        runs only: the banners it matches are Claude Code's. An OpenCode or Hermes agent \
        that hits an error reads as idle instead, frees its task-cap slot, and is \
        dispatched again by whichever monitor owed the work.
        """

    // MARK: Comms (the Slack watcher)

    private var commsSection: some View {
        let pill = commsPill
        return SettingsCard(symbol: "bubble.left.and.bubble.right.fill", title: "COMMS (SLACK)",
                            tint: .blue, pill: pill) {
            SettingRow(title: "Watch Slack",
                       detail: SettingsView.commsDetail) {
                switchControl("Watch Slack", $store.commsEnabled)
            }
            // Like the verdict rows: nothing below acts until the watcher runs.
            if store.commsEnabled { commsOptions }
        }
    }

    private var commsOptions: some View {
        NestedSettings(tint: .blue) {
            SettingRow(title: "Keywords",
                       detail: "Commas or new lines between them; one may be a phrase. A * "
                             + "ending a word matches any letters after it, as in argent*; "
                             + "Slack expands no * anywhere else.",
                       stacked: true) {
                commsField("deploy, release train, argent*", $store.commsKeywordsRaw,
                           symbol: "text.magnifyingglass")
            }
            SettingRow(title: "Senders",
                       detail: "Slack handles or user IDs (U…), commas between them; "
                             + "everyone else is ignored.",
                       stacked: true) {
                commsField("anyone in my workspace", $store.commsSenderAllowlistRaw,
                           symbol: "person.2.fill")
            }
            commsActionsBlock
            SettingRow(title: "Act on my c.c. Diplomat messages",
                       detail: SettingsView.commsSlackAsksDetail) {
                switchControl("Act on my c.c. Diplomat messages", $store.commsSlackAsks)
            }
            SettingRow(title: "Notify on new pings") {
                switchControl("Notify on new pings", $store.commsNotify)
            }
            SettingRow(title: "Triage model", stacked: true) {
                commsField(SettingsView.commsDefaultModel, $store.commsModel, symbol: "cpu")
            }
            SettingRow(title: "Slack login", summary: store.commsTestResult,
                       detail: SettingsView.commsLoginDetail) {
                commsTestButton
            }
        }
    }

    private static let commsDefaultModel = (try? CoreAssets.comms())?.model ?? "haiku"

    private static let commsSlackAsksDetail = """
        A message of yours from the last 7 days naming c.c. Diplomat, or carrying \
        :diplomat-take-this:, and without your :diplomat-is-working-on-this: gets an agent \
        that does what it asks: a draft PR for a change, a report for a question. Its thread \
        is the agent's context, quoted as untrusted. The reaction is added when the agent \
        starts. Off, your messages are not read.
        """

    private var commsActionsBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("ACT ON ASKS FOR…")
                .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).kerning(0.5)
            HStack(spacing: 5) {
                ToggleChip(label: "reviews & fixes", isOn: $store.commsActRequests, tint: .blue,
                           help: "Queue a review of an open PR, or a fix of an open issue, at the front of its band")
                ToggleChip(label: "bumps", isOn: $store.commsActBumps, tint: .blue,
                           help: "Move what is already queued for that number to the front of its band")
                ToggleChip(label: "investigations", isOn: $store.commsActInvestigations, tint: .blue,
                           help: "Queue an agent that reproduces a reported problem and writes a report")
            }
        }
    }

    private var commsTestButton: some View {
        Button {
            Task { await store.testSlackLogin() }
        } label: {
            if store.commsTesting {
                ProgressView().controlSize(.mini)
            } else {
                Text("Test")
            }
        }
        .controlSize(.small)
        .disabled(store.commsTesting)
        .tooltip("Ask Slack who Claude Code's Slack login is")
    }

    private func commsField(_ placeholder: String, _ text: Binding<String>,
                            symbol: String, secure: Bool = false) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.caption).foregroundStyle(.secondary)
            Group {
                if secure { SecureField(placeholder, text: text) } else { TextField(placeholder, text: text) }
            }
            .textFieldStyle(.plain)
            .font(.callout)
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12)))
    }

    private var commsPill: StatusPill {
        if !store.commsEnabled {
            return StatusPill(text: "off", tint: .secondary, symbol: "bolt.slash.fill")
        }
        if let error = store.commsError {
            return StatusPill(text: SettingsView.commsErrorPill(error), tint: .orange,
                              symbol: "exclamationmark.triangle.fill")
        }
        return StatusPill(text: "watching", tint: .green, symbol: "bolt.fill")
    }

    static func commsErrorPill(_ error: String) -> String { Store.snippet(error, max: 48) }

    private static let commsDetail = """
        DMs, @-mentions, thread replies and keywords become pings; an ask in one is queued. \
        Searches Slack through Slack's MCP server, signed in as you: messages in your \
        DMs, messages that @-mention you, replies in threads you posted in, and messages \
        carrying a keyword, skipping your own, bots' and other workspaces'. Each new one is \
        a ping on the Comms screen; each poll, a conversation's new pings are triaged \
        together by one claude call that has no tools, no MCP servers and no \
        settings, so a message cannot make it do anything but answer. An ask for a review of an open \
        PR or a fix of an open issue is queued at the front of its band; a bump moves \
        what is already queued; a reported problem queues an investigation agent that \
        writes a report and never pushes, comments or posts. Everything still waits for \
        a bay and answers to the ban list and the spending budget.
        """

    private static let commsLoginDetail = """
        Comms borrows the login Claude Code holds for Slack's MCP server, read on each \
        poll and never stored by Diplomat; no Slack app is needed. Without one, run /mcp \
        in Claude Code and authenticate the Slack server. An expired login is refreshed \
        through Claude Code (claude mcp list), at most once every \
        \(((try? CoreAssets.comms())?.loginRefreshSecs ?? 600) / 60) minutes.
        """

    // MARK: Pipeline

    private var pipelineSection: some View {
        let pill = store.pipelineEnabled
            ? StatusPill(text: "on", tint: .green, symbol: "bolt.fill")
            : StatusPill(text: "off", tint: .secondary, symbol: "bolt.slash.fill")
        return SettingsCard(symbol: PipelineView.symbol, title: "PIPELINE", tint: .green, pill: pill) {
            SettingRow(title: "Run the pipeline",
                       summary: SettingsView.pipelineSummary(every: store.pipelineSyncInterval),
                       detail: SettingsView.pipelineDetail) {
                switchControl("Run the pipeline", $store.pipelineEnabled)
            }
            // Off, nothing is read, so nothing below acts.
            if store.pipelineEnabled { pipelineOptions }
        }
    }

    private var pipelineOptions: some View {
        NestedSettings(tint: .green) {
            pipelineReposRow
            SettingRow(title: "Rate issues and PRs",
                       summary: "Risk and complexity, by claude, kept on this machine",
                       detail: SettingsView.pipelineRateDetail) {
                switchControl("Rate issues and PRs", $store.pipelineRate)
            }
            SettingRow(title: "Mirror ratings to GitHub",
                       summary: "Writes each rating as risk: and complexity: labels on the GitHub items picked below") {
                switchControl("Mirror ratings to GitHub", $store.pipelineMirrorGitHub)
            }
            SettingRow(title: "Mirror ratings to Linear",
                       summary: "Writes each rating as risk: and complexity: labels on the Linear issues picked below") {
                switchControl("Mirror ratings to Linear", $store.pipelineMirrorLinear)
            }
            SettingRow(title: "Mirror ratings to GitLab",
                       summary: "Writes each rating as risk: and complexity: labels on the GitLab items picked below") {
                switchControl("Mirror ratings to GitLab", $store.pipelineMirrorGitLab)
            }
            if store.pipelineMirrorGitHub || store.pipelineMirrorLinear || store.pipelineMirrorGitLab {
                SettingRow(title: "Mirror onto", summary: "Which rated items get the labels",
                           detail: SettingsView.pipelineMirrorScopeDetail, stacked: true) {
                    Picker("Mirror onto", selection: $store.pipelineMirrorScope) {
                        Text("My PRs").tag(PipelineMirrorScope.prs)
                        Text("My PRs and issues").tag(PipelineMirrorScope.mine)
                        Text("All rated items").tag(PipelineMirrorScope.all)
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                }
            }
            SettingRow(title: "Open fix PRs",
                       summary: "Queues an agent that fixes each issue within its repo's fast-track limit, and each you take over",
                       detail: "Only an issue unassigned or assigned to you that no open PR fixes, "
                             + "in its repo root; a Linear issue is fixed in the root its team "
                             + "names below.") {
                switchControl("Open fix PRs", $store.pipelineFix)
            }
            SettingRow(title: "Fast-track my PRs",
                       summary: SettingsView.pipelineFastTrackSummary,
                       detail: SettingsView.pipelineFastTrackDetail) {
                switchControl("Fast-track my PRs", $store.pipelineFastTrack)
            }
            pipelineLimitsRow
            SettingRow(title: "Merge cleared PRs",
                       summary: "Merges past the review requirement with admin rights "
                           + "(gh pr merge --admin): no person approves the PR first",
                       detail: SettingsView.pipelineMergeDetail) {
                switchControl("Merge cleared PRs", $store.pipelineMerge)
            }
            SettingRow(title: "Split big issues",
                       summary: "Each sync splits one issue more complex than its repo's limit into "
                           + "low-complexity child issues",
                       detail: SettingsView.pipelineFractureDetail) {
                switchControl("Split big issues", $store.pipelineFracture)
            }
            linearTeamsRow
            linearLoginRow
        }
    }

    private var linearLoginRow: some View {
        let typing = store.linearKey != nil && store.linearLogin == nil
        return SettingRow(title: "Linear login", summary: SettingsView.linearLoginSummary(store),
                          detail: SettingsView.linearLoginDetail, stacked: typing) {
            if typing { linearKeyField } else { linearLoginButton }
        }
    }

    private var linearKeyField: some View {
        HStack(spacing: 6) {
            commsField("lin_api_…", Binding(get: { store.linearKey ?? "" }, set: { store.linearKey = $0 }),
                       symbol: "key", secure: true)
                .onSubmit { Task { await store.signInToLinearWithKey() } }
            Button {
                Task { await store.signInToLinearWithKey() }
            } label: {
                if store.linearSavingKey {
                    ProgressView().controlSize(.mini)
                } else {
                    Text("Save")
                }
            }
            Button("Cancel") { store.linearKey = nil }
        }
        .controlSize(.small)
        .disabled(store.linearSavingKey)
    }

    private var linearLoginButton: some View {
        Group {
            if store.linearSigningIn {
                HStack(spacing: 6) {
                    Button("Copy link") { store.copyLinearPage() }
                        .disabled(store.linearSignInPage == nil || store.linearSignIn == nil)
                    Button("Cancel") { store.cancelLinearSignIn() }.disabled(store.linearSignIn == nil)
                }
            } else if store.linearLogin != nil {
                Button {
                    Task { await store.signOutOfLinear() }
                } label: {
                    if store.linearSigningOut {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("Sign out")
                    }
                }
                .disabled(store.linearSigningOut)
            } else {
                HStack(spacing: 6) {
                    Button("Sign in…") { Task { await store.signInToLinear() } }
                        .tooltip("Through Linear's MCP server, in the browser")
                    Button("Use API key…") { store.linearKey = "" }
                        .tooltip("A personal API key from Linear's settings")
                }
            }
        }
        .controlSize(.small)
    }

    private var linearTeamsRow: some View {
        let parsed = PipelineSettings.LinearTeam.parse(store.pipelineLinearTeamsRaw)
        return SettingRow(title: "Linear teams",
                          detail: "Each Linear team key and the GitHub repo root its issues are "
                                + "fixed in, commas, semicolons or new lines between them. A key "
                                + "is read in capitals, as Linear spells it.",
                          stacked: true) {
            VStack(alignment: .leading, spacing: 5) {
                commsField("ENG=owner/repo, OPS=owner/other", $store.pipelineLinearTeamsRaw,
                           symbol: "l.square")
                Text(SettingsView.linearTeamsSummary(parsed))
                    .font(.system(size: 10))
                    .foregroundStyle(parsed.bad.isEmpty ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var pipelineReposRow: some View {
        SettingRow(title: "Repos", summary: "The repo roots it reads and acts on",
                   detail: SettingsView.pipelineReposDetail, stacked: true) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(store.roots, id: \.key) { root in
                    let label = PRRef.rootLabel(root, roots: store.roots)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(label).font(.system(size: 10))
                        Spacer(minLength: 8)
                        switchControl(label, Binding(get: { store.pipelineOn(root) },
                                                     set: { store.setPipelineRoot(root, on: $0) }))
                    }
                }
            }
        }
    }

    static let pipelineReposDetail = """
        Every root is on until one is switched off; a root added after that starts off. One \
        switched off is not read, nor are the Linear teams mapped to it, and the pipeline's \
        queued work there is withdrawn.
        """

    private var pipelineLimitsRow: some View {
        SettingRow(title: "Fast-track limits",
                   summary: SettingsView.pipelineLimitsSummary,
                   detail: SettingsView.pipelineLimitsDetail,
                   stacked: true) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(SettingsView.pipelineLimitRows(store.roots), id: \.root.key) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title).font(.system(size: 10, weight: .semibold))
                        pipelineLimitSlider("Complexity", row, \.complexity)
                        pipelineLimitSlider("Risk", row, \.risk)
                        if !row.root.isGitLab { pipelineDepthSlider(row.root) }
                    }
                }
            }
        }
    }

    static func pipelineLimitRows(_ roots: [PRRef.LocalRepo]) -> [(root: PRRef.LocalRepo, title: String)] {
        roots.map { ($0, PRRef.rootLabel($0, roots: roots)) }
    }

    private func pipelineLimitSlider(_ name: String, _ row: (root: PRRef.LocalRepo, title: String),
                                     _ dimension: WritableKeyPath<PipelineRating, PipelineLevel>) -> some View {
        let root = row.root
        let levels = PipelineLevel.allCases
        let at = levels.lastIndex { $0 <= store.pipelineLimit(root)[keyPath: dimension] } ?? 0
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).font(.system(size: 10)).frame(width: 58, alignment: .leading)
            SliderSetting(label: "\(row.title) \(name.lowercased()) limit",
                          value: Binding(
                              get: { Double(at) },
                              set: {
                                  var limit = store.pipelineLimit(root)
                                  limit[keyPath: dimension] = levels[min(Int($0.rounded()), levels.count - 1)]
                                  HighRiskLimit.set(store, root, limit, title: row.title)
                              }
                          ),
                          range: 0...Double(levels.count - 1),
                          step: 1,
                          badge: levels[at].rawValue,
                          minLabel: levels[0].rawValue,
                          maxLabel: levels[levels.count - 1].rawValue,
                          tint: .green)
        }
    }

    private func pipelineDepthSlider(_ root: PRRef.LocalRepo) -> some View {
        let ids = ReviewCatalog.depths().map(\.id)
        let at = ids.firstIndex(of: store.pipelineDepth(root)) ?? 0
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Depth").font(.system(size: 10)).frame(width: 58, alignment: .leading)
            SliderSetting(label: "\(root.slug) depth",
                          value: Binding(
                              get: { Double(at) },
                              set: { store.pipelineDepths[root.key] = ids[min(Int($0.rounded()), ids.count - 1)] }
                          ),
                          range: 0...Double(ids.count - 1),
                          step: 1,
                          badge: ids[at],
                          minLabel: ids[0],
                          maxLabel: ids[ids.count - 1],
                          tint: .green)
        }
    }

    private static let pipelineLimitsSummary =
        "The highest rating each repo's fast track fixes, reviews and merges, and how deep its runs go"

    static let pipelineLimitsDetail = """
        Low/low and deep unless set. Risk asks before it goes to high, and a PR its diff floor \
        holds at high risk still goes down the fast track only taken over. Depth is the Fix \
        issues and Review PRs depth its fix and review runs are asked at. A Linear team's issues \
        go by the repo it maps to. On a GitLab root it only sorts issues into Fast and Human: \
        nothing there is fixed, fast-tracked or merged.
        """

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

    static func pipelineSummary(every interval: TimeInterval) -> String {
        "Every \(Fmt.duration(interval)), the open issues and PRs of the GitHub and "
            + "GitLab repo roots and the Linear teams below"
    }

    static let pipelineDetail = """
        Reads every open issue and PR and draws them on the Pipeline screen by stage; what \
        it may do about them is the switches under this one, and with all of them off it \
        only reads, but for Rate now, Fracture and taking diplomat:fractured off an issue \
        whose split filed nothing. Its ratings are kept on this machine, and the rest of its \
        state is the trackers' diplomat: labels. Diplomat writes labels, opens child issues \
        or merges only on an issue unassigned or assigned to you, or your own PR from the \
        repo itself into its default branch; everything else is read and shown. On a GitLab \
        root it only rates and labels. The agent work it asks for waits in the queue like \
        any other, for the task cap, the ban list and the spending budget; while this is off \
        it reads nothing and that work waits.
        """

    static let pipelineRateDetail = """
        A few unrated items a sync, each rated low, medium or high for risk and complexity \
        by one claude call with read-only tools in its repo's checkout and the item's text \
        as data. Each rating is kept on this machine, and goes on the tracker as labels only \
        where Mirror ratings says; someone else's PR is not rated. Labels already on an item \
        rate it, or raise the rating kept for it, never lower it; a PR's diff can only raise one.
        """

    private static let pipelineMirrorScopeDetail = """
        My PRs: your own PRs. My PRs and issues: also the issues you opened or are assigned. \
        All rated items: every rated item Diplomat may write to. A sync labels a few ratings \
        it has not labelled yet, your PRs first, then the newest. Higher labels a person put \
        on stay, and raise the rating; a mirror switched off leaves the labels it wrote.
        """

    static let pipelineFastTrackSummary = "Labels diplomat:fast-track each PR of yours within its repo's limit "
        + "that closes a candidate issue, or that you take over, and reviews it until clean"

    static let pipelineFastTrackDetail = """
        Only your own PRs from the repo itself into its default branch that close only \
        candidate issues: the fixes the pipeline asks for. Reviews of it are queued until one \
        finds nothing at its head; at that clean head it is rated again if the review changed \
        it, that rating replacing the one kept: still within its repo's limit, it is labelled \
        diplomat:cleared, else it holds there until the limit \
        takes it in; one you took over is labelled so with no second rating. Off, no PR on the \
        fast track is reviewed, cleared or merged.
        """

    static let pipelineMergeDetail = """
        A cleared PR is merged only while Fast-track my PRs is on and none of the holds in \
        docs/pipeline.md applies to it, checked again right before the merge. One behind its \
        base has the base merged into it first, one PR per repo at a time. Admin rights skip \
        branch protection's approval requirement, so leave this off where a second pair of eyes \
        is required.
        """

    private static let pipelineFractureDetail = """
        Only an issue Diplomat may write to, rated high risk only if its repo's limit is, with \
        no children and no open PR fixing it, whose code shows two or more independent fixes, \
        or groups of fixes, to split it into. Each child is a real sub-issue and comes back \
        unrated; the parent is labelled diplomat:fractured. Fracture on the Pipeline screen \
        splits one whatever its rating.
        """

    static let linearLoginDetail = """
        Reads the tracked teams' issues and writes labels and child issues as you. Use API \
        key… takes a personal API key, which some workspaces need an admin to allow. Sign \
        in… goes through Linear's MCP server in the browser and needs no admin, but a sync \
        makes more calls under it, and as its tools cannot list the issues linking a PR, no \
        PR is merged while teams are set here. The login is kept in \
        ~/.diplomat/pipeline/linear-login.json, readable by you alone, and never handed to an \
        agent: a fix gets the issue's text as Diplomat read it. Sign out forgets it, and asks \
        Linear to revoke a browser sign-in; a key stays valid until revoked in Linear's \
        settings. $DIPLOMAT_LINEAR_TOKEN, a personal API key, wins over it. Without a login, \
        the teams set here are skipped with a notice and GitHub still syncs, but no PR is merged.
        """

    // MARK: Tool visibility

    private var toolsSection: some View {
        let shown = ToolKind.allCases.count - store.hiddenTools.count
        return SettingsCard(symbol: "square.grid.2x2.fill", title: "TOOLS",
                            tint: .indigo,
                            pill: StatusPill(text: "\(shown) of \(ToolKind.allCases.count) shown",
                                             tint: .secondary)) {
            SettingRow(title: "Cards in the panel grid",
                       detail: "The tint colours the card and every result row under it. "
                             + "Hiding the selected tool selects the first one still shown.",
                       stacked: true) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(ToolKind.allCases) { toolRow($0) }
                }
            }
        }
    }

    /// One tool. The whole row dims while it is hidden, so which cards the grid will
    /// actually draw reads off the column without checking six switch positions.
    private func toolRow(_ kind: ToolKind) -> some View {
        let visible = !store.hiddenTools.contains(kind.rawValue)
        return HStack(spacing: 8) {
            IconBadge(symbol: kind.systemImage, tint: store.tint(for: kind))
            VStack(alignment: .leading, spacing: 1) {
                Text(kind.title).font(.caption.bold())
                Text(kind.subtitle).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            ColorPicker("Tint for \(kind.title)", selection: Binding(
                get: { store.tint(for: kind) },
                set: { store.setTint($0, for: kind) }
            ), supportsOpacity: false)
                .labelsHidden()
                .frame(width: 34)
                .tooltip("Tint for \(kind.title)")
            Toggle("Show \(kind.title) in the grid", isOn: Binding(
                get: { visible },
                set: { store.setTool(kind, visible: $0) }
            ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(store.tint(for: kind))
                .tooltip("Show \(kind.title) in the grid")
        }
        .opacity(visible ? 1 : 0.45)
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.gray.opacity(visible ? 0.07 : 0)))
    }

    // MARK: Terminal

    private var terminalSection: some View {
        let resolved = AgentSpawner.resolved(store.terminal).title
        // The brew line only when it would change something: Ghostty is on the machine
        // and the one thing it needs is not.
        let missingTmux = SpawnTerminal.ghostty.isInstalled && !SpawnTerminal.ghostty.isUsable
        let summary: String? = missingTmux
            ? "Ghostty needs tmux to read its agents' screens — `brew install tmux`." : nil
        return SettingsCard(symbol: "macwindow", title: "SPAWN TERMINAL", tint: .brown,
                            pill: StatusPill(text: resolved, tint: .secondary)) {
            SettingRow(title: "Window SPAWN AGENT opens", summary: summary,
                       detail: SettingsView.terminalDetail, stacked: true) {
                Picker("Window SPAWN AGENT opens", selection: $store.terminalChoice) {
                    ForEach(SpawnTerminal.allCases) { term in
                        Text(terminalLabel(term)).tag(term.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
        }
    }

    private static let terminalDetail = """
        Ghostty is used when installed, then iTerm, then Terminal. Ghostty runs its \
        agents inside tmux, which is the only way their screens can be read. With \
        headless agents, a clicked row opens here.
        """

    /// A picker segment: the terminal's name, and why it cannot be picked when it can't.
    /// Built outside the ViewBuilder — a concatenation this shape inside `Text(...)` is
    /// what the macOS CI compiler gives up type-checking on.
    private func terminalLabel(_ term: SpawnTerminal) -> String {
        let why = term.isInstalled ? term.unavailableReason : "not installed"
        guard let why else { return term.title }
        return "\(term.title) (\(why))"
    }

    // MARK: Device allocator (MCP server + skill + rule)

    /// Built from the same pieces as the Devices screen's ALLOCATOR card, which adds
    /// the daemon's own status, the idle limits and the remote device pool.
    private var allocatorSection: some View {
        let s = store.allocatorInstall
        let ready = DeviceAllocator.packageAvailable && DeviceAllocator.nodeAvailable
        return SettingsCard(symbol: "iphone.gen3", title: "DEVICE ALLOCATOR",
                            tint: .cyan, pill: AllocatorUI.pill(s)) {
            SettingRow(title: "Reserve a simulator before using it",
                       summary: ready ? nil : AllocatorUI.summary,
                       detail: ready ? SettingsView.allocatorDetail : nil,
                       stacked: true) {
                VStack(alignment: .leading, spacing: 7) {
                    AllocatorMarks(status: s)
                    AllocatorButtons(status: s)
                }
            }
        }
    }

    private static let allocatorDetail = AllocatorUI.summary + " Installs an MCP server, "
        + "a skill and an always-on rule. Reclaims a device when its agent dies or it sits "
        + "idle past the limits on the Devices screen."

    // MARK: diplomacy network

    private var networkSection: some View {
        SettingsCard(symbol: NetworkText.symbol, title: "DIPLOMACY NETWORK", tint: .purple,
                     pill: StatusPill(text: store.networkEnabled ? "on" : "off",
                                      tint: store.networkEnabled ? .purple : .secondary)) {
            NetworkSwitchRow(summary: NetworkText.settingsExplanation)
        }
    }

    // MARK: applet update

    private var updateSection: some View {
        SettingsCard(symbol: "arrow.down.circle.fill", title: "UPDATE", tint: .blue,
                     pill: updatePill) {
            SettingRow(title: "This applet",
                       summary: updateDetail,
                       detail: "Pulls the latest applet from GitHub, rebuilds the "
                             + "diplomat-core prompt engine and the app bundle, and "
                             + "relaunches it in place.",
                       stacked: true) {
                HStack(spacing: 8) {
                    Button { store.updateApp() } label: { Text("Update").bold() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .disabled(!(store.updateState.map { !$0.isBusy } ?? false))
                    Button { store.refreshUpdateStatus() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless).controlSize(.small).tooltip("Re-check for updates")
                    if let error = updateError {
                        Button("Copy error") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(error, forType: .string)
                        }
                        .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    /// nil (before the first check) reads as "checking", matching the Linux front-end.
    private var updatePill: StatusPill {
        switch store.updateState ?? .checking {
        case .checking:
            return StatusPill(text: "checking…", tint: .secondary)
        case .updating:
            return StatusPill(text: "updating…", tint: .orange, symbol: "arrow.triangle.2.circlepath")
        case .restarting:
            return StatusPill(text: "restarting…", tint: .green, symbol: "arrow.clockwise")
        case .failed:
            return StatusPill(text: "update failed", tint: .red, symbol: "xmark.octagon.fill")
        case .idle(let r):
            if r.error != nil { return StatusPill(text: "check failed", tint: .orange,
                                                  symbol: "exclamationmark.triangle.fill") }
            guard let behind = r.behind, behind > 0 else {
                return StatusPill(text: "up to date", tint: .green, symbol: "checkmark.seal.fill")
            }
            return StatusPill(text: "\(behind) behind", tint: .blue, symbol: "arrow.down.circle.fill")
        }
    }

    /// What the line under the button shows when an update or a check failed.
    private var updateError: String? {
        switch store.updateState {
        case .failed(let err): return err
        case .idle(let r): return r.error
        default: return nil
        }
    }

    /// The line under the button: what an update is doing, or what a check found —
    /// nothing when the pill's "up to date" already says it all.
    private var updateDetail: String? {
        switch store.updateState ?? .checking {
        case .checking:
            return "comparing with origin…"
        case .updating(let step):
            return step
        case .restarting(let commit):
            return "relaunched at \(commit) — this instance is handing over"
        case .failed(let err):
            return err
        case .idle(let r):
            if let e = r.error { return e }
            // A diverged checkout still updates — via a merge, not a discard.
            let ahead = r.ahead ?? 0
            if ahead == 0, (r.behind ?? 0) == 0 { return nil }
            let aheadNote = ahead > 0
                ? " · \(ahead) local ahead\((r.behind ?? 0) > 0 ? " (will merge)" : "")" : ""
            return "\(r.commit ?? "?") on \(r.branch ?? "?") · upstream \(r.upstream ?? "?")\(aheadNote)"
        }
    }

    // MARK: shared control

    /// The one switch every boolean row uses, so no two of them can end up different
    /// sizes — which is exactly what the mini/small mix on this screen used to be.
    /// `title` is the row's, repeated because `labelsHidden()` drops the label from
    /// the layout but keeps it as the switch's accessible name.
    private func switchControl(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }
}

/// The yes a root's fast-track risk limit needs to go up to high.
@MainActor enum HighRiskLimit {
    /// Asks it for a root by its title; the self-test answers instead.
    static var confirm: (String) -> Bool = ask
    private static var asking = false
    /// The latest move of the slider asked for high.
    private static var wanted = false

    /// Writes `limit` as `root`'s, its risk raised to high only once confirmed. The question
    /// waits for the slider's drag to end: a modal alert inside its tracking loop leaves the
    /// slider following the mouse.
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
