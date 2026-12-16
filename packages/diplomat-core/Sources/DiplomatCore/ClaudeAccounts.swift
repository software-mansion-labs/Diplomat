import Foundation

/// One Claude Code sign-in automatic work can run on: a Claude Code config directory
/// (`CLAUDE_CONFIG_DIR`) the operator has logged in under.
public struct ClaudeAccount: Equatable, Sendable {
    /// The key the ledger and run records name it by: "" for Claude Code's default
    /// directory, else `dir`. Empty for the default so samples written before accounts
    /// existed continue its line.
    public let id: String
    public let name: String
    /// Absolute, `~` expanded. The default account's files are read from
    /// `AgentModel.claudeHomeURL()` instead, which honours `DIPLOMAT_CLAUDE_DIR`.
    public let dir: String

    public init(id: String, name: String, dir: String) {
        self.id = id
        self.name = name
        self.dir = dir
    }

    public var isDefault: Bool { id.isEmpty }

    /// Where its credentials file and `projects/` transcripts live.
    public var home: URL {
        isDefault ? AgentModel.claudeHomeURL() : URL(fileURLWithPath: dir, isDirectory: true)
    }

    /// Claude Code's state file, holding `hasCompletedOnboarding` and each folder's
    /// `projects[<dir>].hasTrustDialogAccepted`. The default account's sits beside its home.
    public var stateFile: URL {
        (isDefault ? home.deletingLastPathComponent() : home).appendingPathComponent(".claude.json")
    }

    /// The login-Keychain item Claude Code keeps this account's OAuth token in on macOS:
    /// suffixed with the first 8 hex digits of SHA-256 of `CLAUDE_CONFIG_DIR` when that
    /// is set.
    public var keychainService: String {
        isDefault ? "Claude Code-credentials"
            : "Claude Code-credentials-" + SHA256.hex(Array(dir.utf8)).prefix(8)
    }
}

/// Which account the next Claude Code task goes to, when several are configured.
public enum ClaudeAccountStrategy: String, CaseIterable, Sendable {
    /// The one whose 7-day window resets soonest, so what it has left is used before
    /// the reset wipes it.
    case reset
    /// The first in the list with room; the rest are fallbacks.
    case ordered

    public static func from(_ raw: String) -> ClaudeAccountStrategy {
        ClaudeAccountStrategy(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .reset
    }
}

/// The configured Claude Code accounts and the pure half of choosing between them.
/// Python twin: `diplomat_runtime/claudeaccounts.py`.
public enum ClaudeAccounts {
    /// `~/.diplomat/config.json`: `[{"name": …, "dir": …}]`. Absent or empty = the
    /// default directory alone, and nothing about a spawn changes.
    public static let accountsKey = "claudeAccounts"
    public static let strategyKey = "claudeAccountStrategy"
    public static let configDirEnv = "CLAUDE_CONFIG_DIR"

    /// What the quota probe read of one account.
    public struct Reading: Equatable, Sendable {
        /// Fraction of the 7-day window unspent, 0...1.
        public let weekLeft: Double
        /// Epoch seconds the window resets at, when the endpoint said.
        public let resetsAt: Double?

        public init(weekLeft: Double, resetsAt: Double?) {
            self.weekLeft = weekLeft
            self.resetsAt = resetsAt
        }
    }

    static func defaultDir() -> String {
        normalized(PrivateFiles.home.appendingPathComponent(".claude").path)
    }

    /// `path` made absolute and lexically clean, as Python's `os.path.normpath` does.
    /// Not `standardizedFileURL`: on macOS that drops a `/private` prefix when the rest
    /// exists, and this is exported as `CLAUDE_CONFIG_DIR` and hashed into the Keychain
    /// item's name.
    static func normalized(_ path: String) -> String {
        let abs = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
        var parts: [Substring] = []
        for part in abs.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        let lead = abs.hasPrefix("//") && !abs.hasPrefix("///") ? "//" : "/"
        return lead + parts.joined(separator: "/")
    }

    /// The `claudeAccounts` value parsed: entries without a `dir` and repeats of one are
    /// dropped, a blank `name` falls back to the directory's own name.
    public static func parse(_ raw: Any?) -> [ClaudeAccount] {
        guard let list = raw as? [Any] else { return [] }
        let home = defaultDir()
        var out: [ClaudeAccount] = []
        for entry in list {
            guard let obj = entry as? [String: Any],
                  let rawDir = (obj["dir"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawDir.isEmpty else { continue }
            let dir = normalized(PrivateFiles.expandingTilde(rawDir))
            let id = dir == home ? "" : dir
            guard !out.contains(where: { $0.id == id }) else { continue }
            let named = ((obj["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(ClaudeAccount(id: id, name: named.isEmpty ? (dir as NSString).lastPathComponent : named,
                                     dir: dir))
        }
        return out
    }

    private static func config() -> [String: Any] {
        guard let data = try? Data(contentsOf: AgentModel.configURL()),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [:] }
        return obj
    }

    /// The accounts the operator listed, in their order; empty when none are.
    public static func configured() -> [ClaudeAccount] { parse(config()[accountsKey]) }

    /// The accounts in use: the configured ones, else the default directory alone.
    public static func all() -> [ClaudeAccount] {
        let listed = configured()
        return listed.isEmpty
            ? [ClaudeAccount(id: "", name: "Claude Code", dir: defaultDir())]
            : listed
    }

    public static func strategy() -> ClaudeAccountStrategy {
        .from(config()[strategyKey] as? String ?? "")
    }

    /// `accounts` in the order the next task should try them.
    ///
    /// `ordered` keeps the list's order. `reset` puts the accounts with a reading first,
    /// soonest reset first (one with no reset time after those with one), then the
    /// unread ones in list order: an account the probe cannot read is still usable, as
    /// the budget gate treats it, but it is no evidence of an earlier reset.
    public static func order(_ accounts: [ClaudeAccount], readings: [String: Reading],
                             strategy: ClaudeAccountStrategy) -> [ClaudeAccount] {
        guard strategy == .reset else { return accounts }
        let indexed = Array(accounts.enumerated())
        let read = indexed.filter { readings[$0.element.id] != nil }.sorted {
            let a = readings[$0.element.id]?.resetsAt ?? .infinity
            let b = readings[$1.element.id]?.resetsAt ?? .infinity
            return a != b ? a < b : $0.offset < $1.offset
        }
        let unread = indexed.filter { readings[$0.element.id] == nil }
        return (read + unread).map(\.element)
    }

    /// What a spawn's inner shell runs ahead of the agent, so it signs in as `account`:
    /// nil (no accounts configured) leaves the environment as it was.
    public static func shellPrefix(_ account: ClaudeAccount?) -> String {
        guard let account else { return "" }
        if account.isDefault { return "unset \(configDirEnv); " }
        return "export \(configDirEnv)=\(AgentRunner.shq(account.dir)); "
    }

    /// `env` with `account`'s `CLAUDE_CONFIG_DIR`, for a `claude -p` child.
    public static func apply(_ account: ClaudeAccount?, to env: [String: String]) -> [String: String] {
        guard let account else { return env }
        var out = env
        out[configDirEnv] = account.isDefault ? nil : account.dir
        return out
    }

    /// Has Claude Code refresh `account`'s OAuth login, which it otherwise does only when
    /// it next runs there: `claude mcp list` renews an expired one on the way (`claude auth
    /// status` does not). Bounded, and silent on failure; the next read tells.
    public static func refreshLogin(_ account: ClaudeAccount, timeout: TimeInterval) {
        guard let claude = CommsClassifier.binary() else { return }
        _ = CommsClassifier.execute(claude, ["mcp", "list"], input: Data(), timeout: timeout,
                                    environment: apply(account, to: CommsClassifier.childEnvironment))
    }

    // MARK: - The account in use

    /// Where the front-ends publish the account their last pick chose, for the `claude
    /// -p` calls the core makes (Comms triage, Pipeline rating), which cannot probe.
    static func currentURL() -> URL {
        PrivateFiles.home.appendingPathComponent(".diplomat/pr-monitor/claude-account.json")
    }

    /// Record `account` as the one in use. Best-effort; rewritten only when it changes.
    public static func publish(_ account: ClaudeAccount) {
        let url = currentURL()
        if let data = try? Data(contentsOf: url),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           obj["id"] as? String == account.id { return }
        guard let data = try? JSONSerialization.data(withJSONObject: ["id": account.id]) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// The configured account last published, else the first configured; nil when none
    /// are configured.
    public static func current() -> ClaudeAccount? {
        let listed = configured()
        guard let first = listed.first else { return nil }
        guard let data = try? Data(contentsOf: currentURL()),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = obj["id"] as? String else { return first }
        return listed.first { $0.id == id } ?? first
    }

    // MARK: - Claude Code's own state

    private static func state(_ account: ClaudeAccount) -> [String: Any]? {
        (try? Data(contentsOf: account.stateFile)).flatMap { JSONInput.parse($0) }
    }

    /// Whether `account` has a state file `trust` can record first-run setup done in. One
    /// without stops every agent at its theme picker.
    public static func isSetUp(_ account: ClaudeAccount) -> Bool {
        state(account) != nil
    }

    /// Whether `account` trusts `dir` or a folder above it. Claude Code keys folders by
    /// their physical path, so `dir` is read through its symlinks when it exists.
    public static func trusts(_ account: ClaudeAccount, dir: String) -> Bool {
        guard let projects = state(account)?["projects"] as? [String: Any] else { return false }
        let trusted = Set(projects.compactMap { key, value in
            JSONInput.flag((value as? [String: Any])?["hasTrustDialogAccepted"]) ? normalized(key) : nil
        })
        var path = OpenCodeCLI.physicalPath(normalized(dir))
        while !trusted.contains(path) {
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path { return false }
            path = parent
        }
        return true
    }

    /// Records `dir` trusted and Claude Code's first-run setup done in `account`'s
    /// state file (nil: the default account's), so an agent started in `dir` stops at
    /// neither the trust prompt nor the theme picker. Inside a git repo Claude Code
    /// ignores trust in any folder above the repo's root, so each folder is trusted
    /// itself, by its physical path as Claude Code keys it. A missing or unreadable file
    /// is left alone rather than replaced.
    public static func trust(_ dir: String, for account: ClaudeAccount?) {
        let account = account ?? ClaudeAccount(id: "", name: "Claude Code", dir: defaultDir())
        let file = URL(fileURLWithPath: OpenCodeCLI.physicalPath(account.stateFile.path))
        guard let data = try? Data(contentsOf: file),
              var state = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        let key = OpenCodeCLI.physicalPath(normalized(PrivateFiles.expandingTilde(dir)))
        var projects = state["projects"] as? [String: Any] ?? [:]
        var entry = projects[key] as? [String: Any] ?? [:]
        guard entry["hasTrustDialogAccepted"] as? Bool != true
                || state["hasCompletedOnboarding"] as? Bool != true else { return }
        entry["hasTrustDialogAccepted"] = true
        projects[key] = entry
        state["projects"] = projects
        state["hasCompletedOnboarding"] = true
        guard JSONSerialization.isValidJSONObject(state),
              let out = try? JSONSerialization.data(withJSONObject: state,
                                                    options: [.prettyPrinted, .withoutEscapingSlashes])
        else { return }
        PrivateFiles.writeWhole(out, to: file)
    }
}