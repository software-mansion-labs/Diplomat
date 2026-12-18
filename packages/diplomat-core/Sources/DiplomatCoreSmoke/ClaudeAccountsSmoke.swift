import Foundation
import DiplomatCore

/// Twin of tests/test_claude_accounts_core.py; the telemetry half is diffed against
/// Python in test_telemetry_parity.py.
func claudeAccountsSmoke() throws {
    section("claude accounts")
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(
        "diplomat-smoke-accounts-\(UUID().uuidString)", isDirectory: true).standardizedFileURL
    let names = ["HOME", "DIPLOMAT_CONFIG", "DIPLOMAT_CLAUDE_DIR", "DIPLOMAT_CLAUDE",
                 ClaudeAccounts.configDirEnv]
    let saved = names.map { ($0, ProcessInfo.processInfo.environment[$0]) }
    defer {
        for (name, value) in saved { if let value { setenv(name, value, 1) } else { unsetenv(name) } }
        try? fm.removeItem(at: home)
    }
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    setenv("HOME", home.path, 1)
    let config = home.appendingPathComponent("config.json")
    setenv("DIPLOMAT_CONFIG", config.path, 1)
    let h = home.path

    // parse
    let parsed = ClaudeAccounts.parse([
        ["name": "Personal", "dir": "~/.claude/"],
        ["name": "  ", "dir": " ~/.claude-gmail\n"],
        ["name": "Again", "dir": "\(h)/.claude-gmail"],
        ["name": "Work", "dir": "~/x/../.claude-swm"],
        ["name": "no dir"],
        ["name": "blank", "dir": "  "],
        ["name": "number", "dir": 5],
        "junk",
        ["name": "Private", "dir": "/private\(h)"],
    ] as [Any])
    check(parsed.map(\.id) == ["", "\(h)/.claude-gmail", "\(h)/.claude-swm", "/private\(h)"],
          "ids: \(parsed.map(\.id))")
    check(parsed.map(\.name) == ["Personal", ".claude-gmail", "Work", "Private"],
          "a blank name is the directory's own: \(parsed.map(\.name))")
    check(parsed.map(\.dir) == ["\(h)/.claude", "\(h)/.claude-gmail", "\(h)/.claude-swm", "/private\(h)"],
          "dirs: \(parsed.map(\.dir))")
    check(ClaudeAccounts.parse(["dir": "/x"]).isEmpty && ClaudeAccounts.parse(nil).isEmpty,
          "a value that is not a list holds no accounts")
    check(ClaudeAccounts.parse([["dir": "/"]]).first?.name == "/", "the root's name")

    // configured / all / strategy
    check(ClaudeAccounts.configured().isEmpty, "no config file, no accounts")
    check(ClaudeAccounts.all() == [ClaudeAccount(id: "", name: "Claude Code", dir: "\(h)/.claude")],
          "with none configured, the default directory alone: \(ClaudeAccounts.all())")
    check(ClaudeAccounts.strategy() == .reset && ClaudeAccounts.current() == nil)
    try Data(#"{"claudeAccounts": [{"name": "Gmail", "dir": "~/.claude-gmail"}, {"name": "Me", "dir": "~/.claude"}], "claudeAccountStrategy": " ordered\n"}"#.utf8)
        .write(to: config)
    let gmail = ClaudeAccount(id: "\(h)/.claude-gmail", name: "Gmail", dir: "\(h)/.claude-gmail")
    let me = ClaudeAccount(id: "", name: "Me", dir: "\(h)/.claude")
    check(ClaudeAccounts.configured() == [gmail, me] && ClaudeAccounts.all() == [gmail, me])
    check(ClaudeAccounts.strategy() == .ordered, "the strategy is read trimmed")
    check(ClaudeAccountStrategy.from("random") == .reset && ClaudeAccountStrategy.from("") == .reset)

    // current / publish
    let current = home.appendingPathComponent(".diplomat/pr-monitor/claude-account.json")
    check(ClaudeAccounts.current() == gmail, "nothing published: the first configured")
    ClaudeAccounts.publish(me)
    check(ClaudeAccounts.current() == me, "the default account's \"\" id is a published id")
    ClaudeAccounts.publish(gmail)
    check(ClaudeAccounts.current() == gmail)
    let old = Date(timeIntervalSince1970: 1_000_000)
    try fm.setAttributes([.modificationDate: old], ofItemAtPath: current.path)
    ClaudeAccounts.publish(gmail)
    check((try fm.attributesOfItem(atPath: current.path)[.modificationDate] as? Date) == old,
          "publishing the account already published rewrote the file")
    ClaudeAccounts.publish(me)
    check((try fm.attributesOfItem(atPath: current.path)[.modificationDate] as? Date) != old)
    try Data(#"{"id": "/gone"}"#.utf8).write(to: current)
    check(ClaudeAccounts.current() == gmail, "an account no longer configured: the first")

    // order
    func acct(_ id: String) -> ClaudeAccount { ClaudeAccount(id: id, name: id, dir: id.isEmpty ? "/d" : id) }
    let (a, b, c, d, e) = (acct(""), acct("/b"), acct("/c"), acct("/d"), acct("/e"))
    let readings: [String: ClaudeAccounts.Reading] = [
        "": .init(weekLeft: 0.5, resetsAt: 300),
        "/b": .init(weekLeft: 0.9, resetsAt: 100),
        "/c": .init(weekLeft: 0.1, resetsAt: nil),
        "/e": .init(weekLeft: 0.2, resetsAt: 100),
    ]
    let byReset = ClaudeAccounts.order([a, b, c, d, e], readings: readings, strategy: .reset)
    check(byReset.map(\.id) == ["/b", "/e", "", "/c", "/d"],
          "soonest reset first, ties in list order, no reset time after, unread last: \(byReset.map(\.id))")
    check(ClaudeAccounts.order([d, b, a, c], readings: ["": readings[""]!], strategy: .reset).map(\.id)
            == ["", "/d", "/b", "/c"], "the unread keep their list order")
    check(ClaudeAccounts.order([a, b, c, d, e], readings: readings, strategy: .ordered) == [a, b, c, d, e])

    // spawn prefix, run by a shell
    let quoted = ClaudeAccount(id: "/it's here", name: "q", dir: "/it's here")
    check(ClaudeAccounts.shellPrefix(nil) == "" && ClaudeAccounts.shellPrefix(a) == "unset CLAUDE_CONFIG_DIR; ")
    check(ClaudeAccounts.shellPrefix(gmail) == "export CLAUDE_CONFIG_DIR='\(h)/.claude-gmail'; ",
          ClaudeAccounts.shellPrefix(gmail))
    func shell(_ prefix: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", prefix + #"printf %s "${CLAUDE_CONFIG_DIR-unset}""#]
        p.environment = ["CLAUDE_CONFIG_DIR": "/before", "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
    check(try shell(ClaudeAccounts.shellPrefix(quoted)) == "/it's here", "a quote in the directory")
    check(try shell(ClaudeAccounts.shellPrefix(a)) == "unset", "the default account unsets it")
    check(try shell(ClaudeAccounts.shellPrefix(nil)) == "/before", "no accounts: the environment as it was")

    // apply
    let env = ["CLAUDE_CONFIG_DIR": "/before", "PATH": "/bin"]
    check(ClaudeAccounts.apply(nil, to: env) == env)
    check(ClaudeAccounts.apply(a, to: env) == ["PATH": "/bin"])
    check(ClaudeAccounts.apply(quoted, to: env) == ["CLAUDE_CONFIG_DIR": "/it's here", "PATH": "/bin"])

    // refreshLogin: `claude mcp list` signed in as the account asked for, not the one in use
    let claudeLog = home.appendingPathComponent("claude.log")
    let stub = home.appendingPathComponent("claude-stub")
    try """
    #!/bin/sh
    echo "$* ${CLAUDE_CONFIG_DIR-unset}" >> '\(claudeLog.path)'
    """.write(to: stub, atomically: true, encoding: .utf8)
    chmod(stub.path, 0o755)
    setenv("DIPLOMAT_CLAUDE", stub.path, 1)
    check(ClaudeAccounts.current() == gmail)
    ClaudeAccounts.refreshLogin(quoted, timeout: 10)
    ClaudeAccounts.refreshLogin(a, timeout: 10)
    let refreshed = (try? String(contentsOf: claudeLog, encoding: .utf8)) ?? ""
    check(refreshed == "mcp list /it's here\nmcp list unset\n", "refreshLogin ran: \(refreshed)")

    // where Claude Code keeps each account's sign-in
    check(a.keychainService == "Claude Code-credentials")
    check(ClaudeAccount(id: "x", name: "", dir: "/Users/latekvo/.claude-gmail").keychainService
            == "Claude Code-credentials-d14b0c46")
    check(ClaudeAccount(id: "x", name: "", dir: "/Users/latekvo/.claude-swm").keychainService
            == "Claude Code-credentials-0f0bcc9e")
    check(a.home.path == ProcessInfo.processInfo.environment["DIPLOMAT_CLAUDE_DIR"]
            && gmail.home.path == gmail.dir, "the default account's home honours DIPLOMAT_CLAUDE_DIR")

    // trust: written ahead of each Claude Code spawn
    func physical(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }
    func state(_ url: URL) -> NSDictionary {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? NSDictionary ?? [:]
    }
    let work = ClaudeAccount(id: "\(h)/.claude-work", name: "work", dir: "\(h)/.claude-work")
    let repo = home.appendingPathComponent("repo")
    try fm.createDirectory(at: repo, withIntermediateDirectories: true)
    try fm.createDirectory(atPath: work.dir, withIntermediateDirectories: true)
    let key = physical(repo.path)
    ClaudeAccounts.trust(repo.path, for: work)
    check(!fm.fileExists(atPath: work.stateFile.path), "a state file was made for no sign-in")
    try Data("not json".utf8).write(to: work.stateFile)
    ClaudeAccounts.trust(repo.path, for: work)
    check((try? String(contentsOf: work.stateFile, encoding: .utf8)) == "not json",
          "an unreadable state file was rewritten")
    // Foundation on macOS reads -1e400 as -infinity, which JSON cannot write back.
    let unwritable = #"{"tipsHistory": {"x": -1e400}}"#
    try Data(unwritable.utf8).write(to: work.stateFile)
    ClaudeAccounts.trust(repo.path, for: work)
    check((try? String(contentsOf: work.stateFile, encoding: .utf8)) == unwritable,
          "a state file JSON cannot write back was rewritten")
    try Data(#"{"oauthAccount": {"emailAddress": "a@b"}, "projects": {"/elsewhere": {"allowedTools": ["x"]}, "\#(key)": {"hasTrustDialogAccepted": false, "allowedTools": ["Bash"]}}}"#.utf8)
        .write(to: work.stateFile)
    chmod(work.stateFile.path, 0o600)
    ClaudeAccounts.trust(repo.path, for: work)
    let written = state(work.stateFile)
    check(written["projects"] as? NSDictionary == [
        key: ["hasTrustDialogAccepted": true, "allowedTools": ["Bash"]],
        "/elsewhere": ["allowedTools": ["x"]],
    ] as NSDictionary, "the folder trusted, its other fields and other folders kept: \(written)")
    check(written["hasCompletedOnboarding"] as? Bool == true
            && written["oauthAccount"] as? NSDictionary == ["emailAddress": "a@b"] as NSDictionary)
    check((try fm.attributesOfItem(atPath: work.stateFile.path)[.posixPermissions] as? Int) == 0o600,
          "the state file stays owner-only")
    check((try fm.contentsOfDirectory(atPath: work.dir)) == [".claude.json"], "a tmp file was left")
    try fm.setAttributes([.modificationDate: old], ofItemAtPath: work.stateFile.path)
    let inode = try fm.attributesOfItem(atPath: work.stateFile.path)[.systemFileNumber] as? Int
    ClaudeAccounts.trust(repo.path, for: work)
    let after = try fm.attributesOfItem(atPath: work.stateFile.path)
    check(after[.modificationDate] as? Date == old && after[.systemFileNumber] as? Int == inode,
          "a folder already trusted, setup done, was written again")
    try Data(#"{"projects": {"\#(key)": {"hasTrustDialogAccepted": true}}}"#.utf8).write(to: work.stateFile)
    ClaudeAccounts.trust(repo.path, for: work)
    check(state(work.stateFile)["hasCompletedOnboarding"] as? Bool == true,
          "setup not done is written where the folder is trusted already")

    let claudeHome = home.appendingPathComponent("default-home/.claude")
    try fm.createDirectory(at: claudeHome, withIntermediateDirectories: true)
    setenv("DIPLOMAT_CLAUDE_DIR", claudeHome.path, 1)
    let defaultState = home.appendingPathComponent("default-home/.claude.json")
    try Data("{}".utf8).write(to: defaultState)
    ClaudeAccounts.trust(repo.path, for: nil)
    let defaultEntry = (state(defaultState)["projects"] as? NSDictionary)?[key] as? NSDictionary
    check(defaultEntry?["hasTrustDialogAccepted"] as? Bool == true,
          "no account: the default account's file, beside its home")

    let dotfile = home.appendingPathComponent("dotfiles/claude.json")
    try fm.createDirectory(at: dotfile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: dotfile)
    try fm.removeItem(at: work.stateFile)
    try fm.createSymbolicLink(at: work.stateFile, withDestinationURL: dotfile)
    let linkedRepo = home.appendingPathComponent("link-to-repo")
    try fm.createSymbolicLink(at: linkedRepo, withDestinationURL: repo)
    ClaudeAccounts.trust(linkedRepo.path, for: work)
    check((try? fm.destinationOfSymbolicLink(atPath: work.stateFile.path)) == dotfile.path,
          "the operator's symlinked state file was replaced")
    check((state(dotfile)["projects"] as? NSDictionary)?.allKeys as? [String] == [key],
          "a folder is keyed by its physical path: \(state(dotfile))")

    // Claude Code's own state (twin of test_claude_accounts_state.py)
    let other = ClaudeAccount(id: "\(h)/.claude-gmail", name: "other", dir: "\(h)/.claude-gmail")
    unsetenv("DIPLOMAT_CLAUDE_DIR")
    check(a.stateFile.path == "\(h)/.claude.json", a.stateFile.path)
    check(other.stateFile.path == "\(h)/.claude-gmail/.claude.json", other.stateFile.path)
    setenv("DIPLOMAT_CLAUDE_DIR", "\(h)/fence/claude", 1)
    check(a.stateFile.path == "\(h)/fence/.claude.json", "the default account's honours DIPLOMAT_CLAUDE_DIR")
    func writeState(_ account: ClaudeAccount, _ text: String) throws {
        try fm.createDirectory(at: account.stateFile.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try Data(text.utf8).write(to: account.stateFile)
    }
    check(!ClaudeAccounts.isSetUp(other) && !ClaudeAccounts.trusts(other, dir: "/"),
          "no state file: not set up, trusts nothing")
    let stateFiles: [(String, Bool)] = [
        (#"{"hasCompletedOnboarding": true}"#, true),
        (#"{"hasCompletedOnboarding": false}"#, true),
        (#"{"theme": "dark"}"#, true),
        (#"[{"hasCompletedOnboarding": true}]"#, false),
        ("{not json", false),
    ]
    for (text, setUp) in stateFiles {
        try writeState(other, text)
        check(ClaudeAccounts.isSetUp(other) == setUp, "set up from \(text)")
    }
    try writeState(other, #"""
        {"projects": {"/w/repo": {"hasTrustDialogAccepted": true},
                      "/w/no": {"hasTrustDialogAccepted": false},
                      "/w/number": {"hasTrustDialogAccepted": 1},
                      "/w/slash/": {"hasTrustDialogAccepted": true},
                      "/w/dots/./x/..": {"hasTrustDialogAccepted": true},
                      "/w/other": {"allowedTools": []},
                      "/w/junk": "yes"}}
        """#)
    let trusted = ["/w/repo", "/w/repo/", "/w/repo/sub/deeper", "/w/slash/x", "/w/dots/y",
                   "/w/x/../repo/a"]
    let untrusted = ["/w", "/", "/w/repository", "/w/no", "/w/no/sub", "/w/number",
                     "/w/other", "/w/junk", "/w/repo/../no"]
    check(trusted.filter { !ClaudeAccounts.trusts(other, dir: $0) }.isEmpty
            && untrusted.filter { ClaudeAccounts.trusts(other, dir: $0) }.isEmpty,
          "trust covers a folder and everything under it: "
            + "\(trusted.filter { !ClaudeAccounts.trusts(other, dir: $0) }) "
            + "\(untrusted.filter { ClaudeAccounts.trusts(other, dir: $0) })")
    let real = home.appendingPathComponent("real/repo")
    try fm.createDirectory(at: real, withIntermediateDirectories: true)
    let link = home.appendingPathComponent("link")
    try fm.createSymbolicLink(at: link, withDestinationURL: home.appendingPathComponent("real"))
    try writeState(other, #"{"projects": {"\#(physical(real.path))": {"hasTrustDialogAccepted": true}}}"#)
    check(ClaudeAccounts.trusts(other, dir: link.path + "/repo") && !ClaudeAccounts.trusts(other, dir: link.path),
          "trust is read through the folder's symlinks, as Claude Code keys it")
    try writeState(a, #"{"hasCompletedOnboarding": true, "projects": {"/w": {"hasTrustDialogAccepted": true}}}"#)
    check(ClaudeAccounts.isSetUp(a) && ClaudeAccounts.trusts(a, dir: "/w/repo"),
          "the default account's own state file")
    print("claude accounts assertions passed")
    try accountTelemetrySmoke()
}

/// The per-account half of the Telemetry arithmetic.
private func accountTelemetrySmoke() throws {
    section("telemetry: accounts")
    func sample(_ at: Double, _ extra: String) -> String {
        #"{"at": \#(at), "ev": "sample", "weekLeft": 0.5, "repoTokens": 100, "otherTokens": 200\#(extra)}"#
    }
    let legacy = Telemetry.AccountReading(id: "", weekLeft: 0.5, resetsAt: nil, tokens: 300,
                                          legacy: true)
    let folded = Telemetry.fold(lines: [
        sample(1, ""),
        sample(2, #", "accounts": []"#),
        sample(3, #", "accounts": "none""#),
        sample(4, #", "accounts": [5, {"id": 7, "weekLeft": 0.1}, {"weekLeft": 0.2}, {"id": "/g", "weekLeft": 0.4, "resetsAt": 1000, "tokens": "12"}, {"id": "/g", "weekLeft": 0.01}, {"id": "", "weekLeft": true, "tokens": null}]"#),
    ]).samples
    check(folded[0].accounts == [legacy] && folded[1].accounts == [legacy] && folded[2].accounts == [legacy],
          "a sample with no readings of its own carries the default account's")
    check(folded[3].accounts == [
        .init(id: "/g", weekLeft: 0.4, resetsAt: 1000, tokens: 12),
        .init(id: "", weekLeft: nil, resetsAt: nil, tokens: nil),
    ], "malformed entries skipped, a repeated id first-wins: \(folded[3].accounts)")

    // Pooled: each account against its own counter. The top-level reading (the default
    // account's) stands still while the other spends, which alone prices nothing.
    let priced = Telemetry.fold(lines: [
        #"{"at": 0, "ev": "sample", "weekLeft": 0.5, "repoTokens": 0, "otherTokens": 0, "accounts": [{"id": "", "weekLeft": 0.5, "tokens": 0}, {"id": "/g", "weekLeft": 0.9, "tokens": 0}]}"#,
        #"{"at": 900, "ev": "sample", "weekLeft": 0.5, "repoTokens": 1000000, "otherTokens": 0, "accounts": [{"id": "", "weekLeft": 0.5, "tokens": 0}, {"id": "/g", "weekLeft": 0.8, "tokens": 1000000}]}"#,
        // "/g"'s counter restarts and "" resets: neither prices.
        #"{"at": 1800, "ev": "sample", "weekLeft": 1.0, "repoTokens": 1000000, "otherTokens": 0, "accounts": [{"id": "", "weekLeft": 1.0, "tokens": 500000}, {"id": "/g", "weekLeft": 0.7, "tokens": 10}]}"#,
        #"{"at": 2700, "ev": "sample", "weekLeft": 0.9, "repoTokens": 1000000, "otherTokens": 0, "accounts": [{"id": "", "weekLeft": 0.9, "tokens": 1500000}, {"id": "/s", "weekLeft": 0.2, "tokens": 9}]}"#,
    ]).samples
    let pooled = Telemetry.calibrate(priced, session: false)
    check(pooled.map { abs($0 - 2_000_000 / 0.2) < 1e-3 } == true,
          "the week is priced per account and pooled: \(String(describing: pooled))")

    // The default account configured, then the list emptied, then configured again: a
    // reading without accounts counts every account's tokens, which is no delta from
    // the default account's own counter either way. Only the two legacy samples price.
    let switched = Telemetry.fold(lines: [
        #"{"at": 0, "ev": "sample", "weekLeft": 0.5, "repoTokens": 45000000, "otherTokens": 15000000, "accounts": [{"id": "", "weekLeft": 0.5, "tokens": 1000}, {"id": "/g", "weekLeft": 0.9, "tokens": 59999000}]}"#,
        #"{"at": 900, "ev": "sample", "weekLeft": 0.49, "repoTokens": 45000000, "otherTokens": 15000000}"#,
        #"{"at": 1800, "ev": "sample", "weekLeft": 0.48, "repoTokens": 45075000, "otherTokens": 15025000}"#,
        #"{"at": 2700, "ev": "sample", "weekLeft": 0.47, "repoTokens": 0, "otherTokens": 0, "accounts": [{"id": "", "weekLeft": 0.47, "tokens": 90000000}]}"#,
    ]).samples
    let switchedPrice = Telemetry.calibrate(switched, session: false)
    check(switchedPrice.map { abs($0 - 10_000_000) < 1 } == true,
          "a legacy reading was priced against an account's own counter: \(String(describing: switchedPrice))")

    let now = 1_785_000_000.0, step = 900.0
    func at(_ k: Double) -> Double { now - k * step }
    let ledger = Telemetry.fold(lines: [
        #"{"at": \#(at(8)), "ev": "sample", "weekLeft": 0.8, "repoTokens": 0, "otherTokens": 0}"#,
        #"{"at": \#(at(7)), "ev": "sample", "weekLeft": 0.7, "repoTokens": 0, "otherTokens": 0, "accounts": [{"id": "", "weekLeft": 0.7, "resetsAt": 5000}, {"id": "/g", "weekLeft": 0.9, "resetsAt": 4000}]}"#,
        #"{"at": \#(at(6)), "ev": "sample", "weekLeft": 0.6, "repoTokens": 0, "otherTokens": 0, "accounts": [{"id": "", "weekLeft": 0.6, "resetsAt": 5000}, {"id": "/s", "weekLeft": 0.3, "resetsAt": 3000}]}"#,
        #"{"at": \#(at(5)), "ev": "sample", "weekLeft": 0.5, "repoTokens": 0, "otherTokens": 0, "accounts": [{"id": "", "weekLeft": 0.5, "resetsAt": 5000}, {"id": "/g", "weekLeft": 0.7, "resetsAt": 4100}, {"id": "/s", "weekLeft": null}]}"#,
        #"{"at": \#(at(0)), "ev": "sample", "weekLeft": 0.4, "repoTokens": 0, "otherTokens": 0, "accounts": [{"id": "", "weekLeft": 0.4, "resetsAt": 5000}, {"id": "/g", "weekLeft": null}, {"id": "/s", "weekLeft": null}]}"#,
        #"{"at": \#(at(7) + 450), "ev": "started", "key": "review:o/r#1@a", "account": "/g"}"#,
        #"{"at": \#(at(5) + 450), "ev": "done", "key": "review:o/r#1@a", "account": "/s"}"#,
        #"{"at": \#(at(6)), "ev": "queued", "key": "review:o/r#2@b", "account": "/g"}"#,
        #"{"at": \#(at(6)), "ev": "started", "key": "review:o/r#2@b"}"#,
        #"{"at": \#(at(5)), "ev": "done", "key": "review:o/r#2@b", "account": "/s"}"#,
        #"{"at": \#(at(6)), "ev": "started", "key": "review:o/r#3@c"}"#,
        #"{"at": \#(at(5)), "ev": "started", "key": "review:o/r#3@c", "account": "/g"}"#,
        #"{"at": \#(at(6)), "ev": "started", "key": "review:o/r#4@d", "account": "/nowhere"}"#,
    ])
    check(ledger.tasks.map(\.account) == ["/g", "", "", "/nowhere"],
          "a task's account is its first started's: \(ledger.tasks.map(\.account))")
    let s = Telemetry.summarize(ledger, now: now, days: 1, steps: 8, binCount: 4, z: 1.96,
                                bucketHours: 4)
    check(s.accounts.map(\.id) == ["", "/g", "/s"], "one line per account, in order of first appearance")
    check(s.accounts[0].points.map(\.pct) == [80, 70, 60, 50, 40],
          "a legacy sample continues the default account's line")
    check(s.accounts[1].points.map(\.at) == [at(7), at(5), at(0)],
          "a sample without the account is no point on its line")
    check(s.accounts.map(\.leftPct) == [40, nil, nil],
          "each line's left now, nil once its newest reading is stale")
    check(s.accounts.map(\.resetsAt) == [5000, 4100, 3000], "each line's reset, off its newest reading")
    check(s.weekLeftPct == 40 && s.quota.count == 5, "the top-level reading keeps its meaning")
    check(s.taskSpans.map(\.account) == ["/g", "", "", "/nowhere"])
    check(s.taskSpans[0].startedPct == 85 && s.taskSpans[0].donePct == 70,
          "a marker sits on its account's line: \(s.taskSpans[0])")
    check(s.taskSpans[1].startedPct == 60 && s.taskSpans[1].donePct == 50,
          "a later event's account moved a task's markers: \(s.taskSpans[1])")
    check(s.taskSpans[3].startedPct == nil,
          "an account read nowhere sat on another's line: \(s.taskSpans[3])")
    check(Telemetry.quotaRuns(s.accounts[1].points).map(\.count) == [2],
          "a line's nil reading is a silence drawn through, as on the week line")
    print("telemetry account assertions passed")
}