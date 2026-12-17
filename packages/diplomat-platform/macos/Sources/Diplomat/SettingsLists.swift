import SwiftUI
import AppKit
import DiplomatCore

/// A bordered list inside a row, its items split by hairlines.
struct SettingsListBox<Item, Row: View>: View {
    let items: [Item]
    @ViewBuilder let row: (Int, Item) -> Row

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                if i > 0 { Divider().padding(.leading, 10) }
                row(i, items[i])
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

/// An item's trailing buttons: move up (when the order means something), Choose…
/// (when it names a folder), remove.
struct SettingsItemButtons: View {
    var moveUp: (() -> Void)?
    var upTip = ""
    var choose: (() -> Void)?
    let remove: () -> Void
    var removeTip = "Remove"

    var body: some View {
        HStack(spacing: 8) {
            if let moveUp {
                Button(action: moveUp) { Image(systemName: "arrow.up") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .accessibilityLabel("Move up")
                    .tooltip(upTip)
            }
            if let choose {
                Button("Choose…", action: choose).controlSize(.small)
            }
            Button(action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .accessibilityLabel(removeTip)
                .tooltip(removeTip)
        }
    }
}

/// A list's items, then its add button(s) under them.
struct SettingsList<Content: View, Buttons: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
            HStack(spacing: 8) { buttons }.controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum SettingsPanels {
    static func folders(message: String, prompt: String, multiple: Bool, hidden: Bool = false,
                        from dir: String? = nil) -> [String] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = multiple
        panel.showsHiddenFiles = hidden
        panel.message = message
        panel.prompt = prompt
        if let dir, !dir.isEmpty { panel.directoryURL = URL(fileURLWithPath: RepoRoots.expand(dir)) }
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.map(\.path)
    }
}

// MARK: Claude Code accounts

struct ClaudeAccountsEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        let entries = store.claudeAccounts
        SettingsList {
            if entries.isEmpty {
                SettingsStatusLine(status: SettingsStatus(text: "None listed: agents use ~/.claude"))
            } else {
                SettingsListBox(items: entries) { i, entry in item(i, entry) }
            }
        } buttons: {
            Button("Add Account…") { add() }
                .tooltip("Pick a Claude Code config folder you signed in under")
        }
    }

    private func item(_ i: Int, _ entry: AppConfig.ClaudeAccountEntry) -> some View {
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
        let ok = found && signedIn && setUp
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                TextField("Account name", text: field(\.name), prompt: Text(verbatim: account?.name ?? "Name"))
                    .textFieldStyle(.plain).font(.system(size: 13)).labelsHidden()
                TextField("Folder", text: field(\.dir), prompt: Text(verbatim: "~/.claude"))
                    .textFieldStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary).labelsHidden()
            }
            Spacer(minLength: 12)
            SettingsStatusLine(status: SettingsStatus(text: status, tone: ok ? .normal : .warn))
                .fixedSize()
            SettingsItemButtons(moveUp: i == 0 ? nil : { store.claudeAccounts.swapAt(i, i - 1) },
                                upTip: "Move up: \"In order\" drains them top first",
                                choose: { replace(i) },
                                remove: { store.claudeAccounts.remove(at: i) },
                                removeTip: "Stop using this account")
        }
    }

    private func add() {
        let dirs = SettingsPanels.folders(message: "Choose Claude Code config folders you have signed in under",
                                          prompt: "Add", multiple: true, hidden: true,
                                          from: FileManager.default.homeDirectoryForCurrentUser.path)
        if let entries = SettingsView.addingClaudeAccounts(dirs, to: store.claudeAccounts) {
            store.claudeAccounts = entries
        }
    }

    private func replace(_ i: Int) {
        let from = i < store.claudeAccounts.count && !store.claudeAccounts[i].dir.isEmpty
            ? store.claudeAccounts[i].dir : FileManager.default.homeDirectoryForCurrentUser.path
        guard let dir = SettingsPanels.folders(message: "Choose the Claude Code config folder this account signs in under",
                                               prompt: "Use", multiple: false, hidden: true, from: from).first,
              i < store.claudeAccounts.count else { return }
        store.claudeAccounts[i].dir = dir
    }
}

// MARK: repos

struct RepoRootsEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        let paths = store.repoRootPaths
        SettingsList {
            if !paths.isEmpty {
                SettingsListBox(items: paths) { i, path in item(i, path) }
            }
        } buttons: {
            Button("Add Repository…") {
                let dirs = SettingsPanels.folders(message: "Choose local checkouts the agents should work in",
                                                  prompt: "Add", multiple: true)
                if !dirs.isEmpty { store.repoRootPaths = RepoPaths.rootPaths(adding: dirs, to: store.repoRootPaths) }
            }
        }
        // A remote added or renamed since the last read shows up without a relaunch.
        .onAppear {
            RepoPaths.invalidateRoots()
            Task { await store.refreshRoots() }
        }
    }

    private func item(_ i: Int, _ path: String) -> some View {
        let status = SettingsView.rootStatus(i, path, roots: store.roots, guessed: store.rootsGuessed)
        let field = Binding<String>(
            get: { i < store.repoRootPaths.count ? store.repoRootPaths[i] : "" },
            set: { if i < store.repoRootPaths.count { store.repoRootPaths[i] = $0 } })
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                TextField("Path", text: field, prompt: Text(verbatim: RepoPaths.defaultAgentRepo))
                    .textFieldStyle(.plain).font(.system(size: 13)).labelsHidden()
                SettingsStatusLine(status: SettingsStatus(text: status.text, tone: status.warn ? .warn : .normal))
                    .font(.system(size: 11))
            }
            Spacer(minLength: 12)
            SettingsItemButtons(moveUp: i == 0 ? nil : { store.repoRootPaths.swapAt(i, i - 1) },
                                upTip: "Move up: the first is where an agent with no repo starts",
                                choose: { replace(i) },
                                remove: { store.repoRootPaths.remove(at: i) },
                                removeTip: "Stop working in this repo")
        }
    }

    private func replace(_ i: Int) {
        let from = i < store.repoRootPaths.count ? store.repoRootPaths[i] : nil
        guard let dir = SettingsPanels.folders(message: "Choose the local checkout agents should work in",
                                               prompt: "Use", multiple: false, from: from).first,
              i < store.repoRootPaths.count else { return }
        store.repoRootPaths[i] = dir
    }
}

struct OtherReposEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        let paths = store.localRepoPaths
        let checkouts = store.localRepoCheckouts
        SettingsList {
            if !paths.isEmpty {
                SettingsListBox(items: paths) { i, path in
                    item(path, checkouts.first { $0.path == path }) { store.localRepoPaths.remove(at: i) }
                }
            }
        } buttons: {
            Button("Add Checkout…") {
                let dirs = SettingsPanels.folders(message: "Choose local checkouts whose PR and issue links the wizards accept",
                                                  prompt: "Add", multiple: true)
                store.localRepoPaths.append(contentsOf: dirs.filter { !store.localRepoPaths.contains($0) })
            }
        }
        // A remote added since the last read shows up without a relaunch.
        .onAppear { store.refreshLocalRepos() }
    }

    private func item(_ path: String, _ checkout: LocalRepos.Checkout?, remove: @escaping () -> Void) -> some View {
        let slug = checkout?.repos.first?.slug
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                if let slug {
                    Text(verbatim: slug).font(.system(size: 13))
                } else if checkout == nil {
                    Text(verbatim: "…").font(.system(size: 13)).foregroundStyle(.secondary)
                } else {
                    SettingsStatusLine(status: SettingsStatus(text: "No GitHub or GitLab remote here", tone: .warn))
                }
                Text(verbatim: path).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            SettingsItemButtons(remove: remove, removeTip: "Stop accepting links to this repo")
        }
    }
}

// MARK: reviews

/// Bindings find an item by `id`: by index, a field still being edited when an item above
/// it goes would write into the one that slid into its place.
struct AuthorDepthEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        let rows = store.autoReviewOverrides
        SettingsList {
            if !rows.isEmpty {
                SettingsListBox(items: rows) { _, row in item(row) }
            }
        } buttons: {
            Button("Add Author") { store.autoReviewOverrides.append(AutoReviewOverride(login: "", depth: "max")) }
            if !rows.contains(where: { $0.login == nil }) {
                Button("Add Me") { store.autoReviewOverrides.append(AutoReviewOverride(login: nil, depth: "max")) }
                    .tooltip("Your own PRs, under whichever login gh is signed in as")
            }
        }
    }

    private func item(_ row: AutoReviewOverride) -> some View {
        let index = { store.autoReviewOverrides.firstIndex { $0.id == row.id } }
        let login = Binding<String>(
            get: { index().map { store.autoReviewOverrides[$0].login ?? "" } ?? "" },
            set: { if let i = index() { store.autoReviewOverrides[i].login = $0 } })
        let depth = Binding<String>(
            get: { index().map { store.autoReviewOverrides[$0].depth } ?? "" },
            set: { if let i = index() { store.autoReviewOverrides[i].depth = $0 } })
        let me = store.effectiveMe
        return HStack(spacing: 10) {
            if row.login == nil {
                Text(verbatim: me.isEmpty ? "me" : "me (@\(me))").font(.system(size: 13))
            } else {
                TextField("Login", text: login, prompt: Text("GitHub login"))
                    .textFieldStyle(.plain).font(.system(size: 13)).labelsHidden()
            }
            Spacer(minLength: 12)
            Picker("Depth for this author", selection: depth) {
                ForEach(ReviewCatalog.depths().map(\.id), id: \.self) { Text(verbatim: $0.capitalized).tag($0) }
            }
            .pickerStyle(.menu).labelsHidden().fixedSize().controlSize(.small)
            SettingsItemButtons(remove: { if let i = index() { store.autoReviewOverrides.remove(at: i) } },
                                removeTip: "Remove this author")
        }
    }
}

// MARK: pipeline

struct PipelineReposEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        let roots = store.roots
        SettingsListBox(items: roots) { _, root in
            let label = PRRef.rootLabel(root, roots: roots)
            HStack(spacing: 10) {
                Text(verbatim: label).font(.system(size: 13))
                Spacer(minLength: 12)
                Toggle(label, isOn: Binding(get: { store.pipelineOn(root) },
                                            set: { store.setPipelineRoot(root, on: $0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
        }
    }
}

/// A table of each repo's fast-track limits: complexity, risk and, for a GitHub repo, the
/// depth its runs are asked at.
struct PipelineLimitsEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        let rows = SettingsView.pipelineLimitRows(store.roots)
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 0) {
            GridRow {
                Text("Repository")
                Text("Complexity")
                Text("Risk")
                Text("Depth")
            }
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .padding(.vertical, 6)
            ForEach(rows, id: \.root.key) { row in
                Divider()
                GridRow {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: row.title).font(.system(size: 13))
                        let notes = [row.root.isGitLab ? "GitLab: sorts issues only" : nil,
                                     store.pipelineOn(row.root) ? nil : "Pipeline off here"].compactMap { $0 }
                        if !notes.isEmpty {
                            Text(verbatim: notes.joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
                    menu(PipelineLimitsEditor.level(store, row, \.complexity), PipelineLevel.allCases,
                         "\(row.title) complexity limit") { $0.rawValue.capitalized }
                    menu(PipelineLimitsEditor.level(store, row, \.risk), PipelineLevel.allCases,
                         "\(row.title) risk limit") { $0.rawValue.capitalized }
                    if row.root.isGitLab {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    } else {
                        menu(PipelineLimitsEditor.depth(store, row.root), ReviewCatalog.depths().map(\.id),
                             "\(row.title) depth") { $0.capitalized }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor)))
    }

    private func menu<V: Hashable>(_ value: Binding<V>, _ options: [V], _ title: String,
                                   _ label: @escaping (V) -> String) -> some View {
        Picker(title, selection: value) {
            ForEach(options, id: \.self) { Text(verbatim: label($0)).tag($0) }
        }
        .pickerStyle(.menu).labelsHidden().fixedSize().controlSize(.small)
    }

    /// A root's limit in one dimension; risk raised to high only once confirmed.
    static func level(_ store: Store, _ row: (root: PRRef.LocalRepo, title: String),
                      _ dimension: WritableKeyPath<PipelineRating, PipelineLevel>) -> Binding<PipelineLevel> {
        Binding(get: { store.pipelineLimit(row.root)[keyPath: dimension] },
                set: { v in
                    var limit = store.pipelineLimit(row.root)
                    limit[keyPath: dimension] = v
                    HighRiskLimit.set(store, row.root, limit, title: row.title)
                })
    }

    static func depth(_ store: Store, _ root: PRRef.LocalRepo) -> Binding<String> {
        Binding(get: { store.pipelineDepth(root) }, set: { store.pipelineDepths[root.key] = $0 })
    }
}

// MARK: panel

/// Each tool's card: shown or not, and its tint. A hidden one dims, so which cards the grid
/// draws reads off the list.
struct ToolsEditor: View {
    @EnvironmentObject var store: Store

    var body: some View {
        SettingsListBox(items: ToolKind.allCases) { _, kind in
            let visible = !store.hiddenTools.contains(kind.rawValue)
            HStack(spacing: 10) {
                Image(systemName: kind.systemImage).font(.system(size: 13))
                    .foregroundStyle(.secondary).frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: kind.title).font(.system(size: 13))
                    Text(verbatim: kind.subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                .opacity(visible ? 1 : 0.5)
                Spacer(minLength: 12)
                ColorPicker("Tint for \(kind.title)", selection: Binding(get: { store.tint(for: kind) },
                                                                        set: { store.setTint($0, for: kind) }),
                            supportsOpacity: false)
                    .labelsHidden()
                    .tooltip("Tint for \(kind.title)")
                Toggle("Show \(kind.title) in the grid", isOn: Binding(get: { visible },
                                                                       set: { store.setTool(kind, visible: $0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
        }
    }
}