import SwiftUI
import AppKit
import os
import DiplomatCore

/// macOS UI mapping for a tool's tint. The catalog (`assets/catalog.json`) carries
/// a semantic colour *name* (so the macOS app keeps its native SwiftUI look) and
/// a `#RRGGBB` fallback shared with the Linux front-end.
extension ToolKind {
    var tint: Color {
        switch colorName {
        case "purple": return .purple
        case "orange": return .orange
        case "red": return .red
        case "teal": return .teal
        case "green": return .green
        case "indigo": return .indigo
        case "pink": return .pink
        case "blue": return .blue
        default: return Color(hex: colorHex) ?? .gray
        }
    }
}

@MainActor
final class Store: ObservableObject {
    @Published var prs: [OpenPR] = []
    @Published var issues: [OpenIssue] = []
    @Published var isLoading = false
    @Published var error: String?
    @Published var lastUpdated: Date?
    @Published var selected: ToolKind = .skillPRs
    @Published var hasLoaded = false
    /// The authenticated user's login, used to scope the "my PRs" tools.
    @Published var me = ""

    /// Live device-allocator state (the shared pool + who holds what), read from the
    /// daemon's public state file. Nil until the daemon has run at least once.
    @Published var deviceState: DeviceState?
    /// Whether the device-allocator MCP server + skill + rule are installed.
    /// Nil until the first `--check` completes (so the UI can show "checking…").
    @Published var allocatorInstall: AllocatorInstall?
    /// An install, uninstall, start or restart of the allocator is running. The screens
    /// offer no other meanwhile, and a `--check` that overlaps one is dropped: mid-restart
    /// no daemon answers, which would read as one to start.
    @Published private(set) var allocatorBusy = false
    /// Counts those actions, so a `--check` can tell that one ran while it did.
    private var allocatorActions = 0

    /// The remote-machines daemon's last snapshot and usage history; nil until it has
    /// written one.
    @Published var machinesState: MachinesSnapshot?
    @Published var machinesHistory: MachineHistory?
    /// Its installer's `--check`; nil until one completes.
    @Published var machinesInstall: AllocatorInstall?
    /// `allocatorBusy` for the remote-machines installer and its scan.
    @Published private(set) var machinesBusy = false
    private var machinesActions = 0
    /// Whether the last exclusion change failed to reach config.json.
    @Published private(set) var machineSettingFailed = false

    /// The daemon's last `GET /state` answer; nil while it does not answer, or the switch
    /// is off.
    @Published var networkState: NetworkSnapshot?
    /// nil until the daemon has been asked.
    @Published var networkAnswered: Bool?
    /// `allocatorBusy` for the network daemon's start, restart and stop.
    @Published var networkBusy = false
    /// The daemon's refusal of the Network screen's last action, by pool panel ("" for
    /// the panel shown before any pool).
    @Published var networkRefusals: [String: String] = [:]
    /// The pools that could not be confirmed (`NetworkPools.listing`) and the daemon's
    /// refusal of the list, a line each; "" for neither.
    @Published var networkPoolsHeld = ""
    /// The operator's jobs whose offer got no definite answer (`settleOffering`).
    @Published var networkOffering: [OfferingJob] = []
    var networkCycle = NetworkCycle()
    /// The switch's last start or stop; the next awaits it, so two quick flips leave the
    /// daemon as the second says.
    var networkLifecycle: Task<Void, Never>?
    /// The offers whose claim the feed has logged.
    var networkClaimsLogged: Set<String> = []
    /// Once per spell of the network refusing automatic work.
    var networkUnavailableLogged = false
    /// Once per spell of the shared config being unreadable.
    var configUnreadableLogged = false
    /// `AppConfig.forgottenConfigs` as the feed last logged it.
    var configGoneLogged = AppConfig.forgottenConfigs
    /// `AppConfig.settingsUnknown` while the switch is on: nothing a setting decides is
    /// said to the daemon meanwhile.
    @Published private(set) var networkSettingsUnknown: String
    /// The switch as last reconciled with `AppConfig.switchRecordURL`.
    private var switchNoted: Bool?
    /// The cap and the roots' fields are still the defaults of a launch that could not
    /// read the config.
    private var knobsReadBlind = AppConfig.unreadable
    /// Per queued job's label, why the network refused it for a reason of its own: what
    /// its row says, and what the feed has said.
    @Published var networkJobRefusals: [String: String] = [:]

    // MARK: persisted settings

    /// Persist a settings value — EXCEPT in a one-shot headless mode. A self-test seeds
    /// this Store through the same persisted properties the GUI uses, and it shares the
    /// live app's defaults domain: an unguarded write would silently flip the user's real
    /// settings (a past render turned the auto-approve opt-in ON) or hand a monitor a
    /// dry-run's edge-trigger state. Every UserDefaults-backed settings didSet must go
    /// through here or `persistJSON`. (The one exception is `repoRootPaths`, which
    /// lives in the shared `AppConfig` file, not UserDefaults — its didSet applies the
    /// same guard inline.)
    private func persist(_ value: Any?, forKey key: String) {
        guard !Headless.active else { return }
        UserDefaults.standard.set(value, forKey: key)
    }

    /// `fallback` unless `raw` is a whole number within `range`. Twin of
    /// `store._stored_minutes`.
    static func storedMinutes(_ raw: Any?, _ range: ClosedRange<Int>, fallback: Int) -> Int {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let minutes = Int(exactly: n.doubleValue), range.contains(minutes) else { return fallback }
        return minutes
    }

    static func heldMinutes(_ minutes: Int, _ range: ClosedRange<Int>) -> Int {
        min(max(minutes, range.lowerBound), range.upperBound)
    }

    /// JSON-encoded twin of `persist`, for the Codable caches (the per-PR attempt maps,
    /// the auto-fix fingerprints). Same headless rule; an encode
    /// failure leaves the previous value in place rather than clearing it.
    private func persistJSON<T: Encodable>(_ value: T, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        guard !Headless.active else { headlessJSON?[key] = data; return }
        UserDefaults.standard.set(data, forKey: key)
    }

    /// Headless only: what `persistJSON` writes in place of UserDefaults, by key, so
    /// records carry from one poll to the next.
    var headlessJSON: [String: Data]?
    /// Headless only: a self-test relaunch's `headlessJSON`, read in place of the stored asks.
    static var headlessLaunchJSON: [String: Data]?

    private func storedJSON(forKey key: String) -> Data? {
        if Headless.active, let stored = headlessJSON { return stored[key] }
        return UserDefaults.standard.data(forKey: key)
    }

    @Published var usernameOverride: String {
        didSet { persist(usernameOverride, forKey: Keys.usernameOverride) }
    }
    @Published var hiddenTools: Set<String> {
        didSet { persist(Array(hiddenTools), forKey: Keys.hiddenTools) }
    }
    @Published var colorOverrides: [String: String] {
        didSet { persist(colorOverrides, forKey: Keys.colorOverrides) }
    }
    @Published var terminalChoice: String {
        didSet {
            persist(terminalChoice, forKey: Keys.terminalChoice)
            publishSpawnTerminal()
        }
    }
    /// Hand the allocator daemon the terminal a spawn would open (`AppConfig.spawnTerminalKey`).
    /// Resolved, because the daemon cannot ask whether Ghostty has its tmux. One the disk
    /// refused is published again by the next monitor poll.
    private func publishSpawnTerminal() {
        guard writesConfig else { return }
        terminalUnpublished = !AppConfig.set(AppConfig.spawnTerminalKey,
                                             AgentSpawner.resolved(terminal).rawValue)
    }
    private var terminalUnpublished = false
    /// The repo roots as Settings → Repositories edits them, the first being the primary.
    /// Empty ⇒ fall back to `~/dev/<repo>`; `DIPLOMAT_REPO` outranks the list. Stored raw
    /// (a typed `~/…` is expanded at use), so each field shows back exactly what was
    /// entered.
    ///
    /// NOT in UserDefaults: it lives in the shared `~/.diplomat/config.json` (see
    /// `AppConfig`). Headless-guarded like the rest.
    @Published var repoRootPaths: [String] {
        didSet {
            if writesConfig, !readingConfig,
               !configSaved(AppConfig.setEditableRepoRoots(repoRootPaths)) {
                // A file that cannot be read says nothing of the roots.
                let known = AppConfig.unreadable ? oldValue : AppConfig.editableRepoRoots
                readBack { repoRootPaths = known }
            }
            Task { await refreshRoots() }
        }
    }

    /// `RepoPaths.roots` as last resolved off the main actor; never empty. Every automatic
    /// job runs across all of them, while the panel's right column works on one
    /// (`selectedRoot`).
    @Published private(set) var roots: [PRRef.LocalRepo]
    /// Whether every root path had a GitHub or GitLab remote when `roots` was read
    /// (`RepoRoots.allResolve`). Never for the stand-in `RepoPaths.roots` answers on the
    /// main thread before the first resolution, which knows only the primary path. While
    /// it is false, a repo missing from `roots` may be one that failed to resolve.
    private(set) var rootsResolved = false
    /// Of the same reading: whether the first root is the first path's own repo
    /// (`RepoRoots.primaryResolves`). While not, a reference naming no repo has none to
    /// name, the next path's repo standing first.
    private(set) var primaryResolved = true
    /// Of the same reading: whether none of several root paths resolved, leaving the one
    /// root a guess that the first path checks out the configured repo (`RepoRoots.guessed`).
    private(set) var rootsGuessed = false
    /// Of the same reading: the roots a path's own remote names, and the root paths
    /// that could not be read (`RepoPaths.RootsReading`). Before a first reading every
    /// path is unread.
    private var rootsLinked: [PRRef.LocalRepo] = []
    private var rootPathsUnread = RepoPaths.rootPaths.map(RepoRoots.expand)
    private var rootsPinned = false
    /// The last reading fell while the config was unreadable: its paths are the default
    /// root's, and a pools list made of them would close every pool.
    private(set) var rootsReadBlind = AppConfig.unreadable

    /// Re-resolve the roots off the main actor, and follow a change with the panel.
    func refreshRoots() async {
        guard !rootsPinned else { return }
        let paths = RepoPaths.rootPaths
        let next = await Task.detached(priority: .utility) { RepoPaths.resolved(for: paths) }.value
        guard !rootsPinned, paths == RepoPaths.rootPaths else { return }
        rootsReadBlind = AppConfig.unreadable
        rootsResolved = next.complete
        primaryResolved = next.primaryResolved
        rootsGuessed = next.guessed
        rootsLinked = next.linked
        rootPathsUnread = next.unread
        if next.roots != roots {
            roots = next.roots
            showSelectedRepo()
        }
    }

    /// Pin the roots, for headless self-tests only: resolved for real they are whatever
    /// the developer's own config.json lists. `complete`, `primary` and `guessed` stand
    /// for `rootsResolved`, `primaryResolved` and `rootsGuessed`; `linked` (every pinned
    /// root, unless given) and `unread` for `rootsLinked` and `rootPathsUnread`.
    func pinRoots(_ pinned: [PRRef.LocalRepo], complete: Bool = true, primary: Bool = true,
                  guessed: Bool = false, linked: [PRRef.LocalRepo]? = nil,
                  unread: [String] = []) {
        guard Headless.active, !pinned.isEmpty else { return }
        rootsPinned = true
        rootsReadBlind = false
        rootsResolved = complete
        primaryResolved = primary
        rootsGuessed = guessed
        rootsLinked = linked ?? pinned
        rootPathsUnread = unread
        roots = pinned
        showSelectedRepo()
    }

    /// The root the panel's right column and the Pipeline screen work on, as its
    /// `LocalRepo.key`. One that is not among the roots reads as the primary (`selectedRoot`).
    @Published var selectedRepo: String {
        didSet {
            persist(selectedRepo, forKey: Keys.selectedRepo)
            showSelectedRepo()
        }
    }

    var selectedRoot: PRRef.LocalRepo {
        roots.first { $0.key == selectedRepo } ?? roots[0]
    }

    /// Whether root `key` was taken out of the roots: every root resolved, and none is it.
    private func rootGone(_ key: String) -> Bool {
        rootsResolved && !roots.contains { $0.key == key.lowercased() }
    }

    /// `rootGone` for an ask's repo; an ask naming none runs in the primary root.
    private func askRootGone(_ entry: RequestedWork) -> Bool {
        !entry.repo.isEmpty && rootGone(entry.repo)
    }

    /// `rootGone` for the task queued as `key`: its item's repo, or for an investigation
    /// the repo it was asked in.
    func queuedRootGone(_ key: String) -> Bool {
        if let root = Store.queuedItemRoot(key) { return rootGone(root) }
        return requestedWork.first { $0.key == key }.map(askRootGone) ?? false
    }

    /// The root an item key names, or nil for a repo no root is a checkout of.
    func root(ofItem item: String?) -> PRRef.LocalRepo? {
        guard let key = item.flatMap(PRRef.splitItemKey)?.root else { return nil }
        return roots.first { $0.key == key }
    }

    /// Whether `path` is a root's checkout rather than an Other checkouts one.
    func isRootCheckout(_ path: String?) -> Bool {
        guard let path else { return false }
        return roots.contains { $0.path == path }
    }

    /// The label for a wizard's single item in `target`: an Other checkouts item spells out
    /// its whole slug.
    func itemLabel(_ target: PRRef.LocalRepo, number: Int) -> String {
        let key = PRRef.itemKey(owner: target.owner, repo: target.repo, number: number,
                                host: target.host)
        return root(ofItem: key) == nil ? "\(target.slug)#\(number)" : itemLabel(key)
    }

    func itemLabel(_ item: String) -> String {
        PRRef.itemLabel(item: item, roots: roots.count)
    }

    /// Each root's last panel fetch, so switching roots shows its lists at once while
    /// they refresh.
    private struct PanelLists { var prs: [OpenPR]; var issues: [OpenIssue]; var at: Date }
    private var panelLists: [String: PanelLists] = [:]
    /// The key of the root `prs` and `issues` belong to.
    private(set) var listedKey = ""
    var listedMe: String { knownMe(for: roots.first { $0.key == listedKey }) }

    /// Put the selected root's lists on the panel, from its cache, and fetch them afresh.
    private func showSelectedRepo() {
        let key = selectedRoot.key
        guard key != listedKey else { return }
        listedKey = key
        let cached = panelLists[key]
        prs = cached?.prs ?? []
        issues = cached?.issues ?? []
        lastUpdated = cached?.at
        hasLoaded = cached != nil
        if !Headless.active { Task { await refresh() } }
    }

    /// Seed one root's panel lists, for headless self-tests only.
    func seedPanelLists(key: String, prs: [OpenPR], issues: [OpenIssue]) {
        guard Headless.active else { return }
        panelLists[key] = PanelLists(prs: prs, issues: issues, at: Date())
        if key == listedKey {
            self.prs = prs
            self.issues = issues
            hasLoaded = true
        }
    }

    /// Checkouts besides the repo roots whose PR and issue links the wizards accept
    /// (Settings → Repositories → Other checkouts), as entered.
    @Published var localRepoPaths: [String] {
        didSet {
            persist(localRepoPaths, forKey: Keys.localRepoPaths)
            refreshLocalRepos()
        }
    }
    /// `localRepoPaths` read for their GitHub and GitLab remotes, in list order.
    @Published var localRepoCheckouts: [LocalRepos.Checkout] = []
    var localRepos: [PRRef.LocalRepo] { localRepoCheckouts.flatMap(\.repos) }
    /// What a wizard parses a pasted link against: every root, then the other repos no
    /// root already names.
    var wizardRepos: [PRRef.LocalRepo] {
        let rootKeys = Set(roots.map(\.key))
        return roots + localRepos.filter { !rootKeys.contains($0.key) }
    }

    /// Re-read every listed checkout's remotes, off the main actor.
    func refreshLocalRepos() {
        Task { await rereadLocalRepos() }
    }

    func rereadLocalRepos() async {
        let paths = localRepoPaths
        let resolved = await Task.detached(priority: .userInitiated) {
            LocalRepos.resolve(paths)
        }.value
        if localRepoPaths == paths, localRepoCheckouts != resolved {
            localRepoCheckouts = resolved
        }
    }
    /// Which agent CLI a spawn runs (Settings → Agents). In `AppConfig` rather
    /// than UserDefaults, like the repo roots.
    @Published var agentRunner: AgentRunner {
        didSet {
            guard writesConfig, !readingConfig else { return }
            if !configSaved(AppConfig.set(AppConfig.agentRunnerKey, agentRunner.rawValue)) {
                readBack { agentRunner = AppConfig.agentRunner }
            }
        }
    }
    /// The model OpenCode and Hermes are pinned to; empty leaves the choice to that
    /// runner's own picker. A model id, never a credential — those live in the
    /// runner's provider store.
    @Published var agentModel: String {
        didSet {
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.set(AppConfig.agentModelKey, agentModel))
            else { return }
            readBack { agentModel = AppConfig.agentModel }
        }
    }
    /// The login-Keychain item agents read their `GH_TOKEN` from; empty leaves them on gh's
    /// own login.
    @Published var agentTokenKeychainItem: String {
        didSet {
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.set(AppConfig.agentTokenKeychainItemKey, agentTokenKeychainItem))
            else { return }
            readBack { agentTokenKeychainItem = AppConfig.agentTokenKeychainItem }
        }
    }
    /// The Claude Code pin, passed as `--model`; empty, or anything `AgentRunner.claudePin`
    /// drops, leaves the choice to Claude Code's own settings.
    @Published var claudeModel: String {
        didSet {
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.set(AppConfig.claudeModelKey, claudeModel))
            else { return }
            readBack { claudeModel = AppConfig.claudeModel }
        }
    }
    /// Whether spawns run headless, in a tmux session no window shows (Settings → Agents
    /// → Windows). In `AppConfig` beside the runner, which the Linux front-end shares.
    @Published var agentHeadless: Bool {
        didSet {
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setBool(AppConfig.agentHeadlessKey, agentHeadless))
            else { return }
            readBack { agentHeadless = AppConfig.agentHeadless }
        }
    }
    /// The Claude Code accounts automatic work may run on (Settings → Agents), as
    /// typed. In `AppConfig`, where the core reads them.
    @Published var claudeAccounts: [AppConfig.ClaudeAccountEntry] {
        didSet {
            guard writesConfig, !readingConfig else { return }
            if !configSaved(AppConfig.setClaudeAccounts(claudeAccounts)) {
                let known = AppConfig.unreadable ? oldValue : AppConfig.editableClaudeAccounts
                readBack { claudeAccounts = known }
            }
            refreshClaudeAccountReadings()
        }
    }
    /// Which account the next Claude Code task goes to while several have room.
    @Published var claudeAccountStrategy: ClaudeAccountStrategy {
        didSet {
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.set(ClaudeAccounts.strategyKey, claudeAccountStrategy.rawValue))
            else { return }
            readBack { claudeAccountStrategy = AppConfig.claudeAccountStrategy }
        }
    }
    /// What the quota probe last read of each account, by `ClaudeAccount.id`.
    @Published var claudeAccountReadings: [String: ClaudeAccounts.Reading] = [:]
    /// The configured accounts with no credential stored (`Quota.signedIn`), by id.
    @Published var claudeAccountsSignedOut: Set<String> = []
    /// The configured accounts not set up (`ClaudeAccounts.isSetUp`), by id.
    @Published var claudeAccountsNotSetUp: Set<String> = []

    /// Re-read `claudeAccountReadings`, `claudeAccountsSignedOut` and
    /// `claudeAccountsNotSetUp`, off the main actor: the probe dials the usage endpoint
    /// once its cache is older than a minute.
    func refreshClaudeAccountReadings() {
        guard !Headless.active else { return }
        Task {
            let (read, out, fresh) = await Task.detached(priority: .utility) {
                let listed = ClaudeAccounts.configured()
                return (Quota.readings(),
                        Set(listed.filter { !Quota.signedIn($0) }.map(\.id)),
                        Set(listed.filter { !ClaudeAccounts.isSetUp($0) }.map(\.id)))
            }.value
            if read != claudeAccountReadings { claudeAccountReadings = read }
            if out != claudeAccountsSignedOut { claudeAccountsSignedOut = out }
            if fresh != claudeAccountsNotSetUp { claudeAccountsNotSetUp = fresh }
        }
    }

    /// What a wizard says its spawn opens: "headless", or the terminal's name.
    var spawnTitle: String {
        AgentSpawner.detaches(agentHeadless) ? "headless" : AgentSpawner.resolved(terminal).title
    }
    var spawnTooltip: String {
        AgentSpawner.detaches(agentHeadless)
            ? "Start the agent runner on this prompt headless. Click its row to watch it."
            : "Open a new \(spawnTitle) window running the agent runner with this prompt."
    }
    /// Whether the in-process PR auto-fix monitor is on. Persisted; when turned on we
    /// kick an immediate poll rather than waiting for the next tick.
    @Published var prAutofixEnabled: Bool {
        didSet {
            persist(prAutofixEnabled, forKey: Keys.prAutofixEnabled)
            if prAutofixEnabled && !oldValue && !Headless.active { Task { await runAutofixPollOnce() } }
        }
    }

    /// Which kinds of work the monitor above starts on its own: conflicts, failing CI,
    /// review threads. A kind switched off is still found and queued, as with the whole
    /// monitor off (`isPaused`).
    @Published var prAutofixConflicts: Bool {
        didSet {
            persist(prAutofixConflicts, forKey: Keys.prAutofixConflicts)
            if prAutofixConflicts && !oldValue && !Headless.active { Task { await runAutofixPollOnce() } }
        }
    }
    @Published var prAutofixCI: Bool {
        didSet {
            persist(prAutofixCI, forKey: Keys.prAutofixCI)
            if prAutofixCI && !oldValue && !Headless.active { Task { await runAutofixPollOnce() } }
        }
    }
    @Published var prAutofixThreads: Bool {
        didSet {
            persist(prAutofixThreads, forKey: Keys.prAutofixThreads)
            if prAutofixThreads && !oldValue && !Headless.active { Task { await runAutofixPollOnce() } }
        }
    }
    /// Runs per head of a conflicting PR of mine (`reconcileMyConflicts`): 1-10, 3 until set.
    @Published var conflictAttempts: Int {
        didSet {
            let attempts = ConflictReconcile.attempts(conflictAttempts)
            if attempts != conflictAttempts { conflictAttempts = attempts }
            persist(conflictAttempts, forKey: Keys.conflictAttempts)
        }
    }

    /// Whether to auto-dispatch a review when someone requests my review on a
    /// PR (someone else's PR → review-only, leave comments). Persisted; kicks a poll on
    /// enable. Independent of `prAutofixEnabled`.
    @Published var reviewRequestsEnabled: Bool {
        didSet {
            persist(reviewRequestsEnabled, forKey: Keys.reviewRequestsEnabled)
            if reviewRequestsEnabled && !oldValue && !Headless.active { Task { await runAutofixPollOnce() } }
        }
    }

    /// Whether the operator's `!Diplomat` comments queue agents (`pollDiplomatComments`).
    /// Persisted; kicks a poll on enable. Off, nothing is read and the marks stand, so
    /// switching it back on runs the commands left meanwhile, at most
    /// `diplomatCommentsLookbackDays` back.
    @Published var diplomatCommentsEnabled: Bool {
        didSet {
            persist(diplomatCommentsEnabled, forKey: Keys.diplomatCommentsEnabled)
            if diplomatCommentsEnabled && !oldValue && !Headless.active { Task { await runAutofixPollOnce() } }
        }
    }
    /// How many days old a `!Diplomat` comment may be and still run, so how far back a
    /// root's first read pages: 1-30, 30 until set. Longer costs that read more.
    @Published var diplomatCommentsLookbackDays: Int {
        didSet {
            let days = Commands.lookbackDays(diplomatCommentsLookbackDays)
            if days != diplomatCommentsLookbackDays { diplomatCommentsLookbackDays = days }
            persist(diplomatCommentsLookbackDays, forKey: Keys.diplomatCommentsLookbackDays)
        }
    }
    /// `diplomatCommentsLookbackDays` for a reader with no Store.
    nonisolated static func storedLookbackDays(_ defaults: UserDefaults = .standard) -> Int {
        Commands.lookbackDays(defaults.object(forKey: Keys.diplomatCommentsLookbackDays) as? Int)
    }

    /// How often the three monitors above poll GitHub, in minutes. A change wakes the poll
    /// loop, which then waits it out from the last poll's start. `DIPLOMAT_AUTOFIX_SECS`
    /// wins over it.
    @Published var githubPollMinutes: Int {
        didSet {
            let held = Store.heldMinutes(githubPollMinutes, Store.githubPollRange)
            if held != githubPollMinutes { githubPollMinutes = held }
            persist(githubPollMinutes, forKey: Keys.githubPollMinutes)
            if githubPollMinutes != oldValue { autofixSleep.wake() }
        }
    }

    /// How far each root's `!Diplomat` comments have been read, by root key. A root with no
    /// mark reads back `diplomatCommentsLookbackDays`. A mark is dropped only for a root
    /// that is gone while every root path resolved (`rootsResolved`).
    private(set) var diplomatCommentMarks: [String: CommandMark] {
        didSet { persistJSON(diplomatCommentMarks, forKey: Keys.diplomatCommentReads) }
    }

    /// The logins the auto-review monitor is limited to, as the operator typed them.
    /// Blank ⇒ every author, which is what an applet that was never told otherwise
    /// does. Stored raw because this is a text field: parsing on the way in would
    /// rewrite the line under the cursor. `reviewAllowlist` is the parsed reader.
    @Published var reviewAllowlistRaw: String {
        didSet { persist(reviewAllowlistRaw, forKey: Keys.reviewAllowlistRaw) }
    }

    /// `reviewAllowlistRaw` as logins. Empty ⇒ no limit.
    var reviewAllowlist: [String] { AuthorAllowlist.parse(reviewAllowlistRaw) }

    /// Whether a free bay starts the next queued task by itself. On by default.
    ///
    /// Off, nothing automatic starts on this machine: the monitors keep finding work
    /// and every find queues, and so does every ask — which the monitor toggles do
    /// not speak for, the Pipeline's own asks aside. Rows then move on "execute now"
    /// only.
    /// Persisted; kicks a poll on enable, since the drain runs at the top of one.
    @Published var queueAutoRun: Bool {
        didSet {
            persist(queueAutoRun, forKey: Keys.queueAutoRun)
            if queueAutoRun && !oldValue && !Headless.active { Task { await runAutofixPollOnce() } }
        }
    }

    /// How many automatic agents this machine runs at once — 2 by default.
    ///
    /// The monitors are level-triggered over everything GitHub currently owes, so
    /// without a cap one poll of a busy day dispatches every pending unit in a single
    /// pass: a terminal window and a `claude` session per conflicted PR and per owed
    /// review, all at once, on one machine. Work over the cap is not dropped — the
    /// poll that refuses it writes no attempt record, so the next tick offers it again
    /// as soon as an agent finishes.
    ///
    /// NOT in UserDefaults, like the repo roots (see `AppConfig`). Headless-guarded
    /// like the rest.
    @Published var autoTaskLimit: Int {
        didSet {
            // Normalise in memory as well as on disk. Clamping only on the way out
            // would leave the gate comparing against a number the file does not have.
            let clamped = AgentDispatchGate.clampAutoTaskLimit(autoTaskLimit)
            if clamped != autoTaskLimit { autoTaskLimit = clamped }
            if autoTaskLimit > oldValue { bringPollForward(capLoad: autoTasksMeasured) }
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setInt(AppConfig.autoTaskLimitKey, clamped))
            else { return }
            // A file that cannot be read says nothing of the cap.
            let known = AppConfig.unreadable ? oldValue : AppConfig.autoTaskLimit
            readBack { autoTaskLimit = known }
        }
    }

    /// The spending budget's four knobs - same file as the cap above.
    ///
    /// Each normalises in memory as well as on disk, so the gate here and the file
    /// never hold different numbers. Changing any of
    /// them drops the cached verdict, because it was computed under the old ones and
    /// would otherwise stand for another 20 seconds.
    @Published var autoBudgetGate: Bool {
        didSet {
            AutoBudget.resetCache()
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setBool(AppConfig.autoBudgetGateKey, autoBudgetGate))
            else { return }
            readBack { autoBudgetGate = AppConfig.autoBudgetGate }
        }
    }

    /// Whether jobs are offered to their repository's pool on the Diplomacy Network
    /// instead of spawned here (Settings → Network; `offersToNetwork`). In the shared file, written
    /// before the daemon is started or stopped: the daemon reads it, and exits while off.
    @Published var networkEnabled: Bool {
        didSet {
            guard networkEnabled != oldValue, !readingConfig else { return }
            if writesConfig,
               !configSaved(AppConfig.setBool(NetworkSettings.enabledKey, networkEnabled)) {
                // A file that cannot be read says nothing of the switch.
                let known = AppConfig.unreadable ? oldValue : AppConfig.networkEnabled
                readBack { networkEnabled = known }
                return
            }
            recordNetworkSwitch()
            networkSwitched()
        }
    }

    /// Mirror the switch into `AppConfig.switchRecordURL` when that differs. A failed
    /// write there costs only the record.
    private func recordNetworkSwitch() {
        guard writesConfig, switchNoted != networkEnabled else { return }
        switchNoted = networkEnabled
        if AppConfig.switchRecorded != networkEnabled { AppConfig.recordSwitch(networkEnabled) }
    }

    /// The hours a job offered from here asks for, and the longest job this machine takes
    /// from a pool. The daemon reads both from the shared file.
    @Published var networkRequiredMinimumH: Int {
        didSet {
            let clamped = NetworkSettings.hours(Double(networkRequiredMinimumH))
            if clamped != networkRequiredMinimumH { networkRequiredMinimumH = clamped }
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setInt(NetworkSettings.requiredMinimumHKey, clamped))
            else { return }
            readBack {
                networkRequiredMinimumH = AppConfig.networkHours(NetworkSettings.requiredMinimumHKey)
            }
        }
    }

    @Published var networkMaximumAcceptedH: Int {
        didSet {
            let clamped = NetworkSettings.hours(Double(networkMaximumAcceptedH))
            if clamped != networkMaximumAcceptedH { networkMaximumAcceptedH = clamped }
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setInt(NetworkSettings.maximumAcceptedHKey, clamped))
            else { return }
            readBack {
                networkMaximumAcceptedH = AppConfig.networkHours(NetworkSettings.maximumAcceptedHKey)
            }
        }
    }

    /// Whether a job running here may use this machine's Android devices. The daemon
    /// reads it from the shared file for each job it starts.
    @Published var networkDevices: Bool {
        didSet {
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setBool(NetworkSettings.devicesKey, networkDevices))
            else { return }
            readBack { networkDevices = AppConfig.networkDevices }
        }
    }

    /// Take the network's settings as the shared file has them: the daemon acts on the
    /// file, and another process may have written it. A file there but unreadable (a read
    /// can land mid-rewrite) keeps every setting as last read, said once per spell; one
    /// gone keeps them silently for `NetworkSettings.configGoneGrace`, then defaults,
    /// said once. The first good read after a blind launch also takes the cap and roots
    /// (`knobsReadBlind`).
    func rereadNetworkSettings() {
        guard writesConfig else { return }
        let unreadable = AppConfig.unreadable
        let gone = AppConfig.forgottenConfigs
        if gone != configGoneLogged {
            configGoneLogged = gone
            AuditLog.log("auto", "warn", AppConfig.goneNote)
            refreshAudit()
        }
        let there = FileManager.default.fileExists(atPath: AppConfig.url.path)
        if unreadable, there, !configUnreadableLogged {
            AuditLog.log("auto", "warn", AppConfig.unreadableNote)
            refreshAudit()
        }
        configUnreadableLogged = unreadable && there
        let unknown = unreadable && networkEnabled
            ? NetworkSettings.unknown(path: AppConfig.url.path) : ""
        if unknown != networkSettingsUnknown { networkSettingsUnknown = unknown }
        guard !unreadable else { return }
        let on = AppConfig.networkEnabled
        let switched = on != networkEnabled
        readBack {
            if knobsReadBlind {
                let limit = AppConfig.autoTaskLimit
                if limit != autoTaskLimit { autoTaskLimit = limit }
                let roots = AppConfig.editableRepoRoots
                if roots != repoRootPaths { repoRootPaths = roots }
            }
            if switched { networkEnabled = on }
            let required = AppConfig.networkHours(NetworkSettings.requiredMinimumHKey)
            if required != networkRequiredMinimumH { networkRequiredMinimumH = required }
            let accepted = AppConfig.networkHours(NetworkSettings.maximumAcceptedHKey)
            if accepted != networkMaximumAcceptedH { networkMaximumAcceptedH = accepted }
            let devices = AppConfig.networkDevices
            if devices != networkDevices { networkDevices = devices }
        }
        knobsReadBlind = false
        recordNetworkSwitch()
        if switched { networkSwitched() }
    }

    /// The run deadline's switch (Settings → Agents → When an agent stalls). Beside the
    /// budget knobs because it lives in the same shared file, and read straight back out of
    /// `AppConfig.runDeadline` by the tick rather than from here, so the file and the
    /// resolver cannot disagree about it.
    @Published var runDeadlineEnabled: Bool {
        didSet {
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setBool(AppConfig.runDeadlineKey, runDeadlineEnabled))
            else { return }
            readBack { runDeadlineEnabled = AppConfig.runDeadline != nil }
        }
    }

    @Published var runDeadlineHours: Int {
        didSet {
            let range = AppConfig.runDeadlineHoursRange
            let clamped = min(max(runDeadlineHours, range.lowerBound), range.upperBound)
            if clamped != runDeadlineHours { runDeadlineHours = clamped }
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setInt(AppConfig.runDeadlineHoursKey, clamped))
            else { return }
            readBack { runDeadlineHours = AppConfig.runDeadlineHours }
        }
    }

    /// How long a run's screen may sit still before the tick calls it over.
    @Published var agentQuietMinutes: Int {
        didSet {
            let range = AppConfig.agentQuietMinutesRange
            let clamped = min(max(agentQuietMinutes, range.lowerBound), range.upperBound)
            if clamped != agentQuietMinutes { agentQuietMinutes = clamped }
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setInt(AppConfig.agentQuietMinutesKey, clamped))
            else { return }
            readBack { agentQuietMinutes = AppConfig.agentQuietMinutes }
        }
    }

    /// The memory floor under which automatic work waits. In the shared file, as are the
    /// two below, because every process that gates work reads them (`MemoryFloor`,
    /// `DiskFloor`).
    @Published var minFreeMemoryPct: Int {
        didSet {
            let range = MemoryFloor.settingRange
            let clamped = min(max(minFreeMemoryPct, range.lowerBound), range.upperBound)
            if clamped != minFreeMemoryPct { minFreeMemoryPct = clamped }
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setInt(MemoryFloor.settingKey, clamped))
            else { return }
            readBack { minFreeMemoryPct = AppConfig.minFreeMemoryPct }
        }
    }

    /// The memory floor under which the heaviest automatic agent is stopped.
    @Published var memoryStopPct: Int {
        didSet {
            let range = MemoryFloor.stopSettingRange
            let clamped = min(max(memoryStopPct, range.lowerBound), range.upperBound)
            if clamped != memoryStopPct { memoryStopPct = clamped }
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setInt(MemoryFloor.stopSettingKey, clamped))
            else { return }
            readBack { memoryStopPct = AppConfig.memoryStopPct }
        }
    }

    @Published var minFreeDiskGiB: Double {
        didSet {
            let range = DiskFloor.settingRange
            let clamped = min(max(minFreeDiskGiB, range.lowerBound), range.upperBound)
            if clamped != minFreeDiskGiB { minFreeDiskGiB = clamped }
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setDouble(DiskFloor.settingKey, clamped))
            else { return }
            readBack { minFreeDiskGiB = AppConfig.minFreeDiskGiB }
        }
    }

    @Published var autoBudgetConfidence: Int {
        didSet {
            let clamped = AgentDispatchGate.clampBudgetConfidence(autoBudgetConfidence)
            if clamped != autoBudgetConfidence { autoBudgetConfidence = clamped }
            AutoBudget.resetCache()
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setInt(AppConfig.autoBudgetConfidenceKey, clamped))
            else { return }
            readBack { autoBudgetConfidence = AppConfig.autoBudgetConfidence }
        }
    }

    @Published var autoBudgetFloorPct: Double {
        didSet {
            let clamped = AgentDispatchGate.clampBudgetFloorPct(autoBudgetFloorPct)
            if clamped != autoBudgetFloorPct { autoBudgetFloorPct = clamped }
            AutoBudget.resetCache()
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setDouble(AppConfig.autoBudgetFloorPctKey, clamped))
            else { return }
            readBack { autoBudgetFloorPct = AppConfig.autoBudgetFloorPct }
        }
    }

    @Published var autoBudgetReserveUsd: Double {
        didSet {
            let clamped = AgentDispatchGate.clampBudgetReserveUsd(autoBudgetReserveUsd)
            if clamped != autoBudgetReserveUsd { autoBudgetReserveUsd = clamped }
            AutoBudget.resetCache()
            guard writesConfig, !readingConfig,
                  !configSaved(AppConfig.setDouble(AppConfig.autoBudgetReserveUsdKey, clamped))
            else { return }
            readBack { autoBudgetReserveUsd = AppConfig.autoBudgetReserveUsd }
        }
    }

    /// The device-allocator daemon's two idle limits, in minutes (0 = never). In the
    /// shared file because their reader is the daemon, a Node process; normalised in
    /// memory as well as on disk, like the cap above.
    @Published var deviceIdleFreeMinutes: Int {
        didSet {
            let clamped = AppConfig.clampIdleMinutes(deviceIdleFreeMinutes,
                                                     AppConfig.deviceIdleFreeRange,
                                                     fallback: AppConfig.deviceIdleFreeDefault)
            if clamped != deviceIdleFreeMinutes { deviceIdleFreeMinutes = clamped }
            guard writesConfig, !readingConfig else { return }
            deviceLimitSaveFailed = !AppConfig.setInt(AppConfig.deviceIdleFreeMinutesKey, clamped)
            if deviceLimitSaveFailed { reloadDeviceConfig() }
        }
    }

    @Published var deviceIdleLeasedMinutes: Int {
        didSet {
            let clamped = AppConfig.clampIdleMinutes(deviceIdleLeasedMinutes,
                                                     AppConfig.deviceIdleLeasedRange,
                                                     fallback: AppConfig.deviceIdleLeasedDefault)
            if clamped != deviceIdleLeasedMinutes { deviceIdleLeasedMinutes = clamped }
            guard writesConfig, !readingConfig else { return }
            deviceLimitSaveFailed = !AppConfig.setInt(AppConfig.deviceIdleLeasedMinutesKey, clamped)
            if deviceLimitSaveFailed { reloadDeviceConfig() }
        }
    }

    /// The daemon's ceiling on booted devices, in the shared file as the idle limits are.
    @Published var deviceMaxRunning: Int {
        didSet {
            let range = AppConfig.deviceMaxRunningRange
            let clamped = min(max(deviceMaxRunning, range.lowerBound), range.upperBound)
            if clamped != deviceMaxRunning { deviceMaxRunning = clamped }
            guard writesConfig, !readingConfig else { return }
            deviceLimitSaveFailed = !AppConfig.setInt(AppConfig.deviceMaxRunningKey, clamped)
            if deviceLimitSaveFailed { reloadDeviceConfig() }
        }
    }

    @Published var deviceLimitsFollowLoad: Bool {
        didSet {
            guard writesConfig, !readingConfig else { return }
            deviceLimitSaveFailed = !AppConfig.setBool(AppConfig.deviceLimitsFollowLoadKey,
                                                       deviceLimitsFollowLoad)
            if deviceLimitSaveFailed { reloadDeviceConfig() }
        }
    }

    /// The remote-machines daemon's ARM bias (`MachineArmBias`), which the Machines
    /// screen sets; in the shared file for the reason the idle limits are.
    @Published var remoteMachineArmBias: Int {
        didSet {
            let clamped = MachineArmBias.percent(Double(remoteMachineArmBias))
            if clamped != remoteMachineArmBias { remoteMachineArmBias = clamped }
            guard writesConfig, !readingConfig else { return }
            machineArmBiasSaveFailed = !AppConfig.setInt(MachineArmBias.key, clamped)
            if machineArmBiasSaveFailed { reloadMachineArmBias() }
        }
    }
    @Published private(set) var machineArmBiasSaveFailed = false

    /// Re-read the ARM bias from config.json, which is also edited by hand.
    func reloadMachineArmBias() {
        readBack {
            let bias = AppConfig.remoteMachineArmBias
            if bias != remoteMachineArmBias { remoteMachineArmBias = bias }
        }
    }

    /// Whether settings are written to config.json. Off in a headless run, which
    /// persists nothing; a self-test on a scratch file turns it on.
    var writesConfig = !Headless.active
    /// Whether the last change to a Settings knob in config.json failed to land (a full
    /// disk). The knob then reads back what the file holds, which is what every other
    /// process acts on. Linux twin: `SettingsView._save`.
    @Published private(set) var configSaveFailed = false
    private func configSaved(_ landed: Bool) -> Bool {
        configSaveFailed = !landed
        return landed
    }
    /// The same for the device limits, which the Devices screen sets.
    @Published private(set) var deviceLimitSaveFailed = false
    /// Set while knobs are copied in from config.json, which is no change to write back.
    /// The observers re-enter on an assignment of their own, so `readBack` is how one
    /// puts its knob back.
    private var readingConfig = false
    private func readBack(_ copy: () -> Void) {
        readingConfig = true
        defer { readingConfig = false }
        copy()
    }

    /// The remote device pool's provider module, in config.json because the daemon reads
    /// it; empty = no remote pool.
    @Published private(set) var deviceRemoteProvider: String

    /// Store the provider trimmed (empty removes the key, which turns the remote pool
    /// off) and say whether the write landed. Kept in memory alone without `writesConfig`.
    @discardableResult
    func setDeviceRemoteProvider(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if writesConfig, !AppConfig.set(AppConfig.deviceRemoteProviderKey, value) { return false }
        if value != deviceRemoteProvider { deviceRemoteProvider = value }
        return true
    }

    /// Re-read the device limits and the provider from config.json, which is also edited
    /// by hand.
    func reloadDeviceConfig() {
        readingConfig = true
        defer { readingConfig = false }
        let free = AppConfig.deviceIdleFreeMinutes, leased = AppConfig.deviceIdleLeasedMinutes
        if free != deviceIdleFreeMinutes { deviceIdleFreeMinutes = free }
        if leased != deviceIdleLeasedMinutes { deviceIdleLeasedMinutes = leased }
        let most = AppConfig.deviceMaxRunning
        if most != deviceMaxRunning { deviceMaxRunning = most }
        let follow = AppConfig.deviceLimitsFollowLoad
        if follow != deviceLimitsFollowLoad { deviceLimitsFollowLoad = follow }
        let value = AppConfig.string(AppConfig.deviceRemoteProviderKey)
        if value != deviceRemoteProvider { deviceRemoteProvider = value }
    }

    /// The Devices screen's two remote-pool calls. In the Store, not the screen: a
    /// sign-in runs for up to ten minutes and must outlive the screen being closed.
    enum RemoteCall: Equatable {
        case idle, running
        case answered(RemoteReply, at: Date)
    }
    @Published var remoteSignIn: RemoteCall = .idle
    @Published var remoteListing: RemoteCall = .idle

    /// Latest state from the auto-fix monitor's own poll (nil until the first). Drives
    /// the top-of-panel status pill; freshness (`isLive`) decides active vs. offline.
    @Published var autofixStatus: AutofixStatus?

    /// How many reviews I currently owe (someone requested my review and the request is
    /// newer than my last review) but have no agent on them right now — the "unaddressed"
    /// reviews the reconciler keeps retrying until they land. Refreshed each review poll.
    ///
    /// Counted over what the monitor will act on, so an author outside the auto-review
    /// list is owed by GitHub's reckoning and not by this one.
    @Published var unaddressedReviews: Int = 0

    /// Authors and Slack senders banned for prompt injection (read from the daemon's
    /// banned.json). They receive no automated reviews, their Slack messages are not
    /// triaged, and they appear in the "Banned" list above the sessions.
    @Published var bannedAuthors: [BannedAuthor] = []
    /// banned.json cannot be read, as `refreshBanList` last found it: work naming an author
    /// is held (`heldByBanList`), and the Pipeline acts on nothing, as its sync does
    /// (`PipelineTick.bannedLogins`).
    @Published var banListUnreadable = false

    /// Each ban `refreshBanList` has seen, as login and `at`; nil until its first read,
    /// which notifies nothing.
    private var bansSeen: Set<String>?

    /// Lowercased logins `refreshBanList` marks seen without announcing.
    var bansUnannounced: Set<String> = []

    /// Recent actions (panel-triggered + automatic + agent-reported), newest first — the
    /// unified activity feed shown in the panel.
    @Published var auditEntries: [AuditEntry] = []

    /// Self-update progress for Settings → General → Updates. Nil until the first check.
    @Published var updateState: AppUpdateState?

    /// Master switch for auto-approvals: whether an auto-dispatched review may EVER submit
    /// a verdict (APPROVE / request changes) on my behalf. Default OFF — every auto-review
    /// leaves comments only and the final call stays with me until I opt in. The per-class
    /// withhold flags below only matter when this is on.
    @Published var autoApproveEnabled: Bool {
        didSet { persist(autoApproveEnabled, forKey: Keys.autoApproveEnabled) }
    }

    /// Soft-approvals: when an auto-review that is NOT submitting a real verdict finds a PR
    /// perfectly clean, it submits a COMMENT review whose body is a friendly "ran the sweep,
    /// all clean, thanks for contributing" — never an APPROVE action. Default ON. Independent of
    /// `autoApproveEnabled`: it's what a comments-only review does on a clean PR instead of
    /// staying silent. Moot on any PR that gets a real verdict (that takes precedence).
    @Published var softApproveEnabled: Bool {
        didSet { persist(softApproveEnabled, forKey: Keys.softApproveEnabled) }
    }

    /// The `ReviewCatalog` depth id a review request's auto-review runs at, unless
    /// `autoReviewOverrides` names its author.
    @Published var autoReviewDefaultDepth: String {
        didSet { persist(autoReviewDefaultDepth, forKey: Keys.autoReviewDefaultDepth) }
    }

    @Published var autoReviewOverrides: [AutoReviewOverride] {
        didSet { persistJSON(autoReviewOverrides, forKey: Keys.autoReviewOverrides) }
    }

    /// The depth the run answering review threads on my PRs goes at; an id `ReviewCatalog`
    /// lacks reads as `autofixThreadsDefaultDepth`. Twin of `Store.autofix_threads_depth`.
    @Published var autofixThreadsDepth: String {
        didSet {
            let known = Store.autofixThreadsDepth(autofixThreadsDepth)
            if known != autofixThreadsDepth { autofixThreadsDepth = known }
            persist(autofixThreadsDepth, forKey: Keys.autofixThreadsDepth)
        }
    }
    static let autofixThreadsDefaultDepth = "deep"

    nonisolated static func autofixThreadsDepth(_ raw: String?) -> String {
        guard let raw, ReviewCatalog.depths().contains(where: { $0.id == raw }) else {
            return autofixThreadsDefaultDepth
        }
        return raw
    }

    /// The depth an auto-review of `author`'s PR runs at, `me` being who I am in its repo.
    func autoReviewDepth(of author: String, me: String) -> String {
        AutoReviewDepth.resolve(author: author, me: me, overrides: autoReviewOverrides,
                                otherwise: autoReviewDefaultDepth)
    }

    /// Auto-review verdict policy: each flag independently withholds the "final pass +
    /// verdict" escalation for one class of review-requested PR (SKILL / installer /
    /// community). All default ON. Persisted; no poll kick needed (only affects the next
    /// dispatch). Combined into a `VerdictPolicy` via `verdictPolicy`. Only consulted when
    /// `autoApproveEnabled` is on.
    @Published var verdictWithholdSkill: Bool {
        didSet { persist(verdictWithholdSkill, forKey: Keys.verdictWithholdSkill) }
    }
    @Published var verdictWithholdInstaller: Bool {
        didSet { persist(verdictWithholdInstaller, forKey: Keys.verdictWithholdInstaller) }
    }
    @Published var verdictWithholdCommunity: Bool {
        didSet { persist(verdictWithholdCommunity, forKey: Keys.verdictWithholdCommunity) }
    }

    /// The verdict policy assembled from the three settings toggles.
    var verdictPolicy: VerdictPolicy {
        VerdictPolicy(withholdOnSkill: verdictWithholdSkill,
                      withholdOnInstaller: verdictWithholdInstaller,
                      withholdOnCommunity: verdictWithholdCommunity)
    }

    /// Whether the Claude-API-error terminal watcher is on: it nudges any agent that
    /// stalls on a transient server error to continue. Persisted; kicks a scan on enable.
    @Published var apiWatchEnabled: Bool {
        didSet {
            persist(apiWatchEnabled, forKey: Keys.apiWatchEnabled)
            if apiWatchEnabled && !oldValue && !Headless.active { Task { await runApiErrorScanOnce() } }
        }
    }
    /// The line typed into a stalled agent, sent through `ApiErrorWatcher.nudge`.
    @Published var apiWatchMessage: String {
        didSet { persist(apiWatchMessage, forKey: Keys.apiWatchMessage) }
    }

    // MARK: Comms (the Slack watcher) settings — same key strings as the Linux store

    /// Off by default: it reads the operator's messages and spends a `claude` call on
    /// each conversation addressed to them.
    @Published var commsEnabled: Bool {
        didSet {
            persist(commsEnabled, forKey: Keys.commsEnabled)
            guard commsEnabled, !oldValue, !Headless.active else { return }
            if commsNotify { Notifier.authorize() }
            Task { await runCommsPollOnce() }
        }
    }
    /// As typed; `CommsSettings.keywordList` splits on commas and newlines only, so one
    /// may be a phrase.
    @Published var commsKeywordsRaw: String {
        didSet { persist(commsKeywordsRaw, forKey: Keys.commsKeywordsRaw) }
    }
    /// Slack user ids or handles; blank admits anyone in the operator's workspace.
    @Published var commsSenderAllowlistRaw: String {
        didSet { persist(commsSenderAllowlistRaw, forKey: Keys.commsSenderAllowlistRaw) }
    }
    /// `CommsToggles`: off, that kind of ask is only a ping.
    @Published var commsActRequests: Bool {
        didSet { persist(commsActRequests, forKey: Keys.commsActRequests) }
    }
    /// The depth of the reviews and issue fixes Comms queues: an id both the review and the
    /// Fix-issues ladders hold, else "" for each prompt model's own default. Twin of
    /// `Store.comms_depth`.
    @Published var commsDepth: String {
        didSet {
            let known = Store.commsDepth(commsDepth)
            if known != commsDepth { commsDepth = known }
            persist(commsDepth, forKey: Keys.commsDepth)
        }
    }

    nonisolated static func commsDepth(_ raw: String?) -> String {
        guard let raw, ReviewCatalog.depths().contains(where: { $0.id == raw }),
              IssueCatalog.depths().contains(where: { $0.id == raw }) else { return "" }
        return raw
    }
    @Published var commsActBumps: Bool {
        didSet { persist(commsActBumps, forKey: Keys.commsActBumps) }
    }
    @Published var commsActInvestigations: Bool {
        didSet { persist(commsActInvestigations, forKey: Keys.commsActInvestigations) }
    }
    /// Whether Comms' poll also reads the operator's own Slack asks (`SlackAsks`) and
    /// queues them. Persisted; kicks a poll on enable.
    @Published var commsSlackAsks: Bool {
        didSet {
            persist(commsSlackAsks, forKey: Keys.commsSlackAsks)
            if commsSlackAsks && !oldValue && !Headless.active { Task { await runCommsPollOnce() } }
        }
    }
    @Published var commsNotify: Bool {
        didSet {
            persist(commsNotify, forKey: Keys.commsNotify)
            if commsNotify && !oldValue && commsEnabled { Notifier.authorize() }
        }
    }
    /// Whether a prompt-injection ban posts a notification, Comms on or off. Off, bans are
    /// still read and listed.
    @Published var notifyBans: Bool {
        didSet { persist(notifyBans, forKey: Keys.notifyBans) }
    }
    /// The triage model; blank means `comms.json`'s default.
    @Published var commsModel: String {
        didSet { persist(commsModel, forKey: Keys.commsModel) }
    }
    /// How often Comms reads Slack, in minutes, re-armed as `githubPollMinutes` is but from
    /// the last tick's end. Also how long pings gather before their triage, one per
    /// conversation per tick. `DIPLOMAT_COMMS_SECS` wins over it.
    @Published var commsPollMinutes: Int {
        didSet {
            let held = Store.heldMinutes(commsPollMinutes, Store.commsPollRange)
            if held != commsPollMinutes { commsPollMinutes = held }
            persist(commsPollMinutes, forKey: Keys.commsPollMinutes)
            if commsPollMinutes != oldValue { commsSleep.wake() }
        }
    }
    /// Pings after this are unread.
    @Published var commsSeenAt: Date {
        didSet { persist(commsSeenAt, forKey: Keys.commsSeenAt) }
    }

    // MARK: Comms state the screen draws

    /// `CommsLog.fold` of the events log, newest first.
    @Published var commsItems: [CommsItem] = []
    /// `refreshComms`' read of the log so far, and its off-main-actor read in flight.
    var commsLog = CommsLogCache()
    var commsLogRead: Task<Void, Never>?
    /// The monitor finds a ping took as its ask, by queue key (`commsKeptAdopted`).
    var commsAdopted: [String: QueuedAgentTask] = [:]
    /// Why the last poll failed; nil after a good one.
    @Published var commsError: String?
    @Published var commsIdentity: CommsIdentity?
    @Published var commsLastPoll: Date?
    @Published var commsTestResult: String?
    @Published var commsTesting = false

    /// Driven from `CommsMonitor.swift`, hence not private.
    var commsMonitorTask: Task<Void, Never>?
    let commsSleep = LoopSleep()
    /// When the loop's last tick ended (`commsPollWait`).
    var commsTimedPollEnded: Date?
    var commsPollInFlight = false
    var commsWakeObserver: NSObjectProtocol?

    // MARK: Pipeline settings, under the Linux store's key strings

    /// The master switch: off, nothing is read, rated, labelled or merged, and queued
    /// pipeline work waits (`AutoCounter.pipeline`).
    @Published var pipelineEnabled: Bool {
        didSet {
            if pipelineEnabled != oldValue { pipelineCut(master: true) }
            persist(pipelineEnabled, forKey: Keys.pipelineEnabled)
            writePipelineControl()
            pipelineSwitched(on: pipelineEnabled && !oldValue)
        }
    }
    /// `PipelineSettings.rate`, `.mirrorGitHub`, `.mirrorLinear`, `.mirrorGitLab`,
    /// `.mirrorScope`, `.fix`, `.fixScope`, `.fastTrack`, `.merge`, `.fracture`; moot while
    /// `pipelineEnabled` is off.
    @Published var pipelineRate: Bool {
        didSet {
            persist(pipelineRate, forKey: Keys.pipelineRate)
            writePipelineControl()
            if !pipelineRate { withdrawPipelineAsks(nil) }
            pipelineSwitched(on: pipelineRate && !oldValue)
        }
    }
    @Published var pipelineMirrorGitHub: Bool {
        didSet {
            persist(pipelineMirrorGitHub, forKey: Keys.pipelineMirrorGitHub)
            writePipelineControl()
            pipelineSwitched(on: pipelineMirrorGitHub && !oldValue)
        }
    }
    @Published var pipelineMirrorLinear: Bool {
        didSet {
            persist(pipelineMirrorLinear, forKey: Keys.pipelineMirrorLinear)
            writePipelineControl()
            pipelineSwitched(on: pipelineMirrorLinear && !oldValue)
        }
    }
    @Published var pipelineMirrorGitLab: Bool {
        didSet {
            persist(pipelineMirrorGitLab, forKey: Keys.pipelineMirrorGitLab)
            writePipelineControl()
            pipelineSwitched(on: pipelineMirrorGitLab && !oldValue)
        }
    }
    @Published var pipelineMirrorScope: PipelineMirrorScope {
        didSet {
            persist(pipelineMirrorScope.rawValue, forKey: Keys.pipelineMirrorScope)
            writePipelineControl()
            pipelineSwitched(on: pipelineMirrorScope > oldValue)
        }
    }
    @Published var pipelineFix: Bool {
        didSet {
            if oldValue && !pipelineFix { pipelineCut() }
            persist(pipelineFix, forKey: Keys.pipelineFix)
            writePipelineControl()
            if !pipelineFix { withdrawPipelineAsks(nil) }
            pipelineSwitched(on: pipelineFix && !oldValue)
        }
    }
    /// Any change syncs, holding each fix queued but Start fix's till a sync begun since
    /// withdraws the ones the new scope leaves out (`pipelineCut`).
    @Published var pipelineFixScope: PipelineFixScope {
        didSet {
            if pipelineFixScope != oldValue { pipelineCut(fixScope: true) }
            persist(pipelineFixScope.rawValue, forKey: Keys.pipelineFixScope)
            writePipelineControl()
            pipelineSwitched(on: pipelineFixScope != oldValue)
        }
    }
    @Published var pipelineFastTrack: Bool {
        didSet {
            if oldValue && !pipelineFastTrack { pipelineCut() }
            persist(pipelineFastTrack, forKey: Keys.pipelineFastTrack)
            writePipelineControl()
            if !pipelineFastTrack { withdrawPipelineAsks(nil) }
            pipelineSwitched(on: pipelineFastTrack && !oldValue)
        }
    }
    @Published var pipelineMerge: Bool {
        didSet {
            persist(pipelineMerge, forKey: Keys.pipelineMerge)
            writePipelineControl()
            pipelineSwitched(on: pipelineMerge && !oldValue)
        }
    }
    @Published var pipelineFracture: Bool {
        didSet {
            persist(pipelineFracture, forKey: Keys.pipelineFracture)
            writePipelineControl()
            pipelineSwitched(on: pipelineFracture && !oldValue)
        }
    }
    /// Each root's fast-track limit by its `LocalRepo.key`; a root missing from it
    /// is low/low (`PipelineSettings.Root.limit`).
    @Published var pipelineLimits: [String: PipelineRating] {
        didSet {
            guard pipelineLimits != oldValue else { return }
            if Store.pipelineLimitLowered(from: oldValue, to: pipelineLimits) { pipelineCut() }
            persist(Store.pipelineByRootJSON(pipelineLimits), forKey: Keys.pipelineLimits)
            writePipelineControl()
            pipelineSwitched(on: true)
        }
    }
    /// Each GitHub root's fix and review run depth by its `LocalRepo.key`. Read as each ask
    /// is made, never by a sync.
    @Published var pipelineDepths: [String: String] {
        didSet {
            guard pipelineDepths != oldValue else { return }
            persist(Store.pipelineByRootJSON(pipelineDepths), forKey: Keys.pipelineDepths)
        }
    }
    /// The `LocalRepo.key`s of the roots the pipeline is on for; nil, every root
    /// (`pipelineOn`).
    @Published var pipelineRoots: Set<String>? {
        didSet {
            guard pipelineRoots != oldValue else { return }
            func on(_ keys: Set<String>?, _ root: PRRef.LocalRepo) -> Bool { keys?.contains(root.key) ?? true }
            if roots.contains(where: { on(oldValue, $0) && !on(pipelineRoots, $0) }) { pipelineCut() }
            persist(pipelineRoots.map { Store.pipelineByRootJSON($0.sorted()) }, forKey: Keys.pipelineRoots)
            writePipelineControl()
            withdrawPipelineAsks(nil)
            if roots.contains(where: { !on(oldValue, $0) && on(pipelineRoots, $0) }) { pipelineSwitched(on: true) }
        }
    }
    /// The `LocalRepo.key`s of the roots where Diplomat may answer review threads others
    /// started (`othersThreadsOn`); none unless switched on. Twin of `others_threads_roots`.
    @Published var othersThreadsRoots: Set<String> {
        didSet {
            guard othersThreadsRoots != oldValue else { return }
            persist(Store.pipelineByRootJSON(othersThreadsRoots.sorted()), forKey: Keys.othersThreadsRoots)
        }
    }

    func othersThreadsOn(_ root: PRRef.LocalRepo) -> Bool { othersThreadsRoots.contains(root.key) }

    func setOthersThreads(_ root: PRRef.LocalRepo, on: Bool) {
        if on { othersThreadsRoots.insert(root.key) } else { othersThreadsRoots.remove(root.key) }
    }

    nonisolated static func storedOthersThreadsRoots(_ defaults: UserDefaults = .standard) -> Set<String> {
        pipelineRoots(defaults.string(forKey: Keys.othersThreadsRoots)) ?? []
    }

    /// As typed: `ENG=owner/repo, OPS=owner/other` (`Store.pipelineTeams`).
    @Published var pipelineLinearTeamsRaw: String {
        didSet { persist(pipelineLinearTeamsRaw, forKey: Keys.pipelineLinearTeams) }
    }
    /// The `PipelineSettings.Policy` each sync is handed (`pipelinePolicy`): the rating
    /// models and the triage (skip) and stop labels as typed, blank for `pipeline.json`'s;
    /// the floor's limits held to their ranges.
    @Published var pipelineIssueModel: String {
        didSet { persist(pipelineIssueModel, forKey: Keys.pipelineIssueModel) }
    }
    @Published var pipelinePRModel: String {
        didSet { persist(pipelinePRModel, forKey: Keys.pipelinePRModel) }
    }
    @Published var pipelineFloorFiles: Int {
        didSet {
            let held = pipelinePolicyHeld(pipelineFloorFiles, "maxFiles", Keys.pipelineFloorFiles)
            if held != pipelineFloorFiles { pipelineFloorFiles = held }
        }
    }
    @Published var pipelineFloorSourceFiles: Int {
        didSet {
            let held = pipelinePolicyHeld(pipelineFloorSourceFiles, "maxSourceFiles", Keys.pipelineFloorSourceFiles)
            if held != pipelineFloorSourceFiles { pipelineFloorSourceFiles = held }
        }
    }
    @Published var pipelineFloorSourceLines: Int {
        didSet {
            let held = pipelinePolicyHeld(pipelineFloorSourceLines, "maxSourceLines", Keys.pipelineFloorSourceLines)
            if held != pipelineFloorSourceLines { pipelineFloorSourceLines = held }
        }
    }
    @Published var pipelineFloorTestLines: Int {
        didSet {
            let held = pipelinePolicyHeld(pipelineFloorTestLines, "maxTestLines", Keys.pipelineFloorTestLines)
            if held != pipelineFloorTestLines { pipelineFloorTestLines = held }
        }
    }
    @Published var pipelineSkipLabels: String {
        didSet { persist(pipelineSkipLabels, forKey: Keys.pipelineSkipLabels) }
    }
    @Published var pipelineStopLabels: String {
        didSet { persist(pipelineStopLabels, forKey: Keys.pipelineStopLabels) }
    }

    private func pipelinePolicyHeld(_ value: Int, _ name: String, _ key: String) -> Int {
        let held = Store.pipelinePolicyClamped(value, name)
        persist(held, forKey: key)
        return held
    }

    /// The Pipeline screen's Only mine (`PipelineView.mineOnly`).
    @Published var pipelineMineOnly: Bool {
        didSet { persist(pipelineMineOnly, forKey: Keys.pipelineMineOnly) }
    }
    /// How often the pipeline syncs, in minutes, re-armed as `githubPollMinutes` is but from
    /// the last timed sync's end. `DIPLOMAT_PIPELINE_SECS` wins over it.
    @Published var pipelineSyncMinutes: Int {
        didSet {
            let held = Store.heldMinutes(pipelineSyncMinutes, Store.pipelineSyncRange)
            if held != pipelineSyncMinutes { pipelineSyncMinutes = held }
            persist(pipelineSyncMinutes, forKey: Keys.pipelineSyncMinutes)
            if pipelineSyncMinutes != oldValue { pipelineSleep.wake() }
        }
    }

    // MARK: Pipeline state the screen draws

    /// The last sync's result, or `PipelineLog.last` until the first one here lands.
    @Published var pipelineResult: PipelineTickResult?
    @Published var pipelineSyncing = false
    /// Why syncs are held, nil while they run (`runPipelineSyncOnce`).
    @Published var pipelineError: String?
    /// What the screen asked for (Rate now, Fracture, a takeover or its revoke) that no sync has taken yet.
    @Published var pipelineForce = PipelineSettings.Force()
    /// `LinearLogin.saved`, read at launch, after each sign-in and sign-out, and after each sync.
    @Published var linearLogin: LinearLogin.Saved?
    @Published var linearSigningIn = false
    @Published var linearSigningOut = false
    /// The API key typed into the Linear login row, nil while its field is hidden; showing or
    /// hiding the field clears the last note.
    @Published var linearKey: String? {
        didSet { if (oldValue == nil) != (linearKey == nil) { linearLoginNote = nil } }
    }
    @Published var linearSavingKey = false
    /// The running sign-in's consent page, for Copy link, and whether a browser opened it.
    @Published var linearSignInPage: (url: URL, opened: Bool)?
    /// Why the last sign-in or sign-out failed, or why Linear did not revoke the login.
    @Published var linearLoginNote: String?
    /// The running sign-in, until it ends or Cancel cancels it.
    @Published var linearSignIn: Task<Result<LinearLogin.Saved, Error>, Never>?
    /// Driven from `PipelineMonitor.swift`, hence not private.
    var pipelineMonitorTask: Task<Void, Never>?
    let pipelineSleep = LoopSleep()
    var pipelineWakeObserver: NSObjectProtocol?
    /// When the loop's or a wake's sync last ended, and whether one runs (`pipelineSyncWait`).
    var pipelineTimedSyncEnded: Date?
    var pipelineTimedSyncing = false
    var pipelineSyncAgain = false
    /// A sync begun before a bump (`pipelineCut`) may have been switched off or rescoped
    /// midway, emitting other than it owes, so its result withdraws and prunes nothing.
    var pipelineEpoch = 0
    /// A sync begun since launch, the master switch went on or Whose issues changed was
    /// applied: until then each pipeline ask queued is stale (`pipelineStale`).
    var pipelineJudged = false
    /// The keys of the pipeline asks queued before that sync, each until a sync begun since
    /// judged its item (`pipelineJudgedAsks`): till then it may be stale, so it does not
    /// start (`isHeld`). Whose issues changing adds only the fixes queued but Start fix's.
    @Published var pipelineStale: Set<String> = []
    /// The rating jobs the queue dispatched that have not returned, each holding a bay of
    /// the task cap (`startPipelineRate`, in `PipelineMonitor.swift`). In memory only: a
    /// job a quit cuts off leaves no answer, so the next sync asks for it again.
    @Published var pipelineRateRuns: [PipelineRateRun] = []
    /// The bays of the task cap held outside `capLoad`: the ratings running, and the runs
    /// this machine executes for the network (`NetworkAdmit.running`).
    var ratingsAndPoolRuns: Int { pipelineRateRuns.count + NetworkAdmit.running(networkState) }

    /// Every dispatched agent run the panel draws, in reading order: the sessions this
    /// machine spawned, and any live agent nobody dispatched at all.
    ///
    /// A projection of the last tick (`agentTick`), never a book of its own: the book is
    /// `~/.diplomat/agents/runs.json`, which is where the list survives a restart.
    @Published private(set) var agentRows: [AgentRow] = []

    /// One row of the Agent-tasks list: the record, what this tick resolved it to, and
    /// the handle its spawn kept — nil for a run this applet did not spawn.
    struct AgentRow: Identifiable, Equatable {
        var record: AgentState.RunRecord
        var state: AgentState.RunState
        /// The one fact that decided the state. Drawn beside `unknown`, which is the
        /// state where "which probe went quiet" is the difference between two entirely
        /// different things to go and fix.
        var reason: String
        var window: AgentWindows.Handle?

        var id: String { record.runID }
        var status: AgentTaskStatus { AgentTaskStatus.of(state) }

        /// Whether a click can reach a terminal: the handle this applet's own spawn kept,
        /// or the agent's own process to walk out from (`TerminalFocus`). A run with
        /// neither is the one row that draws and cannot be clicked.
        ///
        /// One place, because the two callers disagree visibly: the row stops being a
        /// button, or it stays one and does nothing when pressed.
        var isFocusable: Bool { window != nil || !record.tty.isEmpty }
    }

    /// The folded telemetry ledger the Telemetry screen draws. Republished when a
    /// sample lands or an agent finishes, so an open screen follows the ledger
    /// without a timer of its own.
    @Published var telemetryLedger = Telemetry.Ledger()

    /// Automatic work nothing has started yet — held by the task cap, or by its own
    /// monitor being switched off — in the order it will run. The other half of the
    /// panel's Agent-tasks list.
    ///
    /// Deliberately NOT persisted. A deferral writes no attempt record precisely so
    /// that every poll re-offers everything GitHub still owes, which means the queue
    /// is rebuilt from live evidence every 3 minutes; a stored copy would only ever
    /// be a staler answer to a question already being re-asked, and would hand
    /// "execute now" a prompt assembled against a PR that has since moved on. What
    /// IS persisted is `queuedTaskOrder` — the operator's arrangement — and
    /// `requestedWork`, the work asked for, both being things a poll cannot
    /// reconstruct.
    @Published var queuedTasks: [QueuedAgentTask] = []

    /// The reviews, issue fixes, investigations and ratings asked for, and the
    /// `!Diplomat` and Slack asks, that nothing has started yet, in the order they were
    /// asked for.
    ///
    /// Persisted, alone among the things the queue is built from, because it is the
    /// only one GitHub cannot answer for: a poll can always re-derive that a PR
    /// conflicts or that a thread is waiting on me, but nothing about a PR records
    /// that somebody swept it into a review, nor about an issue that somebody swept
    /// it into a fix. Losing this list on a restart would silently drop the rest of a
    /// fifty-item sweep, which is exactly the run long enough to be interrupted.
    var requestedWork: [RequestedWork] {
        didSet {
            persistJSON(requestedWork, forKey: Keys.requestedWork)
            let stale = pipelineStale.intersection(requestedWork.map(\.key))
            if stale != pipelineStale { pipelineStale = stale }
        }
    }

    /// Queued work whose dispatch is under way: it has left the queue and its spawn
    /// has not answered yet.
    ///
    /// That span is seconds long - a `ps` scan, an AppleScript terminal - and for
    /// all of it the task is neither queued nor yet a session. It
    /// is held here so that it is a ROW throughout, saying what the click just did to
    /// it, rather than a gap where the operator's task used to be.
    ///
    /// In memory only, like the queue it comes from: a start that outlived the applet
    /// would be a spawn nothing is waiting on, and the work is re-offered by the next
    /// poll either way.
    @Published private(set) var startingTasks: [QueuedAgentTask] = []

    /// Starting keys the last commit no longer offered (`requeue`).
    private var unofferedStarting: Set<String> = []

    /// This poll's deferrals, published as `queuedTasks` only once the whole cycle
    /// has succeeded: a failed fetch means "we no longer know what is owed", which
    /// is not the same as "nothing is owed", and must not empty the list.
    private var stagedQueue: [QueuedAgentTask] = []

    /// The operator's drag order, by queue key. Pruned to what is still offered or
    /// starting on every commit, so it can't grow past the work it describes. Held in
    /// memory and mirrored to disk, like every other persisted setting — a read-through
    /// property would lose the arrangement for a whole session in the modes where writes
    /// are suppressed.
    private var queuedTaskOrder: [String] {
        didSet { persist(queuedTaskOrder, forKey: Keys.queuedTaskOrder) }
    }

    private enum Keys {
        static let usernameOverride = "usernameOverride"
        static let hiddenTools = "hiddenTools"
        static let localRepoPaths = "localRepoPaths"
        static let colorOverrides = "colorOverrides"
        static let terminalChoice = "terminalChoice"
        static let prAutofixEnabled = "prAutofixEnabled"
        static let prAutofixConflicts = "prAutofixConflicts"
        static let prAutofixCI = "prAutofixCI"
        static let prAutofixThreads = "prAutofixThreads"
        static let conflictAttempts = "conflictAttempts"
        static let autofixFingerprints = "autofixFingerprints"
        static let autofixConflicts = "autofixConflictsHandled"
        static let autofixCI = "autofixCIHandled"
        static let autofixReviews = "autofixReviewsHandled"
        static let reviewRequestsEnabled = "reviewRequestsEnabled"
        static let reviewAllowlistRaw = "reviewAllowlistRaw"
        static let diplomatCommentsEnabled = "diplomatCommentsEnabled"
        static let diplomatCommentsLookbackDays = "diplomatCommentsLookbackDays"
        static let githubPollMinutes = "githubPollMinutes"
        static let diplomatCommentReads = "diplomatCommentReads"
        static let reviewReqAttempts = "reviewReqAttempts"
        static let myReviewAttempts = "myReviewAttempts"
        static let reviewRequestsHandled = "reviewRequestsHandled"
        static let autoApproveEnabled = "autoApproveEnabled"
        static let softApproveEnabled = "softApproveEnabled"
        static let autoReviewDefaultDepth = "autoReviewDefaultDepth"
        static let autoReviewOverrides = "autoReviewOverrides"
        static let autofixThreadsDepth = "autofixThreadsDepth"
        static let verdictWithholdSkill = "verdictWithholdSkill"
        static let verdictWithholdInstaller = "verdictWithholdInstaller"
        static let verdictWithholdCommunity = "verdictWithholdCommunity"
        static let apiWatchEnabled = "apiWatchEnabled"
        static let apiWatchMessage = "apiWatchMessage"
        static let apiWatchContinues = "apiWatchContinues"
        static let myConflictAttempts = "myConflictAttempts"
        static let myCIAttempts = "myCIAttempts"
        static let allocatorSetupDone = "allocatorSetupDone"
        static let autoUpdateAt = "autoUpdateAt"
        static let queuedTaskOrder = "queuedTaskOrder"
        static let selectedRepo = "selectedRepo"
        static let queueAutoRun = "queueAutoRun"
        static let commsEnabled = "commsEnabled"
        static let commsKeywordsRaw = "commsKeywordsRaw"
        static let commsSenderAllowlistRaw = "commsSenderAllowlistRaw"
        static let commsActRequests = "commsActRequests"
        static let commsDepth = "commsDepth"
        static let commsActBumps = "commsActBumps"
        static let commsActInvestigations = "commsActInvestigations"
        static let commsSlackAsks = "commsSlackAsks"
        static let commsNotify = "commsNotify"
        static let notifyBans = "notifyBans"
        static let commsModel = "commsModel"
        static let commsPollMinutes = "commsPollMinutes"
        static let commsSeenAt = "commsSeenAt"
        static let pipelineEnabled = "pipelineEnabled"
        static let pipelineRate = "pipelineRate"
        static let pipelineMirrorGitHub = "pipelineMirrorGitHub"
        static let pipelineMirrorLinear = "pipelineMirrorLinear"
        static let pipelineMirrorGitLab = "pipelineMirrorGitLab"
        static let pipelineMirrorScope = "pipelineMirrorScope"
        static let pipelineFix = "pipelineFix"
        static let pipelineFixScope = "pipelineFixScope"
        static let pipelineFastTrack = "pipelineFastTrack"
        static let pipelineMerge = "pipelineMerge"
        static let pipelineFracture = "pipelineFracture"
        static let pipelineLimits = "pipelineLimits"
        static let pipelineDepths = "pipelineDepths"
        static let pipelineRoots = "pipelineRoots"
        static let othersThreadsRoots = "othersThreadsRoots"
        static let pipelineLinearTeams = "pipelineLinearTeams"
        static let pipelineIssueModel = "pipelineIssueModel"
        static let pipelinePRModel = "pipelinePRModel"
        static let pipelineFloorFiles = "pipelineFloorFiles"
        static let pipelineFloorSourceFiles = "pipelineFloorSourceFiles"
        static let pipelineFloorSourceLines = "pipelineFloorSourceLines"
        static let pipelineFloorTestLines = "pipelineFloorTestLines"
        static let pipelineSkipLabels = "pipelineSkipLabels"
        static let pipelineStopLabels = "pipelineStopLabels"
        static let pipelineMineOnly = "pipelineMineOnly"
        static let pipelineSyncMinutes = "pipelineSyncMinutes"
        static let pipelineAttempts = "pipelineAttempts"
        /// The name this list has always been stored under. Kept when it widened
        /// from reviews alone to every sweep, so the asks a Review-PRs sweep left
        /// standing outlive the upgrade that widened it (`RequestedWork` decodes a
        /// row with no verb as the review it was written as).
        static let requestedWork = "requestedReviews"
    }

    /// The persisted terminal choice, readable before a Store exists (the AppDelegate's
    /// first-launch automation prompt) — single-sourced so a key rename can't desync it.
    nonisolated static var storedTerminalChoice: String? {
        UserDefaults.standard.string(forKey: Keys.terminalChoice)
    }

    /// The handle to treat as "me": the user's override if set, else the gh login.
    var effectiveMe: String {
        let o = usernameOverride.trimmingCharacters(in: .whitespaces)
        return o.isEmpty ? me : o
    }

    static let githubLoginUnknown = "GitHub login unknown — is `gh` installed and authenticated?"

    private let gitlabMe = GitLabLogins()

    /// Who "me" is in `root`. Throws while unknown, failing the root's read for the cycle
    /// like any other failed read.
    func me(for root: PRRef.LocalRepo) async throws -> String {
        guard root.isGitLab else {
            guard !effectiveMe.isEmpty else {
                throw GHError.unanswered(Store.githubLoginUnknown)
            }
            return effectiveMe
        }
        return try await gitlabMe.login(host: root.host)
    }

    /// `me(for:)` as last read, without asking: "" for a GitLab host not read yet.
    func knownMe(for root: PRRef.LocalRepo?) -> String {
        guard let root, root.isGitLab else { return effectiveMe }
        return gitlabMe.known(host: root.host)
    }

    /// `cfg` as a wizard runs it. "me" follows `targetLocal`, not the selected root: a
    /// pasted link can name another root or checkout.
    func wizardRun<C: WizardRunConfig>(_ cfg: C) -> C {
        var cfg = cfg
        cfg.home = selectedRoot
        cfg.localRepos = wizardRepos
        cfg.me = knownMe(for: cfg.targetLocal)
        return cfg
    }

    /// Seed a GitLab host's user, for headless self-tests only.
    func pinGitLabMe(_ login: String, host: String) {
        guard Headless.active else { return }
        gitlabMe.pin(login, host: host)
    }

    /// A tool's tint: the user's override if set & valid, else its catalog default.
    func tint(for kind: ToolKind) -> Color {
        if let hex = colorOverrides[kind.rawValue], let c = Color(hex: hex) { return c }
        return kind.tint
    }
    func setTint(_ color: Color, for kind: ToolKind) {
        colorOverrides[kind.rawValue] = color.hexRGB
    }
    var terminal: SpawnTerminal { SpawnTerminal(rawValue: terminalChoice) ?? .ghostty }
    var visibleTools: [ToolKind] {
        ToolKind.allCases.filter { !hiddenTools.contains($0.rawValue) }
    }
    func setTool(_ kind: ToolKind, visible: Bool) {
        if visible {
            hiddenTools.remove(kind.rawValue)
        } else {
            hiddenTools.insert(kind.rawValue)
            if selected == kind, let first = visibleTools.first { selected = first }
        }
    }

    /// How often the data auto-refreshes. Defaults to 5 minutes; override with
    /// `DIPLOMAT_REFRESH_SECS` (clamped to ≥5s) for tuning/testing.
    static var autoRefreshInterval: TimeInterval {
        let secs = ProcessInfo.processInfo.environment["DIPLOMAT_REFRESH_SECS"].flatMap(Double.init)
        return max(5, secs ?? 5 * 60)
    }
    private var autoRefreshTask: Task<Void, Never>?

    /// One-time carry-over of the pre-rename defaults domain. The Diplomat rename
    /// changed the bundle id (com.ignacy.argent-utils → com.ignacy.diplomat), which
    /// points UserDefaults at a FRESH domain — without this, the first post-rename
    /// launch silently resets every preference. Most dangerously the monitor
    /// toggles, which default ON: an operator who explicitly disabled them (e.g.
    /// after the 2026-07-20 duplicate-dispatch incident) would have them re-enable
    /// themselves. Copies only keys the new domain doesn't already have, so a
    /// setting changed post-rename is never clobbered, and runs once (marker key).
    static func migrateLegacyDefaultsIfNeeded() {
        let marker = "legacyDefaultsMigrated"
        let std = UserDefaults.standard
        guard !std.bool(forKey: marker) else { return }
        if let legacy = std.persistentDomain(forName: "com.ignacy.argent-utils") {
            for (key, value) in legacy where std.object(forKey: key) == nil {
                std.set(value, forKey: key)
            }
        }
        std.set(true, forKey: marker)
    }

    /// One-time move of the spawn terminal to Ghostty, for an install that predates it.
    ///
    /// The stored choice is what an operator picked out of a two-way picker, so on every
    /// existing install it reads "iterm" — whether that was a decision or a default they
    /// never touched. Without this, a picker that grew a third option would leave every
    /// running install on the terminal the third option was added to replace.
    ///
    /// Only a choice of iTerm is moved, and only onto a box that can drive Ghostty.
    /// Terminal.app was picked over an installed iTerm, which is a decision against a
    /// default rather than the absence of one, and is left alone. Runs once either way: a
    /// box with no Ghostty right now keeps its terminal and is not asked again, because a
    /// second ask cannot be told from overriding the operator's own switch back.
    static func migrateTerminalChoiceIfNeeded() {
        let marker = "ghosttyTerminalDefaultMigrated"
        let std = UserDefaults.standard
        guard !std.bool(forKey: marker) else { return }
        std.set(true, forKey: marker)
        guard let moved = terminalChoiceMigration(stored: std.string(forKey: Keys.terminalChoice),
                                                  ghosttyUsable: SpawnTerminal.ghostty.isUsable)
        else { return }
        std.set(moved, forKey: Keys.terminalChoice)
    }

    /// What the migration above decides, without the defaults it decides it about — so
    /// which choices it moves is checkable without writing to the operator's own.
    /// nil leaves the stored choice alone.
    nonisolated static func terminalChoiceMigration(stored: String?, ghosttyUsable: Bool) -> String? {
        guard ghosttyUsable, stored == nil || stored == SpawnTerminal.iterm.rawValue
        else { return nil }
        return SpawnTerminal.ghostty.rawValue
    }

    init() {
        // Each writes the operator's state, which a one-shot mode never does (`persist`).
        if !Headless.active {
            Store.migrateLegacyDefaultsIfNeeded()
            Store.migrateTerminalChoiceIfNeeded()
            // The `!Diplomat` marks' old key: they may stand past a command never taken.
            UserDefaults.standard.removeObject(forKey: "diplomatCommentMarks")
            // Left by older builds; nothing reads them.
            UserDefaults.standard.removeObject(forKey: "communityIssuesEnabled")
            UserDefaults.standard.removeObject(forKey: "communityIssuesSince")
        }
        let defaults = UserDefaults.standard
        usernameOverride = defaults.string(forKey: Keys.usernameOverride) ?? ""
        // SKILL.md + Installer/CLI tools ship hidden (absent key ⇒ default); any
        // Settings toggle persists the explicit set from then on.
        hiddenTools = Set(defaults.stringArray(forKey: Keys.hiddenTools)
            ?? [ToolKind.skillPRs.rawValue, ToolKind.installerPRs.rawValue])
        colorOverrides = (defaults.dictionary(forKey: Keys.colorOverrides) as? [String: String]) ?? [:]
        // The whole preference ladder, so a fresh install lands on the terminal a spawn
        // would have resolved to anyway.
        terminalChoice = defaults.string(forKey: Keys.terminalChoice)
            ?? AgentSpawner.resolved(.ghostty).rawValue
        repoRootPaths = AppConfig.editableRepoRoots
        let launchRoots = RepoPaths.roots
        let primary = launchRoots[0].key
        roots = launchRoots
        selectedRepo = defaults.string(forKey: Keys.selectedRepo) ?? ""
        localRepoPaths = defaults.stringArray(forKey: Keys.localRepoPaths) ?? []
        agentRunner = AppConfig.agentRunner
        agentModel = AppConfig.agentModel
        agentTokenKeychainItem = AppConfig.agentTokenKeychainItem
        claudeModel = AppConfig.claudeModel
        agentHeadless = AppConfig.agentHeadless
        claudeAccounts = AppConfig.editableClaudeAccounts
        claudeAccountStrategy = AppConfig.claudeAccountStrategy
        autoTaskLimit = AppConfig.autoTaskLimit
        autoBudgetGate = AppConfig.autoBudgetGate
        let switchLastRead = AppConfig.networkEnabledLastRead
        networkEnabled = switchLastRead
        networkSettingsUnknown = switchLastRead ? AppConfig.settingsUnknown : ""
        networkRequiredMinimumH = AppConfig.networkHours(NetworkSettings.requiredMinimumHKey)
        networkMaximumAcceptedH = AppConfig.networkHours(NetworkSettings.maximumAcceptedHKey)
        networkDevices = AppConfig.networkDevices
        runDeadlineEnabled = AppConfig.runDeadline != nil
        runDeadlineHours = AppConfig.runDeadlineHours
        agentQuietMinutes = AppConfig.agentQuietMinutes
        minFreeMemoryPct = AppConfig.minFreeMemoryPct
        memoryStopPct = AppConfig.memoryStopPct
        minFreeDiskGiB = AppConfig.minFreeDiskGiB
        autoBudgetConfidence = AppConfig.autoBudgetConfidence
        autoBudgetFloorPct = AppConfig.autoBudgetFloorPct
        autoBudgetReserveUsd = AppConfig.autoBudgetReserveUsd
        deviceIdleFreeMinutes = AppConfig.deviceIdleFreeMinutes
        deviceIdleLeasedMinutes = AppConfig.deviceIdleLeasedMinutes
        deviceMaxRunning = AppConfig.deviceMaxRunning
        deviceLimitsFollowLoad = AppConfig.deviceLimitsFollowLoad
        remoteMachineArmBias = AppConfig.remoteMachineArmBias
        deviceRemoteProvider = AppConfig.string(AppConfig.deviceRemoteProviderKey)
        // Default ON (absent key ⇒ true): the pill only lights up on a live heartbeat,
        // so defaulting on can't falsely claim "active" when no monitor is running.
        prAutofixEnabled = defaults.object(forKey: Keys.prAutofixEnabled) as? Bool ?? true
        prAutofixConflicts = defaults.object(forKey: Keys.prAutofixConflicts) as? Bool ?? true
        prAutofixCI = defaults.object(forKey: Keys.prAutofixCI) as? Bool ?? true
        prAutofixThreads = defaults.object(forKey: Keys.prAutofixThreads) as? Bool ?? true
        conflictAttempts = ConflictReconcile.attempts(defaults.object(forKey: Keys.conflictAttempts) as? Int)
        reviewRequestsEnabled = defaults.object(forKey: Keys.reviewRequestsEnabled) as? Bool ?? true
        reviewAllowlistRaw = defaults.string(forKey: Keys.reviewAllowlistRaw) ?? ""
        diplomatCommentsEnabled = defaults.object(forKey: Keys.diplomatCommentsEnabled) as? Bool ?? true
        diplomatCommentsLookbackDays = Store.storedLookbackDays(defaults)
        githubPollMinutes = Store.storedMinutes(defaults.object(forKey: Keys.githubPollMinutes),
                                                Store.githubPollRange, fallback: Store.githubPollDefault)
        diplomatCommentMarks = defaults.data(forKey: Keys.diplomatCommentReads)
            .flatMap { try? JSONDecoder().decode([String: CommandMark].self, from: $0) } ?? [:]
        queueAutoRun = defaults.object(forKey: Keys.queueAutoRun) as? Bool ?? true
        // Auto-approvals OFF by default — an auto-review never submits a verdict on my
        // behalf until I explicitly opt in.
        autoApproveEnabled = defaults.object(forKey: Keys.autoApproveEnabled) as? Bool ?? false
        // Soft-approvals ON by default (absent key ⇒ true): a clean comments-only review
        // still submits a thank-you COMMENT review — never an APPROVE on my behalf.
        softApproveEnabled = defaults.object(forKey: Keys.softApproveEnabled) as? Bool ?? true
        autoReviewDefaultDepth = defaults.string(forKey: Keys.autoReviewDefaultDepth)
            ?? AutoReviewDepth.defaultDepth
        autoReviewOverrides = defaults.data(forKey: Keys.autoReviewOverrides)
            .flatMap { try? JSONDecoder().decode([AutoReviewOverride].self, from: $0) }
            ?? AutoReviewDepth.seed
        autofixThreadsDepth = Store.autofixThreadsDepth(defaults.string(forKey: Keys.autofixThreadsDepth))
        verdictWithholdSkill = defaults.object(forKey: Keys.verdictWithholdSkill) as? Bool ?? true
        verdictWithholdInstaller = defaults.object(forKey: Keys.verdictWithholdInstaller) as? Bool ?? true
        verdictWithholdCommunity = defaults.object(forKey: Keys.verdictWithholdCommunity) as? Bool ?? true
        apiWatchEnabled = defaults.object(forKey: Keys.apiWatchEnabled) as? Bool ?? true
        apiWatchMessage = defaults.string(forKey: Keys.apiWatchMessage) ?? ""
        commsEnabled = defaults.object(forKey: Keys.commsEnabled) as? Bool ?? false
        commsKeywordsRaw = defaults.string(forKey: Keys.commsKeywordsRaw) ?? ""
        commsSenderAllowlistRaw = defaults.string(forKey: Keys.commsSenderAllowlistRaw) ?? ""
        commsActRequests = defaults.object(forKey: Keys.commsActRequests) as? Bool ?? true
        commsDepth = Store.commsDepth(defaults.string(forKey: Keys.commsDepth))
        commsActBumps = defaults.object(forKey: Keys.commsActBumps) as? Bool ?? true
        commsActInvestigations = defaults.object(forKey: Keys.commsActInvestigations) as? Bool ?? true
        commsSlackAsks = defaults.object(forKey: Keys.commsSlackAsks) as? Bool ?? true
        commsNotify = defaults.object(forKey: Keys.commsNotify) as? Bool ?? true
        notifyBans = defaults.object(forKey: Keys.notifyBans) as? Bool ?? true
        commsModel = defaults.string(forKey: Keys.commsModel) ?? ""
        commsPollMinutes = Store.storedMinutes(defaults.object(forKey: Keys.commsPollMinutes),
                                               Store.commsPollRange, fallback: Store.commsPollDefault)
        // Absent, everything already logged reads as seen: an upgrade must not open on a
        // badge for history the operator never saw being kept.
        commsSeenAt = defaults.object(forKey: Keys.commsSeenAt) as? Date ?? Date()
        pipelineEnabled = defaults.bool(forKey: Keys.pipelineEnabled)
        pipelineRate = defaults.bool(forKey: Keys.pipelineRate)
        pipelineMirrorGitHub = defaults.bool(forKey: Keys.pipelineMirrorGitHub)
        pipelineMirrorLinear = defaults.bool(forKey: Keys.pipelineMirrorLinear)
        pipelineMirrorGitLab = defaults.bool(forKey: Keys.pipelineMirrorGitLab)
        pipelineMirrorScope = defaults.string(forKey: Keys.pipelineMirrorScope)
            .flatMap(PipelineMirrorScope.init(rawValue:)) ?? .prs
        pipelineFix = defaults.bool(forKey: Keys.pipelineFix)
        pipelineFixScope = defaults.string(forKey: Keys.pipelineFixScope)
            .flatMap(PipelineFixScope.init(rawValue:)) ?? .all
        pipelineFastTrack = defaults.bool(forKey: Keys.pipelineFastTrack)
        pipelineMerge = defaults.bool(forKey: Keys.pipelineMerge)
        pipelineFracture = defaults.bool(forKey: Keys.pipelineFracture)
        pipelineLimits = Store.pipelineLimits(defaults.string(forKey: Keys.pipelineLimits))
        pipelineDepths = Store.pipelineDepths(defaults.string(forKey: Keys.pipelineDepths))
        pipelineRoots = Store.pipelineRoots(defaults.string(forKey: Keys.pipelineRoots))
        othersThreadsRoots = Store.storedOthersThreadsRoots(defaults)
        pipelineLinearTeamsRaw = defaults.string(forKey: Keys.pipelineLinearTeams) ?? ""
        pipelineIssueModel = defaults.string(forKey: Keys.pipelineIssueModel) ?? ""
        pipelinePRModel = defaults.string(forKey: Keys.pipelinePRModel) ?? ""
        pipelineFloorFiles = Store.pipelinePolicyLimit(defaults.object(forKey: Keys.pipelineFloorFiles), "maxFiles")
        pipelineFloorSourceFiles = Store.pipelinePolicyLimit(defaults.object(forKey: Keys.pipelineFloorSourceFiles),
                                                             "maxSourceFiles")
        pipelineFloorSourceLines = Store.pipelinePolicyLimit(defaults.object(forKey: Keys.pipelineFloorSourceLines),
                                                             "maxSourceLines")
        pipelineFloorTestLines = Store.pipelinePolicyLimit(defaults.object(forKey: Keys.pipelineFloorTestLines),
                                                           "maxTestLines")
        pipelineSkipLabels = defaults.string(forKey: Keys.pipelineSkipLabels) ?? ""
        pipelineStopLabels = defaults.string(forKey: Keys.pipelineStopLabels) ?? ""
        pipelineMineOnly = defaults.object(forKey: Keys.pipelineMineOnly) as? Bool ?? true
        pipelineSyncMinutes = Store.storedMinutes(defaults.object(forKey: Keys.pipelineSyncMinutes),
                                                  Store.pipelineSyncRange, fallback: Store.pipelineSyncDefault)
        queuedTaskOrder = (defaults.stringArray(forKey: Keys.queuedTaskOrder) ?? [])
            .map { PRRef.migrateQueueKey($0, primary: primary) }
        let configured = CoreAssets.repoCoordinates()
        let launched = Headless.active ? Store.headlessLaunchJSON?[Keys.requestedWork] : nil
        requestedWork = Store.decodeRequestedWork(launched ?? defaults.data(forKey: Keys.requestedWork),
                                                  configured: "\(configured.owner)/\(configured.repo)")
        pipelineStale = Set(requestedWork.filter(\.config.isPipeline).map(\.key))
        listedKey = selectedRoot.key
        startup.setUpdateAt(defaults.string(forKey: Keys.autoUpdateAt))
        refreshLocalRepos()
        if hiddenTools.contains(selected.rawValue),
           let first = ToolKind.allCases.first(where: { !hiddenTools.contains($0.rawValue) }) {
            selected = first
        }

        // One-shot self-test modes (render, dumps, track-test) must not start polls
        // or shell `node` for the allocator status — see `Headless` for the single
        // env-var list shared with the AppDelegate.
        if !Headless.active {
            startAutoRefresh()
            startProcessPoll()
            startAutofixMonitor()
            startApiErrorWatcher()
            // Written once, so the next launch does not move "seen" up to its own start.
            if defaults.object(forKey: Keys.commsSeenAt) == nil {
                persist(commsSeenAt, forKey: Keys.commsSeenAt)
            }
            // Live only: a self-test ticking against the operator's log would write
            // `finished` lines into it (`noteCommsRuns`).
            refreshComms()
            startCommsMonitor()
            restorePipelineRevokes()
            startPipelineMonitor()
            refreshLinearLogin()
            refreshBanList()
            refreshAudit()
            publishSpawnTerminal()
            Task { await refreshRoots() }
            Task { await fetchMe() }
            Task { await refreshDeviceState() }
            // Installs the device allocator on first run and refreshes a stale one
            // afterwards; publishes the status either way, so it stands in for the
            // plain `refreshAllocatorInstall()` this used to do here.
            Task { await ensureAllocatorInstalled() }
            Task { await retireLegacyMeshNode() }
            Task { await refreshStartup() }
        }
    }

    // MARK: startup agents

    /// What is installed, read by `refreshStartup` and changed through the properties below.
    @Published private(set) var startup = Daemon.Startup()
    /// A line per script that failed the last change; "" when none did.
    @Published private(set) var startupError = ""
    /// Where they are installed. nil in a headless run, which reads and installs none; a
    /// self-test points it at a scratch home.
    var startupSite: Daemon.Site? = Headless.active ? nil : .live
    /// The state last asked for, until a change applies it.
    private var startupWanted: Daemon.Startup?
    private(set) var startupApplying: Task<Void, Never>?

    /// Starts the app at login (`install/install-login-entry.sh`).
    var openAtLogin: Bool {
        get { startup.openAtLogin }
        set { changeStartup { $0.openAtLogin = newValue } }
    }

    /// Brings a dead app back within five minutes (`install/install-watchdog.sh`).
    var reopenAfterCrash: Bool {
        get { startup.reopenAfterCrash }
        set { changeStartup { $0.reopenAfterCrash = newValue } }
    }

    /// Updates daily at `autoUpdateHour`:`autoUpdateMinute` (`install/install-autoupdate.sh`).
    var autoUpdate: Bool {
        get { startup.autoUpdate }
        set { changeStartup { $0.autoUpdate = newValue } }
    }

    /// Kept while `autoUpdate` is off, for when it is turned on.
    var autoUpdateHour: Int {
        get { startup.updateHour }
        set { changeStartup { $0.updateHour = min(max(newValue, 0), 23) } }
    }

    var autoUpdateMinute: Int {
        get { startup.updateMinute }
        set { changeStartup { $0.updateMinute = min(max(newValue, 0), 59) } }
    }

    func refreshStartup() async {
        guard startupApplying == nil, let site = startupSite else { return }
        let time = startup
        let installed = await Task.detached(priority: .utility) { Daemon.startup(at: site, time: time) }.value
        if startupApplying == nil { settleStartup(installed) }
    }

    /// Shows `change` at once and installs it off the main thread, pass after pass until
    /// what is installed matches the latest state asked for.
    private func changeStartup(_ change: (inout Daemon.Startup) -> Void) {
        var want = startup
        change(&want)
        guard want != startup else { return }
        settleStartup(want)
        guard startupSite != nil else { return }
        startupWanted = want
        guard startupApplying == nil else { return }
        startupApplying = Task {
            while let want = startupWanted, let site = startupSite {
                startupWanted = nil
                let (installed, error) = await Task.detached(priority: .userInitiated) {
                    Daemon.applyStartup(want, at: site)
                }.value
                if startupWanted == nil {
                    settleStartup(installed)
                    if error != startupError { startupError = error }
                }
            }
            startupApplying = nil
        }
    }

    /// `startup` set to `next`, its time kept for the next launch.
    private func settleStartup(_ next: Daemon.Startup) {
        if next.updateAt != startup.updateAt { persist(next.updateAt, forKey: Keys.autoUpdateAt) }
        if next != startup { startup = next }
    }

    // MARK: device allocator

    /// Re-read the device-allocator's public state file (cheap) so the Devices
    /// section stays live. Off-main read; publish only on change to avoid redraws.
    func refreshDeviceState() async {
        let next = await Task.detached(priority: .utility) { DeviceState.read() }.value
        if next != deviceState { deviceState = next }
    }

    /// Force-kill a device (the panel's per-device X): free it + shut it down, then
    /// refresh so the row updates.
    func killDevice(_ key: String) async {
        let ok = await Task.detached(priority: .userInitiated) { DeviceAllocator.killDevice(key: key) }.value
        // Log AFTER the call, with the real outcome — the audit feed must not
        // assert a kill that actually failed.
        AuditLog.log("panel", "kill-device", ok ? "Killed device \(key)" : "Kill FAILED for device \(key)")
        refreshAudit()
        await refreshDeviceState()
    }

    func releaseDevice(_ dev: DeviceAllocation) async {
        guard let pid = dev.owner?.ownerPid else { return }
        let key = dev.key
        let ok = await Task.detached(priority: .userInitiated) {
            DeviceAllocator.releaseDevice(key: key, ownerPid: pid)
        }.value
        let who = dev.owner?.agentName ?? "pid \(pid)"
        AuditLog.log("panel", "release-device",
                     ok ? "Freed \(dev.name ?? key) from \(who)" : "Free FAILED for \(dev.name ?? key)")
        refreshAudit()
        await refreshDeviceState()
    }

    /// The daemon logs a success itself; only a refusal is this app's to report, under
    /// the daemon's action so the Recent card shows it.
    func markDeviceRepaired(_ key: String) async {
        let ok = await Task.detached(priority: .userInitiated) {
            DeviceAllocator.markRepaired(key: key)
        }.value
        if !ok { AuditLog.log("panel", "repair-done", "Repaired FAILED for device \(key)") }
        refreshAudit()
        await refreshDeviceState()
    }

    /// One at a time; the poll and other daemon calls go on while it waits.
    func remoteSignInNow() async {
        guard remoteSignIn != .running else { return }
        remoteSignIn = .running
        let reply = await Task.detached(priority: .userInitiated) { DeviceAllocator.remoteSignIn() }.value
        remoteSignIn = .answered(reply, at: Date())
        await refreshDeviceState()
    }

    func listRemotePool() async {
        guard remoteListing != .running else { return }
        remoteListing = .running
        let reply = await Task.detached(priority: .userInitiated) { DeviceAllocator.remoteDevices() }.value
        remoteListing = .answered(reply, at: Date())
    }

    /// Whether the allocator's setup has been settled on this machine — installed, or
    /// deliberately uninstalled in Settings. Gates the first-run auto-install so it
    /// never re-installs behind a user who removed it. Plain UserDefaults rather than
    /// `@Published`: no view renders it, and a publish here would invalidate the whole
    /// panel from a background launch task. Twin of `Store.allocator_setup_done`.
    var allocatorSetupDone: Bool {
        get { UserDefaults.standard.bool(forKey: Keys.allocatorSetupDone) }
        set { persist(newValue, forKey: Keys.allocatorSetupDone) }
    }

    /// Shell the installer's `--check` (Node startup, ~100-300ms) off-main and
    /// publish the result, unless an allocator action ran meanwhile.
    func refreshAllocatorInstall() async {
        guard !allocatorBusy else { return }
        let actions = allocatorActions
        let status = await Task.detached(priority: .utility) { DeviceAllocator.check() }.value
        guard !allocatorBusy, actions == allocatorActions else { return }
        allocatorInstall = status
    }

    private func allocatorAction(_ body: () async -> Void) async {
        guard !allocatorBusy else { return }
        allocatorBusy = true
        allocatorActions += 1
        await body()
        allocatorBusy = false
    }

    /// Install the device-allocator MCP on first run, and keep an existing install
    /// current afterwards. Called on every launch; twin of the Linux applet's
    /// `ensure_allocator_installed_async`.
    ///
    /// Everything the installer writes — the skill, the always-on rule, the CLAUDE.md
    /// block, the MCP registration — is a *copy* of something in this checkout, and a
    /// `git pull` moves the originals alone. So an install is not a one-time event:
    /// without this, a machine set up once keeps coercing its agents with whatever
    /// text shipped that day.
    ///
    /// Which of the three situations this is — first run, stale, or an install the
    /// user deliberately removed — is `DeviceAllocator.needsInstall`, shared with its
    /// Linux twin so the two applets can't drift on the one question where being
    /// wrong reinstalls something behind the user's back.
    func ensureAllocatorInstalled() async {
        guard DeviceAllocator.packageAvailable else { return }
        await allocatorAction {
            let status = await Task.detached(priority: .utility) { DeviceAllocator.check() }.value
            if !DeviceAllocator.needsInstall(status: status, setupDone: allocatorSetupDone) {
                allocatorInstall = status
                if status.installed { allocatorSetupDone = true }
                return
            }
            // A first install or a stale one — the same act either way, since `--install`
            // rewrites every artifact and is therefore also the repair.
            let reason = status.installed ? "update (stale: \(status.drift.joined(separator: ", ")))"
                                          : "first-run install"
            let result = await Task.detached(priority: .utility) { () -> AllocatorInstall in
                DeviceAllocator.ensureDeps()
                return DeviceAllocator.install()
            }.value
            allocatorInstall = result
            if result.installed { allocatorSetupDone = true }
            AuditLog.log("panel", "allocator-install",
                         "Device allocator \(reason) (ok: \(result.installed))")
            refreshAudit()
            await refreshDeviceState()
        }
    }

    func installAllocator() async {
        await allocatorAction {
            allocatorInstall = await Task.detached(priority: .utility) { () -> AllocatorInstall in
                // Deps first: the installer would otherwise register an MCP server that
                // dies on spawn for want of its one runtime dependency.
                DeviceAllocator.ensureDeps()
                return DeviceAllocator.install()
            }.value
            allocatorSetupDone = true
            AuditLog.log("panel", "allocator-install",
                         "Installed device allocator (ok: \(allocatorInstall?.installed == true))")
            refreshAudit()
            await refreshDeviceState()
        }
    }

    func uninstallAllocator() async {
        await allocatorAction {
            let result = await Task.detached(priority: .utility) { DeviceAllocator.uninstall() }.value
            allocatorInstall = result
            // An explicit uninstall is a settled choice — the launch-time install must
            // not put it back on the next start.
            allocatorSetupDone = true
            AuditLog.log("panel", "allocator-uninstall",
                         "Uninstalled device allocator (ok: \(result.reportsInstalled && !result.installed))")
            refreshAudit()
            await refreshDeviceState()
        }
    }

    func startAllocatorDaemon() async {
        await allocatorAction {
            let result = await Task.detached(priority: .userInitiated) { DeviceAllocator.startDaemon() }.value
            allocatorInstall = result.installStatus(over: allocatorInstall)
            let why = result.error.map { ": \($0)" } ?? ""
            AuditLog.log("panel", "allocator-install",
                         "Started the device-allocator daemon (ok: \(result.daemonRunning))\(why)")
            refreshAudit()
            await refreshDeviceState()
        }
    }

    func restartAllocatorDaemon() async {
        await allocatorAction {
            let result = await Task.detached(priority: .userInitiated) { DeviceAllocator.restartDaemon() }.value
            allocatorInstall = result.installStatus(over: allocatorInstall)
            let why = result.error.map { ": \($0)" } ?? ""
            AuditLog.log("panel", "allocator-install",
                         "Restarted the device-allocator daemon (ok: \(result.daemonRunning && result.error == nil))\(why)")
            refreshAudit()
            await refreshDeviceState()
        }
    }

    // MARK: remote machines

    /// Re-read the snapshot, and the history only when the snapshot moved on: the daemon
    /// writes both in one publish, and the history is the larger file.
    func refreshMachinesState() async {
        let known = machinesState?.updatedAt
        let haveHistory = machinesHistory != nil
        let (state, history) = await Task.detached(priority: .utility) {
            () -> (MachinesSnapshot?, MachineHistory??) in
            let s = RemoteMachines.readState()
            let stale = s?.updatedAt != known || !haveHistory
            return (s, stale ? .some(RemoteMachines.readHistory()) : nil)
        }.value
        if state != machinesState { machinesState = state }
        if let history, history != machinesHistory { machinesHistory = history }
    }

    func refreshMachinesInstall() async {
        guard !machinesBusy else { return }
        let actions = machinesActions
        let status = await Task.detached(priority: .utility) { RemoteMachines.check() }.value
        guard !machinesBusy, actions == machinesActions else { return }
        if status != machinesInstall { machinesInstall = status }
    }

    /// `work` under the busy flag, then the feed and the snapshot re-read.
    private func whileMachinesBusy(_ work: () async -> Void) async {
        guard !machinesBusy else { return }
        machinesBusy = true
        machinesActions += 1
        await work()
        refreshAudit()
        await refreshMachinesState()
        machinesBusy = false
    }

    /// One installer verb, logged with its outcome.
    private func runMachinesInstaller(_ run: @escaping @Sendable () -> AllocatorInstall,
                                      action: String,
                                      source: AgentDispatchGate.Source = .panel,
                                      log: (AllocatorInstall) -> String) async {
        let result = await Task.detached(priority: .userInitiated) { run() }.value
        machinesInstall = result.installStatus(over: machinesInstall)
        AuditLog.log(source.rawValue, action, log(result))
    }

    private func machinesInstaller(_ run: @escaping @Sendable () -> AllocatorInstall,
                                   action: String,
                                   source: AgentDispatchGate.Source = .panel,
                                   log: (AllocatorInstall) -> String) async {
        await whileMachinesBusy {
            await runMachinesInstaller(run, action: action, source: source, log: log)
        }
    }

    private static func startedLog(_ r: AllocatorInstall) -> String {
        let why = r.error.map { ": \($0)" } ?? ""
        return "Started the remote-machines daemon (ok: \(r.daemonRunning))\(why)"
    }

    func installMachines() async {
        await machinesInstaller({
            // As for the allocator: without its dependency the MCP server dies on spawn.
            RemoteMachines.package.ensureDeps()
            return RemoteMachines.install()
        }, action: "machines-install") { "Installed remote machines (ok: \($0.installed))" }
    }

    func uninstallMachines() async {
        await machinesInstaller({ RemoteMachines.uninstall() }, action: "machines-uninstall") {
            "Uninstalled remote machines (ok: \($0.reportsInstalled && !$0.installed))"
        }
    }

    func startMachinesDaemon(source: AgentDispatchGate.Source = .panel) async {
        await machinesInstaller({ RemoteMachines.startDaemon() }, action: "machines-install",
                                source: source, log: Self.startedLog)
    }

    func restartMachinesDaemon() async {
        await machinesInstaller({ RemoteMachines.restartDaemon() }, action: "machines-install") {
            let why = $0.error.map { ": \($0)" } ?? ""
            return "Restarted the remote-machines daemon (ok: \($0.daemonRunning && $0.error == nil))\(why)"
        }
    }

    /// A listening daemon re-discovers and re-reads every machine; with none, one is
    /// started, which scans as it comes up. The socket decides, not `--check`, whose
    /// answer is up to a poll old.
    func refreshMachines() async {
        await whileMachinesBusy {
            let scanned = await Task.detached(priority: .userInitiated) { RemoteMachines.scan() }.value
            switch scanned {
            case .done:
                AuditLog.log("panel", MachinesScan.action, MachinesScan.auditText(failure: nil))
            case .failed(let why):
                AuditLog.log("panel", MachinesScan.action, MachinesScan.auditText(failure: why))
            case .unreachable:
                await runMachinesInstaller({ RemoteMachines.startDaemon() }, action: "machines-install",
                                           log: Self.startedLog)
            }
        }
    }

    func setMachineExclusion(_ action: MachineExclusions.Action, for machine: RemoteMachine) {
        guard writesConfig, let target = machine.target else { return }
        let now = Date()
        let ok = RemoteMachines.applyExclusion(action, target: target, names: machine.names, now: now)
        let verb: String, what: String
        switch action {
        case .pause(let d):
            verb = "machine-pause"
            what = "Paused \(target) until \(Fmt.clock(now.addingTimeInterval(d)))"
        case .exclude:
            verb = "machine-exclude"
            what = "Excluded \(target) from the pool"
        case .resume:
            verb = "machine-resume"
            what = "Resumed \(target)"
        case .include:
            verb = "machine-include"
            what = "Put \(target) back in the pool"
        }
        machineSettingWritten(ok, verb, what)
    }

    func setMachineNote(_ text: String, on machine: RemoteMachine) {
        guard writesConfig, let target = machine.target else { return }
        machineSettingWritten(RemoteMachines.applyNote(text, on: machine, target: target),
                              "machine-note", MachineNotes.auditText(text, target: target))
    }

    /// Logs a change to config.json, which a running daemon applies within a second. One
    /// that is not running is started, or the screen would keep showing its last snapshot,
    /// which predates the change.
    private func machineSettingWritten(_ ok: Bool, _ verb: String, _ what: String) {
        machineSettingFailed = !ok
        if ok, machinesInstall?.installed == true {
            Task {
                let listening = await Task.detached { RemoteMachines.listening() }.value
                if !listening { await startMachinesDaemon() }
            }
        }
        AuditLog.log("panel", verb, ok ? what : "\(what) FAILED: config.json was not written")
        refreshAudit()
    }

    func fetchMe() async {
        guard me.isEmpty, let login = try? await API.fetchViewerLogin() else { return }
        me = login
    }

    func startAutoRefresh() {
        guard autoRefreshTask == nil else { return }
        autoRefreshTask = Task { [weak self] in
            let ns = UInt64(Store.autoRefreshInterval * 1_000_000_000)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: ns)
                if Task.isCancelled { break }
                await self?.refresh()
            }
        }
    }

    func refresh() async { await AppLog.timed("refresh") { await load() } }

    /// ↻: the lists, a poll (`pollByHand`), and a quota reading the Telemetry screen
    /// would otherwise wait up to a sample interval for.
    func refreshByHand() async {
        runTelemetrySampleOnce(force: true)
        pollByHand()
        await refresh()
    }

    private func load() async {
        isLoading = true
        error = nil
        // The panel's lists are the selected root's alone. Comms reads them before gh
        // (`commsLookup`); no other automatic job does.
        let root = selectedRoot
        let key = root.key
        do {
            async let p = API.fetchOpenPRs(root)
            async let i = API.fetchOpenIssues(root)
            if root.isGitLab {
                // Only glab's user can fail these lists; the GitHub login is not needed.
                _ = try await me(for: root)
                await fetchMe()
            } else {
                me = try await API.fetchViewerLogin()
            }
            let (pp, ii) = try await (p, i)
            let at = Date()
            panelLists[key] = PanelLists(prs: pp, issues: ii, at: at)
            // The operator may have switched roots while this one was fetching.
            if key == listedKey {
                prs = pp
                issues = ii
                lastUpdated = at
                hasLoaded = true
            }
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
        isLoading = false
        // A full refresh is also where we re-ask which of the tracked PRs have landed.
        // Best-effort and after the main load so a PR-state hiccup never blocks the
        // tool data or clobbers its error.
        await refreshMergedStatuses()
        await refreshTokenBudget()
    }

    /// Ask GitHub or GitLab which of the tracked PRs have landed — the one terminal outcome that
    /// outranks whatever a process is doing.
    ///
    /// On the slow refresh, not the 8-second tick: it costs a `gh` or `glab` call per PR. The answer
    /// is carried forward by the fast ticks in between.
    ///
    /// Only the runs this applet dispatched: the resolver ends no untracked run on a
    /// merge, since a landed PR does not make its agent leave. What ends one of those is
    /// the scan that made it.
    func refreshMergedStatuses() async {
        mergedPRs = await AgentProbes.mergedPRs(
            Set(AgentRegistry.load().filter { !$0.untracked }.compactMap(\.item)), roots: roots)
    }

    /// Pin the merged PRs, for headless self-tests only: read for real they cost a `gh`
    /// call each.
    func pinMergedPRs(_ items: Set<String>) {
        guard Headless.active else { return }
        mergedPRs = .present(items)
    }

    /// Ask whether the account still has room to spend — the precondition on the
    /// resolver's run deadline.
    ///
    /// On the slow refresh, not the 8-second tick, for the reason the merged statuses
    /// are: this one dials an endpoint over HTTPS, and the tick runs on the panel's
    /// repaint as well as on the poll. The ticks in between carry the answer forward.
    ///
    /// With the deadline switched off the endpoint is left alone: it is one small
    /// per-account bucket shared by every Claude Code session on the box, and the
    /// telemetry sampler already loses readings to it, so spending a round of it on a
    /// value `AgentState.pastDeadline` cannot consult is pure contention.
    func refreshTokenBudget() async {
        guard AppConfig.runDeadline != nil else {
            // Dropped rather than carried: nothing refreshes this while the switch is
            // off, and switching it back on reaches the deadline on the panel's 8-second
            // tick, a poll interval before this runs again. Kept across that gap, the
            // reading arms the backstop off a balance as old as the switch was off for.
            tokensLeft = .unavailable("not probed with the deadline switched off")
            return
        }
        // Off the book on disk rather than off the last tick: this runs on the slow
        // refresh, where a tick may be seconds old, and a spawn since then is a run
        // whose currency the reading would otherwise miss.
        let book = AgentRegistry.load()
        let runners = AgentRegistry.runners(of: book)
        let accounts = AutoBudget.claudeAccounts(of: book)
        tokensLeft = await Task.detached(priority: .utility) {
            AgentProbes.tokensLeft(runners, accounts: accounts)
        }.value
    }

    // MARK: tracked agent runs

    /// Outcome of clicking an agent row.
    enum FocusOutcome { case focused, dismissed }

    /// How often the agent rows are re-resolved. Default 8s; override with
    /// `DIPLOMAT_PROC_POLL_SECS` (clamped ≥2s) for tuning/testing.
    static var processPollInterval: TimeInterval {
        let secs = ProcessInfo.processInfo.environment["DIPLOMAT_PROC_POLL_SECS"].flatMap(Double.init)
        return max(2, secs ?? 8)
    }
    private var processPollTask: Task<Void, Never>?

    /// Register a run, then spawn its agent into it. Returns the terminal that opened, or
    /// nil for a headless run.
    ///
    /// The record is written BEFORE the spawn, not after. A terminal takes seconds to
    /// open and the poll that dispatched it can ask about the same PR again inside that
    /// window; a run booked only on success is a PR that reads free while its agent is
    /// starting.
    ///
    /// The agent's shell writes its own pid into the run directory before handing over
    /// to the agent, so what identifies this run afterwards is that pid rather than the
    /// wording of its prompt (`AgentSpawner.shellCommand`).
    ///
    /// Which runner is spawned is written down here rather than re-read later: the setting
    /// is what the NEXT spawn will use, so a run started under one runner and asked about
    /// after the operator switched would be interrogated through the wrong store. An
    /// OpenCode 1.x run also gets a port reserved for its own server. A port that cannot
    /// be had is not a failure to spawn — the run goes ahead without one and is read off
    /// its screen, exactly as a Claude Code run is. An OpenCode 2.x run is instead bound to
    /// the session its spawn stages on the shared service; a session that cannot be staged
    /// IS a failure to spawn, because the command reads its prompt from nowhere else.
    ///
    /// `kind` drives the row's tint; `auditAction` (defaulting to `kind`) is the verb
    /// written to the activity feed. They're decoupled so a review-reply agent can log a
    /// distinct `review-reply` action — feeding the Activity filter its own "Replies"
    /// category — while still rendering as a plain review session.
    ///
    /// A Claude Code run goes to `account`, else to `spawnAccount()`'s.
    @discardableResult
    func spawnTracked(kind: String, label: String, prURL: String?, prNumber: Int?,
                      prompt: String, source: String, auditAction: String? = nil,
                      ledgerKey: String = "", pipeline: Bool = false, directory: String? = nil,
                      account: ClaudeAccount? = nil,
                      terminal preferred: SpawnTerminal,
                      restoreFocusTo restoreBID: String? = nil) async throws -> SpawnTerminal? {
        // Backstop for a caller that bypasses `dispatchAgent`'s network offer.
        guard !offersToNetwork(kind) else { throw AgentSpawner.SpawnError.network }
        let now = Date().timeIntervalSince1970
        guard let record = AgentRegistry.createRun(
            AgentState.RunRecord(runID: AgentRegistry.newRunID(now: now), dispatchedAt: now,
                                 prNumber: prNumber, prURL: prURL ?? "", kind: kind,
                                 label: label, source: source, ledgerKey: ledgerKey,
                                 pipeline: pipeline),
            prompt: prompt) else {
            throw AgentSpawner.SpawnError.write("could not register the run")
        }
        let runner = AppConfig.agentRunner
        AgentRegistry.stageRunner(record.runID, runner.rawValue)
        var claudeAccount: ClaudeAccount?
        if runner == .claude {
            if let account { claudeAccount = account } else { claudeAccount = await Store.spawnAccount() }
            if let claudeAccount { AgentRegistry.stageAccount(record.runID, claudeAccount.id) }
        }
        // Recorded whatever it is: the repo root can change while the run is up.
        let folder = directory ?? AgentSpawner.repoPath
        AgentRegistry.stageDirectory(record.runID, folder)
        var service = false
        if runner == .opencode {
            // Off this actor: it runs the binary, which takes most of a second on 1.x.
            service = await Task.detached(priority: .userInitiated) {
                OpenCodeCLI.installedIsService()
            }.value
        }
        var port = 0
        var session: String?
        if service {
            guard let minted = OpenCodeCLI.stageSession(
                promptFile: AgentRegistry.promptPath(record.runID),
                directory: folder, model: AppConfig.agentModel) else {
                bookWritten(AgentRegistry.forget([record.runID]))
                throw AgentSpawner.SpawnError.write("could not stage the OpenCode session")
            }
            AgentRegistry.bindSession(record.runID, minted)
            session = minted
        } else if runner == .opencode, let free = OpenCodeProbe.freePort(),
                  AgentRegistry.stagePort(record.runID, free) {
            port = free
        }
        let plan = AgentSpawner.SpawnPlan(
            promptFile: AgentRegistry.promptPath(record.runID),
            donePath: AgentRegistry.donePath(record.runID).path,
            pidPath: AgentRegistry.pidPath(record.runID).path,
            runner: runner, port: port, serviceSession: session,
            settingsPath: AgentRegistry.stageHooks(record.runID),
            tokenItem: AppConfig.agentTokenKeychainItem, directory: folder,
            account: claudeAccount)
        let detached = AgentSpawner.detaches(AppConfig.agentHeadless)
        do {
            // Detached: the spawn's `osascript` blocks for `inputSettleDelay` seconds,
            // and this actor draws the panel.
            let result = try await Task.detached(priority: .userInitiated) {
                try AgentSpawner.spawn(plan, terminal: preferred, detached: detached,
                                       restoreFocusTo: restoreBID)
            }.value
            AgentWindows.stage(record.runID, result.window)
            // The tty the spawn captured is the window's, which is the agent's: known a
            // moment before the pid file is, so the run has a screen from its very first
            // tick instead of from whichever one adopts its pid.
            var seeded = record
            seeded.tty = result.tty
            bookWritten(Store.persistRunChanges([seeded]))
            let accountNote = claudeAccount.flatMap {
                ClaudeAccounts.configured().count > 1 ? AgentSpawner.accountAuditNote($0) : nil
            } ?? ""
            AuditLog.log(source, auditAction ?? kind,
                         label + (plan.tokenItem.isEmpty ? "" : AgentSpawner.tokenAuditNote)
                            + accountNote)
            return result.terminal
        } catch {
            // Nothing is running, so the record would be a bay held for an agent that
            // never started — and, being a record, one nothing can ever retire.
            bookWritten(AgentRegistry.forget([record.runID]))
            throw error
        }
    }

    /// The Claude Code account the next spawn signs in as (`AutoBudget.pick`), or nil
    /// with none configured, which leaves the spawn as it was. Asks no endpoint: a
    /// spawn a click starts must not wait on one.
    static func spawnAccount() async -> ClaudeAccount? {
        let listed = ClaudeAccounts.configured()
        guard listed.count > 1 else { return listed.first }
        // Off the main actor: the pick reads credentials and folds the ledger.
        return await Task.detached(priority: .userInitiated) {
            AutoBudget.pick(probe: false).account
        }.value
    }

    /// Stop tracking one run — the row's ✕.
    ///
    /// Drops it from the book and deletes its run directory. Only offered for a run this
    /// applet booked: a live agent nobody dispatched is re-derived from the process table
    /// every tick, so forgetting one would redraw it a second later.
    ///
    /// Priced on the way out: this is the one way a run leaves the book without being
    /// retired, and retirement is what would otherwise close its ledger entry.
    ///
    /// A run the network carries is also withdrawn from its pool: forgotten here alone,
    /// some machine would start on work nobody is waiting for.
    func forgetRun(_ runID: String) {
        let records = AgentRegistry.load().filter { $0.runID == runID }
        let priced = Store.pricingInputs(records.filter(\.runsHere))
        guard bookWritten(AgentRegistry.forget([runID])) else { return }
        Task {
            for r in records where !r.runsHere {
                forgetOffered(r.network ?? "")
                await withdrawForgotten(r)
            }
            await settleLedger(priced)
            await settleAgents()
        }
    }

    // MARK: - the one tick every agent question is a projection of

    /// Everything one pass of evidence produced, plus what the panel needs to click a row.
    struct AgentPass {
        var tick: AgentState.Tick
        /// Window handles for the runs that have one, read in the same pass so a repaint
        /// never touches the disk.
        var windows: [String: AgentWindows.Handle]
        /// The 2.x sessions a TUI in the same pass's process table is attached to.
        var attached: Observation<[String]>
        /// Whether the pass asked the network daemon, and its snapshot if it answered.
        var networkAsked = false
        var network: NetworkSnapshot?
    }

    /// Resolve every registered run against one pass of evidence. READ-ONLY.
    ///
    /// This is the single place the applet asks what its agents are doing. The dedup, the
    /// cap, the panel rows and the retirement are all projections of the result
    /// (`DiplomatCore.AgentState`), so they cannot come to disagree — which is what four
    /// independent re-derivations of the same question did.
    ///
    /// Nothing here writes, retires or logs. The panel asks for the rows and the free slots
    /// on every repaint, so a read with consequences means a screenshot retires records and
    /// a redraw writes to the operator's activity feed. What the consequences are, and when
    /// they happen, is `settleAgents`.
    ///
    /// Deliberately not cached either. The expensive part is the I/O, and that is already
    /// cached where it happens (`AgentProbes`), so resolving again costs a file read and
    /// some set arithmetic. A cache here would instead buy a staleness window in which an
    /// agent that just finished still holds its bay — the exact class of wrong answer this
    /// whole mechanism exists to remove.
    ///
    /// The probes shell out, run AppleScript and dial sockets, so the whole pass is done
    /// off the main actor.
    ///
    /// The network daemon is asked within the pass, never answered for from an earlier
    /// one: a snapshot older than an offer lacks its task, which past the grace ends the
    /// run. With the switch off it is asked only while the book still holds a network
    /// run, for `retireNetworkRuns` to withdraw.
    func agentTick() async -> AgentPass {
        let limit = autoTaskLimit
        let roots = roots
        let keys = Set(roots.map(\.key))
        let (merged, tokens, deadline) = (mergedPRs, tokensLeft, AppConfig.runDeadline)
        let quiet = AppConfig.agentQuiet
        let directory = AgentSpawner.repoPath
        let enabled = networkEnabled
        return await Task.detached(priority: .userInitiated) {
            let now = Date().timeIntervalSince1970
            let records = AgentRegistry.adoptPids(AgentRegistry.load())
            let network = enabled || records.contains { !$0.runsHere }
            let snapshot = network ? DiplomacyNetwork.state() : nil
            let gathered = AgentProbes.gather(
                records: records, now: now, keys: keys, directory: directory,
                merged: merged, tokens: tokens,
                network: network ? NetworkEvidence.tasks(snapshot)
                    : .unavailable(DiplomacyNetwork.switchedOff))
            let tick = AgentState.tick(records: records, evidence: gathered.evidence,
                                       roots: roots, now: now, limit: limit, deadline: deadline,
                                       quiet: quiet)
            var windows: [String: AgentWindows.Handle] = [:]
            for r in tick.records where !r.untracked {
                windows[r.runID] = AgentWindows.handle(r.runID)
            }
            return AgentPass(tick: tick, windows: windows, attached: gathered.attached,
                             networkAsked: network, network: snapshot)
        }.value
    }

    /// The settle under way: what the next one waits behind, and the display refresh yields to.
    private var settleInFlight: Task<AgentPass, Never>?

    /// Where a headless self-test holds a settle between its tick and the write-back, so
    /// one is caught under way by construction rather than by winning a race against the
    /// scheduler, and a run registered across the tick is on disk when the write-back runs.
    static var settleGate: (@MainActor () async -> Void)?

    /// One tick, and the consequences of it: publish the rows, write back what was learned,
    /// retire what has ended, and report a probe that has gone quiet.
    ///
    /// Called from the process poll and from the display refresh — the two ticks that are
    /// meant to move the world on — and from nowhere that merely draws.
    ///
    /// One at a time: the tick is a suspension point the main actor is reentrant across, so
    /// a second settle would otherwise tick a book the first has not retired from yet and
    /// retire the same run again. It waits, then takes a tick of its own — the spawn or
    /// forget it follows may postdate the one under way.
    @discardableResult
    func settleAgents() async -> AgentPass {
        while let running = settleInFlight { _ = await running.value }
        let settle = Task {
            let pass = await agentTick()
            if Headless.active, let gate = Store.settleGate { await gate() }
            bookWritten(Store.persistRunChanges(pass.tick.records))
            publish(pass)
            await answerFirstRuns(pass.tick)
            await retireFinished(pass)
            if !networkEnabled { await retireNetworkRuns(pass) }
            noteSilentProbes()
            settleInFlight = nil
            return pass
        }
        settleInFlight = settle
        return await settle.value
    }

    /// The rows and the cap load this pass produced.
    ///
    /// Runs that are over are left out (`AgentState.ended`), so the list this publishes
    /// starts at `.awaitingInput`.
    private func publish(_ pass: AgentPass) {
        let rows = pass.tick.rows
            .filter { !AgentState.ended.contains($0.1.state) }
            .map { AgentRow(record: $0.0, state: $0.1.state, reason: $0.1.reason,
                            window: pass.windows[$0.0.runID] ?? nil) }
        // Assigned only on a change, like every other value the 8-second poll re-derives:
        // `@Published` fires on assignment, not on difference, so an unconditional write
        // would redraw the panel on every tick of an idle machine.
        if agentRows != rows { agentRows = rows }
        let load = pass.tick.capLoad.count
        if load < autoTasksMeasured { bringPollForward(capLoad: load) }
        if autoTasksMeasured != load { autoTasksMeasured = load }
        publishNetwork(pass)
        let failed = pass.tick.rows.filter { $0.1.state == .failed && !$0.1.spent }
            .map { ($0.0.label, $0.1.reason) }
        let spent = pass.tick.rows.filter { $0.1.spent }.map { ($0.0.label, $0.1.reason) }
        noteCommsRuns(neverRan: Dictionary(failed, uniquingKeysWith: { first, _ in first }),
                      spent: Dictionary(spent, uniquingKeysWith: { first, _ in first }))
    }

    /// Write back what a tick learns about a run: the pid its shell has since written,
    /// the tty its process turned out to be on, and when its screen last changed.
    ///
    /// Merged into whatever is on disk NOW rather than replacing the book with this tick's
    /// copy of it. A spawn that registered while this tick was resolving would otherwise be
    /// dropped — an agent nothing counts, which is a bay of the cap the machine can then
    /// spend twice.
    ///
    /// A synthesized row is APPENDED, having none on disk to merge into — that memory is
    /// the whole reason one is kept rather than re-derived from the process table every
    /// tick. Only a synthesized one: a tracked record missing from the book was retired
    /// while this tick resolved, and writing it back would raise the dead.
    private static func persistRunChanges(
        _ learned: [AgentState.RunRecord]) -> AgentRegistry.BookWrite {
        let fresh = Dictionary(learned.map { ($0.runID, $0) },
                               uniquingKeysWith: { _, last in last })
        return AgentRegistry.update { book in
            var out = book.map { r -> AgentState.RunRecord in
                guard let f = fresh[r.runID] else { return r }
                var merged = r
                if merged.pid == nil { merged.pid = f.pid }
                // The fresher one wins here, unlike the pid: a synthesized run's tty
                // follows whichever agent its PR's sighting currently names.
                if !f.tty.isEmpty { merged.tty = f.tty }
                // Taken wholesale, unlike the two above: this pair is the only thing a
                // tick learns by comparing itself to the LAST one, so it is the only one
                // worthless unless written down. Unpersisted, every tick re-reads a
                // screen it has no memory of, the stillness clock restarts at zero, and
                // the twenty-minute backstop can never elapse however long an agent sits
                // wedged.
                merged.quietDigest = f.quietDigest
                merged.quietSince = f.quietSince
                // What a tick that cannot read the screen goes by.
                merged.atFirstRun = f.atFirstRun
                return merged
            }
            // The rows with no line on disk to merge into, in `learned`'s order.
            let booked = Set(book.map(\.runID))
            out.append(contentsOf: learned.filter { $0.untracked && !booked.contains($0.runID) })
            return out
        }
    }

    /// Price what has ended and drop it from the book.
    ///
    /// Only on positive evidence that the agent ended, or on the one clock the operator
    /// switched on for the runs no evidence reaches (Settings → Agents → When an agent
    /// stalls). The prompt comes out of the run directory, so an applet that restarted
    /// mid-agent can still attribute the run to its transcript; the in-memory list could
    /// not, and every such run landed in the ledger unpriced.
    ///
    /// A synthesized run is dropped here too, and priced by nothing: it has no ledger key,
    /// and no dispatch time, prompt or transcript to be priced from. Dropping it is the
    /// whole of what it needs, and it does need it: a record kept so the stillness
    /// backstop has a memory must not outlive the agent it remembers.
    ///
    /// A run whose window would not close is kept instead. Every reapable run is one
    /// this very tick saw ALIVE — the stillness rung only classifies a process already
    /// known to be up, and the deadline overrules the verdict that says so — so a refused
    /// close means the agent is still working in a window nothing here can reach.
    /// Retiring it writes a completion into the ledger against that agent and deletes the
    /// directory holding the prompt and the exit stamp that would have priced it
    /// properly.
    ///
    /// Keeping the record is also what re-arms the backstop. Retired, the run comes back
    /// as an UNTRACKED row — which `pastDeadline` refuses by name — so the deadline
    /// fired once against a window it could not close and then never again.
    ///
    /// The record does not linger: the reaper stamps the refusal, both backstops go
    /// quiet for one of their own periods (`AgentState.reapCooling`), and the run is a
    /// running one holding its bay again until the next attempt. When its agent finally
    /// leaves, no backstop stamps the verdict at all and it retires and prices on the
    /// ordinary road.
    ///
    /// An automatic run its own runner reported done has its window closed as it
    /// retires (`closeFinishedWindows`), and retires whether or not it closed.
    ///
    /// An OpenCode 2.x run whose window is closed here, or whose TUI is gone, is
    /// interrupted (`OpenCodeProbe.interrupts`): its turn outlives the TUI, and would go on
    /// spending tokens after the ledger has closed its entry.
    ///
    /// A network run has no window, session or transcript here: a merged PR withdraws its
    /// offer first (retried next tick while no daemon answers), and it is priced from its
    /// executor's outcome (`settleNetworkLedger`).
    private func retireFinished(_ pass: AgentPass) async {
        let t = pass.tick
        let unwithdrawn = await withdrawMerged(t.withdrawable)
        let refused = reapWedgedWindows(t).union(unwithdrawn)
        let gone = t.retirable.filter { !refused.contains($0.runID) }
        let closed = closeFinishedWindows(t)
        let stops = OpenCodeProbe.interrupts(closing: t.reapable + t.closeOnRetire,
                                             retired: gone, attached: pass.attached)
        guard !gone.isEmpty else {
            await Store.interrupt(stops)
            return
        }
        // A run whose command never ran has nothing to price — no agent, no transcript,
        // no tokens — and a `done` against its key would count it among the completed
        // ones. Its ledger entry stays open, which is what it is: still owed.
        let priced = Store.pricingInputs(gone.filter {
            $0.runsHere && t.states[$0.runID]?.state != .failed
        })
        // Only a run whose agent is done: a merge retires one that may still be filling
        // its review. Decided here, while the sentinel `forget` deletes is still there.
        let audited = gone
            .filter { ReviewAudit.checkedOnRetire($0)
                && (t.states[$0.runID]?.state == .finished || AgentRegistry.finishedAt($0.runID) != nil) }
            .map { (label: $0.label.isEmpty ? $0.runID : $0.label, source: $0.source,
                    url: $0.prURL, since: $0.dispatchedAt) }
        await Store.interrupt(stops)
        Store.endFinishedSessions(gone, states: t.states)
        // Before anything is said or priced, because a run the book still holds (a full
        // disk) is retired again next tick: nothing below may happen to one that stays,
        // or it is logged and priced twice.
        guard bookWritten(AgentRegistry.forget(Set(gone.map(\.runID)))) else { return }
        for r in gone where t.states[r.runID]?.state == .finished
            || t.states[r.runID]?.spent == true {
            forgetOffered(r.network ?? "")
        }
        let concluded = ReviewReconcile.concluded(gone, verdicts: t.states)
        if !concluded.isEmpty {
            saveReviewReqAttempts(ReviewReconcile.conclude(loadReviewReqAttempts(),
                                                           prs: concluded, at: Date()))
        }
        let ciConcluded = ReviewReconcile.concluded(gone, verdicts: t.states, kind: AutofixWork.kindCI)
        if !ciConcluded.isEmpty {
            saveMyCIAttempts(ReviewReconcile.conclude(loadMyCIAttempts(), prs: ciConcluded, at: Date()))
        }
        let conflictsConcluded = ReviewReconcile.concluded(gone, verdicts: t.states,
                                                           kind: AutofixWork.kindConflicts)
        if !conflictsConcluded.isEmpty {
            saveMyConflictAttempts(ReviewReconcile.conclude(loadMyConflictAttempts(),
                                                            prs: conflictsConcluded, at: Date()))
        }
        concludePipelineRuns(gone, verdicts: t.states)
        // Forgetting deletes every trace a run leaves — record, directory, prompt,
        // handle — so a retirement that was wrong is otherwise just a row that stopped
        // being there. This line is the only thing that says which rung decided.
        for r in gone {
            let verdict = t.states[r.runID]
            AuditLog.log(r.source, Store.retireVerb(r, verdict?.state),
                         "\(r.label.isEmpty ? r.runID : r.label) — \(verdict?.reason ?? "no verdict")")
        }
        networkClaimsLogged.subtract(gone.compactMap(\.network))
        settleNetworkLedger(gone.filter { !$0.runsHere }, snapshot: pass.network)
        for (r, ok) in closed {
            let who = r.label.isEmpty ? r.runID : r.label
            let why = t.states[r.runID]?.reason.components(separatedBy: "; ").last ?? ""
            AuditLog.log("auto", "kill-device", ok ? "closed \(who)'s window — \(why)"
                         : "could not close \(who)'s window; it stays open")
        }
        if !audited.isEmpty { Store.auditReviews(audited, me: me) }
        OpenCodeProbe.forgetAdopted(Set(gone.map(\.runID)))
        await settleLedger(priced)
    }

    /// The first-run screens each run in the book has been answered or reported at.
    private var firstRunsSeen: [String: Set<AgentActivity.FirstRunScreen>] = [:]

    /// Answer or report, once per screen, each tracked run held at a Claude Code first-run
    /// screen (`Resolution.firstRun`).
    private func answerFirstRuns(_ t: AgentState.Tick) async {
        let booked = Set(t.records.map(\.runID))
        firstRunsSeen = firstRunsSeen.filter { booked.contains($0.key) }
        let waiting = t.rows.compactMap {
            r, verdict -> (AgentState.RunRecord, AgentActivity.FirstRunScreen)? in
            guard !r.untracked, let screen = verdict.firstRun,
                  firstRunsSeen[r.runID, default: []].insert(screen).inserted else { return nil }
            return (r, screen)
        }
        guard !waiting.isEmpty else { return }
        let root = AgentSpawner.repoPath
        let lines = await Task.detached(priority: .userInitiated) {
            waiting.map { Store.answerFirstRun($0.0, $0.1, root: root) }
        }.value
        for line in lines { AuditLog.log("auto", "first-run", line) }
        refreshAudit()
    }

    /// Answer a trust prompt on an account other than the default with "Yes, I trust this
    /// folder" (Down, Enter) when it asks about the folder the run was spawned in and
    /// ~/.claude trusts that, in a tmux pane, where keys reach the agent without a window;
    /// else tell the operator what to run. The feed's line.
    nonisolated static func answerFirstRun(_ r: AgentState.RunRecord,
                                           _ screen: AgentActivity.FirstRunScreen,
                                           root: String) -> String {
        let id = AgentRegistry.runAccount(r.runID) ?? ""
        let home = ClaudeAccounts.parse([["dir": "~/.claude"]])[0]
        // A run outlives its account's removal from Settings; its id is its dir.
        let account = ClaudeAccounts.all().first { $0.id == id }
            ?? (id.isEmpty ? home : ClaudeAccounts.parse([["dir": id]])[0])
        // "" for a run booked before spawns recorded the repo root.
        let own = AgentRegistry.runDirectory(r.runID)
        let folder = own.isEmpty ? root : own
        // Read off the screen again just before the keys: the menu wraps, so Down from
        // "Yes" lands on "No, exit", and a spawn whose `cd` failed asks about another folder.
        func answerable(_ now: String) -> Bool {
            let seen: AgentActivity.FirstRunScreen? = AgentActivity.firstRunScreen(in: now)
            guard seen == .trust, let named: String = trustPromptFolder(now) else { return false }
            let asked: String = physical(named)
            let ours: String = physical(folder)
            return asked == ours
        }
        if screen == .trust, !account.isDefault, ClaudeAccounts.trusts(home, dir: folder),
           TerminalFocus.pressKeys(tty: r.tty, ["Down", "Enter"], showing: answerable) {
            return "Trusted \(folder) for account \(account.name), as ~/.claude does"
        }
        var what: String = screen.phrase
        if screen == .trust { what += " for " + folder }
        // Plain `claude` never shows the bypass warning.
        let claude: String = screen == .bypass ? "claude --dangerously-skip-permissions" : "claude"
        var run: String = claude
        if !account.isDefault {
            run = ClaudeAccounts.configDirEnv + "=" + account.dir + " " + claude
        }
        let who: String = r.label.isEmpty ? r.runID : r.label
        return who + " waits at Claude Code's " + what + " on account " + account.name
            + ": run " + run + " there once"
    }

    /// The folder Claude Code's trust prompt on `screen` names, while its cursor is on
    /// "No, exit"; nil otherwise. The path is the rows after "Accessing workspace:" up to a
    /// blank one, as the prompt wraps it at the pane's width. Twin of
    /// `store._trust_prompt_folder`.
    nonisolated static func trustPromptFolder(_ screen: String) -> String? {
        let lines: [String] = screen.components(separatedBy: .newlines)
        let rows: [String] = lines.map { (row: String) -> String in
            row.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        guard rows.contains("❯ No, exit"),
              let head: Int = rows.firstIndex(of: "Accessing workspace:") else { return nil }
        var path: [String] = []
        for row in rows[(head + 1)...] {
            if !row.isEmpty {
                path.append(row)
            } else if !path.isEmpty {
                break
            }
        }
        return path.isEmpty ? nil : path.joined()
    }

    /// `path` through its symlinks, as Claude Code names a folder; lexically cleaned when
    /// it does not exist.
    nonisolated static func physical(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return (path as NSString).standardizingPath }
        defer { free(real) }
        return String(cString: real)
    }

    /// The feed's verb for a run leaving the book. A merged PR's run is "retire" wherever
    /// it ran.
    private static func retireVerb(_ r: AgentState.RunRecord,
                                   _ state: AgentState.RunState?) -> String {
        if r.runsHere { return state == .failed ? "spawn-failed" : "retire" }
        switch state {
        case .failed: return NetworkAudit.failed
        case .finished: return NetworkAudit.done
        default: return "retire"
        }
    }

    /// The network's half of a published pass: the snapshot the Network screen draws, and
    /// one feed line the first time an offer is seen claimed.
    func publishNetwork(_ pass: AgentPass) {
        // A pass begun before the switch moved says nothing of the daemon as it is.
        guard pass.networkAsked, networkEnabled else { return }
        noteNetworkState(pass.network)
        for (r, verdict) in pass.tick.rows where verdict.state == .running {
            guard let task = r.network, networkClaimsLogged.insert(task).inserted else { continue }
            AuditLog.log(r.source, NetworkAudit.claimed,
                         "\(r.label.isEmpty ? r.runID : r.label) - \(verdict.reason)")
        }
    }

    var networkTrouble: String? {
        let line = NetworkTrouble.line(answered: networkAnswered, snapshot: networkState,
                                       unknown: networkSettingsUnknown)
        return line.isEmpty ? nil : line
    }

    func noteNetworkState(_ snapshot: NetworkSnapshot?) {
        let answered = snapshot != nil
        if networkAnswered != answered {
            let back = networkAnswered == false
            networkAnswered = answered
            // Work held while the daemon was silent has somewhere to go again.
            if back { bringPollForward(capLoad: autoTasksMeasured) }
        }
        // Its clock ticks on every write; that alone is no reason to redraw.
        let same = snapshot.map { $0.saysTheSame(as: networkState) } ?? (networkState == nil)
        if !same { networkState = snapshot }
    }

    /// Every linked repository as a pool, with the login each is worked as; what could
    /// not be confirmed stays as the daemon has it (`known`: `NetworkPools.listing`). A
    /// listed path with no checkout read yet counts as unread.
    ///
    /// GitHub's login is `gh`'s own, not the username override: the agents act as it.
    func networkPools(known: [NetworkSnapshot.Pool]) -> NetworkPools.Listing {
        let unread = rootPathsUnread + localRepoPaths.filter { path in
            !localRepoCheckouts.contains { $0.path == path && $0.read }
        }.map(RepoRoots.expand)
        let others = localRepos
        var identities: [String: String] = [:]
        for repo in rootsLinked + others where identities[repo.host] == nil {
            identities[repo.host] = repo.isGitLab ? gitlabMe.known(host: repo.host) : me
        }
        return NetworkPools.listing(roots: rootsLinked, others: others, unread: unread,
                                    identities: identities, known: known)
    }

    /// Say in the feed which pools the daemon had that the list it just took omits,
    /// each with what became of its path.
    func logPoolsLeft(_ known: [NetworkSnapshot.Pool], said: [NetworkPools.Pool]) {
        let listed = Set((RepoPaths.rootPaths + localRepoPaths).map(RepoRoots.expand))
        let left = known.filter { pool in !said.contains { $0.id == pool.id } }
        for pool in left {
            AuditLog.log("auto", NetworkAudit.leave, "Left \(pool.id): " + (
                listed.contains(pool.path) ? "\(pool.path) no longer names it"
                    : "\(pool.path) is no longer listed in Settings"))
        }
        if !left.isEmpty { refreshAudit() }
    }

    /// Ask for each GitLab login `networkPools` lacks: a host no root is on is read by
    /// nothing else. GitHub's is the poll's to fetch.
    func readNetworkIdentities() async {
        guard !Headless.active else { return }
        for repo in wizardRepos where repo.isGitLab && gitlabMe.known(host: repo.host).isEmpty {
            _ = try? await gitlabMe.login(host: repo.host)
        }
    }

    /// Withdraw the offers of runs whose PR merged while the network still carried them.
    /// Returns the runs no daemon answered for, which stay in the book for the next tick.
    private func withdrawMerged(_ runs: [AgentState.RunRecord]) async -> Set<String> {
        var unanswered: Set<String> = []
        for r in runs {
            guard let task = r.network else { continue }
            let body = NetworkRoute.withdrawBody(task: task, reason: NetworkRoute.withdrawMerged)
            let (reply, reach) = await Task.detached(priority: .utility) {
                DiplomacyNetwork.ask(NetworkRoute.withdraw, body)
            }.value
            let who = r.label.isEmpty ? r.runID : r.label
            // Only a definite answer ends it. Asking again is safe: the daemon answers a
            // withdrawal of a task it no longer holds as done.
            switch (reach, reply) {
            case (.answered, .ok):
                AuditLog.log(r.source, NetworkAudit.withdraw,
                             "\(who) - its PR merged, so its offer is withdrawn")
            case (.answered, .refused(let why)):
                AuditLog.log(r.source, NetworkAudit.withdraw,
                             "\(who) - its PR merged; the network kept its offer: \(why)")
            default:
                unanswered.insert(r.runID)
            }
        }
        return unanswered
    }

    /// With the switch off nothing carries a network run: each one left after
    /// `retireFinished` leaves the book as failed, freeing its PR or issue for a local
    /// run at once. A daemon that answered this pass is told to withdraw each first; a
    /// silent one is not waited on.
    private func retireNetworkRuns(_ pass: AgentPass) async {
        guard pass.tick.records.contains(where: { !$0.runsHere }) else { return }
        let left = AgentRegistry.load().filter { !$0.runsHere }
        guard !left.isEmpty else { return }
        for task in left.compactMap(\.network) where pass.network != nil {
            let body = NetworkRoute.withdrawBody(
                task: task, reason: NetworkRoute.withdrawSwitchedOff)
            _ = await Task.detached(priority: .userInitiated) {
                DiplomacyNetwork.post(NetworkRoute.withdraw, body)
            }.value
        }
        guard bookWritten(AgentRegistry.forget(Set(left.map(\.runID)))) else { return }
        for r in left {
            AuditLog.log(r.source, NetworkAudit.failed,
                         "\(r.label.isEmpty ? r.runID : r.label) - \(NetworkText.switchedOffRun)")
        }
        networkClaimsLogged.subtract(left.compactMap(\.network))
        // This pass's rows were published with them in.
        let gone = Set(left.map(\.runID))
        agentRows.removeAll { gone.contains($0.record.runID) }
        // A ping whose run this was reads that it never ran, not that it finished.
        noteCommsRuns(neverRan: Dictionary(left.map { ($0.label, NetworkText.switchedOffRun) },
                                           uniquingKeysWith: { first, _ in first }))
    }

    /// Close the ledger entries of network runs from the outcome each executor reported.
    ///
    /// A task another machine ran drew on that machine's account, so it is filed under
    /// `DiplomacyNetwork.foreignRunner` and counts against no window here. An offer with
    /// no outcome, or one that spent nothing, leaves its entry open.
    private func settleNetworkLedger(_ runs: [AgentState.RunRecord],
                                     snapshot: NetworkSnapshot?) {
        let tasks = NetworkEvidence.tasks(snapshot).value ?? [:]
        var recorded = false
        for r in runs where !r.ledgerKey.isEmpty {
            guard let task = r.network,
                  let offer = snapshot?.offers?.first(where: { $0.taskId == task }),
                  let outcome = offer.outcome,
                  (outcome.tokens ?? 0) > 0 || (outcome.usd ?? 0) > 0 else { continue }
            let here = tasks[task]?.executorHere == true
            TelemetryLog.done(key: r.ledgerKey,
                              at: offer.endedAt ?? Date().timeIntervalSince1970,
                              tokens: outcome.tokens,
                              runner: here ? outcome.runner : DiplomacyNetwork.foreignRunner,
                              usd: outcome.usd, model: outcome.model)
            recorded = true
        }
        if recorded { refreshTelemetry() }
    }

    /// Warn about each retired review run whose review did not go through GitHub's
    /// lifecycle (`ReviewAudit`). `me` is the gh login, not the username override: a
    /// PENDING review is listed to its author alone, and the agent posts as the login.
    private static func auditReviews(_ runs: [(label: String, source: String, url: String,
                                               since: TimeInterval)], me: String) {
        Task.detached(priority: .utility) {
            for run in runs {
                var found: [String]
                do {
                    found = try await ReviewAudit.audit(prURL: run.url, me: me, since: run.since)
                } catch {
                    found = ["could not check its review: \(error.localizedDescription)"]
                }
                for line in found { AuditLog.log(run.source, "warn", "\(run.label) \(line)") }
            }
        }
    }

    /// Stop these 2.x sessions' turns, off the main actor: each request can wait out a
    /// timeout on a service that has stopped answering.
    private static func interrupt(_ sessions: [String]) async {
        guard !sessions.isEmpty else { return }
        await Task.detached(priority: .utility) {
            for session in sessions { OpenCodeProbe.interrupt(sessionID: session) }
        }.value
    }

    /// A run that is over leaves its agent at its prompt. In a tmux session (headless, or
    /// Ghostty) with no window on it, nobody is watching it and no row is left to click,
    /// so that session ends with the run; one a window is on is the operator's, as a
    /// windowed run's is. Not a merged run's, whose agent may still be working. Before
    /// `forget` deletes the handle the session is named in. Linux twin:
    /// `Store._end_finished_sessions`.
    private static func endFinishedSessions(_ gone: [AgentState.RunRecord],
                                            states: [String: AgentState.Resolution]) {
        for r in gone {
            guard let state = states[r.runID]?.state, state == .finished || state == .failed,
                  let handle = AgentWindows.handle(r.runID),
                  [AgentWindows.detached, SpawnTerminal.ghostty.rawValue].contains(handle.terminal)
            else { continue }
            TerminalFocus.endIfUnattached(handle.sessionID)
        }
    }

    /// Close each `AgentState.closeOnRetire` run's window, before `forget` deletes its
    /// handle. `retireFinished` logs the result once the book lets the run go; a run it
    /// keeps is closed again next tick.
    private func closeFinishedWindows(_ t: AgentState.Tick) -> [(AgentState.RunRecord, Bool)] {
        t.closeOnRetire.map { ($0, Store.closeWindow(of: $0)) }
    }

    /// Hang up a run's agent and close its window: by the handle its spawn recorded,
    /// else by walking its process out to the window showing it.
    nonisolated static func closeWindow(of record: AgentState.RunRecord) -> Bool {
        TerminalFocus.hangUp(pid: record.pid, tty: record.tty)
        let byHandle = AgentWindows.handle(record.runID).map(AgentWindows.close) ?? false
        return byHandle || TerminalFocus.close(tty: record.tty, pid: record.pid)
    }

    /// Close the terminal of every run a backstop ended — the stillness clock, or the
    /// operator's run deadline.
    ///
    /// Only those, and the verdict is asked rather than reconstructed
    /// (`AgentState.reapable`). One whose screen has not changed in twenty minutes is
    /// nobody's, and so is one that has been going for four hours with nothing able to
    /// say it ever stopped. A run its runner reported done is `closeFinishedWindows`'s,
    /// which retires it either way; a panel run that finished keeps its window, being
    /// the operator's own session.
    ///
    /// "`.finished`, and its stillness clock is past the timeout" is a WIDER set than
    /// that, because the clock advances only on ticks that saw the screen and so keeps
    /// maturing while nobody can look. An evidence outage that outlasts `quietTimeout`
    /// with the agent exiting inside it produces exactly one tick where a run is
    /// finished-because-its-pid-is-gone while carrying twenty-plus minutes of stillness
    /// — and `ttys<nnn>` is recycled freely, so the walk out of that tty may reach
    /// somebody else's terminal window by then.
    ///
    /// Closing it is not decoration on either verdict: an agent left alive is found again
    /// by the prompt scan the moment its record is retired, and comes straight back as an
    /// untracked row holding the same bay and the same PR, stripped of its label and with
    /// a completion recorded against it. So the window closing is what licenses the
    /// retirement, and a close that reached nothing withholds it.
    ///
    /// Returns the runs whose window would NOT close, and stamps the refusal on each so
    /// both backstops wait out a period before ending it again. `retireFinished` keeps
    /// those rather than pricing them; see there for why, and `AgentState.reapCooling`
    /// for what the stamp buys.
    ///
    /// A run nobody dispatched is reaped like any other: a wedged session is just as dead
    /// whether or not this applet opened it. Its window is reached the same two ways a
    /// clicked row's is (`activate`) — the handle a spawn recorded, else the agent's own
    /// process walked out to whatever terminal is showing it. A synthesized run has no run
    /// directory, so it never has a handle and the walk is its only route.
    ///
    /// An OpenCode 2.x run this reaps is interrupted too, whatever its window does
    /// (`retireFinished`).
    private func reapWedgedWindows(_ t: AgentState.Tick) -> Set<String> {
        var refused: Set<String> = []
        for record in t.reapable {
            guard Store.closeWindow(of: record) else {
                refused.insert(record.runID)
                // Once per episode: the stamp is nil only before the first refusal.
                // A window nothing can close is retried for the life of the app, and
                // the operator needs its held bay explained once, not once per period.
                if record.reapRefusedAt == nil {
                    let who = record.label.isEmpty ? record.runID : record.label
                    AuditLog.log("auto", "kill-device",
                                 "could not close \(who)'s window — keeping the run "
                                 + "and trying again")
                }
                continue
            }
            let who = record.label.isEmpty ? record.runID : record.label
            let reason = t.states[record.runID]?.reason ?? ""
            let why = reason.components(separatedBy: "; ").last ?? ""
            AuditLog.log("auto", "kill-device", "closed \(who)'s window — \(why)")
        }
        if !refused.isEmpty {
            bookWritten(AgentRegistry.update { book in
                book.map { r -> AgentState.RunRecord in
                    guard refused.contains(r.runID) else { return r }
                    var stamped = r
                    stamped.reapRefusedAt = t.now
                    return stamped
                }
            })
        }
        return refused
    }

    /// What pricing a finished run needs, read off disk while its run directory still exists.
    private struct Completion: Sendable {
        let key: String, prompt: String, runner: String
        let at: TimeInterval, done: TimeInterval, session: String
        let account: String?
    }

    /// Read every pricing input for these runs. MUST be called before `forget` deletes
    /// their directories — all of it lives in there, and a record that is gone can never
    /// be retired, so an entry left open here stays open for good.
    ///
    /// The sentinel's mtime is when the agent actually exited; now() is whenever a poll got
    /// round to looking, which is up to a poll period later and would inflate every recorded
    /// run time. A run with no sentinel is dated from the poll, which is the best this
    /// machine has.
    private static func pricingInputs(_ records: [AgentState.RunRecord]) -> [Completion] {
        let now = Date().timeIntervalSince1970
        return records.filter { !$0.ledgerKey.isEmpty }.map {
            Completion(key: $0.ledgerKey, prompt: AgentRegistry.prompt($0.runID),
                       runner: AgentRegistry.runRunner($0.runID),
                       at: $0.dispatchedAt, done: AgentRegistry.finishedAt($0.runID) ?? now,
                       session: AgentRegistry.boundSession($0.runID),
                       account: AgentRegistry.runAccount($0.runID))
        }
    }

    /// Close these runs' ledger entries, pricing each from whatever ran it.
    private func settleLedger(_ completions: [Completion]) async {
        guard !completions.isEmpty else { return }
        // Scanning transcripts walks ~/.claude, so it stays off the main actor. The batch
        // is bound to a `let` first because capturing a mutable var in concurrently-
        // executing code is an error before Swift 6, which the 5.9 tools version admits
        // and no CI job builds with, so 6.x accepting it proves nothing.
        let batch = completions
        await Task.detached(priority: .utility) {
            for f in batch {
                // Which transcript prices a run depends on what ran it, and the run says
                // which by what it left behind. A matched session under a foreign runner is
                // priced by that runner's own store — OpenCode through its exporter, Hermes
                // from the session row it keeps running totals on. Everything else is a
                // Claude Code run, found in its accounts' transcripts by the prompt it
                // opened with.
                let tokens: Double?
                var usd: Double?
                var model = ""
                switch (f.session.isEmpty, AgentRunner(rawValue: f.runner)) {
                case (false, .hermes):
                    tokens = HermesProbe.sessionTokens(sessionID: f.session)
                    // Hermes prices its own sessions in dollars, which is the unit the
                    // run was actually billed in — the tokens above buy a comparison
                    // with every other runner, this buys the gate that pauses before
                    // the money runs out.
                    (usd, model) = HermesProbe.sessionPrice(sessionID: f.session)
                case (false, .opencode):
                    tokens = UsageScan.opencodeTaskTokens(sessionID: f.session)
                default:
                    tokens = UsageScan.taskTokens(prompt: f.prompt, startedAt: f.at,
                                                  endedAt: f.done, account: f.account)
                }
                // Nothing spent: its agent never answered, so it finished nothing and
                // its entry stays open. Twin of `telemetry.record_completion`.
                if tokens == 0, (usd ?? 0) <= 0 { continue }
                TelemetryLog.done(key: f.key, at: f.done, tokens: tokens,
                                  runner: f.runner, usd: usd, model: model)
            }
        }.value
        refreshTelemetry()
    }

    /// Say out loud when a probe has stopped answering.
    ///
    /// This is the failure with no symptom of its own. Every other bug here shows up as a
    /// wrong row; a probe going quiet shows up as rows that are merely *less certain*,
    /// which looks exactly like an applet working correctly. Left unsaid, the operator sees
    /// agents pile up holding bays and has no way to know that the reason is an automation
    /// permission revoked an hour ago.
    ///
    /// Once per probe per episode, cleared when it answers again — the same shape as the
    /// at-capacity note, for the same reason.
    private func noteSilentProbes() {
        for h in AgentProbes.health() {
            let was = probeWarned[h.name] ?? false
            if h.silent, !was {
                probeWarned[h.name] = true
                AuditLog.log("auto", "probe-silent",
                             "Agent \(h.name) \(h.reason.isEmpty ? "cannot be read" : h.reason)"
                             + " — agent rows fall back to whatever weaker evidence is left"
                             + " and keep their slots until it answers again")
                refreshAudit()
            } else if !h.silent, was {
                probeWarned[h.name] = false
                AuditLog.log("auto", "probe-recovered", "Agent \(h.name) readable again")
                refreshAudit()
            }
        }
        noteStaleBusyMarker()
        noteBlindBudgetGate()
    }

    /// Say out loud when the budget gate has nothing left to gate on.
    ///
    /// What is left of the rate-limit window comes from one probe, and `budgetDecide`
    /// SKIPS a ceiling it cannot read — with the window unreadable every task is
    /// affordable. So a probe that stops answering does not fail the gate closed or
    /// loudly: it stops gating, while the toggle still reads on and nothing else looks
    /// wrong. A stale `.credentials.json` did exactly that here for four days, ending
    /// in a night of agents dispatched into an exhausted weekly window.
    ///
    /// Only what was measured is stated: rounds asked, none answered. Whether that is a
    /// dead credential, a revoked login or an endpoint outage is the operator's to find
    /// out, and the wording must not guess.
    private func noteBlindBudgetGate() {
        let (rounds, readings) = Quota.probeStats()
        guard readings == 0, rounds >= Store.quotaSample, !quotaWarned,
              AutoBudget.enabled else { return }
        quotaWarned = true
        AuditLog.log("auto", "warn",
                     "Asked what is left of the rate-limit window \(rounds) times "
                     + "without one answer — the automatic budget is gating on nothing, "
                     + "and auto work will dispatch whatever the limits have left")
        refreshAudit()
    }

    /// How many quota probe rounds must come back empty before a blind budget gate is
    /// called out. Low, because unlike `markerSample` there is no innocent machine that
    /// produces this reading: a probe that is switched off or logged out never rounds at
    /// all, so every round counted here is one that asked and was refused. Matches the
    /// Linux applet's threshold.
    private static let quotaSample = 20

    /// Say out loud when no CLI's interrupt hint has ever once matched.
    ///
    /// Telling a working agent from one waiting at its prompt rests on literal strings
    /// borrowed from someone else's UI (`AgentActivity.busyMarkers`). If the runner in use
    /// rewords its status bar, every agent reads as idle at once: every bay of the cap
    /// frees, and the monitors dispatch a burst onto a machine that is already full.
    /// Nothing else on this screen would look wrong.
    ///
    /// So a machine that has read plenty of agent screens and never seen a hint on any of
    /// them is reported. It is not proof — every agent really can be idle — which is why
    /// the threshold is high and the wording says what was measured rather than what it
    /// means.
    private func noteStaleBusyMarker() {
        let (read, seen) = AgentProbes.markerStats()
        guard seen == 0, read >= Store.markerSample, !markerWarned else { return }
        markerWarned = true
        let markers = AgentActivity.busyMarkers.map { "“\($0)”" }.joined(separator: " / ")
        AuditLog.log("auto", "warn",
                     "Read \(read) agent screens without once seeing \(markers) — if the CLI "
                     + "reworded it, every agent now reads as idle and the task cap will not "
                     + "hold")
        refreshAudit()
    }

    /// How many agent screens must be read with no interrupt hint on any of them before the
    /// marker is called stale. High, because every agent on a quiet machine really can be
    /// at its prompt. Matches the Linux applet's threshold.
    private static let markerSample = 40

    /// Which probes have had their silence reported, and whether the stale-marker and
    /// blind-budget warnings have been given. All latch once per episode; the probe one
    /// clears when that probe answers again, the other two do not — a machine that has
    /// read that many screens without a single hint, or asked that many times without a
    /// single answer, says so once and then stops.
    private var probeWarned: [String: Bool] = [:]
    private var markerWarned = false
    private var quotaWarned = false

    /// Which of the tracked PRs GitHub or GitLab calls MERGED, carried forward by the fast ticks
    /// between the slow refreshes that probe it. `.unavailable` until the first, which
    /// reads as "nothing is known about any PR" rather than as "none of them landed".
    private var mergedPRs: Observation<Set<String>> = .unavailable("have not been probed yet")

    /// Whether the account still has room to spend, carried forward the same way and for
    /// the same reason: the probe behind it dials an endpoint, and the tick runs on every
    /// repaint.
    private var tokensLeft: Observation<Bool> = .unavailable("has not been probed yet")

    // MARK: PR auto-fix monitor

    /// `githubPollMinutes`' default and range. 3 min by default — the GraphQL rate limit
    /// (5000 points/hr) is real and these searches aren't cheap, so a tight cadence blows
    /// the budget. Responsiveness comes from the immediate poll on wake / on enable, and
    /// from the one a freed bay brings forward (`bringPollForward`), not from a fast
    /// steady cadence.
    static let githubPollDefault = 3
    static let githubPollRange = 1...60

    /// How often the monitors poll GitHub: `DIPLOMAT_AUTOFIX_SECS` (ignored unless finite),
    /// else `githubPollMinutes`. Never under a minute, nor over a day (a huge value would
    /// overflow the nanosecond sleep). Twin of `app.autofix_poll_secs`.
    var autofixPollInterval: TimeInterval {
        let secs = ProcessInfo.processInfo.environment["DIPLOMAT_AUTOFIX_SECS"]
            .flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
        return min(max(60, secs ?? Double(githubPollMinutes * 60)), 86_400)
    }
    private var autofixMonitorTask: Task<Void, Never>?
    let autofixSleep = LoopSleep()
    private var wakeObserver: NSObjectProtocol?

    private func startAutofixMonitor() {
        guard autofixMonitorTask == nil else { return }
        autofixMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = self.map({ $0.secondsUntilPoll(gap: $0.autofixPollInterval) })
                else { return }
                if wait > 0 {
                    await self?.autofixSleep.sleep(wait)
                } else {
                    await AppLog.timed("autofixPoll") { await self?.runAutofixPollOnce() }
                }
            }
        }
        // The poll loop's sleep is suspended while the Mac sleeps, so a review that arrives
        // overnight would otherwise wait until the next tick after wake (once cost #462 an
        // hour). Poll immediately on wake so we catch up the moment we're back.
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { await self?.runAutofixPollOnce() }
            }
        }
    }

    /// Guards `runAutofixPollOnce` against overlap. The poll suspends at every gh
    /// fetch and agent spawn, and its dedup state (in-flight processes, attempt
    /// records, fingerprints) is only committed after those suspensions — so two
    /// interleaved polls (timer tick + wake + Settings-open + toggle-enable all kick
    /// one) could each see "no agent on #N" and double-dispatch. @MainActor makes
    /// this flag race-free.
    private var autofixPollInFlight = false

    /// When the last poll started, whatever started it. Both the loop's next tick and a
    /// poll brought forward are measured from it.
    private var autofixPollStartedAt: Date?

    /// Seconds until a poll may start, `gap` after the last one started — and a second
    /// at a time while one is still running, which a poll started then would bounce off.
    ///
    /// Not private: the queue self-test reads when the loop's next tick is due.
    func secondsUntilPoll(gap: TimeInterval) -> TimeInterval {
        let due = autofixPollStartedAt.map { $0.addingTimeInterval(gap).timeIntervalSinceNow } ?? 0
        return autofixPollInFlight ? max(due, 1) : due
    }

    /// Whether a freed bay or a fresh ask brings the next poll forward, and ↻ starts one.
    /// Off in a headless run, which polls nothing; the queue self-test turns it on over a
    /// stand-in `gh`.
    var pollsEarly = !Headless.active

    /// The least time from one poll's start to a poll brought forward. A poll is 15
    /// GraphQL points per root (monitor-prs 13, closed-prs 1, review-requests 1), plus
    /// base-checks' 1 per base branch a PR failing a check targets, check-annotations' 1
    /// for each of those two reads that holds a failed check run and pr-threads' 1 per
    /// page of a PR's review threads past the first, so one a minute with one root is
    /// ~900 of the 5000 an hour, beside the slow refresh's ~700.
    var earlyPollFloor: TimeInterval = 60

    /// The poll brought forward and not yet started.
    private var earlyAutofixPoll: Task<Void, Never>?

    /// Start the next poll early, for a bay that freed or work that was asked for: the
    /// queue drains only at the top of a poll, so otherwise both wait out the rest of the
    /// interval with room on the machine and work in the list. A whole poll rather than
    /// the drain alone, because the drain reads the poll's fresh fetch (`drainQueuedTasks`).
    ///
    /// Only with something the drain may start and a bay to start it in, never sooner
    /// than `earlyPollFloor` after the last poll started, and one waiting covers every
    /// call until it starts.
    func bringPollForward(capLoad: Int) {
        guard pollsEarly, earlyAutofixPoll == nil, drainHasRoom(capLoad: capLoad) else { return }
        earlyAutofixPoll = Task { [weak self] in
            while let wait = self?.secondsUntilPoll(gap: self?.earlyPollFloor ?? 0), wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            guard let self else { return }
            earlyAutofixPoll = nil
            // A poll that started while this one waited may have drained already.
            guard drainHasRoom(capLoad: autoTasksMeasured) else { return }
            await AppLog.timed("autofixPollEarly") { await self.runAutofixPollOnce() }
        }
    }

    /// ↻'s poll, waiting for none of `bringPollForward`'s conditions: the operator is
    /// refreshing for something asked on the forge since the last poll read it, a
    /// `!Diplomat` comment or a review request. After a poll still running, which may have
    /// read before the ask; one waiting covers every ↻ until it starts.
    func pollByHand() {
        guard pollsEarly, handPoll == nil else { return }
        handPoll = Task { [weak self] in
            while let wait = self?.secondsUntilPoll(gap: 0), wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            guard let self else { return }
            handPoll = nil
            await AppLog.timed("autofixPollByHand") { await self.runAutofixPollOnce() }
        }
    }

    /// The poll ↻ asked for and not yet started.
    private var handPoll: Task<Void, Never>?

    /// With the network on the room is the pool's, which has it whenever its daemon
    /// answers and the settings can be read; that of a job that runs here is this device's.
    func drainHasRoom(capLoad: Int) -> Bool {
        let here = capLoad + ratingsAndPoolRuns < autoTaskLimit
        let pool = networkAnswered != false && networkSettingsUnknown.isEmpty
        return drainableTasks.contains { offersToNetwork($0.job.kind) ? pool : here }
    }

    /// Whether a job of `kind` would go to the Diplomacy Network rather than run here: with
    /// the network on, anything but a rating, a Slack ask or a cleanup, which reaches its
    /// machine with this one's SSH keys.
    func offersToNetwork(_ kind: String) -> Bool {
        networkEnabled && kind != AgentTaskQueue.rateAction && kind != AgentTaskQueue.slackAction
            && kind != AgentTaskQueue.cleanupAction
    }

    /// Set when the last monitor poll cycle failed (gh/auth/network), so persistent
    /// breakage is visible in Settings instead of silently freezing stale counts.
    /// Cleared by the next fully-successful cycle.
    @Published var autofixPollError: String?
    @Published var autofixPollErrorAt: Date?
    /// Failure recorded by the sub-polls during the current cycle; evaluated once at
    /// the end of `runAutofixPollOnce` (so one failing sub-poll can't be masked — or
    /// re-audit-logged every tick — by the other succeeding).
    private var pollErrorThisCycle: String?

    private func notePollFailure(_ error: Error) {
        pollErrorThisCycle = (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    /// One poll: fetch my open PRs, diff against saved fingerprints, and dispatch an
    /// agent for each PR that just gained a conflict, failing CI or new review work.
    /// No-op until our login is known.
    ///
    /// Both PR monitors poll on every cycle, switched on or off. A switched-off one
    /// still finds what it would have done and queues it (`isPaused`) — the panel is
    /// where the operator sees what their PRs owe, and that question does not go away
    /// with the toggle that answers it automatically.
    func runAutofixPollOnce() async {
        guard !autofixPollInFlight else { return }
        autofixPollInFlight = true
        autofixPollStartedAt = Date()
        defer { autofixPollInFlight = false }
        pollErrorThisCycle = nil
        if terminalUnpublished { publishSpawnTerminal() }
        if me.isEmpty { await fetchMe() }
        await refreshRoots()
        if effectiveMe.isEmpty, !roots.contains(where: \.isGitLab) {
            // The most common total-breakage mode (gh missing/unauthenticated) used to
            // bail before the failure surfacing — the toggles said "on" and nothing
            // ever polled, silently. With a GitLab root, only the GitHub roots' reads fail
            // (`me(for:)`).
            pollErrorThisCycle = Store.githubLoginUnknown
        } else if rootsGuessed {
            // Its one root would be the configured repo at the first path, which may
            // check out another.
            pollErrorThisCycle = "no repo root in Settings resolves to a GitHub or GitLab checkout"
        } else {
            // Every root is polled, and everything below reads the roots' finds as ONE
            // list: one drain, one fingerprint diff, one ledger observation per kind (a
            // per-root observation would close the other roots' pending entries).
            let polled = roots
            var complete = rootsResolved
            // Off the main thread, so every prompt this cycle builds on it (each queued
            // task's, every poll) names the model from memory instead of walking Claude
            // Code's transcripts once per prompt.
            await Task.detached(priority: .utility) { AgentModel.detectedAfresh() }.value
            // One fetch of my PRs per cycle, taken before anything acts on it: the
            // drain re-checks the waiting queue against it and the reconcilers below
            // diff from the same list. Fetching it here rather than inside the monitor
            // is what lets the queue be checked at all — the drain runs first, and the
            // whole point of the check is that it reads THIS cycle's evidence, not the
            // one the queue was built from.
            //
            // And which PRs have left the open state: the one thing that fetch cannot
            // answer, because it lists what is open and the queue has to be checked
            // against what is not. Every verb answers to it, the operator's own ask
            // included (`AgentTaskQueue.stillOwed`). A root either read fails in is
            // left out of everything below, as one that failed to resolve is.
            let (snaps, closed, read) = await fetchMyPRs(polled)
            complete = complete && read.count == polled.count
            // The queue first, in the operator's order: a slot that freed since the
            // last cycle belongs to work already waiting for it, not to whichever PR
            // this poll's fetch happens to return first.
            //
            // Only on evidence a cycle actually confirmed. The queue survives a failed
            // cycle deliberately (see `stagedQueue`), but surviving is not the same as
            // being current: while `gh` is down the list freezes, and a drain that kept
            // firing from it would spawn agents at work answered by hand hours ago. A
            // fetch that failed just now is the same blindness one cycle earlier, so it
            // holds the drain too — either of them, since a missing answer is not a
            // pass.
            if autofixPollError == nil, let snaps, let closed {
                await drainQueuedTasks(snaps: snaps, closed: closed, read: read)
            }
            // Start this cycle's staging empty. A commit clears it too, so this is
            // what discards the offers of a cycle that failed part-way and never
            // committed — they are re-offered by the cycle that succeeds.
            stagedQueue = []
            if let snaps { await pollMyPRs(snaps: snaps) }
            await pollReviewRequests(read, complete: complete)
            await pollDiplomatComments(read)
            await offerCleanups()
            // Last, so the monitors' finds keep the places they were found in: every
            // ask but a `!Diplomat` or Slack one bands behind them anyway, and a fifty-item ask
            // offered first would otherwise decide the arrangement of a queue it is
            // meant to wait in.
            offerRequestedWork()
            // A cycle that failed part-way knows what it fetched, not what is owed —
            // committing then would drop every task the failing half would have
            // re-offered, and with it the operator's arrangement of them.
            if pollErrorThisCycle == nil { commitQueue() }
        }
        if let e = pollErrorThisCycle {
            // Audit only the transition into failure, not every 3-minute tick.
            if autofixPollError == nil {
                AuditLog.log("auto", "poll-failed", "Monitor poll failing: \(e.prefix(120))")
                refreshAudit()
            }
            autofixPollError = e
            autofixPollErrorAt = Date()
        } else if autofixPollError != nil {
            AuditLog.log("auto", "poll-recovered", "Monitor polls succeeding again")
            refreshAudit()
            autofixPollError = nil
            autofixPollErrorAt = nil
        }
    }

    /// This cycle's read of my open PRs and of the PRs that left the open state, and the
    /// roots both were read in. A root either read fails in is left out and held
    /// (`heldKeys`): its queued tasks, fingerprints and attempt records stand untouched
    /// rather than be read as done. Only when every root's read fails is it a poll
    /// failure: both reads are `nil`, which stands their consumers down, and every root
    /// is returned, so the reads after this one fail on their own.
    private func fetchMyPRs(_ polled: [PRRef.LocalRepo]) async
        -> (snaps: [PRSnapshot]?, closed: Set<String>?, read: [PRRef.LocalRepo]) {
        var snaps: [PRSnapshot] = []
        var closed = Set<String>()
        var read: [PRRef.LocalRepo] = []
        var failed: [(root: PRRef.LocalRepo, error: Error)] = []
        for root in polled {
            do {
                let found = try await AutofixMonitor.fetchSnapshots(root: root, me: try await me(for: root),
                                                                    othersThreads: othersThreadsOn(root))
                let gone = try await AutofixMonitor.fetchClosedPRs(root: root)
                snaps += found
                closed.formUnion(gone)
                read.append(root)
            } catch {
                failed.append((root, error))
            }
        }
        heldKeys = Set(failed.map { $0.root.key })
        if read.isEmpty, let first = failed.first {
            notePollFailure(first.error)
            return (nil, nil, polled)
        }
        noteRootsRead("PRs", read: read, failed: failed)
        return (snaps, closed, read)
    }

    /// Keys of the roots this cycle's read of my PRs or of review requests failed in.
    private var heldKeys: Set<String> = []

    private func inUnreadRoot(_ item: String) -> Bool {
        PRRef.splitItemKey(item).map { heldKeys.contains($0.root) } ?? false
    }

    /// Log `what` of a root unreadable once per run of failed reads, and readable again
    /// once it reads. Not a poll failure: the other roots' work goes on. A root taken out
    /// of Settings loses its markers, so re-added it logs its next failed read.
    private func noteRootsRead(_ what: String, read: [PRRef.LocalRepo],
                               failed: [(root: PRRef.LocalRepo, error: Error)]) {
        let configured = Set(roots.map(\.key))
        rootsUnread = rootsUnread.filter { key in
            key.firstIndex(of: ":").map { configured.contains(String(key[key.index(after: $0)...])) }
                ?? false
        }
        var logged = false
        for (root, error) in failed
        where rootsUnread.insert("\(what):\(root.key)").inserted {
            let why = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            AuditLog.log("auto", "root-read-failed",
                         "\(what) of \(root.slug) unreadable, its work waits: \(why.prefix(120))")
            logged = true
        }
        for root in read where rootsUnread.remove("\(what):\(root.key)") != nil {
            AuditLog.log("auto", "root-read-recovered", "\(what) of \(root.slug) readable again")
            logged = true
        }
        if logged { refreshAudit() }
    }

    /// `"<what>:<root key>"` of each root read that failed last time (`noteRootsRead`).
    private var rootsUnread: Set<String> = []

    /// The `what` the review-request pass's reads are logged and marked under.
    private static let reviewRequestsRead = "Review requests"

    /// My own PRs: dispatch on new conflicts / failing CI / new review work. Edge-triggered
    /// for the real-time case (a transition observed live), plus a level-triggered reconcile
    /// pass so a review that landed while we were offline — and so was already present the
    /// first time we saw the PR (which the edge-trigger silently baselines) — still gets an
    /// agent.
    private func pollMyPRs(snaps: [PRSnapshot]) async {
        let prior = loadAutofixFingerprints()
        let (events, fingerprints) = AutofixDiff.compute(prior: prior, now: snaps)
        for event in events { await dispatchAutofix(event) }
        saveAutofixFingerprints(fingerprints.merging(prior.filter { inUnreadRoot($0.key) },
                                                     uniquingKeysWith: { new, _ in new }))
        // Record what is owed BEFORE reconciling, so a unit of work is queued in the
        // ledger before the same poll can start it — otherwise the first dispatch of
        // every item would look like it came from nowhere and its time-to-start would
        // be unmeasurable.
        observeOwed(mine: snaps)
        await reconcileMyReviews(snaps: snaps, now: Date())
        await reconcileMyConflicts(snaps: snaps, now: Date())
        await reconcileMyCIFailures(snaps: snaps, now: Date())
        await commentSharedCIFailures(snaps: snaps)
        autofixStatus = AutofixStatus(
            updatedAt: Date(), watching: snaps.count,
            conflictsHandled: autofixConflictsHandled, ciHandled: autofixCIHandled,
            reviewsHandled: autofixReviewsHandled)
    }

    /// Tell the ledger what my PRs owe, every root's in one observation per kind: an
    /// observation closes whatever pending entry it does not list.
    ///
    /// Not private: the queue self-test drives it with two roots' snapshots.
    func observeOwed(mine snaps: [PRSnapshot]) {
        TelemetryLog.observeOwed(
            kind: AutofixWork.kindReviewReply, duty: "review",
            owed: Dictionary(snaps.filter { $0.threadsIOwe > 0 }.map {
                (AutofixWork.ledgerKey(kind: AutofixWork.kindReviewReply,
                                       prURL: $0.url, headSha: $0.headSha), $0.number)
            }, uniquingKeysWith: { first, _ in first }))
        TelemetryLog.observeOwed(
            kind: AutofixWork.kindConflicts, duty: "conflicts",
            owed: Dictionary(snaps.filter { $0.mergeable == "CONFLICTING" }.map {
                (AutofixWork.ledgerKey(kind: AutofixWork.kindConflicts,
                                       prURL: $0.url, headSha: $0.headSha), $0.number)
            }, uniquingKeysWith: { first, _ in first }))
        TelemetryLog.observeOwed(
            kind: AutofixWork.kindCI, duty: "ci",
            owed: Dictionary(snaps.filter { !$0.ciRegressions.isEmpty }.map {
                (AutofixWork.ledgerKey(kind: AutofixWork.kindCI,
                                       prURL: $0.url, headSha: $0.headSha), $0.number)
            }, uniquingKeysWith: { first, _ in first }))
    }

    /// Level-triggered safety net for reviews received on MY PRs: any PR of mine that
    /// currently carries unresolved review threads but has no agent on it is an unaddressed
    /// review — (re)dispatch a fix agent as soon as it's possible, deduped by in-flight +
    /// retry backoff (`ReviewReconcile`) so it never loops. This catches exactly what the
    /// edge-trigger misses: a review already present when we first saw the PR (landed while
    /// offline / a PR opened before the monitor was watching / a spawn that failed). When
    /// the threads get resolved the PR drops out and its record is pruned.
    ///
    /// Not private: the queue self-test drives it.
    func reconcileMyReviews(snaps: [PRSnapshot], now: Date) async {
        var attempts = loadMyReviewAttempts()
        let owed = snaps.filter { $0.threadsIOwe > 0 }
        for s in owed {
            let key = item(url: s.url, number: s.number)
            let inFlight = await self.inFlight(key)
            let decision = ReviewReconcile.decide(prior: attempts[key],
                                                  stamp: AttemptStamp.unresolvedReview,
                                                  inFlight: inFlight, banned: false, now: now)
            if case .dispatch(let attemptNumber) = decision {
                if await dispatchMyReview(s, attemptNumber: attemptNumber) {
                    attempts[key] = ReviewAttempt(requestedAt: AttemptStamp.unresolvedReview,
                                                  lastDispatchedAt: now, attempts: attemptNumber)
                }
            }
        }
        let owedKeys = Set(owed.map { item(url: $0.url, number: $0.number) })
        attempts = attempts.filter { owedKeys.contains($0.key) || inUnreadRoot($0.key) }
        saveMyReviewAttempts(attempts)
    }

    /// Level-triggered reconcile for conflicts on MY PRs, mirroring `reconcileMyReviews`:
    /// any PR of mine that GitHub currently reports CONFLICTING and that has no agent on
    /// it gets a Resolve-conflicts agent. A spawn that failed (e.g. terminal-automation
    /// permission revoked) leaves no attempt record, so it retries on every poll tick
    /// until an agent launches (and is audit-logged each time). Attempts are stamped with
    /// the head sha (`ConflictReconcile`): a head gets at most `conflictAttempts` runs on the
    /// `ReviewReconcile` ladder, and none after one that ended on its own word
    /// (`retireFinished`). A conflict that already existed when the monitor first saw the
    /// PR (which the edge-trigger baselines) still gets an agent. The record is pruned
    /// once the PR is known mergeable again.
    ///
    /// An unchecked GitLab merge request (`AgentTaskQueue.conflicting`) is re-offered only
    /// while its fix is queued, since the commit drops what a cycle does not offer: it
    /// keeps a fix, never starts one.
    ///
    /// Not private: the queue self-test drives it.
    func reconcileMyConflicts(snaps: [PRSnapshot], now: Date) async {
        let prior = loadMyConflictAttempts()
        var dispatched: [String: ReviewAttempt] = [:]
        let queued = Set(queuedTasks.filter { $0.job.auditAction == "conflicts" }.compactMap(\.job.item))
        let owed = AgentTaskQueue.conflicting(snaps, roots: roots)
        let conflicted = snaps.filter { s in
            s.mergeable == "CONFLICTING" || s.item.map { owed.contains($0) && queued.contains($0) } == true
        }
        for s in conflicted {
            let key = item(url: s.url, number: s.number)
            let decision = ConflictReconcile.decide(prior: prior[key], head: s.headSha,
                                                    inFlight: await inFlight(key), now: now,
                                                    attempts: conflictAttempts)
            if case .dispatch(let attemptNumber) = decision,
               await dispatchConflictFix(number: s.number, url: s.url,
                                         attemptNumber: attemptNumber, source: .auto,
                                         headSha: s.headSha).didSpawn {
                dispatched[key] = ReviewAttempt(requestedAt: s.headSha, lastDispatchedAt: now,
                                                attempts: attemptNumber)
            }
        }
        // Prune only when the PR is known NOT conflicting. GitHub transiently reports
        // UNKNOWN while recomputing mergeability (after any push to main) — pruning on
        // that flap would reset the backoff and double-count the same conflict when it
        // comes back as CONFLICTING a poll later.
        let keepKeys = Set(snaps.filter { $0.mergeable != "MERGEABLE" }
            .map { item(url: $0.url, number: $0.number) })
        // Onto the records as they stand now: the awaits above let a retirement conclude one.
        saveMyConflictAttempts(loadMyConflictAttempts().merging(dispatched) { _, new in new }
            .filter { keepKeys.contains($0.key) || inUnreadRoot($0.key) })
    }

    private func loadMyConflictAttempts() -> [String: ReviewAttempt] {
        guard let data = storedJSON(forKey: Keys.myConflictAttempts),
              let decoded = try? JSONDecoder().decode([String: ReviewAttempt].self, from: data)
        else { return [:] }
        return Store.migrated(decoded, primary: primaryKey)
    }
    private func saveMyConflictAttempts(_ map: [String: ReviewAttempt]) {
        persistJSON(map, forKey: Keys.myConflictAttempts)
    }

    /// Where a headless self-test lands a retirement among `reconcileMyCIFailures`' awaits.
    static var ciReconcileGate: (@MainActor () async -> Void)?

    /// Level-triggered reconcile for MY PRs whose head fails checks its base branch does
    /// not (`PRSnapshot.ciRegressions`): each with no agent on it gets a Fix-CI agent.
    /// Attempts are stamped with the head sha, so a run that died is retried on the
    /// `ReviewReconcile` ladder for the same head, and one that ended on its own word
    /// concludes that head (`retireFinished`) unless a poll since its dispatch found its base
    /// failing every check failing there (`CIReconcile.rearmed`). A new failing head waits an
    /// hour after the last dispatch, or the ladder's delay for the attempts so far if longer,
    /// and counts on from them (`CIReconcile`): fixes that keep failing slow to the 3h
    /// ceiling. A record is dropped once its PR's head passes or the PR is no longer open.
    ///
    /// Not private: the queue self-test drives it.
    func reconcileMyCIFailures(snaps: [PRSnapshot], now: Date) async {
        let prior = loadMyCIAttempts()
        var dispatched: [String: ReviewAttempt] = [:]
        for s in snaps where !s.ciRegressions.isEmpty {
            let key = item(url: s.url, number: s.number)
            let stamp = AttemptStamp.failingCI(s)
            let decision = CIReconcile.decide(prior: prior[key], head: stamp,
                                              inFlight: await inFlight(key), now: now)
            if case .dispatch(let attemptNumber) = decision,
               await dispatchCIFix(s, attemptNumber: attemptNumber).didSpawn {
                dispatched[key] = ReviewAttempt(requestedAt: stamp, lastDispatchedAt: now,
                                                attempts: attemptNumber)
            }
        }
        if Headless.active, let gate = Store.ciReconcileGate { await gate() }
        // Onto the records as they stand now: the awaits above let a retirement conclude one.
        let notPassing = Set(snaps.filter { $0.ciState != "SUCCESS" }
            .map { item(url: $0.url, number: $0.number) })
        var records = loadMyCIAttempts().merging(dispatched) { _, new in new }
            .filter { notPassing.contains($0.key) || inUnreadRoot($0.key) }
        for s in snaps where !s.ciFailing.isEmpty && s.ciRegressions.isEmpty {
            let key = item(url: s.url, number: s.number)
            records[key] = records[key].map { CIReconcile.rearmed($0, head: AttemptStamp.failingCI(s)) }
        }
        saveMyCIAttempts(records)
    }

    private func loadMyCIAttempts() -> [String: ReviewAttempt] {
        guard let data = storedJSON(forKey: Keys.myCIAttempts),
              let decoded = try? JSONDecoder().decode([String: ReviewAttempt].self, from: data)
        else { return [:] }
        return decoded
    }
    private func saveMyCIAttempts(_ map: [String: ReviewAttempt]) {
        persistJSON(map, forKey: Keys.myCIAttempts)
    }

    /// Item -> the head its `CIRead.sharedComment` is known to be on.
    private var ciSharedCommented: [String: String] = [:]

    /// The `what` `commentSharedCIFailures`' failed reads and posts are logged under.
    private static let ciSharedRead = "CI comments"

    /// Leave `CIRead.sharedComment` on each of MY GitHub PRs whose every failing check its
    /// base fails too, once per head, while a Fix-CI agent could start (`isPaused`,
    /// `queueAutoRun`). GitHub is the record: none is posted where one of mine already is
    /// at that head (`CIRead.sharedPosted`), `ciSharedCommented` only sparing the read. A
    /// read or post that fails is tried again next poll, logged per root (`noteRootsRead`).
    ///
    /// Not private: the queue self-test drives it with a stubbed gh.
    func commentSharedCIFailures(snaps: [PRSnapshot]) async {
        let open = Set(snaps.map { item(url: $0.url, number: $0.number) })
        ciSharedCommented = ciSharedCommented.filter { open.contains($0.key) }
        guard !isPaused(.ci), queueAutoRun else { return }
        var read: [PRRef.LocalRepo] = []
        var failed: [(root: PRRef.LocalRepo, error: Error)] = []
        for s in snaps {
            let key = item(url: s.url, number: s.number)
            guard ciSharedCommented[key] != s.headSha, let body = CIRead.sharedComment(s),
                  let root = root(ofItem: key), !root.isGitLab else { continue }
            do {
                let mine = try await AutofixMonitor.commentBodies(root: root, number: s.number,
                                                                  by: try await signedInLogin(root))
                if !CIRead.sharedPosted(head: s.headSha, bodies: mine) {
                    _ = try await GH.run(["pr", "comment", "\(s.number)", "-R", root.slug, "--body", body])
                    AuditLog.log("auto", "ci-shared", "Commented on \(itemLabel(key)) that the checks failing "
                                 + "at \(s.headSha.prefix(7)) fail on \(s.baseRef) too")
                    refreshAudit()
                }
                ciSharedCommented[key] = s.headSha
                read.append(root)
            } catch {
                failed.append((root, error))
            }
        }
        let failedKeys = Set(failed.map(\.root.key))
        noteRootsRead(Store.ciSharedRead, read: read.filter { !failedKeys.contains($0.key) }, failed: failed)
    }

    /// The `what` the `!Diplomat` comment reads are logged under (`noteRootsRead`).
    private static let diplomatCommentsRead = "!Diplomat comments"

    /// Each root on its own `CommandMark`, so one root's failed read holds back that root
    /// alone: it keeps its mark and is logged, never failed as a poll. A root with no mark
    /// reads back `diplomatCommentsLookbackDays` (`CommandMark.unread`). A command found
    /// but not taken holds the mark at it (`Commands.advance`'s `deferred`), so a later
    /// read still returns it. Each command queued gets 👀 (`reactToCommands`), which later
    /// reads skip.
    ///
    /// Not private: the queue self-test drives it with a stubbed gh, and `clock` in place of
    /// each root's read time.
    func pollDiplomatComments(_ polled: [PRRef.LocalRepo], clock: Date? = nil) async {
        guard diplomatCommentsEnabled else { return }
        if rootsResolved {
            let current: Set<String> = Set(roots.map(\.key))
            let kept: [String: CommandMark] = diplomatCommentMarks.filter { current.contains($0.key) }
            if kept.count != diplomatCommentMarks.count { diplomatCommentMarks = kept }
        }
        var read: [PRRef.LocalRepo] = []
        var failed: [(root: PRRef.LocalRepo, error: Error)] = []
        for root in polled {
            let now = clock ?? Date()
            let mark: CommandMark = diplomatCommentMarks[root.key] ?? .unread
            let me: String
            let page: CommandRead.Page
            do {
                me = try await signedInLogin(root)
                page = try await AutofixMonitor.fetchDiplomatComments(
                    root: root, me: me,
                    since: Commands.windowStart(mark, now: now, days: diplomatCommentsLookbackDays))
            } catch {
                failed.append((root, error))
                continue
            }
            // Switched off while that ran: nothing more is queued.
            guard diplomatCommentsEnabled else { return }
            read.append(root)
            let found: [ForgeComment] = Commands.scan(page.comments, me: me, mark: mark, now: now,
                                                      days: diplomatCommentsLookbackDays)
            let put = queueDiplomatComments(found, root: root)
            let takenIDs: Set<String> = Set(put.taken.map(\.id))
            let deferred: [ForgeComment] = found.filter { !takenIDs.contains($0.id) }
            diplomatCommentMarks[root.key] = Commands.advance(mark, taken: put.taken, now: now,
                                                              heldAt: page.heldAt, deferred: deferred)
            // After the mark, so a slow or failing reaction costs no ask and no mark.
            await reactToCommands(put.queued, root: root)
        }
        noteRootsRead(Store.diplomatCommentsRead, read: read, failed: failed)
    }

    /// Who may command the agents in `root`: the forge's signed-in account, never
    /// `usernameOverride`, which can name anyone. Throws while unknown.
    private func signedInLogin(_ root: PRRef.LocalRepo) async throws -> String {
        guard !root.isGitLab else { return try await me(for: root) }
        guard !me.isEmpty else { throw GHError.unanswered(Store.githubLoginUnknown) }
        return me
    }

    /// `c`'s ask in `root`. No author: the operator's own ask has no one to ban.
    private func commandAsk(_ c: ForgeComment, root: PRRef.LocalRepo) -> RequestedWork {
        RequestedWork(number: c.number, url: c.itemURL, author: "",
                      config: .command(CommandConfig(comment: c)), repo: root.key)
    }

    /// Queue `found`, `root`'s commands (`Commands.scan`). One ask per item: a comment on an
    /// item whose ask waits is added to it, so one agent handles them all, in order. One
    /// whose ask is starting, or carried by the network, would miss the prompt already sent:
    /// it is not taken, and a later poll offers it again. `taken` is what is in an ask now,
    /// `queued` what this call put there.
    ///
    /// Not private: the queue self-test drives it.
    @discardableResult
    func queueDiplomatComments(_ found: [ForgeComment], root: PRRef.LocalRepo)
        -> (taken: [ForgeComment], queued: [ForgeComment]) {
        let starting: Set<String> = Set(startingTasks.map(\.id))
        var taken: [ForgeComment] = []
        var queued: [ForgeComment] = []
        for c in found {
            let ask: RequestedWork = commandAsk(c, root: root)
            let key: String = ask.key
            guard !starting.contains(key) else { continue }
            let what = "!Diplomat comment on \(itemLabel(ask.item))"
            guard let at = requestedWork.firstIndex(where: { $0.key == key }) else {
                requestOne(ask)
                AuditLog.log("auto", ask.config.action, "\(what) - queued: \(c.url)")
                taken.append(c)
                queued.append(c)
                continue
            }
            let held: RequestedWork = requestedWork[at]
            guard held.offered.isEmpty, case .command(let cfg) = held.config else { continue }
            taken.append(c)
            let next: CommandConfig = cfg.adding(c)
            guard next != cfg else { continue }
            let added = RequestedWork(number: held.number, url: held.url, author: held.author,
                                      config: .command(next), repo: held.repo)
            requestedWork[at] = added
            publishRequested([added])
            AuditLog.log("auto", ask.config.action, "\(what) - added to the queued ask: \(c.url)")
            queued.append(c)
        }
        if !queued.isEmpty { refreshAudit() }
        return (taken, queued)
    }

    /// Put 👀 on each of `queued`: what tells the operator, and every later read, that an
    /// agent took it. Best effort: a failure is said in the feed and never retried, its ask
    /// and mark standing; only this machine's `seen` then keeps it from being queued again.
    private func reactToCommands(_ queued: [ForgeComment], root: PRRef.LocalRepo) async {
        var said = false
        for c in queued {
            do {
                try await AutofixMonitor.reactToCommand(root: root, comment: c)
            } catch {
                let ask: RequestedWork = commandAsk(c, root: root)
                let why = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                AuditLog.log("auto", ask.config.action, "!Diplomat comment on \(itemLabel(ask.item)) - "
                             + "queued, but 👀 could not be added: \(why.prefix(120))")
                said = true
            }
        }
        if said { refreshAudit() }
    }

    // MARK: the operator's own Slack asks

    /// Stands in for `SlackAsks.markTaken` in a self-test. Headless without one, no mark
    /// is attempted: a self-test must never reach Slack.
    static var slackAskMarker: ((SlackAsk) -> [String])?

    /// Queue the asks a Comms tick found (`SlackAsks.scan`), each in the root of the
    /// repository it names (the primary's when that is no root). One joins a waiting ask
    /// of its conversation, so one agent reads them all; any other is an ask of its own.
    ///
    /// Not private: the Comms self-test drives it.
    func queueSlackAsks(_ asks: [SlackAsk]) {
        let starting: Set<String> = Set(startingTasks.map(\.id))
        var changed = false
        for ask in asks {
            let root: PRRef.LocalRepo? = Store.commsRoot("\(ask.owner)/\(ask.repo)") ?? roots.first
            let link: String = ask.messages.first?.permalink ?? ""
            if let at = requestedWork.firstIndex(where: { held in
                guard held.offered.isEmpty, !starting.contains(held.key),
                      case .slack(let cfg) = held.config else { return false }
                return cfg.conversation == ask.conversation
            }), case .slack(let cfg) = requestedWork[at].config {
                let held: RequestedWork = requestedWork[at]
                let added = RequestedWork(number: held.number, url: held.url, author: "",
                                          config: .slack(cfg.adding(ask)), repo: held.repo)
                requestedWork[at] = added
                publishRequested([added])
                AuditLog.log("auto", AgentTaskQueue.slackAction,
                             "\(cfg.label) - your Slack ask added to it: \(link)")
            } else {
                let work = RequestedWork(number: ask.number, url: link, author: "",
                                         config: .slack(ask), repo: root?.key ?? "")
                requestOne(work)
                AuditLog.log("auto", AgentTaskQueue.slackAction, "\(ask.label) - your Slack ask queued: \(link)")
            }
            changed = true
        }
        if changed { refreshAudit() }
    }

    /// Once an ask's agent starts, mark its messages taken in Slack, off the main actor; a
    /// mark that fails is said in the feed and not tried again, the ask's messages staying
    /// `asked` on this machine alone.
    ///
    /// Not private: the Comms self-test drives it.
    func slackAskStarted(_ entry: QueuedAgentTask, _ outcome: DispatchOutcome) {
        guard outcome.didSpawn,
              case .slack(let ask)? = requestedWork.first(where: { $0.key == entry.id })?.config else { return }
        let marker: ((SlackAsk) -> [String])?
        if let stub = Store.slackAskMarker {
            marker = stub
        } else {
            marker = Headless.active ? nil : { SlackAsks.markTaken($0) }
        }
        guard let marker else { return }
        Task { [weak self] in
            let failed: [String] = await Task.detached(priority: .utility) { marker(ask) }.value
            guard let self, !failed.isEmpty else { return }
            for why in failed {
                AuditLog.log("auto", AgentTaskQueue.slackAction, "\(ask.label) started, but \(why)")
            }
            self.refreshAudit()
        }
    }

    /// PRs that request MY review: dispatch a review whenever I OWE
    /// one — i.e. the latest "review requested from me" is newer than my last review of
    /// that PR. Robust to re-requests (a fresh request re-qualifies even after I reviewed
    /// once) and does NOT depend on observing a "request removed" transition, which a
    /// re-request can slip past.
    ///
    /// Crucially, the local "we dispatched an agent" record no longer suppresses a review
    /// *forever*: a dispatched agent can die, hit an API error, or have its window closed
    /// without ever leaving a review, in which case GitHub still shows the review owed and
    /// no agent is running — an *unaddressed* review. `ReviewReconcile` re-dispatches those
    /// as soon as it's possible (no in-flight agent, retry backoff elapsed), so a slip
    /// never leaves a review permanently unanswered.
    ///
    /// `complete` is false while a root failed to resolve or to be read this cycle. A
    /// concluded record is kept only while the pass sees its request owed, so the
    /// records of repos no root read is a checkout of are then all kept
    /// (`retainedReviewReqAttempts`). A read that fails in every root is a poll failure.
    private func pollReviewRequests(_ polled: [PRRef.LocalRepo], complete: Bool) async {
        var reqs: [AutofixMonitor.ReviewRequest] = []
        var read: [PRRef.LocalRepo] = []
        var failed: [(root: PRRef.LocalRepo, error: Error)] = []
        for root in polled {
            do {
                // Only pull changed-file paths (a big slice of the query cost) when
                // auto-approvals are on; they're only used to gate the verdict, which is
                // off by default.
                reqs += try await AutofixMonitor.fetchReviewRequests(
                    root: root, me: try await me(for: root),
                    includeFiles: autoApproveEnabled)
                read.append(root)
            } catch {
                failed.append((root, error))
            }
        }
        if read.isEmpty, let first = failed.first {
            notePollFailure(first.error)
            return
        }
        noteRootsRead(Store.reviewRequestsRead, read: read, failed: failed)
        heldKeys.formUnion(failed.map { $0.root.key })
        let bans = BanList.readFile()
        let banned = BanList.read(bans)
        let now = Date()
        let prior = loadReviewReqAttempts()
        // An author outside the allowlist is dropped here rather than carried down as a
        // decision the way a ban is, because there is nothing further to say about them:
        // the ledger, the backoff ladder and the "owed" count all describe work this
        // machine intends to do, and it does not intend to do this. The dispatch gate
        // still answers for the same author, for the row a queue was already holding.
        let allowlist = reviewAllowlist
        let owed = reqs.filter {
            $0.oweReview && AuthorAllowlist.allows($0.author, in: allowlist)
        }
        // Before dispatching, so the ledger has a queue instant to measure the
        // time-to-start against. A banned author's request is owed by GitHub's
        // reckoning but will never be dispatched, so it is left out — counting it
        // would show a review pending forever that nothing is meant to pick up. While the
        // list cannot be read, the last one read stands in for it.
        let standing = bans.isUnreadable ? bannedAuthors : banned
        TelemetryLog.observeOwed(
            kind: AutofixWork.kindReviewReq, duty: "review",
            owed: Dictionary(owed.filter { !BanList.isBanned($0.author, in: standing) }.map {
                (AutofixWork.ledgerKey(kind: AutofixWork.kindReviewReq,
                                       prURL: $0.url, headSha: $0.headSha), $0.number)
            }, uniquingKeysWith: { first, _ in first }))
        var concluded: Set<String> = []
        var dispatched: [String: ReviewAttempt] = [:]
        for r in owed {
            let key = item(url: r.url, number: r.number)
            let stamp = AttemptStamp.reviewRequest(r)
            // An unreadable list reads as empty here; the dispatch gate queues the
            // request, held.
            let decision = ReviewReconcile.decide(
                prior: prior[key], stamp: stamp, inFlight: await inFlight(key),
                banned: BanList.isBanned(r.author, in: banned), now: now)
            switch decision {
            case .skipBanned, .skipInFlight, .skipCoolingDown, .skipExhausted:
                continue
            case .skipConcluded:
                concluded.insert(key)
            case .dispatch(let attemptNumber):
                // Record the attempt (start the retry backoff) only if an agent actually
                // launched — a transient spawn failure should retry next tick, not sit out
                // a 5m–3h cooldown while the review stays unanswered.
                if await dispatchReviewRequest(r, attemptNumber: attemptNumber) {
                    dispatched[key] = ReviewAttempt(requestedAt: stamp, lastDispatchedAt: now,
                                                    attempts: attemptNumber)
                }
            }
        }
        // Onto the records as they stand now, not as this pass read them: the awaits above
        // let a retirement conclude a request, or the queue record a dispatch, meanwhile.
        // Aged-out records are dropped so the store can't grow unbounded and a real future
        // re-request is fresh (`ReviewReconcile.retained`).
        let attempts = Store.retainedReviewReqAttempts(
            loadReviewReqAttempts().merging(dispatched) { _, new in new },
            owed: Dictionary(owed.map { (item(url: $0.url, number: $0.number),
                                         AttemptStamp.reviewRequest($0)) },
                             uniquingKeysWith: { first, _ in first }),
            polled: read, complete: complete && failed.isEmpty, now: now)
        saveReviewReqAttempts(attempts)
        // Reviews still owed with no agent on them AFTER this poll — the ones a freshly
        // spawned agent didn't cover (cooling down between retries, or a spawn that failed).
        // Excludes banned authors, which we never auto-review, and requests a run concluded,
        // so it stands while the list cannot be read.
        guard !bans.isUnreadable else { return }
        var unaddressed = 0
        for r in owed where !BanList.isBanned(r.author, in: banned) {
            let key = item(url: r.url, number: r.number)
            if !concluded.contains(key), await !inFlight(key) { unaddressed += 1 }
        }
        unaddressedReviews = unaddressed
    }

    /// The review-request records a poll of `polled` keeps (`ReviewReconcile.retained`,
    /// `owed` being what those roots owe). While a root path fails to resolve or a root
    /// fails to be read (`complete` false), every record outside `polled` is kept too: its
    /// root may be that one, and dropping a concluded record reviews its PR again.
    /// Not private: the queue self-test drives it, a headless Store persisting no records.
    nonisolated static func retainedReviewReqAttempts(
        _ attempts: [String: ReviewAttempt], owed: [String: String],
        polled: [PRRef.LocalRepo], complete: Bool, now: Date
    ) -> [String: ReviewAttempt] {
        let kept = ReviewReconcile.retained(attempts, owed: owed, now: now)
        guard !complete else { return kept }
        let read = Set(polled.map(\.key))
        return attempts.filter { key, _ in
            kept[key] != nil || PRRef.splitItemKey(key).map { !read.contains($0.root) } == true
        }
    }

    /// Re-read the prompt-injection ban list (cheap local file). Publishes on change, and
    /// while `notifyBans` is on posts a notification for each ban not seen by an earlier
    /// read: a new login, or a repeat offence (a new `at`). An unreadable list leaves the
    /// last read standing, and the feed says so once per spell.
    func refreshBanList() {
        let file = BanList.readFile()
        if file.isUnreadable != banListUnreadable {
            banListUnreadable = file.isUnreadable
            if file.isUnreadable {
                AuditLog.log("auto", "warn", BanList.unreadNote)
                refreshAudit()
            }
        }
        guard !file.isUnreadable else { return }
        let next = BanList.read(file)
        let keys = next.map { "\($0.login.lowercased())@\($0.at ?? "")" }
        if notifyBans, let seen = bansSeen {
            for (ban, key) in zip(next, keys)
            where !seen.contains(key) && !bansUnannounced.contains(ban.login.lowercased()) {
                Notifier.postBan(ban)
            }
        }
        bansSeen = Set(keys)
        if next != bannedAuthors { bannedAuthors = next }
    }
    /// Re-read the audit log's tail. The file IO runs off-main (the log grows without
    /// bound, and this fires on the 8s panel poll); publishes on change.
    func refreshAudit() {
        Task { [weak self] in
            let next = await Task.detached(priority: .utility) { AuditLog.read() }.value
            guard let self else { return }
            if next != self.auditEntries { self.auditEntries = next }
        }
    }
    /// Remove a ban (the UI's un-ban button) and refresh. The daemon round-trip
    /// (curl over the unix socket, up to 5s against a wedged daemon) runs off-main
    /// so the panel can't freeze. When the daemon handled the unban it also wrote
    /// the audit entry - don't double-log.
    func unban(_ login: String) {
        Task { [weak self] in
            let done = await Task.detached(priority: .userInitiated) {
                BanList.unban(login)
            }.value
            guard let self else { return }
            switch done {
            case .file: AuditLog.log("panel", "unban", "Un-banned @\(login)")
            case .failed(let why): self.error = "Could not un-ban @\(login): \(why)"
            case .daemon, .notBanned: break
            }
            self.refreshAudit()
            self.refreshBanList()
        }
    }

    /// Does this PR already have an agent, for the monitors' dedup?
    ///
    /// Every state that is not over counts, including one waiting at its prompt (that
    /// session holds the PR's context) and one nothing is known about — releasing a PR on
    /// missing evidence is how two agents end up on it. A released agent does not: its
    /// run ended.
    func inFlight(_ item: String) async -> Bool {
        if pinnedInFlight.contains(item) { return true }
        return await agentTick().tick.inFlight(item: item)
    }

    /// How many bays of this device's cap the last tick found held, published so the panel
    /// can draw the free slots without resolving again.
    @Published private(set) var autoTasksMeasured = 0

    /// Re-resolve for the display alone, and act on what it finds.
    ///
    /// The panel calls it on its own tick, including the ticks where nothing is registered:
    /// an agent can be alive with no record behind it (one this applet never spawned), and
    /// that is exactly when a wrongly-drawn free bay would be most misleading.
    ///
    /// A settle already under way is left to finish; the next tick asks again.
    func refreshAutoTaskCount() async {
        guard settleInFlight == nil else { return }
        await settleAgents()
    }

    /// Pin the measurement, for headless self-tests only. The real one reads `ps` on
    /// whatever machine is running the test, so an assertion about free slots would
    /// otherwise pass or fail on how many agents the developer happens to have open.
    func pinAutoTasksMeasured(_ n: Int) {
        guard Headless.active else { return }
        autoTasksMeasured = n
    }

    /// Pin the rows, for headless snapshots only. Resolved for real, a render would
    /// draw whichever of the developer's own agents and terminals happen to be up when
    /// the picture is taken.
    func pinAgentRows(_ rows: [AgentRow]) {
        guard Headless.active else { return }
        agentRows = rows
    }

    /// Items `inFlight` answers taken, for headless runs only: a pinned row is drawn,
    /// not booked, so the tick the dedup reads has no run on its PR.
    func pinInFlight(_ items: Set<String>) {
        guard Headless.active else { return }
        pinnedInFlight = items
    }
    private var pinnedInFlight: Set<String> = []

    /// Drive `publish` over a tick a self-test composed itself.
    ///
    /// `pinAgentRows` above assigns the list directly, which is what a render needs and
    /// is also why no render covers `publish`: the filter that keeps an ended run off the
    /// panel is on a path the one artefact CI inspects never takes. This is the way in
    /// for the check that does (`PublishTest`).
    func publishForSelfTest(_ pass: AgentPass) {
        guard Headless.active else { return }
        publish(pass)
    }

    /// Slots of this device's cap with nothing in them, as the panel draws them.
    ///
    /// Work that is starting holds one. Its spawn has not registered anywhere yet, but the
    /// bay is spoken for — and drawn as free it would put a row that is launching next to
    /// the empty slot it is launching into, which is one row more than the cap allows. So
    /// does a running rating, which no tick measures.
    var freeAutoSlots: Int {
        AgentTaskQueue.freeSlots(limit: autoTaskLimit,
                                 running: autoTasksMeasured + startingTasks.count + pipelineRateRuns.count)
    }

    /// Whether the "deferring auto work" note has been logged for the current
    /// at-capacity episode, the current out-of-budget one, the current low-disk one and
    /// the current low-memory one. A flag each: a machine can saturate and drain several
    /// times over inside a single spell of having nothing left to spend, and each episode
    /// is worth one line of its own.
    private var capacityLogged = false
    /// Per currency (`AutoBudget.inClaude`).
    private var budgetLogged = Set<Bool>()
    private var diskLogged = false
    private var memoryLogged = false

    /// The free space of whichever volume an agent here runs out of first: a repo root
    /// its worktree goes in, or the `~/.diplomat` tree beside the tool caches.
    nonisolated static func agentDisk() -> DiskFloor.Reading? {
        let home = PrivateFiles.home
        return DiskFloor.lowest(of: RepoPaths.roots.map(\.path)
                                    + [home.appendingPathComponent(".diplomat").path])
    }

    /// Note that automatic work is being held for want of disk — once per episode,
    /// like `logAtCapacity`, and cleared by the first dispatch that finds the disk
    /// above its floor again.
    private func logLowDisk(_ disk: DiskFloor.Reading?) {
        guard !diskLogged, let disk else { return }
        diskLogged = true
        AuditLog.log("auto", "low-disk", "Deferring auto work — " + DiskFloor.describe(disk))
        refreshAudit()
    }

    /// The same for memory.
    private func logLowMemory(_ memory: MemoryFloor.Reading?) {
        guard !memoryLogged, let memory else { return }
        memoryLogged = true
        AuditLog.log("auto", "low-memory", "Deferring auto work — " + MemoryFloor.describe(memory))
        refreshAudit()
    }

    /// Whether the run book refused its last write (a full disk): one feed line when it
    /// stops saving, one when a write lands again. Every write to the book reports here.
    /// No retry needed, since each tick re-derives its writes from the book. Python twin:
    /// `Store._write_book`.
    private var bookUnsaved = false

    /// Whether the write landed. Only `.written` ends a spell of `.failed`: `.unchanged`
    /// touched no disk.
    @discardableResult
    func bookWritten(_ w: AgentRegistry.BookWrite) -> Bool {
        if w == .failed, !bookUnsaved {
            bookUnsaved = true
            AuditLog.log("auto", "warn",
                         "Can't write the agent run book — runs are not booked or retired until it saves")
            refreshAudit()
        } else if w == .written, bookUnsaved {
            bookUnsaved = false
            AuditLog.log("auto", "poll-recovered", "Agent run book saving again")
            refreshAudit()
        }
        return w != .failed
    }

    /// Note that automatic work is being held for want of budget — once per episode,
    /// like `logAtCapacity`, and cleared the moment a dispatch in its currency finds room
    /// again. Without that, a machine sitting under its floor would write one of these per
    /// owed PR per poll, for hours.
    private func logUnaffordable(_ budget: AgentDispatchGate.Budget, claude: Bool) {
        guard budgetLogged.insert(claude).inserted else { return }
        AuditLog.log("auto", "no-budget",
                     "Deferring auto work — " + AutoBudget.shortfall(budget))
        refreshAudit()
    }

    /// Note that automatic work is being held back — once per episode, not once per
    /// PR per poll. Cleared the moment a dispatch finds room again, so the feed gets
    /// one line when the device saturates and another when it drains.
    private func logAtCapacity() {
        guard !capacityLogged else { return }
        capacityLogged = true
        let limit = autoTaskLimit
        AuditLog.log("auto", "at-capacity",
                     "Deferring auto work — this machine already runs its cap of "
                     + "\(limit) automatic task\(limit == 1 ? "" : "s")")
        refreshAudit()
    }

    /// The `ReviewAttempt.requestedAt` stamp each monitor files its dispatches
    /// under. The review-thread reconciler has no GitHub timestamp to use — the PR
    /// simply is or isn't in the state it watches — so a constant stands in. A conflict
    /// fix is filed under the head sha `dispatchConflictFix` is handed.
    ///
    /// Single-sourced because two places write the same stamp: the reconciler when it
    /// dispatches, and the queue when it runs a dispatch the cap deferred
    /// (`AgentJob.attemptStamp`). Two spellings of "unresolved" would
    /// not fail anything loudly — `ReviewReconcile` would just read the queue's
    /// record as a *different* request and hold the retry for the 1h re-request
    /// cooldown instead of the 5m→3h ladder.
    enum AttemptStamp {
        static let unresolvedReview = "unresolved"
        /// A review request has a real timestamp; `"-"` is the unknown-stamp
        /// sentinel `ReviewReconcile` already documents.
        static func reviewRequest(_ r: AutofixMonitor.ReviewRequest) -> String {
            r.requestedAt ?? "-"
        }
        /// Failing CI is owed per head: a push is a new request.
        static func failingCI(_ s: PRSnapshot) -> String { s.headSha }
    }

    // MARK: - The queue behind the cap
    //
    // A refusal writes no attempt record, so every poll re-offers whatever GitHub
    // still owes: that is where the queue's contents come from, and why nothing here
    // is a second copy of monitor state. What the queue adds is a list the panel can
    // show and the operator can arrange, drained in THEIR order at the top of a cycle,
    // before the monitors go looking for more.
    //
    // The dispatch gate's holds put work here: the device's cap, a switched-off
    // monitor, a switched-off queue, low disk, the budget, an unreadable ban list, and
    // a network that does not take automatic work. The cap holds work it has no slot
    // for, and the drain releases it as slots free. A switched-off monitor holds its
    // own work indefinitely: it is queued so the panel can show what the PRs owe, and
    // only a click ("execute now"), a Comms ping that asks for it, or the toggle coming
    // back on starts it.

    /// Remember one held job as a queued task. Called from the single
    /// dispatch gate, so every deferral is queued exactly once however it was
    /// triggered — the my-PR reconcilers, the review-request monitor, or the review
    /// edge-trigger.
    ///
    /// A second offer of the same key within one poll replaces the first: the
    /// reconcilers run after the edge-trigger and carry the backoff-aware attempt
    /// number, so theirs is the job that should run.
    private func stageQueued(_ job: AgentJob, attemptNumber: Int) {
        // Only PR-scoped work with a monitor behind it is queued by a REFUSAL: a task
        // nothing can name is one the next poll cannot recognise as the same one, and a
        // task no monitor owns is one nothing would re-offer from here — so the refusal
        // would be the only record of it, and a poll that never happened would lose it.
        // (Every PR monitor's find is both. Work the operator or the Pipeline asked
        // for is re-offered from the list that remembers the ask instead —
        // `offerRequestedWork`. A wizard click owns no monitor; when an unreadable ban
        // list refuses one, its panel says so.)
        guard let item = job.item, let counter = job.counter, counter != .pipeline
        else { return }
        let entry = QueuedAgentTask(
            id: AgentTaskQueue.key(auditAction: job.auditAction, item: item),
            job: job, attemptNumber: attemptNumber)
        if let i = stagedQueue.firstIndex(where: { $0.id == entry.id }) {
            stagedQueue[i] = entry
        } else {
            stagedQueue.append(entry)
        }
    }

    /// Publish this poll's deferrals as the queue, arranged by the operator's saved
    /// order. Called only after a fully successful cycle — see `stagedQueue`.
    ///
    /// Not private: `QueueTest` commits a cycle directly, which is the only way to
    /// exercise this without a live GitHub fetch.
    ///
    /// Committing also ENDS the cycle. Leaving the staging behind would carry this
    /// poll's offers into the next one, where they would read as work still owed —
    /// so a task would never leave the queue once it entered.
    func commitQueue() {
        var staged = stagedQueue + commsKeptAdopted(offered: stagedQueue)
        // A root whose read failed offered nothing this cycle; its rows stand.
        let offered = Set(staged.map(\.id))
        staged += (queuedTasks + startingTasks).filter { entry in
            !offered.contains(entry.id) && entry.job.item.map(inUnreadRoot) == true
        }
        stagedQueue = []
        let ordered = arrangement(staged.map(\.id))
        queuedTaskOrder = ordered
        // Work already starting can still be offered — the attempt record that stops it
        // being offered is written when its spawn answers — so a poll landing mid-
        // dispatch would draw it a second time, back in the queue it just left.
        let starting = Set(startingTasks.map(\.id))
        unofferedStarting = starting.subtracting(staged.map(\.id))
        queuedTasks = ordered.compactMap { id in
            starting.contains(id) ? nil : staged.first { $0.id == id }
        }
        let waiting = Set(staged.map(\.job.label))
        forgetJobRefusals { waiting.contains($0) }
    }

    /// `keys` in the operator's saved order, with the work starting kept in its place: a
    /// start that fails is re-offered, and dropping its key would send it to the back.
    private func arrangement(_ keys: [String]) -> [String] {
        AgentTaskQueue.order(offered: keys + startingTasks.map(\.id), saved: queuedTaskOrder)
    }

    func forgetJobRefusals(keeping keep: (String) -> Bool) {
        let kept = networkJobRefusals.filter { keep($0.key) }
        if kept != networkJobRefusals { networkJobRefusals = kept }
    }

    /// Run the queue down into whatever room this device has, in the operator's
    /// order. This is what makes the drag order mean anything: it runs at the TOP of
    /// a poll, before the monitors offer their own finds, so a slot that freed since
    /// the last cycle goes to the work already waiting for it rather than to whatever
    /// this poll's fetch happens to list first.
    ///
    /// The list is re-checked against `snaps` — this cycle's read of my PRs — and
    /// against `closed`, the PRs that have left the open state, before any of it is
    /// run: a queued task carries the verdict of the poll that staged it, which is as
    /// old as a whole poll period by the time a bay frees, and what filled that bay in
    /// the meantime was an agent working one of these same branches — or the author,
    /// landing the PR. Work the fetch no longer owes, and work on a PR that is no
    /// longer there to work on, leaves the list instead of spawning
    /// (`AgentTaskQueue.stillOwed`).
    ///
    /// That pass covers the whole queue, not the part the drain reaches: a row
    /// standing for work somebody already did is wrong on the panel exactly as it is
    /// wrong to start, and it is the rows of a machine with no room — which returns
    /// below on its first entry — that sit there longest.
    ///
    /// Capacity is re-counted per task because each spawn fills a slot. A spawn
    /// failure holds every later task that would open a terminal here: it means terminal
    /// automation is broken, not that this one task was unlucky (bar a prompt that lost
    /// an asset, which is that task's own), and each entry is taken off the list before
    /// it is tried — so walking the whole queue into the same failure would clear the
    /// panel of every queued row at once, for a reason none of them caused. An offer to
    /// the network and a rating open none, and go on. With the network on, a rating, a
    /// Slack ask or a cleanup still runs here (`offersToNetwork`), so the cap, the budget,
    /// the disk or memory holding one holds only those after it, and a silent daemon only
    /// the rest.
    ///
    /// A task in a repo outside `read` (the roots this cycle read, by default every
    /// root) is neither priced nor started: nothing this cycle speaks for it, and a root
    /// just taken out of Settings is no longer the operator's to work. Nor is a review
    /// request in a root whose last read of review requests failed. This cycle's commit
    /// keeps or drops its row (`commitQueue`).
    ///
    /// Not private: the refresh pass is what `QueueTest` drives. It runs before the
    /// capacity guard and starts nothing by itself, so a self-test at capacity — the
    /// state that whole test sets up — exercises it without a spawn.
    func drainQueuedTasks(snaps: [PRSnapshot], closed: Set<String>,
                          read: [PRRef.LocalRepo]? = nil) async {
        let polled = Set((read ?? roots).map(\.key))
        func outside(_ entry: QueuedAgentTask) -> Bool {
            guard let key = Store.queuedItemRoot(entry.id)?.lowercased() else {
                return queuedRootGone(entry.id)
            }
            return !polled.contains(key)
                || (entry.job.auditAction == "review-req"
                    && rootsUnread.contains("\(Store.reviewRequestsRead):\(key)"))
        }
        let conflicting = AgentTaskQueue.conflicting(snaps, roots: roots)
        let failingCI = AgentTaskQueue.failingCI(snaps)
        let owingReply = Set(snaps.filter { $0.threadsIOwe > 0 }.compactMap(\.item))
        // Dropped here rather than left for this cycle's commit to omit: the commit is
        // the far side of two monitor runs, and a row already known to be answered
        // should not be sitting in the list underneath them, one "execute now" away
        // from spawning. Paused work is swept too — a switched-off monitor's row is
        // still a claim about what the PR owes.
        //
        // A task with no PR number stands, which is every ask but a review or a PR's
        // `!Diplomat` ask. A fix is numbered in the issue space, and pricing issue #421
        // against the PRs closed this cycle would retire it for something that happened
        // to the PR of the same number.
        let answered = queuedTasks.filter { entry in
            guard let item = entry.job.item, !outside(entry) else { return false }
            return !AgentTaskQueue.stillOwed(auditAction: entry.job.auditAction,
                                             item: item,
                                             conflicting: conflicting,
                                             failingCI: failingCI,
                                             owingReply: owingReply,
                                             closed: closed)
        }
        for entry in answered {
            // An ask outlives its row by design — the row is rebuilt from it on every
            // poll — so it has to be forgotten as well as dropped, or this same cycle
            // offers it straight back. Logged because it is the one retirement neither
            // a dispatch nor the operator is behind: a row that vanished in silence
            // reads exactly like the review having run.
            if entry.job.requested {
                forgetRequested(entry.id)
                AuditLog.log("panel", "queue-drop",
                             "\(entry.job.label) — PR no longer open, not run")
            }
            dropQueuedTask(entry.id)
        }
        // Whether the tasks run here (true) or offered to the network (false) have met a
        // refusal every later one of them would meet too, and in which currencies
        // (`AutoBudget.inClaude`) a task run here was refused as unaffordable.
        var stopped = Set<Bool>(), broke = Set<Bool>(), spawnFailed = false
        for entry in drainableTasks {
            let here = !offersToNetwork(entry.job.kind), claude = AutoBudget.inClaude(entry.job)
            let spawns = here && entry.job.kind != AgentTaskQueue.rateAction
            // The list moves under this loop: it awaits a spawn per task and the bay
            // count below, and an "execute now" during either takes its row off the
            // queue and starts it there and then. A row gone by here costs no count; one
            // taken during the count is not dispatched again (`runQueuedTask`).
            guard queuedTasks.contains(where: { $0.id == entry.id }), !outside(entry),
                  !stopped.contains(here), !(here && broke.contains(claude)),
                  !(spawns && spawnFailed) else { continue }
            // A job offered to the network takes no bay of this device's cap.
            if here, await agentTick().tick.capLoad.count + ratingsAndPoolRuns >= autoTaskLimit {
                stopped.insert(here)
                continue
            }
            // Finding room here is what re-arms the saturation notice. The gate's own
            // reset sits behind the capacity measurement this path skips, so without
            // this the feed would carry one `at-capacity` line for an unbounded run of
            // saturate-and-drain episodes instead of one apiece.
            capacityLogged = false
            switch await runQueuedTask(entry, forced: false) {
            case .failed where entry.job.promptFailure == nil:
                guard spawns else { return }  // an offer whose run could not be booked
                spawnFailed = true
            // Every remaining entry run in the same place would be priced against the
            // same windows (one in the same currency), or the same disk or memory, or
            // offered to the same silent daemon, and get the same answer, and this one is
            // back in its place on the list. Draining on would cost a round of refusals to
            // no end. A refusal for the job's own reason moves on to the next.
            case .unaffordable: broke.insert(claude)
            case .lowDisk, .lowMemory, .networkDown: stopped.insert(here)
            default: break
            }
        }
    }

    // MARK: - the work asked for
    //
    // A Review-PRs or Fix-issues sweep is expanded here into one queued task per PR /
    // per issue, rather than handed to a single agent as "review every draft PR of
    // mine" or "fix every open issue". On a repo with fifty of either that agent is
    // fifty jobs in one session: one context, one terminal, one machine, and no way to
    // see where it has got to or to stop it halfway. Split, each item is a row of the
    // Agent-tasks list, gets a bay of the task cap to itself, and runs when the cap
    // has room — behind the monitors' finds, a review ahead of the conflict fixes and an
    // issue fix behind them (`AgentTaskQueue.band`).

    /// The config behind one ask: a review, an issue fix, a Comms investigation, a
    /// Pipeline rating, or the operator's `!Diplomat` comments on one item.
    ///
    /// Everything downstream reads an ask through `action` / `noun` / `depth` /
    /// `buildPrompt`, so the queue, the panel and the drain never branch on which kind
    /// it is — the one place that does is `requestedTask`, where a PR is dedup-able
    /// work and an issue or an investigation is not, and a rating runs no agent.
    enum RequestedConfig: Equatable {
        case review(ReviewConfig)
        case issues(IssueConfig)
        case investigate(InvestigateConfig)
        case rate(RateConfig)
        case command(CommandConfig)
        case slack(SlackAsk)

        /// The queue verb this ask waits under, which is also its `AgentJob.kind`
        /// and the verb its dispatch writes to the activity feed.
        var action: String {
            switch self {
            case .review: return AgentTaskQueue.reviewAction
            case .issues: return AgentTaskQueue.issuesAction
            case .investigate: return AgentTaskQueue.investigateAction
            case .rate: return AgentTaskQueue.rateAction
            case .command(let cfg): return cfg.verb
            case .slack: return AgentTaskQueue.slackAction
            }
        }

        /// What the row calls itself — the wizard's own word for the work.
        var noun: String {
            switch self {
            case .review: return "Review"
            case .issues: return "Issues"
            case .investigate: return "Investigate"
            case .rate: return "Rating"
            case .command: return "!Diplomat"
            case .slack: return "Slack"
            }
        }

        var depth: String {
            switch self {
            case .review(let cfg): return cfg.depth
            case .issues(let cfg): return cfg.depth
            case .investigate: return "slack"
            case .rate, .command, .slack: return ""
            }
        }

        func buildPrompt() -> String {
            switch self {
            case .review(let cfg): return cfg.buildPrompt()
            case .issues(let cfg): return cfg.buildPrompt()
            case .investigate(let cfg): return cfg.buildPrompt()
            case .rate: return ""
            case .command(let cfg): return cfg.buildPrompt()
            case .slack(let cfg): return cfg.buildPrompt()
            }
        }

        /// What `buildPrompt` lets the agent do.
        var allows: AgentJob.Allows {
            switch self {
            case .review(let cfg): return .init(review: cfg)
            case .issues(let cfg): return .init(issues: cfg)
            case .investigate, .rate, .command, .slack: return .init()
            }
        }

        /// Asked for by the pipeline (`applyPipeline`), whose master switch holds it.
        var isPipeline: Bool {
            switch self {
            case .review(let cfg): return cfg.fastTrack == true
            case .issues(let cfg): return cfg.pipeline == true || cfg.linear != nil
            case .investigate, .command, .slack: return false
            case .rate: return true
            }
        }
    }

    /// One PR to review, issue to fix, investigation to run or item to rate that was
    /// asked for, or one of the operator's `!Diplomat` or Slack asks, waiting for a free
    /// slot.
    ///
    /// This is the only work in the queue the applet has to REMEMBER. Everything else
    /// there is a monitor's find, re-derived from GitHub on every poll — but a PR
    /// records nothing about somebody having wanted it reviewed, nor an issue about
    /// somebody having swept it, so if this list is lost the ask is lost with it.
    /// Hence the whole config rather than a number: the prompt for each is assembled
    /// from it when the task is offered, exactly as the wizard would have assembled it
    /// at the moment of the click.
    struct RequestedWork: Codable, Equatable {
        /// The PR number, the issue number, or the Slack ts (`CommsTS`) of an
        /// investigation or of a Slack ask's first message: three numbering spaces, told
        /// apart by the verb in `key` and nowhere else. 0 for a Linear issue's fix or
        /// rating, which `item` names by its identifier instead.
        let number: Int
        let url: String
        /// Whose PR / issue — the pipeline's ban dimension. Empty where the sweep
        /// names nobody (my own PRs, an association scope).
        let author: String
        let config: RequestedConfig
        /// The key (`LocalRepo.key`) of the repo the PR or issue is in, or an investigation
        /// is about, whose root the ask runs in; "" for an investigation stored before asks
        /// named one, which runs in the primary root.
        var repo: String
        /// The network task this ask is offered as; "" while no offer carries it.
        var offered = ""
        /// Asked for by the operator, not by a sync: a fix by the Pipeline screen's Start
        /// fix, a rating by Rate now (`pipelineWithdrawn`).
        var byHand = false
        /// Queued by a Review-PRs or Fix-issues sweep, which sweeping again asks for anew.
        var swept = false
        /// The Pipeline ask the network carries that this one took the place of (`request`),
        /// whose offer a sync that no longer owes it takes back (`withdrawPipelineAsks`).
        /// Dropped once this one is offered, which waits for the Pipeline's run to leave the
        /// book and may reuse its task id. At most one: an array because a struct cannot hold
        /// itself.
        var displaced: [RequestedWork] = []

        /// This ask's identity everywhere it has one: the queued task's id, the row
        /// the panel draws it as, and what `forgetRequested` drops it by.
        var key: String { AgentTaskQueue.key(auditAction: config.action, item: item) }

        /// The item this ask is about, an investigation's Slack ts, or a Linear issue's
        /// `linearItem`.
        var item: String {
            if case .issues(let cfg) = config, let linear = cfg.linear {
                return Store.linearItem(linear.identifier)
            }
            if case .rate = config { return Store.pipelineIdentity(url) }
            if case .slack(let cfg) = config { return cfg.item }
            return config.action == AgentTaskQueue.investigateAction ? String(number)
                : Store.item(url: url, number: number, root: repo)
        }

        /// The row this task wears in the panel and the activity feed, `roots` being how
        /// many repo roots are loaded (`PRRef.itemLabel`). Carries the depth because that
        /// is the choice a sweep is worth re-reading later: the same PR queued from a
        /// `max` sweep and from a `quick` one are different jobs. An investigation's
        /// number is a meaningless Slack ts, so it wears its own label; a rating and a
        /// `!Diplomat` ask have no depth.
        func label(roots: Int) -> String {
            if case .investigate(let cfg) = config { return cfg.label }
            if case .slack(let cfg) = config { return cfg.label }
            if case .rate = config {
                let linear = Store.linearItem("")
                if item.hasPrefix(linear) { return "\(config.noun) · " + item.dropFirst(linear.count) }
                let (key, mr) = Store.pipelineItemKey(item)
                let label = PRRef.itemLabel(item: key, roots: roots)
                return "\(config.noun) · " + (mr ? label.replacingOccurrences(of: "#", with: "!") : label)
            }
            if case .issues(let cfg) = config, let linear = cfg.linear {
                return "\(config.noun) · \(linear.identifier) · \(config.depth)"
            }
            if case .command = config { return "\(config.noun) · \(PRRef.itemLabel(item: item, roots: roots))" }
            return "\(config.noun) · \(PRRef.itemLabel(item: item, roots: roots)) · \(config.depth)"
        }

        var label: String { label(roots: 1) }

        /// The issue's link a fix records on its run: a pipeline fix's is its effect's, which
        /// its attempt record is found by; any other's is built from `repo`, by its key once
        /// its root is gone, so the run stays that repo's.
        func issueLink(in roots: [PRRef.LocalRepo]) -> String {
            if config.isPipeline { return url }
            return (roots.first { $0.key == repo } ?? PRRef.repo(ofKey: repo)).webURL(.issues, number: number)
        }

        private enum CodingKeys: String, CodingKey {
            case number, url, author, action, config, repo, offered, byHand, swept, displaced
        }

        /// `repo` nil reads it off `url`.
        init(number: Int, url: String, author: String, config: RequestedConfig,
             repo: String? = nil, swept: Bool = false) {
            self.number = number
            self.url = url
            self.author = author
            self.config = config
            self.swept = swept
            let named = [AgentTaskQueue.investigateAction, AgentTaskQueue.slackAction].contains(config.action)
                ? nil : PRRef.itemKey(url: url).flatMap(PRRef.splitItemKey)?.root
            self.repo = repo ?? named ?? ""
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            number = try c.decode(Int.self, forKey: .number)
            url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
            author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
            // Absent from a row a single-repo build wrote: `decodeRequestedWork` fills it.
            repo = try c.decodeIfPresent(String.self, forKey: .repo) ?? ""
            offered = try c.decodeIfPresent(String.self, forKey: .offered) ?? ""
            byHand = try c.decodeIfPresent(Bool.self, forKey: .byHand) ?? false
            swept = try c.decodeIfPresent(Bool.self, forKey: .swept) ?? false
            displaced = (try? c.decode(RequestedWork.self, forKey: .displaced)).map { [$0] } ?? []
            // No verb means a row written while this list held reviews alone, whose
            // `config` is the bare `ReviewConfig` it was stored as.
            let action = try c.decodeIfPresent(String.self, forKey: .action)
            if action == AgentTaskQueue.issuesAction {
                config = .issues(try c.decode(IssueConfig.self, forKey: .config))
            } else if action == AgentTaskQueue.investigateAction {
                config = .investigate(try c.decode(InvestigateConfig.self, forKey: .config))
            } else if action == AgentTaskQueue.rateAction {
                config = .rate(try c.decode(RateConfig.self, forKey: .config))
            } else if action == CommandConfig.prKind || action == CommandConfig.issueKind {
                config = .command(try c.decode(CommandConfig.self, forKey: .config))
            } else if action == AgentTaskQueue.slackAction {
                config = .slack(try c.decode(SlackAsk.self, forKey: .config))
            } else {
                config = .review(try c.decode(ReviewConfig.self, forKey: .config))
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(number, forKey: .number)
            try c.encode(url, forKey: .url)
            try c.encode(author, forKey: .author)
            try c.encode(config.action, forKey: .action)
            try c.encode(repo, forKey: .repo)
            if !offered.isEmpty { try c.encode(offered, forKey: .offered) }
            if byHand { try c.encode(byHand, forKey: .byHand) }
            if swept { try c.encode(swept, forKey: .swept) }
            if let held = displaced.first { try c.encode(held, forKey: .displaced) }
            switch config {
            case .review(let cfg): try c.encode(cfg, forKey: .config)
            case .issues(let cfg): try c.encode(cfg, forKey: .config)
            case .investigate(let cfg): try c.encode(cfg, forKey: .config)
            case .rate(let cfg): try c.encode(cfg, forKey: .config)
            case .command(let cfg): try c.encode(cfg, forKey: .config)
            case .slack(let cfg): try c.encode(cfg, forKey: .config)
            }
        }
    }

    /// One stored ask, decoded so that a row which will not read costs only itself.
    ///
    /// Decoding the array whole would make any single bad row empty the list, and the
    /// stored element is an entire `ReviewConfig` / `IssueConfig` — shared types that
    /// gain fields. The first release to add one would silently drop every ask a sweep
    /// left standing, which is the loss this list is persisted to prevent.
    private struct StoredAsk: Decodable {
        let work: RequestedWork?

        init(from decoder: Decoder) throws {
            work = try? decoder.singleValueContainer().decode(RequestedWork.self)
        }
    }

    /// The stored asks. A row a single-repo build wrote names no repo: it reads as its
    /// link's, else as `configured` (the one repo those builds knew). Split from the
    /// defaults read so a self-test can run an ask through a restart's decode: headless,
    /// nothing is written to those defaults.
    static func decodeRequestedWork(_ data: Data?, configured: String) -> [RequestedWork] {
        guard let data, let rows = try? JSONDecoder().decode([StoredAsk].self, from: data)
        else { return [] }
        return rows.compactMap(\.work).map { ask in
            guard ask.repo.isEmpty, ask.config.action != AgentTaskQueue.investigateAction,
                  ask.config.action != AgentTaskQueue.slackAction
            else { return ask }
            var legacy = ask
            legacy.repo = PRRef.itemKey(url: ask.url).flatMap(PRRef.splitItemKey)?.root
                ?? configured.lowercased()
            return legacy
        }
    }

    /// Queue one review per PR `cfg` sweeps (`requestSweep`).
    ///
    /// The PRs come from the panel's own last fetch rather than a fresh one: it is the
    /// list the operator was looking at when they pressed the button, which is the list
    /// they meant. One that merges or closes before its turn comes is dropped by the
    /// drain (`AgentTaskQueue.stillOwed`); one the sweep should not have caught in the
    /// first place is what **cancel** is for.
    @discardableResult
    func requestReviewSweep(_ cfg: ReviewConfig) -> (queued: Int, already: Int, lost: String?) {
        let targets = Filters.sweptPRs(prs, author: cfg.sweepAuthor,
                                       includeDrafts: cfg.includeDrafts,
                                       includeReady: cfg.includeReady)
        return requestSweep(targets.map { pr in
            RequestedWork(number: pr.number, url: pr.url,
                          // The ban dimension, and only someone else's PR has one.
                          author: cfg.disposition == .theirs ? pr.author : "",
                          config: .review(cfg.forPR(pr.number)), swept: true)
        })
    }

    /// Queue one fix per issue `cfg` sweeps (`requestSweep`).
    ///
    /// The issues come from the panel's own last fetch, for the same reason the PRs
    /// above do. What the drain cannot do for these is retire them: the monitor poll
    /// reads PRs, so nothing there notices an issue closing under a waiting ask. The
    /// swept prompt covers it instead — it re-reads the issue's state and stops if it
    /// has been dealt with since — and **cancel** is the way out of an ask the sweep
    /// should not have caught.
    @discardableResult
    func requestIssueSweep(_ cfg: IssueConfig) -> (queued: Int, already: Int, lost: String?) {
        let targets = Filters.sweptIssues(issues, target: cfg.target,
                                          author: cfg.sweepAuthor,
                                          unassignedOnly: cfg.unassignedOnly)
        return requestSweep(targets.map { issue in
            RequestedWork(number: issue.number, url: issue.url,
                          // The ban dimension. Only a scope that names one person has
                          // one, matching the login the wizard would ban-check.
                          author: cfg.target == .someone ? issue.author : "",
                          config: .issues(cfg.forIssue(issue.number)), swept: true)
        })
    }

    /// `request` for a sweep: `(queued, already)`, or nothing queued and the first asset
    /// load its prompts lost. They are built before any ask is stored, so a press that
    /// cannot build them gets the error rather than asks that fail on every poll.
    private func requestSweep(_ asks: [RequestedWork]) -> (queued: Int, already: Int, lost: String?) {
        if let lost = asks.lazy.compactMap({ self.requestedTask($0)?.job.promptFailure }).first {
            return (0, 0, lost)
        }
        let (queued, already) = request(asks)
        return (queued, already, nil)
    }

    /// Store and publish whichever of `asks` is not already queued, and say how many
    /// of each there were.
    ///
    /// An item already waiting keeps the ask it has instead of gaining a second: the
    /// queue is keyed by the ask, so two would be one row that dispatches twice (and
    /// the second dispatch would find the first agent still on it). That makes
    /// pressing SPAWN twice, or sweeping a scope that overlaps an earlier one,
    /// idempotent rather than a way to double up. Any other ask takes the place of a
    /// Pipeline ask nothing has started, which the Pipeline's switches would withdraw or
    /// pause. Unless the network carries that ask, whose run stays the Pipeline's (the new
    /// ask keeps it as `displaced`), the Pipeline's next ask for that item is a first attempt
    /// (`pipelinePreempted`).
    private func request(_ asks: [RequestedWork]) -> (queued: Int, already: Int) {
        let starting = Set(startingTasks.map(\.id))
        let fresh = asks.filter { ask in
            guard let held = requestedWork.first(where: { $0.key == ask.key }) else { return true }
            return held.config.isPipeline && !ask.config.isPipeline && !starting.contains(ask.key)
        }
        guard !fresh.isEmpty else { return (0, asks.count) }
        if !pipelineJudged { pipelineStale.formUnion(fresh.filter(\.config.isPipeline).map(\.key)) }
        let taken = Set(fresh.map(\.key))
        let replaced = requestedWork.filter { taken.contains($0.key) && $0.offered.isEmpty }
        if !replaced.isEmpty {
            savePipelineAttempts(Store.pipelinePreempted(loadPipelineAttempts(), by: replaced))
        }
        let placed = fresh.map { ask in
            var ask = ask
            ask.displaced = requestedWork.filter { $0.key == ask.key && !$0.offered.isEmpty }
            return ask
        }
        requestedWork = requestedWork.filter { !taken.contains($0.key) } + placed
        publishRequested(placed)
        bringPollForward(capLoad: autoTasksMeasured)
        return (fresh.count, asks.count - fresh.count)
    }

    /// False when already queued, leaving the existing ask as it is.
    @discardableResult
    func requestOne(_ ask: RequestedWork) -> Bool {
        request([ask]).queued == 1
    }

    /// One stored ask as the queued task it stands for.
    ///
    /// Carries no `ledgerKey`, and no `counter` but the pipeline's: no monitor owns it (so
    /// no toggle pauses it and no auto-handled counter counts it), and the telemetry
    /// ledger measures the monitors, not the asks. The pipeline's asks wait while its
    /// master switch is off (`AutoCounter.pipeline`).
    ///
    /// The prompt is rebuilt in the root the ask's repo is now, since the root path a
    /// stored config carries is as old as the ask. nil for an ask made in a root that is
    /// not loaded: it has nowhere to run.
    private func requestedTask(_ entry: RequestedWork) -> QueuedAgentTask? {
        let action = entry.config.action
        var config = entry.config
        var rating: RateConfig?
        var quoted: [String] = []
        let root = roots.first { $0.key == entry.repo }
        switch config {
        case .review(var cfg):
            if let root { cfg.home = root } else if cfg.home != nil { return nil }
            config = .review(cfg)
        case .issues(var cfg):
            if let root { cfg.home = root } else if cfg.home != nil { return nil }
            config = .issues(cfg)
        case .investigate(let cfg):
            quoted = cfg.banLogins.filter { $0 != entry.author }
        case .rate(let cfg):
            rating = cfg
        case .command(var cfg):
            guard let root else { return nil }
            cfg.home = root
            cfg.othersThreads = othersThreadsOn(root)
            config = .command(cfg)
        case .slack(var cfg):
            if let root { cfg.checkout = root.path }
            config = .slack(cfg)
        }
        // A fix is deliberately NOT PR-scoped (an issue link, no PR number): the dispatch
        // dedup keys on a PR number, so an issue number would collide with the PR sharing
        // it. The gate holds it while an agent fixes its issue (`fixing`); the assignee
        // claim keeps one on another machine off it.
        // Nor is a rating, which runs no agent, nor a `!Diplomat` ask on an issue.
        let isPR: Bool = action == AgentTaskQueue.reviewAction || action == CommandConfig.prKind
        let linked: Bool = isPR || rating != nil || action == CommandConfig.issueKind
        let link: String? = linked ? entry.url
            : action == AgentTaskQueue.issuesAction ? entry.issueLink(in: roots) : nil
        return QueuedAgentTask(
            id: entry.key,
            job: AgentJob(kind: action, auditAction: action,
                          label: entry.label(roots: roots.count), prompt: config.buildPrompt(),
                          prURL: link,
                          prNumber: isPR ? entry.number : nil,
                          authorLogin: entry.author.isEmpty ? nil : entry.author,
                          quotedLogins: quoted,
                          counter: entry.config.isPipeline ? .pipeline : nil,
                          swept: entry.swept,
                          directory: root?.path ?? entry.config.checkout,
                          allows: config.allows, rating: rating),
            attemptNumber: 1)
    }

    /// Put freshly asked-for work into the queue there and then.
    ///
    /// Without this it would appear on the next poll, up to a poll period after the
    /// press — and a press that leaves the panel exactly as it was reads as a press
    /// that did nothing. Re-arranged through the same `arrangement` the commit uses, so
    /// the rows land in their band and in the operator's arrangement, not merely at the
    /// end.
    private func publishRequested(_ entries: [RequestedWork]) {
        let tasks = queuedTasks + entries.compactMap(requestedTask)
        let ordered = arrangement(tasks.map(\.id))
        queuedTaskOrder = ordered
        queuedTasks = ordered.compactMap { id in tasks.last { $0.id == id } }
    }

    /// Offer every ask nothing has started, alongside the monitors' own finds.
    ///
    /// This is the list's whole job in a poll. A monitor re-offers its work by finding
    /// it on GitHub again; nothing on GitHub says a PR or an issue was swept, so what
    /// re-offers these is the ask itself, until the dispatch that starts one takes it
    /// off (`settleRequested`), the operator cancels it, or — for a review — the drain
    /// finds its PR closed (`drainQueuedTasks`). Or its root is removed from Settings,
    /// which this says in the feed. While a root path fails to resolve (`rootsResolved`)
    /// its repo may be that one, so the ask is kept and skipped instead.
    ///
    /// An ask the network carries (`RequestedWork.offered`) is skipped while the book
    /// holds its offer's run. Once that run leaves without having run (withdrawn, unknown
    /// to the daemon, the switch turned off) the ask is offered again here.
    ///
    /// Not private: the queue self-test commits a cycle directly, which is the only way
    /// to exercise the offer without a live GitHub fetch.
    func offerRequestedWork() {
        var carried: Set<String>?
        for entry in requestedWork {
            if !entry.offered.isEmpty {
                let tasks = carried ?? Set(AgentRegistry.load().compactMap(\.network))
                carried = tasks
                if tasks.contains(entry.offered) { continue }
                markOffered(entry.key, task: "")
            }
            // An investigation, or an ask stored without its home, would still run in
            // the primary root: its repo leaving the roots drops it all the same.
            if let task = requestedTask(entry), !askRootGone(entry) {
                stagedQueue.append(task)
            } else if rootsResolved {
                forgetRequested(entry.key)
                AuditLog.log("panel", "queue-drop",
                             "\(entry.label(roots: roots.count)) - \(entry.repo) is no longer "
                             + "a repo root, not run")
                refreshAudit()
            }
        }
    }

    /// Queue a cleanup for each use of a remote machine that ran out of time. The
    /// remote-machines daemon says which are due, so one its agent extends or ends is not
    /// offered again. It publishes none while it is not running, so it is started for the
    /// next poll.
    ///
    /// Not private: the queue self-test drives it.
    func offerCleanups() async {
        guard let cleanups = RemoteMachines.readCleanups(), cleanups.timeIsUp(now: Date()) else { return }
        guard await Task.detached(operation: { RemoteMachines.listening() }).value else {
            if await Task.detached(operation: { RemoteMachines.check() }).value.installed {
                await startMachinesDaemon(source: .auto)
            }
            return
        }
        stagedQueue += cleanups.due.map {
            Store.cleanupTask(id: $0.id, label: $0.label, attempt: $0.attempt)
        }
    }

    /// Its prompt comes from the daemon as it starts (`RemoteMachines.takeCleanup`).
    static func cleanupTask(id: String, label: String, attempt: Int) -> QueuedAgentTask {
        let action = AgentTaskQueue.cleanupAction
        return QueuedAgentTask(
            id: AgentTaskQueue.key(auditAction: action, item: id),
            job: AgentJob(kind: action, auditAction: action, label: label, prompt: "",
                          counter: .cleanup, attemptStamp: id),
            attemptNumber: attempt)
    }

    nonisolated static let cleanupNotDue = "not due any more, or the remote-machines daemon did not answer."

    /// Take an ask off the list once its dispatch has answered for it.
    ///
    /// Started is the obvious one. A BAN is the other: the agent would refuse to run for as long as the ban stands, and a
    /// row nothing will ever start is a row that lies about what this machine is going
    /// to do. Every other outcome leaves the ask alone — an in-flight PR, a window with
    /// no budget left and a terminal that failed to open are all reasons to try again
    /// next poll, which is exactly what staying in the list means.
    ///
    /// An offer to the network is not a start: the ask stays, marked with its task, until
    /// `forgetOffered` drops it or `offerRequestedWork` offers it again.
    private func settleRequested(_ entry: QueuedAgentTask, _ outcome: DispatchOutcome) {
        guard entry.job.requested else { return }
        switch outcome {
        case .offered(let task): markOffered(entry.id, task: task)
        case .spawned, .banned: forgetRequested(entry.id)
        // `.notAllowed` is listed only because the switch is exhaustive: an ask can
        // never draw it, since the allowlist answers for the review monitor's own
        // finds and an ask is not one (`AgentJob.counter`). Nor `.notDue`, a cleanup's.
        case .inFlight, .atCapacity, .unaffordable, .lowDisk, .lowMemory, .failed, .notAllowed,
             .offering, .networkRefused, .networkDown, .banListUnreadable, .notDue: break
        }
    }

    /// Drop one ask, by the queue key that is its identity. Not private: the pipeline
    /// withdraws its own (`PipelineMonitor.swift`).
    func forgetRequested(_ key: String) {
        requestedWork.removeAll { $0.key == key }
    }

    /// `task` "" marks that no offer carries the ask.
    private func markOffered(_ key: String, task: String) {
        guard let at = requestedWork.firstIndex(where: { $0.key == key }) else { return }
        requestedWork[at].offered = task
        if !task.isEmpty { requestedWork[at].displaced = [] }
    }

    /// Drop the ask the network carried as `task`: its run is over, or the operator
    /// forgot it.
    func forgetOffered(_ task: String) {
        guard !task.isEmpty else { return }
        requestedWork.removeAll { $0.offered == task }
    }

    /// The queued row's "cancel": drop an ask the operator has changed their mind
    /// about, without starting it.
    ///
    /// A sweep is the one thing in this list that can be asked for by the fifty, and
    /// asks are the rows GitHub does not answer for: a monitor's row leaves when the
    /// work is no longer owed, while a swept PR that is still open stands until it
    /// runs, and a swept issue whatever happens to it. Without a way back out, a
    /// mis-aimed sweep is a day of agents nobody can call off.
    /// A pipeline ask's attempt record is concluded (`pipelineCancelled`), or its next sync
    /// would queue it again; a rating's job is cancelled instead, which its next sync
    /// reads as the operator's no (`PipelineRateJob.cancel`).
    func cancelRequestedWork(_ id: String) {
        guard let entry = queuedTasks.first(where: { $0.id == id }), entry.job.requested
        else { return }
        if let rating = entry.job.rating {
            PipelineRateJob.cancel(item: rating.url, stamp: rating.stamp)
        } else if entry.job.counter == .pipeline {
            savePipelineAttempts(Store.pipelineCancelled(loadPipelineAttempts(), job: entry.job, at: Date()))
        }
        forgetRequested(entry.id)
        dropQueuedTask(id)
        AuditLog.log("panel", "queue-cancel", "\(entry.job.label) — cancelled, not run")
        refreshAudit()
    }

    /// Whether the monitor, or the Pipeline, that owns this work is switched off; for my
    /// PRs' work, the monitor or that kind of it.
    ///
    /// A switched-off monitor still finds its work and still queues it — what your
    /// PRs owe is worth seeing whether or not this machine is set to act on it — but
    /// nothing automatic starts it. It waits for "execute now", a Comms ping that asks
    /// for it (`isHeld`), or for the toggle to come back on. That is the whole
    /// difference the toggles make: they decide who starts the work, not whether
    /// it is known.
    func isPaused(_ counter: AutoCounter?) -> Bool {
        switch counter {
        case .reviewRequests: return !reviewRequestsEnabled
        case .myReviews:      return !prAutofixEnabled || !prAutofixThreads
        case .conflicts:      return !prAutofixEnabled || !prAutofixConflicts
        case .ci:             return !prAutofixEnabled || !prAutofixCI
        case .pipeline:       return !pipelineEnabled
        // Any other ask: no toggle speaks for it. Switching a monitor off says what this
        // machine may go looking for, not that it should hold what it already took on —
        // for an ask, that is what `queueAutoRun` says.
        case .cleanup, nil:   return false
        }
    }

    /// The queued tasks the drain may start, in the operator's order — everything
    /// whose monitor is still on, plus the asks, which no monitor speaks for either
    /// way, the Pipeline's own aside, less what `isHeld` holds. Empty while `queueAutoRun` is off, including the
    /// asks: that switch is over the queue itself, not over what fills it.
    ///
    /// Not private: this is the seam the queue self-test drives. Asserting on the
    /// list the drain walks is how the "a paused monitor's work is held, not run"
    /// rule gets a test at all — driving the drain itself would end in a real spawn.
    var drainableTasks: [QueuedAgentTask] {
        guard queueAutoRun else { return [] }
        let owned = commsOwnedKeys
        return queuedTasks.filter { !isHeld($0, owned: owned) }
    }

    /// Paused, or a pipeline ask still stale (`pipelineStale`) or held by an unreadable ban
    /// list (`banListUnreadable`), unless a Slack ping took it as its ask: then it is
    /// asked-for work, which switching a monitor off never stops (`isPaused`). Work naming
    /// an author waits while that list cannot be read, whoever asked for it
    /// (`heldByBanList`).
    func isHeld(_ task: QueuedAgentTask, owned: Set<String>? = nil) -> Bool {
        heldByBanList(task)
            || ((isPaused(task.job.counter)
                || (task.job.counter == .pipeline && (banListUnreadable || pipelineStale.contains(task.id))))
                && !(owned ?? commsOwnedKeys).contains(task.id))
    }

    func heldByBanList(_ task: QueuedAgentTask) -> Bool {
        banListUnreadable && !task.job.banLogins.isEmpty
    }

    /// Held by its switched-off monitor: of `isHeld`'s holds, the one nothing automatic
    /// releases, and the one the queued row reads as *monitor off*.
    func heldByMonitor(_ task: QueuedAgentTask) -> Bool {
        isPaused(task.job.counter) && !commsOwnedKeys.contains(task.id)
    }

    /// Dispatch one queued task past the capacity check its caller already made, and
    /// record the attempt its monitor would have recorded.
    ///
    /// `forced` is the operator's "execute now", and is the only thing that also
    /// overrides the spending budget and the disk and memory floors. The drain does not: it is the
    /// machine starting its own automatic work, and a task that could not be afforded
    /// when it was found is not afforded by having waited in a list.
    ///
    /// Dispatched as `.auto` whatever put it in the queue, including a review the
    /// operator asked for. That is not about who wanted the work but about what
    /// starting it costs: this dispatch spends a bay of the device's cap and its share
    /// of whatever pays for it, and the gate's `.panel` branch is for the agent a
    /// click opens *now*, outside the cap entirely. What the operator's ask does change
    /// is the label — see `AgentDispatchGate.label`.
    ///
    /// That record is not bookkeeping polish: the whole retry ladder hangs off it. A
    /// queued dispatch that wrote none would look, to the very next poll after the
    /// agent exits, exactly like work never attempted — so an agent that finishes
    /// without clearing the conflict or leaving the review would be re-dispatched
    /// three minutes later, and again, with no backoff ever engaging.
    ///
    /// This is also the one place a task crosses from the queue into the starting
    /// band, whether the drain reached it or the operator clicked. The move out of
    /// `queuedTasks` runs before the first suspension, so the panel shows the click
    /// landing and a second click finds nothing to start; the move out of
    /// `startingTasks` runs only once the row that replaces it is already published
    /// (`dispatchAgent` books the run - `spawnTracked` - and awaits
    /// `settleAgents` before it returns, and `endStarting` resumes on that continuation
    /// without suspending again). Between them the task is a row the whole way: never
    /// drawn twice, and never missing. One the gate defers crosses back (`requeue`).
    /// A task no longer queued is another start's, and is not dispatched again.
    @discardableResult
    private func runQueuedTask(_ entry: QueuedAgentTask,
                               forced: Bool) async -> DispatchOutcome {
        guard beginStarting(entry) else { return .inFlight }
        let outcome = await dispatchAgent(entry.job, source: .auto,
                                          attemptNumber: entry.attemptNumber,
                                          bypassCapacity: true, forced: forced)
        endStarting(entry.id)
        if outcome.didSpawn { recordQueuedAttempt(entry) }
        switch outcome {
        case .unaffordable, .lowDisk, .lowMemory, .banListUnreadable, .networkRefused,
             .networkDown:
            requeue(entry)
        default: break
        }
        slackAskStarted(entry, outcome)
        commsSettled(entry, outcome)
        settleRequested(entry, outcome)
        return outcome
    }

    /// Move one task out of the queue and into the starting band, and back out of it
    /// when its dispatch answers.
    ///
    /// Not private: these are the halves of the transition the queue self-test drives.
    /// The middle of a real one is a suspension inside `dispatchAgent`, which a test
    /// could only observe by racing the spawn it is suspended on.
    ///
    /// The band is keyed by queue key like the queue itself — one task cannot be
    /// starting twice, and the panel draws its list `ForEach` that key. False, leaving
    /// the band as it is, for a task no longer queued: another start took it.
    @discardableResult
    func beginStarting(_ entry: QueuedAgentTask) -> Bool {
        let queued = queuedTasks.contains { $0.id == entry.id }
        queuedTasks.removeAll { $0.id == entry.id }
        guard queued, !startingTasks.contains(where: { $0.id == entry.id }) else { return false }
        unofferedStarting.remove(entry.id)
        startingTasks.append(entry)
        return true
    }

    func endStarting(_ id: String) {
        startingTasks.removeAll { $0.id == id }
    }

    /// Take `job`'s row, and this cycle's offer of it, off the queue as it starts: either
    /// would start it again once it ends, past its retry backoff.
    private func dropStarted(_ job: AgentJob) {
        guard let item = job.item else { return }
        let id = AgentTaskQueue.key(auditAction: job.auditAction, item: item)
        stagedQueue.removeAll { $0.id == id }
        dropQueuedTask(id)
    }

    /// Take one task off the queue without starting it — the work it stands for is
    /// already done or running.
    ///
    /// Its place in the saved arrangement is left alone: that list drops keys nothing
    /// offers on the next commit (`AgentTaskQueue.order`), and a task that turns out
    /// to be owed after all should come back where the operator put it, not at the
    /// end.
    func dropQueuedTask(_ id: String) {
        queuedTasks.removeAll { $0.id == id }
    }

    /// Put a task back where the operator's arrangement places it, unless a poll that
    /// no longer offered it committed while it was starting. The arrangement is only
    /// read: rewriting it here would prune the keys of rows starting or just dropped.
    private func requeue(_ entry: QueuedAgentTask) {
        guard !unofferedStarting.contains(entry.id) else { return }
        let tasks = [entry] + queuedTasks
        queuedTasks = AgentTaskQueue.order(offered: tasks.map(\.id), saved: queuedTaskOrder)
            .compactMap { id in tasks.last { $0.id == id } }
    }

    /// Write the retry-backoff record for a task the queue dispatched, into the same
    /// per-monitor ledger that monitor writes itself: `AgentJob.counter` names the
    /// ledger, `attemptStamp` is the stamp that monitor compares against. Not private:
    /// the pipeline self-test, which spawns nothing, drives it.
    func recordQueuedAttempt(_ entry: QueuedAgentTask) {
        guard let counter = entry.job.counter else { return }
        let record = ReviewAttempt(requestedAt: entry.job.attemptStamp,
                                   lastDispatchedAt: Date(), attempts: entry.attemptNumber)
        func put(_ load: () -> [String: ReviewAttempt], _ save: ([String: ReviewAttempt]) -> Void) {
            guard let key = entry.job.item else { return }
            var map = load(); map[key] = record; save(map)
        }
        switch counter {
        case .reviewRequests: put(loadReviewReqAttempts, saveReviewReqAttempts)
        case .myReviews: put(loadMyReviewAttempts, saveMyReviewAttempts)
        case .conflicts: put(loadMyConflictAttempts, saveMyConflictAttempts)
        case .ci: put(loadMyCIAttempts, saveMyCIAttempts)
        // Keyed by effect, which a fix (no `item`) has too; queueing it wrote the record.
        case .pipeline:
            savePipelineAttempts(Store.pipelineSpawned(loadPipelineAttempts(), job: entry.job,
                                                       at: record.lastDispatchedAt))
        case .cleanup: break // the daemon counts them
        }
    }

    /// The queued row's "execute now": start this task immediately, past the holds that
    /// are the machine's own judgement.
    ///
    /// It stays AUTO work - the label and counter the queue would have given it, and once
    /// running it occupies a slot like any other automatic agent, so the rest of the
    /// queue waits behind it. Of the seven
    /// asymmetries the gate draws between a click and a monitor tick (focus, capacity,
    /// disk, memory, budget, counters, label) this borrows exactly four: the cap, the
    /// disk and memory floors and the spending budget, which are the four the operator
    /// is overriding. All four are this machine's judgement of what it should do next,
    /// and the operator looking at the row knows something it does not.
    ///
    /// The ROW answers the click at once — `runQueuedTask` moves it into the starting
    /// band before it suspends, so it reads as starting from the frame after the
    /// press, through the seconds the terminal spawn takes.
    /// The FEED line is written from the outcome instead, never ahead of it: the PR
    /// can have gained an agent since the list was built, and the spawn can fail -
    /// announcing "started" before asking would report a launch that never happened
    /// in both.
    func executeQueuedTask(_ id: String) async {
        guard let entry = queuedTasks.first(where: { $0.id == id }) else { return }
        // Refused in place, rather than sent through the starting band to be refused there.
        refreshBanList()
        if heldByBanList(entry) {
            error = "\(entry.job.label): \(BanList.unreadReason)."
            return
        }
        switch await runQueuedTask(entry, forced: true) {
        case .spawned:
            AuditLog.log("panel", "queue-run",
                         "\(entry.job.label) — started ahead of the task cap")
        case .offered:
            AuditLog.log("panel", "queue-run",
                         "\(entry.job.label) - offered for this machine to run at once")
        case .networkRefused(let why), .networkDown(let why):
            error = "\(entry.job.label) was not offered: \(why)."
        // The rest are all logged by the step that decided them, but a feed line is
        // not an answer to a click: nothing opened, so say why in the panel, as the
        // per-row Resolve button does (`resolveConflicts`).
        case .failed:
            error = "\(entry.job.label) failed to spawn — see the activity log."
        case .inFlight:
            error = "\(entry.job.label): \(Store.onIt(entry.job))."
        case .banned:
            let who = BanList.refusedWho(entry.job)
            error = "\(entry.job.label): \(who) is banned (\(Store.banRemedy(entry.job)))."
        case .banListUnreadable:
            error = "\(entry.job.label): \(BanList.unreadReason)."
        case .notDue:
            error = "\(entry.job.label): \(Store.cleanupNotDue)"
        case .notAllowed:
            error = "\(entry.job.label): the PR's author is not on the auto-review list "
                  + "(add them, or review it from the wizard)."
        case .atCapacity, .unaffordable, .lowDisk, .lowMemory, .offering:
            // Unreachable: the run bypasses the holds the operator overrode, and an
            // unanswered offer of queued work is offered again from the queue.
            break
        }
        refreshAudit()
    }

    /// Reorder the queue by drag: `id` lands where it was dropped relative to
    /// `target`. The arrangement is persisted, so it survives both the poll that
    /// rebuilds the list and the restart that empties it.
    func moveQueuedTask(_ id: String, onto target: String) {
        let current = queuedTasks
        let ordered = AgentTaskQueue.reorder(arrangement(current.map(\.id)),
                                             moving: id, onto: target)
        queuedTaskOrder = ordered
        queuedTasks = ordered.compactMap { key in current.first { $0.id == key } }
    }

    /// As if dragged onto its band's first row.
    func moveQueuedTaskToFront(_ id: String) {
        let band = AgentTaskQueue.band(id)
        guard queuedTasks.contains(where: { $0.id == id }),
              let first = queuedTasks.first(where: { AgentTaskQueue.band($0.id) == band }),
              first.id != id else { return }
        moveQueuedTask(id, onto: first.id)
    }

    /// The app the user is currently working in, so a background (auto-fix) spawn can
    /// bounce focus straight back to it instead of yanking them into a new terminal
    /// window. Read on the main actor (Store is @MainActor). nil when there is no
    /// resolvable frontmost app — the spawn then behaves like a foreground one.
    private var frontmostAppBundleID: String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    /// Auto-handled counters bump only on a monitor's FIRST dispatch (a retry is not
    /// new work; a manual run is the user's own action).
    private func bumpAutoCounter(_ job: AgentJob, source: AgentDispatchGate.Source,
                                 attemptNumber: Int) {
        guard AgentDispatchGate.bumpsCounter(source: source, attemptNumber: attemptNumber)
        else { return }
        switch job.counter {
        case .reviewRequests: reviewRequestsHandled += 1
        case .myReviews: autofixReviewsHandled += 1
        case .conflicts: autofixConflictsHandled += 1
        case .ci: autofixCIHandled += 1
        case .pipeline, .cleanup, nil: break
        }
    }

    // MARK: - The one dispatch pipeline (buttons and monitors are triggers, not paths)

    /// One agent job, whoever triggers it. The trigger supplies WHAT to run (config
    /// → prompt, labels, PR identity); the pipeline owns everything that HAPPENS —
    /// the ban check, in-flight dedup, spawn, tracking, counters - so
    /// a button click and a monitor tick cannot behave differently by accident.
    struct AgentJob: Equatable {
        /// "review" | "issues" | "conflicts" | "ci" | "audit" | "investigate" | "rate" |
        /// "command" | "command-issue" | "slack" | "cleanup"
        var kind: String
        var auditAction: String     // activity-feed verb
        var label: String           // label core (source prefix / retry suffix added by the gate)
        var prompt: String
        /// The PR's or issue's link, which its run records; nil for neither (sweeps,
        /// audits). Deduped as PR-scoped only with `prNumber`.
        var prURL: String?
        var prNumber: Int?
        var authorLogin: String?    // whose PR, issue or Slack ask — the ban dimension (nil = none)
        /// The other senders a Comms investigation's prompt quotes
        /// (`InvestigateConfig.banLogins`): ban dimensions too.
        var quotedLogins: [String]
        /// Telemetry ledger identity ("" = not tracked).
        var ledgerKey: String
        var counter: AutoCounter?   // which monitor, or the Pipeline, owns this job
        /// Queued by a sweep (`RequestedWork.swept`).
        var swept = false
        /// The stamp the monitor that owns this job records against the PR when an
        /// agent launches (`ReviewAttempt.requestedAt`) — the request timestamp for a
        /// review request, the head sha for failing CI, a constant for the other
        /// level-triggered reconcilers.
        /// Carried on the job so a dispatch the *queue* runs later starts the same
        /// retry backoff the reconciler's own dispatch would have. Read only on that
        /// path: a panel spawn keeps no attempt record, and an ask has no stamp to
        /// carry. A cleanup's is its manifest's id.
        var attemptStamp: String
        /// The checkout the agent works in: its repo root, or the checkout of a repo
        /// listed under Settings → Repositories → Other checkouts. nil is the primary root.
        var directory: String?
        /// What `prompt` was built to let the agent do. An offer to the network states it
        /// beside the prompt (`NetworkOffer.from`).
        var allows: Allows
        /// A Pipeline rating's, whose dispatch runs its job headless here
        /// (`startPipelineRate`) rather than an agent.
        var rating: RateConfig?
        /// The first asset load that failed while `prompt` was built, which then lacks
        /// that asset's text: `dispatchAgent` starts nothing on it.
        let promptFailure: String?

        init(kind: String, auditAction: String, label: String, prompt: @autoclosure () -> String,
             prURL: String? = nil, prNumber: Int? = nil, authorLogin: String? = nil,
             quotedLogins: [String] = [],
             ledgerKey: String = "", counter: AutoCounter? = nil, swept: Bool = false,
             attemptStamp: String = "", directory: String? = nil, allows: Allows = Allows(),
             rating: RateConfig? = nil) {
            let built = CoreAssets.firstFailure(during: prompt)
            self.kind = kind
            self.auditAction = auditAction
            self.label = label
            self.prompt = built.value
            self.prURL = prURL
            self.prNumber = prNumber
            self.authorLogin = authorLogin
            self.quotedLogins = quotedLogins
            self.ledgerKey = ledgerKey
            self.counter = counter
            self.swept = swept
            self.attemptStamp = attemptStamp
            self.directory = directory
            self.allows = allows
            self.rating = rating
            promptFailure = built.failure
        }

        struct Allows: Equatable {
            /// A review of the operator's own PR: fixes go on its branch.
            var ownPR = false
            var verdict = false
            var markReady = false
            var noPRs = false
            var readOnly = false

            init() {}
            init(review cfg: ReviewConfig) {
                ownPR = cfg.disposition == .mine
                verdict = cfg.effVerdict
                markReady = cfg.effMarkReady
            }
            init(issues cfg: IssueConfig) { noPRs = !cfg.openPRs }
            init(audit cfg: AuditConfig) { readOnly = !cfg.openPRs }
        }

        /// Whether this exact unit of work is an ask, as opposed to a find the monitors
        /// re-derive every poll. Read off the verb, which already distinguishes them:
        /// `review`, `issues`, `investigate`, `rate`, `command`, `command-issue` and
        /// `slack` are asks — a Review or Fix-issues wizard click, or one of
        /// `requestedWork` — while the monitors dispatch under `review-req`,
        /// `review-reply`, `conflicts` and `ci`. It decides the label
        /// (`AgentDispatchGate.label`) and, in the panel, which queued rows can be
        /// cancelled.
        var requested: Bool { AgentTaskQueue.requestedActions.contains(auditAction) }

        /// The PR this job is about, as `RunRecord.item` reads the run it becomes.
        var item: String? { prNumber == nil ? nil : prURL.flatMap(PRRef.itemKey(url:)) }

        /// Every login a ban of which refuses this job.
        var banLogins: [String] { ([authorLogin ?? ""] + quotedLogins).filter { !$0.isEmpty } }
    }

    /// `pipeline`: owned by its master switch rather than by a monitor, and tallied nowhere.
    /// `cleanup`: owned by the remote-machines daemon, which no switch here pauses.
    enum AutoCounter { case reviewRequests, myReviews, conflicts, ci, pipeline, cleanup }

    /// What holds a job the gate found in flight (Linux `on_it`).
    static func onIt(_ job: AgentJob) -> String {
        job.kind == AgentTaskQueue.issuesAction ? "an agent is already fixing this issue"
            : "an agent is already on this PR"
    }

    /// What to do about a dispatch the ban gate refused. A monitor's find comes back by
    /// itself once the ban lifts; an ask is retired by the refusal (`settleRequested`), and
    /// only a sweep's is re-queued by sweeping again.
    static func banRemedy(_ job: AgentJob) -> String {
        guard job.requested else { return "un-ban to review" }
        return job.swept ? "the ask is dropped, sweep again to re-queue it" : "the ask is dropped"
    }

    /// One unit of automatic work nothing has started yet: the whole job, held by the
    /// device's task cap, by the spending budget, by the disk or memory floor, or by a
    /// switch the operator set (its own monitor, or the queue itself), until a slot frees
    /// or the operator runs it. Rebuilt from live evidence on each poll — see `queuedTasks`.
    struct QueuedAgentTask: Identifiable, Equatable {
        /// `AgentTaskQueue.key` — stable across polls and applet restarts, which is
        /// what lets the operator's drag order outlive the list itself.
        let id: String
        var job: AgentJob
        /// The attempt number the monitor would have dispatched under, so a queued
        /// retry keeps its place on the 5m→3h backoff ladder instead of restarting it.
        var attemptNumber: Int
    }

    /// What one dispatch did — wizards surface it as status text; monitors only
    /// care whether it spawned.
    enum DispatchOutcome: Equatable {
        case spawned(terminal: String)
        case inFlight
        case banned
        /// The ban list could not be read: a find is queued again and an ask kept, as
        /// deferrals are; a wizard click is neither.
        case banListUnreadable
        case notAllowed
        case atCapacity
        case unaffordable
        case lowDisk
        case lowMemory
        case failed(String)
        /// The job went into its repository's pool on the Diplomacy Network as this task.
        case offered(task: String)
        /// An operator's job whose offer got no definite answer: kept (`networkOffering`)
        /// until a later cycle books or drops it.
        case offering
        /// The daemon refused this job for a reason of its own, or no offer could be made
        /// of it. Both network cases carry a sentence fit to show the operator.
        case networkRefused(String)
        /// No daemon took the offer, and none takes any job while that lasts.
        case networkDown(String)
        /// A cleanup the remote-machines daemon no longer has due: its agent extended or
        /// ended the use, or the machine stopped answering.
        case notDue
        /// An agent launched, here or through the network: the signal to record the
        /// attempt and start the retry backoff. `.failed` deliberately does NOT count (a
        /// transient spawn error retries next poll), and counting a deferral or a
        /// network refusal would drop held work into a 5m–3h cooldown instead of
        /// offering it again the moment an agent finishes, the window refills or the
        /// daemon answers.
        var didSpawn: Bool {
            switch self {
            case .spawned, .offered: return true
            default: return false
            }
        }
    }

    /// Run one agent job through the shared gate (`AgentDispatchGate` — the pure,
    /// smoke-tested decision both platforms mirror) and, on `.proceed`, spawn +
    /// track it. `resolvingPRs` is taken for the whole await span of any PR-scoped
    /// job, so a double-click or an overlapping poll can't race two spawns onto
    /// one PR (it also drives the panel row's spinner). In-flight evidence is one
    /// tick's verdict on every registered run plus every agent visible in `ps` with
    /// no record behind it, so it also catches agents whose local bookkeeping was
    /// lost.
    ///
    /// An AUTO job is additionally capped at `autoTaskLimit` concurrent agents on
    /// this device (`AgentState.capLoad`), held outright while its own monitor is
    /// switched off (`isPaused`) or the queue is (`queueAutoRun`), held again
    /// when what is left of the limits it spends against will not cover it
    /// (`AutoBudget`), and held while the disk agents write to is below its floor
    /// (`DiskFloor`) or this machine's memory is below its own (`MemoryFloor`);
    /// a panel click is subject to none of them. Every one of those refusals queues
    /// the job, which is what the panel's Agent-tasks list shows as *queued*: a
    /// monitor's find by `stageQueued`, an ask by staying on the ask list, which
    /// `offerRequestedWork` re-offers every poll, and one the queue dispatched also
    /// by `requeue`.
    ///
    /// `bypassCapacity` is for the two callers that have already answered the
    /// capacity question themselves: the queue drain (which counted the free slot it
    /// is filling, and skips held work by construction) and "execute now" (where
    /// the operator is overriding both holds deliberately). It skips the measurement —
    /// not just its verdict — so neither pays for a second `ps` scan, and so a forced
    /// run cannot re-queue itself for want of a slot.
    ///
    /// `forced` is only the second of those, and it also overrides the budget and the
    /// disk and memory floors. The drain runs the machine's own automatic work, and work
    /// that could not be afforded when it was found, or had no room on disk or in memory,
    /// gains neither by having waited in a list; only the operator pressing "execute now"
    /// overrides them, exactly as only they override the cap.
    ///
    /// A rating (`AgentJob.rating`) passes the same gates, never through the network,
    /// and in place of a spawn starts its job headless (`startPipelineRate`): no
    /// terminal, run book record or telemetry.
    ///
    /// A cleanup starts only once the remote-machines daemon hands it over, with its prompt
    /// (`RemoteMachines.takeCleanup`), else the outcome is `.notDue`.
    ///
    /// A job whose prompt lost an asset (`AgentJob.promptFailure`) passes the gates and
    /// then fails, starting and offering nothing.
    @discardableResult
    func dispatchAgent(_ job: AgentJob, source: AgentDispatchGate.Source,
                       attemptNumber: Int = 1,
                       bypassCapacity: Bool = false,
                       forced: Bool = false) async -> DispatchOutcome {
        if let item = job.item {
            if resolvingPRs.contains(item) { return .inFlight }
            resolvingPRs.insert(item)
        }
        defer { if let item = job.item { resolvingPRs.remove(item) } }
        // An unreadable list could be banning anyone.
        let bans = BanList.readFile()
        let listed = BanList.read(bans)
        let banned = !job.banLogins.isEmpty
            && (bans.isUnreadable || job.banLogins.contains { BanList.isBanned($0, in: listed) })
        // The allowlist speaks for the review monitor's work and nothing else, so the
        // counter — which is what makes a job that monitor's — is the whole test. A
        // sweep, a wizard press and the reconcilers over my own PRs carry no counter or
        // another one, and are never held here. Reached when a find the queue was
        // holding drains, or is run by hand, after the list stopped covering its author.
        let outsideAllowlist = job.counter == .reviewRequests
            && !AuthorAllowlist.allows(job.authorLogin ?? "", in: reviewAllowlist)
        // A fix has no PR number, and is held by an agent fixing its issue.
        var agentOnPR = false
        if let item = job.item {
            agentOnPR = await inFlight(item)
        } else if job.kind == AgentTaskQueue.issuesAction, let url = job.prURL {
            let rows = await agentTick().tick.rows
            agentOnPR = Store.fixing(url, rows.map {
                AgentRow(record: $0.0, state: $0.1.state, reason: $0.1.reason)
            })
        }
        // With the network on the job runs in a container on whichever machine claims
        // it, so this device's disk, memory, cap and budget are not measured for it: they
        // shape what this machine admits from the pool instead (`runNetworkCycleOnce`).
        let network = offersToNetwork(job.kind)
        // First: a low disk, then low memory, holds the job whatever the cap or the budget
        // would say. The disk off the main actor, since a volume can be a network mount.
        var disk: DiskFloor.Reading?
        var memory: MemoryFloor.Reading?
        if source == .auto, !agentOnPR, !forced, !network {
            disk = await Task.detached(priority: .utility) { Store.agentDisk() }.value
            if disk?.low != true { diskLogged = false }
            memory = MemoryFloor.read()
            if memory?.low != true { memoryLogged = false }
        }
        let lowDisk = disk?.low == true, lowMemory = memory?.low == true
        // Measured only for an auto job that would otherwise run: the count costs a
        // `ps` scan, a panel click is never capped, and an in-flight PR spawns
        // nothing either way — so in both of those the answer would be discarded.
        // Finding room is also what re-arms the "deferring" note.
        var atCapacity = false, full = false, paused = false
        if source == .auto, !agentOnPR, !bypassCapacity, !lowDisk, !lowMemory {
            if !network {
                full = await agentTick().tick.capLoad.count + ratingsAndPoolRuns >= autoTaskLimit
                if !full { capacityLogged = false }
            }
            // A switched-off monitor has no room for its own work, whatever the
            // device's, and neither has a switched-off queue — for anything. Both are
            // modelled as capacity because the answer is the same one in every respect
            // that matters here — hold the job, write no attempt record, re-offer it
            // next poll. The gate still takes them apart from the device's own cap,
            // which holds nothing offered to the network. The queue switch has to hold
            // HERE and not only at the drain: a find that meets a free bay never
            // reaches the queue at all.
            paused = isPaused(job.counter) || !queueAutoRun
            atCapacity = full || paused
        }
        // Measured after capacity and under the same conditions: a device with no free
        // bay has nothing to spend a budget on, so the probe and the ledger fold are
        // work that would be thrown away. The drain reaches here with `bypassCapacity`
        // set and this one clear — that is the whole difference between deferring work
        // and forcing it.
        var budget = AgentDispatchGate.Budget(affordable: true)
        let claude = AutoBudget.inClaude(job)
        if source == .auto, !agentOnPR, !forced, !lowDisk, !lowMemory, !atCapacity, !network,
           AutoBudget.enabled {
            // Off the main actor: the probe behind it dials the usage endpoint.
            budget = await Task.detached(priority: .utility) { AutoBudget.decide(claude: claude) }.value
            if budget.affordable { budgetLogged.remove(claude) }
        }
        switch AgentDispatchGate.decide(source: source, banned: banned,
                                        agentOnPR: agentOnPR, atCapacity: full,
                                        unaffordable: !budget.affordable,
                                        outsideAllowlist: outsideAllowlist,
                                        lowDisk: lowDisk, lowMemory: lowMemory, paused: paused,
                                        network: network) {
        case .lowDisk:
            logLowDisk(disk)
            stageQueued(job, attemptNumber: attemptNumber)
            return .lowDisk
        case .lowMemory:
            logLowMemory(memory)
            stageQueued(job, attemptNumber: attemptNumber)
            return .lowMemory
        case .atCapacity:
            // A paused monitor is not a saturated device: it queues silently, because
            // the operator switched it off on purpose and the row says the rest.
            if !paused { logAtCapacity() }
            stageQueued(job, attemptNumber: attemptNumber)
            return .atCapacity
        case .unaffordable:
            logUnaffordable(budget, claude: claude)
            stageQueued(job, attemptNumber: attemptNumber)
            return .unaffordable
        case .banned:
            if bans.isUnreadable {
                stageQueued(job, attemptNumber: attemptNumber)
                return .banListUnreadable
            }
            let who = BanList.refusedWho(job)
            AuditLog.log(source.rawValue, "ban-skip",
                         "\(job.label) — \(who) is banned (\(Store.banRemedy(job)))")
            refreshAudit()
            return .banned
        case .notAllowed:
            // A deleted account reaches the monitor as "", which `??` would print as
            // an empty name; the Python twin's `or` already reads it as absent.
            let who = job.authorLogin.flatMap { $0.isEmpty ? nil : $0 } ?? "the author"
            AuditLog.log(source.rawValue, "allowlist-skip",
                         "\(job.label) — \(who) is not on the "
                         + "auto-review list (add them, or review it from the wizard)")
            refreshAudit()
            return .notAllowed
        case .inFlight:
            // A monitor tick hitting a busy PR is routine (stays silent); a click
            // deserves an answer for why nothing opened.
            if source == .panel {
                AuditLog.log("panel", "in-flight", "\(job.label) — \(Store.onIt(job))")
                refreshAudit()
            }
            return .inFlight
        case .proceed:
            break
        }
        // What this dispatch is called wherever it is named: the activity line it writes,
        // and — while it runs — the row it wears in the Agent-tasks list. One string, so a
        // retry cannot read as a first attempt in one of them.
        let rowLabel = AgentDispatchGate.label(source: source, core: job.label,
                                               attemptNumber: attemptNumber,
                                               requested: job.requested)
        if let failure = job.promptFailure {
            return spawnFailed(job, source: source, rowLabel: rowLabel,
                               "couldn't build the prompt: \(failure)")
        }
        if let rating = job.rating {
            startPipelineRate(rating, label: rowLabel)
            dropStarted(job)
            return .spawned(terminal: "")
        }
        if network {
            let outcome = await offerToNetwork(job, source: source, attemptNumber: attemptNumber,
                                               forced: forced, rowLabel: rowLabel)
            if outcome.didSpawn { dropStarted(job) }
            return outcome
        }
        var prompt = job.prompt
        if job.kind == AgentTaskQueue.cleanupAction {
            let manifest = job.attemptStamp
            guard let taken = await Task.detached(operation: { RemoteMachines.takeCleanup(manifest) }).value
            else { return .notDue }
            prompt = taken
        }
        do {
            let account = AppConfig.agentRunner == .claude ? await Store.spawnAccount() : nil
            let opened = try await spawnTracked(
                kind: job.kind, label: rowLabel, prURL: job.prURL, prNumber: job.prNumber,
                prompt: prompt, source: source.rawValue, auditAction: job.auditAction,
                ledgerKey: source == .auto ? job.ledgerKey : "", pipeline: job.counter == .pipeline,
                directory: job.directory, account: account, terminal: terminal,
                restoreFocusTo: AgentDispatchGate.stealsFocus(source) ? nil : frontmostAppBundleID)
            dropStarted(job)
            bumpAutoCounter(job, source: source, attemptNumber: attemptNumber)
            recordTelemetryStart(job, source: source, attemptNumber: attemptNumber,
                                 account: account?.id)
            await settleAgents()
            return .spawned(terminal: opened?.rawValue ?? AgentWindows.detached)
        } catch {
            return spawnFailed(job, source: source, rowLabel: rowLabel,
                               (error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }

    private func spawnFailed(_ job: AgentJob, source: AgentDispatchGate.Source,
                             rowLabel: String, _ msg: String) -> DispatchOutcome {
        AuditLog.log(source.rawValue, "spawn-failed", "\(job.label) failed to spawn: \(msg)")
        refreshAudit()
        commsSpawnFailed(label: rowLabel, why: msg)
        return .failed(msg)
    }

    /// Offer one job the gate passed to its repository's pool, and book the run the pool
    /// carries: a record like a spawned run's, with the offer's task id where a spawn has
    /// a pid and a window.
    ///
    /// A job the network does not take starts no agent here either. Automatic work is
    /// queued again: a monitor's find by `stageQueued`, an ask by staying on the ask list,
    /// which `offerRequestedWork` re-offers every poll, and one the queue dispatched also
    /// by `requeue`. A refusal of the job's own is said once for the job, in the feed and
    /// on its row (`networkJobRefusals`), a daemon that takes no job once per spell. A job
    /// the operator started is answered with the sentence.
    ///
    /// An offer with no definite answer may be in the pool. Automatic work is offered
    /// again from the queue, which the daemon answers with the task it holds; the
    /// operator's job is kept in `networkOffering`.
    ///
    /// While the daemon is known silent (`networkAnswered`) automatic work is not offered:
    /// each offer would wait out its timeout, and the network cycle finds the daemon back.
    ///
    /// While the config is unreadable (`AppConfig.settingsUnknown`) nothing is offered:
    /// the job and its pool would come of settings read as defaults.
    private func offerToNetwork(_ job: AgentJob, source: AgentDispatchGate.Source,
                                attemptNumber: Int, forced: Bool,
                                rowLabel: String) async -> DispatchOutcome {
        let refusal: String
        var own = false
        let unknown = AppConfig.settingsUnknown
        switch NetworkOffer.from(
            verb: job.auditAction, ownPR: job.allows.ownPR, number: networkNumber(job),
            repoKey: networkRepoKey(job), label: job.label, prompt: job.prompt,
            source: source, forced: forced, verdict: job.allows.verdict,
            markReady: job.allows.markReady, noPRs: job.allows.noPRs,
            readOnly: job.allows.readOnly) {
        case _ where !unknown.isEmpty:
            refusal = unknown
        case .refused(let why):
            refusal = why
            own = true
        case .offer(let offer):
            if source == .auto, !forced, networkAnswered == false {
                refusal = DiplomacyNetwork.notAnswering
                break
            }
            let (reply, reach) = await Task.detached(priority: .userInitiated) {
                DiplomacyNetwork.ask(NetworkRoute.offer, offer.body)
            }.value
            if reach == .unsure, source != .auto {
                let held = OfferingJob(job: job, source: source, attemptNumber: attemptNumber,
                                       rowLabel: rowLabel, offer: offer)
                networkOffering.removeAll { $0.id == held.id }
                networkOffering.append(held)
                return .offering
            }
            switch reply {
            case .ok(let answer):
                if let task = answer?["taskId"]?.string {
                    return await bookOffer(job, task: task, pool: offer.pool, source: source,
                                           attemptNumber: attemptNumber, rowLabel: rowLabel)
                }
                refusal = "the daemon named no task for the offer"
            case .refused(let why):
                refusal = why
                own = reach == .answered
            case .down:
                refusal = DiplomacyNetwork.notAnswering
            }
        }
        if source == .auto {
            stageQueued(job, attemptNumber: attemptNumber)
            if own {
                if networkJobRefusals[job.label] != refusal {
                    networkJobRefusals[job.label] = refusal
                    AuditLog.log("auto", NetworkAudit.unavailable,
                                 "\(job.label) was not offered: \(refusal)")
                    refreshAudit()
                }
            } else if !networkUnavailableLogged {
                networkUnavailableLogged = true
                AuditLog.log("auto", NetworkAudit.unavailable,
                             "Holding auto work - the Diplomacy Network did not take "
                             + "\(job.label): \(refusal)")
                refreshAudit()
            }
        } else {
            AuditLog.log(source.rawValue, NetworkAudit.unavailable,
                         "\(job.label) was not offered: \(refusal)")
            refreshAudit()
        }
        return own ? .networkRefused(refusal) : .networkDown(refusal)
    }

    struct OfferingJob: Identifiable, Equatable {
        let job: AgentJob
        let source: AgentDispatchGate.Source
        let attemptNumber: Int
        let rowLabel: String
        let offer: NetworkOffer.Offer
        /// What the daemon names its task by.
        var id: String { "\(offer.pool) \(offer.kind) \(offer.item)" }

        func task(in snapshot: NetworkSnapshot?) -> String? {
            NetworkEvidence.openTask(pool: offer.pool, kind: offer.kind, item: offer.item,
                                     in: snapshot)
        }
    }

    /// Settle each job in `networkOffering` against a daemon that answers: book the task
    /// the snapshot holds for it, else offer again (answered with the existing task if
    /// the first offer arrived). A refusal drops the job; no definite answer keeps it.
    func settleOffering(_ snapshot: NetworkSnapshot) async {
        for held in networkOffering {
            var task = held.task(in: snapshot)
            var refusal = ""
            if task == nil {
                let body = held.offer.body
                let (reply, reach) = await Task.detached(priority: .utility) {
                    DiplomacyNetwork.ask(NetworkRoute.offer, body)
                }.value
                guard reach == .answered else { continue }
                switch reply {
                case .ok(let answer):
                    task = answer?["taskId"]?.string
                    refusal = "the daemon named no task for the offer"
                case .refused(let why): refusal = why
                case .down: continue
                }
            }
            // The switch may have moved across the wait, which empties the list.
            guard let at = networkOffering.firstIndex(of: held) else { continue }
            networkOffering.remove(at: at)
            guard let task else {
                AuditLog.log(held.source.rawValue, NetworkAudit.unavailable,
                             "\(held.job.label) was not offered: \(refusal)")
                refreshAudit()
                continue
            }
            // A second press of the same job books the task ahead of this.
            guard !AgentRegistry.load().contains(where: { $0.network == task }) else { continue }
            _ = await bookOffer(held.job, task: task, pool: held.offer.pool, source: held.source,
                                attemptNumber: held.attemptNumber, rowLabel: held.rowLabel)
        }
    }

    /// Book the run of an offer the pool took, and count it as a dispatch.
    ///
    /// The daemon answers an offer still open with the id it already has, so a task this
    /// book already carries gains no second run.
    private func bookOffer(_ job: AgentJob, task: String, pool: String,
                           source: AgentDispatchGate.Source, attemptNumber: Int,
                           rowLabel: String) async -> DispatchOutcome {
        networkUnavailableLogged = false
        forgetJobRefusals { $0 != job.label }
        guard !AgentRegistry.load().contains(where: { $0.network == task }) else {
            if source == .panel {
                AuditLog.log("panel", "in-flight", "\(job.label) - already offered to \(pool)")
                refreshAudit()
            }
            return .inFlight
        }
        let now = Date().timeIntervalSince1970
        let record = AgentState.RunRecord(
            runID: AgentRegistry.newRunID(now: now), dispatchedAt: now,
            prNumber: job.prNumber, prURL: job.prURL ?? "", kind: job.kind, label: rowLabel,
            source: source.rawValue, ledgerKey: source == .auto ? job.ledgerKey : "",
            network: task, pipeline: job.counter == .pipeline)
        guard AgentRegistry.createRun(record, prompt: job.prompt) != nil else {
            // An offer nothing here tracks is work nobody waits for.
            let body = NetworkRoute.withdrawBody(task: task,
                                                 reason: NetworkRoute.withdrawNotBooked)
            _ = await Task.detached(priority: .utility) {
                DiplomacyNetwork.post(NetworkRoute.withdraw, body)
            }.value
            let msg = "could not register the run, so its offer is withdrawn"
            AuditLog.log(source.rawValue, NetworkAudit.failed, "\(job.label) - \(msg)")
            refreshAudit()
            return .failed(msg)
        }
        AuditLog.log(source.rawValue, NetworkAudit.offer, "\(rowLabel) - offered to \(pool)")
        bumpAutoCounter(job, source: source, attemptNumber: attemptNumber)
        recordTelemetryStart(job, source: source, attemptNumber: attemptNumber)
        await settleAgents()
        return .offered(task: task)
    }

    /// The number the job's pull request or issue has: the one it dedups on, else the one
    /// in its link (an issue fix, and a PR in one of the Other checkouts, carry only that).
    private func networkNumber(_ job: AgentJob) -> Int? {
        job.prNumber ?? job.prURL.flatMap(PRRef.itemKey(url:)).flatMap(PRRef.splitItemKey)?.number
    }

    /// The repository the job works in, as `PRRef.LocalRepo.key`: the one its link names,
    /// else its checkout's, and the primary root's for a job that names no checkout. ""
    /// for a checkout that is no linked repository's.
    private func networkRepoKey(_ job: AgentJob) -> String {
        if let root = job.prURL.flatMap(PRRef.itemKey(url:)).flatMap(PRRef.splitItemKey)?.root {
            return root
        }
        guard let directory = job.directory else { return primaryKey }
        return wizardRepos.first { $0.path == directory }?.key ?? ""
    }

    /// Review a PR someone asked me to review (`reviewRequestConfig`) — the review-request
    /// monitor's job builder. `attemptNumber` ≥2 means a retry of a review a previous
    /// agent left unaddressed.
    @discardableResult
    private func dispatchReviewRequest(_ r: AutofixMonitor.ReviewRequest, attemptNumber: Int = 1) async -> Bool {
        // Auto-approvals must be enabled AND no configured suppressor may match (SKILL /
        // installer / community PR) for an auto-review to submit a verdict. Otherwise it's
        // comments-only and the final call stays with me.
        let reasons = verdictPolicy.withholdReasons(files: r.files, authorAssociation: r.authorAssociation)
        let verdict = autoApproveEnabled && reasons.isEmpty
        // Without a real verdict, a clean review still soft-approves (thank-you COMMENT
        // review, no APPROVE) unless the user turned that off too. Moot when `verdict` is true.
        let soft = softApproveEnabled
        let tag: String
        if verdict {
            tag = " +verdict"
        } else {
            let why = !autoApproveEnabled ? "auto-approvals off" : reasons.joined(separator: ", ")
            tag = soft ? " ~soft-approve (\(why))" : " −verdict (\(why))"
        }
        let key = item(url: r.url, number: r.number)
        guard let root = root(ofItem: key) else { return false }
        let cfg = reviewRequestConfig(r, root: root, verdict: verdict)
        let job = AgentJob(kind: "review", auditAction: "review-req",
                           label: "Review-req · \(itemLabel(key)) (@\(r.author))\(tag)",
                           prompt: cfg.buildPrompt(), prURL: r.url, prNumber: r.number,
                           authorLogin: r.author,
                           ledgerKey: AutofixWork.ledgerKey(kind: AutofixWork.kindReviewReq,
                                                            prURL: r.url, headSha: r.headSha),
                           counter: .reviewRequests, attemptStamp: AttemptStamp.reviewRequest(r),
                           directory: root.path, allows: .init(review: cfg))
        return await dispatchAgent(job, source: .auto, attemptNumber: attemptNumber).didSpawn
    }

    /// The review-request monitor's review of `r` in `root`, at `autoReviewDepth(of:me:)`
    /// and left on the PR; `verdict` lets a clean one approve, and without it a clean
    /// one soft-approves unless that is switched off.
    func reviewRequestConfig(_ r: AutofixMonitor.ReviewRequest, root: PRRef.LocalRepo,
                             verdict: Bool) -> ReviewConfig {
        let me = knownMe(for: root)
        var cfg = ReviewConfig(depth: autoReviewDepth(of: r.author, me: me),
                               target: .specific, me: me, markReady: false,
                               leaveReviews: true, replyToReviews: othersThreadsOn(root),
                               specificPR: String(r.number),
                               softApprove: softApproveEnabled, specificAuthor: .theirs)
        cfg.automaticVerdict = verdict
        cfg.home = root
        return cfg
    }

    var reviewRequestsHandled: Int {
        get { UserDefaults.standard.integer(forKey: Keys.reviewRequestsHandled) }
        set { persist(newValue, forKey: Keys.reviewRequestsHandled) }
    }
    /// Item key -> our attempt record (request stamp, last dispatch, attempt count).
    /// Persisted as JSON so the retry backoff survives an applet restart.
    private func loadReviewReqAttempts() -> [String: ReviewAttempt] {
        guard let data = storedJSON(forKey: Keys.reviewReqAttempts),
              let decoded = try? JSONDecoder().decode([String: ReviewAttempt].self, from: data)
        else { return [:] }
        return Store.migrated(decoded, primary: primaryKey)
    }
    private func saveReviewReqAttempts(_ map: [String: ReviewAttempt]) {
        persistJSON(map, forKey: Keys.reviewReqAttempts)
    }

    /// Spawn the appropriate action-button agent for a detected transition and track
    /// it, mirroring exactly what the Resolve-conflicts / Review wizards do
    /// (`autofixThreadsDepth`, don't-mark-ready / no-formal-review / reply-"Fixed in <hash>").
    private func dispatchAutofix(_ event: AutofixEvent) async {
        switch event {
        case .review(let s):
            _ = await dispatchMyReview(s)   // shared with the offline-review reconciler
        case .conflict:
            // Conflicts are handled by the level-triggered `reconcileMyConflicts` (same
            // poll sees the CONFLICTING state, so nothing is slower) — which also covers
            // conflicts that predate the baseline and retries failed spawns with backoff.
            break
        }
    }

    /// Resolve the conflicts on one PR — the job builder shared by the conflicts
    /// reconciler (`.auto`) and the panel's per-row button (`.panel`). Everything
    /// else (dedup, focus, label, counter) is the pipeline's.
    @discardableResult
    private func dispatchConflictFix(number: Int, url: String,
                                     attemptNumber: Int = 1,
                                     source: AgentDispatchGate.Source,
                                     headSha: String = "") async -> DispatchOutcome {
        let key = item(url: url, number: number)
        // An item in no root is skipped: that number in the primary is another PR.
        guard let root = root(ofItem: key) else { return .failed("\(key) is in no repo root") }
        var cfg = ConflictConfig(target: .specific, me: knownMe(for: root), specificPR: String(number))
        cfg.home = root
        let job = AgentJob(kind: "conflicts", auditAction: "conflicts",
                           label: "Resolve · \(itemLabel(key))",
                           prompt: cfg.buildPrompt(), prURL: url, prNumber: number,
                           authorLogin: nil,
                           ledgerKey: AutofixWork.ledgerKey(kind: AutofixWork.kindConflicts,
                                                            prURL: url, headSha: headSha),
                           counter: .conflicts, attemptStamp: headSha,
                           directory: root.path)
        return await dispatchAgent(job, source: source, attemptNumber: attemptNumber)
    }

    /// Fix the checks one of MY PRs fails where its base passes - the CI reconciler's job
    /// builder.
    @discardableResult
    private func dispatchCIFix(_ s: PRSnapshot, attemptNumber: Int) async -> DispatchOutcome {
        let key = item(url: s.url, number: s.number)
        guard let root = root(ofItem: key) else { return .failed("\(key) is in no repo root") }
        let cfg = CIFixConfig(specificPR: String(s.number), checks: s.ciRegressions, home: root)
        let job = AgentJob(kind: "ci", auditAction: "ci",
                           label: "Fix CI · \(itemLabel(key))",
                           prompt: cfg.buildPrompt(), prURL: s.url, prNumber: s.number,
                           authorLogin: nil,
                           ledgerKey: AutofixWork.ledgerKey(kind: AutofixWork.kindCI,
                                                            prURL: s.url, headSha: s.headSha),
                           counter: .ci, attemptStamp: AttemptStamp.failingCI(s),
                           directory: root.path)
        return await dispatchAgent(job, source: .auto, attemptNumber: attemptNumber)
    }

    /// Reply-to-reviews on one of MY PRs (at `autofixThreadsDepth`, fix-on-branch,
    /// "Fixed in <hash>", no formal review) — the my-reviews monitor's job builder. Returns
    /// whether an agent launched, so the reconciler only starts its backoff on a real spawn.
    @discardableResult
    private func dispatchMyReview(_ s: PRSnapshot, attemptNumber: Int = 1) async -> Bool {
        let key = item(url: s.url, number: s.number)
        guard let root = root(ofItem: key) else { return false }
        var cfg = ReviewConfig(depth: autofixThreadsDepth, target: .specific, me: knownMe(for: root),
                               markReady: false, leaveReviews: false,
                               replyToReviews: othersThreadsOn(root),
                               specificPR: String(s.number), specificAuthor: .mine)
        cfg.home = root
        let job = AgentJob(kind: "review", auditAction: "review-reply",
                           label: "Review · \(itemLabel(key))",
                           prompt: cfg.buildPrompt(), prURL: s.url, prNumber: s.number,
                           authorLogin: nil,
                           ledgerKey: AutofixWork.ledgerKey(kind: AutofixWork.kindReviewReply,
                                                            prURL: s.url, headSha: s.headSha),
                           counter: .myReviews, attemptStamp: AttemptStamp.unresolvedReview,
                           directory: root.path, allows: .init(review: cfg))
        return await dispatchAgent(job, source: .auto, attemptNumber: attemptNumber).didSpawn
    }

    /// Item key -> our attempt record for reviews received on my own PRs (unresolved
    /// threads). Persisted as JSON so the retry backoff survives an applet restart.
    private func loadMyReviewAttempts() -> [String: ReviewAttempt] {
        guard let data = storedJSON(forKey: Keys.myReviewAttempts),
              let decoded = try? JSONDecoder().decode([String: ReviewAttempt].self, from: data)
        else { return [:] }
        return Store.migrated(decoded, primary: primaryKey)
    }
    private func saveMyReviewAttempts(_ map: [String: ReviewAttempt]) {
        persistJSON(map, forKey: Keys.myReviewAttempts)
    }

    /// The pipeline's attempt records, by `PipelineEffect.key`. Not private: written from
    /// `PipelineMonitor.swift`.
    func loadPipelineAttempts() -> [String: ReviewAttempt] {
        guard let data = storedJSON(forKey: Keys.pipelineAttempts),
              let decoded = try? JSONDecoder().decode([String: ReviewAttempt].self, from: data)
        else { return [:] }
        return decoded
    }
    func savePipelineAttempts(_ map: [String: ReviewAttempt]) {
        persistJSON(map, forKey: Keys.pipelineAttempts)
    }

    /// The primary root's key, which owns the bare-number keys a single-repo build stored.
    private var primaryKey: String { roots[0].key }
    /// The item a fetched PR's URL names, else `number` in the root of key `root`.
    nonisolated static func item(url: String, number: Int, root: String) -> String {
        PRRef.itemKey(url: url) ?? PRRef.migrateItemKey(String(number), primary: root)
    }
    private func item(url: String, number: Int) -> String {
        Store.item(url: url, number: number, root: primaryKey)
    }
    /// A persisted per-item map with its legacy bare-number keys read as `primary`'s
    /// items. A key already migrated wins over a legacy twin.
    nonisolated static func migrated<V>(_ map: [String: V], primary: String) -> [String: V] {
        var out: [String: V] = [:]
        for (key, value) in map {
            let item = PRRef.migrateItemKey(key, primary: primary)
            if item == key || out[item] == nil { out[item] = value }
        }
        return out
    }

    // MARK: - Approved-PR actions (merge / resolve conflicts from the panel)

    /// Items (`PRRef.itemKey`) currently being merged (drives the row button's spinner +
    /// guards double-taps).
    @Published var mergingPRs: Set<String> = []
    /// Items with a PR-scoped spawn in flight: same double-tap guard as `mergingPRs`,
    /// inserted before the seconds-long spawn await (see `dispatchAgent`).
    @Published var resolvingPRs: Set<String> = []

    /// Merge an approved PR of the panel's root straight from the applet (squash,
    /// matching the repo's convention) instead of opening the website. Refreshes on
    /// success so the PR drops off the Approved list; surfaces any error (e.g. checks
    /// still pending).
    func mergePR(_ pr: OpenPR) async {
        let root = selectedRoot
        let key = Store.item(url: pr.url, number: pr.number, root: root.key)
        guard !mergingPRs.contains(key) else { return }
        let label = itemLabel(key)
        mergingPRs.insert(key)
        defer { mergingPRs.remove(key) }
        do {
            if root.isGitLab {
                // Merge now or fail, like `gh pr merge`, not once a running pipeline passes.
                _ = try await GLab.run(["mr", "merge", "\(pr.number)", "--squash", "--yes",
                                        "--auto-merge=false"]
                                       + GLab.repoFlag(host: root.host, slug: root.slug))
            } else {
                _ = try await GH.run(["pr", "merge", "\(pr.number)", "--repo", root.slug, "--squash"])
            }
            AuditLog.log("panel", "merge", "Merged \(label)")
            refreshAudit()
            await refresh()
        } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            self.error = "Merge \(label) failed: \(msg)"
            AuditLog.log("panel", "merge-failed", "Merge \(label) failed: \(msg.prefix(120))")
            refreshAudit()
        }
    }

    /// Dispatch a Resolve-conflicts agent for one PR (the blue button shown when a PR
    /// conflicts) — the very same job the reconciler dispatches, through the same
    /// pipeline; only the trigger (a click) differs.
    func resolveConflicts(for pr: OpenPR) async {
        let label = itemLabel(item(url: pr.url, number: pr.number))
        switch await dispatchConflictFix(number: pr.number, url: pr.url, source: .panel) {
        case .failed:
            self.error = "Resolve \(label) failed to spawn — see the activity log."
        case .inFlight:
            self.error = "Resolve \(label): an agent is already on this PR."
        case .networkRefused(let why), .networkDown(let why):
            self.error = "Resolve \(label) was not offered: \(why)."
        case .spawned, .offered, .offering, .banned, .banListUnreadable, .atCapacity,
             .unaffordable, .lowDisk, .lowMemory, .notAllowed, .notDue:
            // `.atCapacity`, `.unaffordable`, `.lowDisk` and `.lowMemory` are answers only a
            // monitor gets - none of the automatic-task cap, the spending budget and the disk
            // and memory floors applies to a click - and `.notAllowed` speaks for the review
            // monitor's finds and `.notDue` for a cleanup, never a conflict.
            break
        }
    }

    // Persisted so restarts don't re-dispatch, and the pill's counts survive.
    private var autofixConflictsHandled: Int {
        get { UserDefaults.standard.integer(forKey: Keys.autofixConflicts) }
        set { persist(newValue, forKey: Keys.autofixConflicts) }
    }
    private var autofixCIHandled: Int {
        get { UserDefaults.standard.integer(forKey: Keys.autofixCI) }
        set { persist(newValue, forKey: Keys.autofixCI) }
    }
    private var autofixReviewsHandled: Int {
        get { UserDefaults.standard.integer(forKey: Keys.autofixReviews) }
        set { persist(newValue, forKey: Keys.autofixReviews) }
    }
    private func loadAutofixFingerprints() -> [String: PRFingerprint] {
        guard let data = storedJSON(forKey: Keys.autofixFingerprints),
              let decoded = try? JSONDecoder().decode([String: PRFingerprint].self, from: data)
        else { return [:] }
        return Store.migrated(decoded, primary: primaryKey)
    }
    private func saveAutofixFingerprints(_ fps: [String: PRFingerprint]) {
        persistJSON(fps, forKey: Keys.autofixFingerprints)
    }

    // MARK: Claude API-error terminal watcher

    /// How often to scan terminals for a stalled agent. 20s by default; env-overridable.
    static var apiWatchInterval: TimeInterval {
        let secs = ProcessInfo.processInfo.environment["DIPLOMAT_APIWATCH_SECS"].flatMap(Double.init)
        return max(5, secs ?? 20)
    }
    /// Base delay before re-nudging the same tty. Doubles on every successive retry to a
    /// session that keeps erroring (exponential backoff), so an agent stuck on a persistent
    /// overload isn't hammered every two minutes forever.
    static let apiWatchCooldown: TimeInterval = 120
    /// Backoff ceiling: never wait longer than this between retries to one session.
    static let apiWatchMaxBackoff: TimeInterval = 3 * 60 * 60   // 3h
    private var apiWatchTask: Task<Void, Never>?

    /// Per-tty backoff state: when the next nudge is allowed, and the interval that got us
    /// there (doubled to schedule the one after). Cleared when the session recovers.
    private struct ApiBackoff { var nextAllowed: Date; var interval: TimeInterval }
    private var apiErrorBackoff: [String: ApiBackoff] = [:]

    /// Per-tty last erroring tail — the previous-scan half of
    /// `ApiErrorMatch.isConfirmedStall`, whose doc comment carries what that gate can and
    /// cannot separate. Pruned alongside `apiErrorBackoff` to currently-erroring ttys.
    private var apiErrorSeenTail: [String: String] = [:]

    /// Compact "2m" / "45m" / "3h" for the audit line.
    static func humanInterval(_ s: TimeInterval) -> String {
        if s >= 3600 { return "\(Int((s / 3600).rounded()))h" }
        if s >= 60 { return "\(Int((s / 60).rounded()))m" }
        return "\(Int(s))s"
    }

    /// Count of nudges sent, for the Settings display.
    var apiWatchContinues: Int {
        get { UserDefaults.standard.integer(forKey: Keys.apiWatchContinues) }
        set { persist(newValue, forKey: Keys.apiWatchContinues) }
    }

    private func startApiErrorWatcher() {
        guard apiWatchTask == nil else { return }
        apiWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                await AppLog.timed("apiErrorScan") { await self?.runApiErrorScanOnce() }
                let ns = UInt64(Store.apiWatchInterval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
        }
    }

    /// Serializes overlapping scans (same shape as the autofix poll guard: the backoff
    /// map is read before and written after detached awaits).
    private var apiScanInFlight = false

    /// One scan: read every terminal's last visible lines and, for any session an agent
    /// is running in that shows a Claude API error (outside its cooldown), send the
    /// continue nudge to that exact session.
    func runApiErrorScanOnce() async {
        guard apiWatchEnabled, !apiScanInFlight else { return }
        apiScanInFlight = true
        defer { apiScanInFlight = false }
        // Unavailable = a source of the dump failed (automation permission revoked,
        // AppleEvent timeout, tmux listing nothing) — skip the whole scan rather than
        // treating it as "no sessions", which would wrongly clear every backoff and hide
        // the breakage.
        let dump = await Task.detached(priority: .utility) { ApiErrorWatcher.dumpSessionsCached() }.value
        guard let sessions = dump.value else { return }
        // The other half of "may this session be written to". Unreadable evidence —
        // the process table, or the tmux listings the walk out of a pane needs — skips
        // the scan for the same reason a failed dump does, and more: the answer decides
        // whether a line of text is typed into somebody's shell, so not knowing has to
        // mean not typing. Skipping also leaves the step's backoff and idle-confirmation
        // state alone, which an empty set would have pruned.
        let ttys = await Task.detached(priority: .utility) {
            AgentProbes.ttysRunningAnAgent(now: Date().timeIntervalSince1970)
        }.value
        guard let agentTTYs = ttys.value else { return }
        await apiErrorScanStep(sessions: sessions, agentTTYs: agentTTYs, now: Date()) { tty, message in
            await Task.detached(priority: .userInitiated) {
                ApiErrorWatcher.sendContinue(tty: tty, message: message)
            }.value
        }
    }

    /// The scan's whole decision — which sessions may be written to, which of those are
    /// confirmed stalled, and which are still inside a backoff — over evidence already
    /// read, with the writing left to `send`: a tty and the line to type into it.
    ///
    /// Split out so it can be driven without a terminal: everything above is AppleEvents
    /// and `ps`, and everything below types into somebody's session. `ApiWatchTest` is
    /// the check that drives it.
    func apiErrorScanStep(sessions: [ApiErrorWatcher.Session], agentTTYs: Set<String>,
                          now: Date, send: (String, String) async -> Bool) async {
        var erroring = Set<String>()
        for s in sessions {
            // A session no agent is running in is left alone whatever it shows. The
            // nudge is submitted as a line of input, so in a plain shell it is a command
            // — and a shell can show a matching tail for entirely innocent reasons.
            guard agentTTYs.contains(AgentProbes.shortTTY(s.tty)) else { continue }
            // Out-of-quota banners return false here (looksLikeApiError ignores them):
            // a quota-limited agent can't progress until its window resets, so nudging
            // it is pointless — only transient failures are nudged.
            guard ApiErrorMatch.looksLikeApiError(s.tail) else { continue }
            erroring.insert(s.tty)
            // Idle-confirmation (ApiErrorMatch.isConfirmedStall): only nudge a session
            // whose erroring tail is UNCHANGED since the previous scan. Costs one extra
            // scan (~apiWatchInterval) of latency on a real stall — nothing against a
            // feature meant for overnight overload stalls.
            let stalled = ApiErrorMatch.isConfirmedStall(previousTail: apiErrorSeenTail[s.tty],
                                                         currentTail: s.tail)
            apiErrorSeenTail[s.tty] = s.tail
            guard stalled else { continue }
            // Still inside this session's current backoff window — hold off.
            if let b = apiErrorBackoff[s.tty], now < b.nextAllowed { continue }
            let sent = await send(s.tty, ApiErrorWatcher.nudge(apiWatchMessage))
            // Only count/audit a nudge that actually landed — the send scripts now
            // report whether any session owned the tty.
            guard sent else { continue }
            apiWatchContinues += 1
            // Schedule the next retry: double the prior interval (base on first hit),
            // capped at the 3h ceiling.
            let next = apiErrorBackoff[s.tty].map { min($0.interval * 2, Store.apiWatchMaxBackoff) }
                ?? Store.apiWatchCooldown
            apiErrorBackoff[s.tty] = ApiBackoff(nextAllowed: now.addingTimeInterval(next), interval: next)
            AuditLog.log("auto", "nudge",
                "Continued a stalled agent (API error) on \(s.tty); "
                + "next retry in ≥ \(Store.humanInterval(next))")
        }
        // Keep backoff state ONLY for currently-erroring ttys: an on-screen session
        // that stopped erroring has recovered (reset to base), and a CLOSED session's
        // entry must not linger — macOS recycles tty numbers, so stale state would
        // misgate an unrelated new session on the same tty.
        apiErrorBackoff = apiErrorBackoff.filter { erroring.contains($0.key) }
        // Same pruning for the idle-confirmation tails: a tty that stopped erroring (or
        // closed — macOS recycles tty numbers) must start fresh, needing a new two-scan
        // confirmation before it can be nudged again.
        apiErrorSeenTail = apiErrorSeenTail.filter { erroring.contains($0.key) }
    }

    private func startProcessPoll() {
        guard processPollTask == nil else { return }
        processPollTask = Task { [weak self] in
            while !Task.isCancelled {
                await AppLog.timed("processPoll") {
                    await self?.refreshAutoTaskCount()
                    await self?.runNetworkCycleOnce()
                    await self?.refreshDeviceState()
                    self?.refreshBanList()
                    self?.refreshAudit()
                    self?.runTelemetrySampleOnce()
                }
                let ns = UInt64(Store.processPollInterval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
        }
    }

    // MARK: - Telemetry

    /// Re-fold the ledger for an open Telemetry screen. Cheap on a repaint:
    /// `TelemetryLog.load` caches the fold until the file actually changes.
    func refreshTelemetry() {
        let next = TelemetryLog.load()
        if next != telemetryLedger { telemetryLedger = next }
    }

    /// Record a monitor dispatch in the ledger. A wizard click is deliberately not
    /// recorded: the screen measures the MONITORS, and an operator's own click has no
    /// queue instant to be late against.
    ///
    /// `account` is the Claude Code account it went to, nil when none are configured.
    private func recordTelemetryStart(_ job: AgentJob, source: AgentDispatchGate.Source,
                                      attemptNumber: Int, account: String? = nil) {
        guard source == .auto, !job.ledgerKey.isEmpty else { return }
        TelemetryLog.started(key: job.ledgerKey, attempt: attemptNumber, account: account)
        refreshTelemetry()
    }

    /// True while a sample worker is out. The insisting probe can keep one alive for
    /// minutes — far longer than the gap between process polls — and until it writes,
    /// `TelemetryLog.sampleDue` still says a sample is owed, so without this the ledger
    /// would collect a burst of samples for one turn.
    private var takingTelemetrySample = false

    /// Take one quota/token reading for the ledger, off the main actor.
    ///
    /// Rides the process poll but answers to its own pacing: the share of this
    /// machine's tokens that goes on the monitored repo is worth knowing whether or
    /// not the monitors are enabled, and pricing the rate-limit window needs an
    /// unbroken sample series regardless. `TelemetryLog.sampleDue` does the pacing, so calling
    /// this more often than the sample interval is free. `force` skips it, for ↻.
    ///
    /// The worker is launched rather than awaited: its probe insists
    /// (`Quota.readings`), and the poll loop this rides has agent rows and device
    /// state to refresh every few seconds. It runs on a plain background queue rather
    /// than as a `Task`, because insisting means waiting out the endpoint's bucket —
    /// minutes of blocking, which must not sit on one of the cooperative pool's few
    /// threads.
    func runTelemetrySampleOnce(force: Bool = false) {
        guard !takingTelemetrySample, force || TelemetryLog.sampleDue() else { return }
        takingTelemetrySample = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            TelemetryLog.takeSample()
            let store = self
            Task { @MainActor in store?.finishTelemetrySample() }
        }
    }

    /// The sample is on disk: let the next turn take one, and re-fold for an open
    /// screen.
    private func finishTelemetrySample() {
        takingTelemetrySample = false
        refreshTelemetry()
    }

    /// Rows whose click is still being answered.
    private var activating: Set<String> = []

    /// Click a row: bring its terminal window to the front.
    ///
    /// The handle is exact, and belongs to a run this applet spawned. Failing it — a run
    /// nobody dispatched, one whose handle never landed — the agent's own process is
    /// walked out to whatever window is showing it (`TerminalFocus`), which is the only
    /// route to a live agent this applet did not open.
    ///
    /// A headless run has no window to raise until it is clicked, which opens one on it.
    ///
    /// A run with neither dismisses rather than pretending. If both fail the
    /// window is gone, so the tick is re-run to drop the dead row immediately rather than
    /// leaving it to linger. The AppleScript runs off the main thread so the panel
    /// never hitches.
    func activate(_ row: AgentRow) async -> FocusOutcome {
        guard row.isFocusable else { return .dismissed }
        // A second click while the first is opening a window would open another: iTerm
        // and Terminal attach only after their input settle.
        guard activating.insert(row.id).inserted else { return .focused }
        defer { activating.remove(row.id) }
        let (handle, tty, pid, term) = (row.window, row.record.tty, row.record.pid, terminal)
        let focused = await Task.detached(priority: .userInitiated) {
            if let handle, AgentWindows.focus(handle) { return true }
            return TerminalFocus.focus(tty: tty, pid: pid, attachIn: term)
        }.value
        if focused { return .focused }
        await settleAgents()
        return .dismissed
    }

    // MARK: - self-update

    /// Fetch origin and compare this build to upstream, off the UI thread. Guards against
    /// re-entry while an update is already in flight.
    func refreshUpdateStatus() {
        switch updateState {
        case .checking, .updating, .restarting: return
        default: break
        }
        updateState = .checking
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { SelfUpdate.check() }.value
            self?.updateState = .idle(result)
        }
    }

    /// Pull the checkout, rebuild `Diplomat.app`, relaunch it. The relaunched instance
    /// terminates this one (newest-wins singleton), so a successful run ends in `.restarting`
    /// with this process about to be replaced; only a failure leaves state to interact with.
    func updateApp() {
        switch updateState {
        case .updating, .restarting: return
        default: break
        }
        updateState = .updating(step: "pulling from origin…")
        Task { [weak self] in
            do {
                let commit = try await Task.detached(priority: .userInitiated) { try SelfUpdate.pull() }.value
                self?.updateState = .updating(step: "building the app at \(commit)…")
                try await Task.detached(priority: .userInitiated) { try SelfUpdate.rebuild() }.value
                self?.updateState = .updating(step: "relaunching…")
                try await Task.detached(priority: .userInitiated) { try SelfUpdate.relaunch(background: false) }.value
                self?.updateState = .restarting(commit: commit)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                SelfUpdate.schedLog("update failed: \(message)")
                self?.updateState = .failed(message)
            }
        }
    }

    // MARK: tool data (delegated to the shared core engine)

    func count(for kind: ToolKind) -> Int {
        ToolData.count(for: kind, prs: prs, issues: issues, me: listedMe, othersThreads: listedOthersThreads)
    }
    func items(for kind: ToolKind) -> [DisplayItem] {
        ToolData.items(for: kind, prs: prs, issues: issues, me: listedMe, othersThreads: listedOthersThreads)
    }
    func lookup(_ number: Int) -> LookupResult {
        ToolData.lookup(number, prs: prs, issues: issues, me: listedMe, othersThreads: listedOthersThreads,
                        visible: visibleTools)
    }
    private var listedOthersThreads: Bool { roots.first { $0.key == listedKey }.map(othersThreadsOn) ?? false }
}

/// A monitor loop's sleep, which `wake()` ends early so the loop re-reads a period
/// changed while it slept.
@MainActor
final class LoopSleep {
    private var current: Task<Void, Never>?

    func sleep(_ seconds: TimeInterval) async {
        let sleep = Task { _ = try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        current = sleep
        await sleep.value
    }

    func wake() { current?.cancel() }
}

/// The self-update flow's UI state, mirroring the phases of the Linux front-end's
/// `update_state` dict: checking → idle(result) → updating(step) → restarting, or failed.
enum AppUpdateState: Equatable {
    case checking
    case idle(SelfUpdate.CheckResult)
    case updating(step: String)
    case restarting(commit: String)
    case failed(String)

    /// True while a check or an update is in flight — the Update button is disabled then.
    var isBusy: Bool {
        switch self {
        case .checking, .updating, .restarting: return true
        case .idle, .failed: return false
        }
    }
}

/// A wizard's run config, as `Store.wizardRun` fills it in.
protocol WizardRunConfig {
    var me: String { get set }
    var home: PRRef.LocalRepo? { get set }
    var localRepos: [PRRef.LocalRepo]? { get set }
    var targetLocal: PRRef.LocalRepo? { get }
}

extension ReviewConfig: WizardRunConfig {}
extension IssueConfig: WizardRunConfig {}
extension ConflictConfig: WizardRunConfig {}
