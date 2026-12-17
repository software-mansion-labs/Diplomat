import Foundation
import DiplomatCore

/// Headless self-test for runs held at Claude Code's first-run screens, driven by
/// `DIPLOMAT_FIRSTRUN_TEST=1`: the account pick that passes over an account never set up,
/// and what a tick does about a run stopped at the trust prompt or the setup screen.
///
/// Each run is a real pane on a tmux server of its own, under a private socket directory,
/// that shows a screen and records every byte typed into it. Only the process table is
/// pinned; the ticks are the Store's own (`settleAgents`). HOME, the accounts, the run
/// book and the feed are scratch.
///
/// With `DIPLOMAT_FIRSTRUN_CLAUDE` naming a Claude Code binary, one more run is that CLI,
/// on a scratch account, and its answer is read back from the account's state file.
///
///     DIPLOMAT_FIRSTRUN_TEST=1 swift run Diplomat
enum FirstRunTest {
    /// The trust prompt as Claude Code draws it: `folder` broken every `wrap` characters
    /// as a narrow pane breaks it, the cursor on "No, exit" unless `onYes`.
    static func trustScreen(_ folder: String, wrap: Int = 0, onYes: Bool = false) -> String {
        var rows: [String] = []
        var rest: Substring = Substring(folder)
        while wrap > 0, rest.count > wrap {
            rows.append(String(rest.prefix(wrap)))
            rest = rest.dropFirst(wrap)
        }
        rows.append(String(rest))
        let shown: String = rows.joined(separator: "\n ")
        let no: String = onYes ? "   No, exit" : " ❯ No, exit"
        let yes: String = onYes ? " ❯ Yes, I trust this folder" : "   Yes, I trust this folder"
        return """
         Accessing workspace:

         \(shown)

         Quick safety check: Is this a project you created or one you trust? (Like your
         own code, a well-known open source project, or work from your team). If not,
         take a moment to review what's in this folder first.

         Claude Code'll be able to read, edit, and execute files here.

         Security guide

        \(no)
        \(yes)

         Enter to confirm · Esc to cancel
        """
    }

    static let bypassScreen = """
          WARNING: Claude Code running in Bypass Permissions mode

          In Bypass Permissions mode, Claude Code will not ask for your approval before running
          potentially dangerous commands.

          ❯ No, exit
            Yes, I accept

          Enter to confirm · Esc to cancel
        """

    /// `path` as the kernel names it, which is how Claude Code shows a folder.
    static func real(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }

    static let setupScreen = """
         Let's get started.

         Choose the text style that looks best with your terminal
         To change this later, run /theme

         ❯ ✔ Auto (match terminal)
             Dark mode
        """

    @MainActor
    @discardableResult
    static func run() async -> Bool {
        var pass = true
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL") — \(name)")
            if !ok { pass = false }
        }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("diplomat-firstrun-\(UUID().uuidString)")
        let home = scratch.appendingPathComponent("home")
        let work = scratch.appendingPathComponent("work"), fresh = scratch.appendingPathComponent("fresh")
        let dev = scratch.appendingPathComponent("dev")
        for d in [home.appendingPathComponent(".claude"), work, fresh, dev] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: scratch) }
        let config = scratch.appendingPathComponent("config.json")
        setenv("HOME", home.path, 1)
        setenv("DIPLOMAT_CLAUDE_DIR", home.appendingPathComponent(".claude").path, 1)
        setenv("DIPLOMAT_CONFIG", config.path, 1)
        setenv("DIPLOMAT_AUDIT_DIR", scratch.appendingPathComponent("feed").path, 1)
        setenv("DIPLOMAT_AGENTS_DIR", scratch.appendingPathComponent("agents").path, 1)
        setenv("DIPLOMAT_REPO", dev.appendingPathComponent("root").path, 1)
        setenv(DiskFloor.envOverride, "0", 1)
        func json(_ obj: Any, _ url: URL) {
            try? JSONSerialization.data(withJSONObject: obj).write(to: url)
        }
        func writeConfig(_ accounts: [(String, URL)]) {
            json([ClaudeAccounts.accountsKey: accounts.map { ["name": $0.0, "dir": $0.1.path] },
                  ClaudeAccounts.strategyKey: "ordered"], config)
        }
        // ~/.claude is set up and trusts everything under dev/, keyed as Claude Code keys
        // it, by the physical path; Work is set up and trusts nothing; Fresh never got
        // past the theme picker.
        let physical = realpath(dev.path, nil).map { p in defer { free(p) }; return String(cString: p) }
        json(["hasCompletedOnboarding": true,
              "projects": [physical ?? dev.path: ["hasTrustDialogAccepted": true]]],
             home.appendingPathComponent(".claude.json"))
        json(["hasCompletedOnboarding": true], work.appendingPathComponent(".claude.json"))
        for d in [home.appendingPathComponent(".claude"), work, fresh] {
            json(["claudeAiOauth": ["accessToken": "oat-\(d.lastPathComponent)"]],
                 d.appendingPathComponent(".credentials.json"))
        }
        let personal = home.appendingPathComponent(".claude")

        // The pick, live: in order, Fresh first.
        writeConfig([("Fresh", fresh), ("Work", work), ("Personal", personal)])
        Quota.pinKeychain(nil)
        for a in ClaudeAccounts.all() { Quota.pinKeychain(nil, service: a.keychainService) }
        AutoBudget.resetCache()
        check("the pick passes over an account that never finished Claude Code's setup",
              AutoBudget.pick(probe: false).account.name == "Work")
        writeConfig([("Fresh", fresh)])
        AutoBudget.resetCache()
        check("…but a lone account is used set up or not",
              AutoBudget.pick(probe: false).account.name == "Fresh")
        check("the state files say who is set up",
              ClaudeAccounts.isSetUp(ClaudeAccounts.parse([["dir": "~/.claude"]])[0])
                && ClaudeAccounts.isSetUp(ClaudeAccounts.parse([["dir": work.path]])[0])
                && !ClaudeAccounts.isSetUp(ClaudeAccounts.parse([["dir": fresh.path]])[0]))

        // A spawn records the folder its agent starts in, the repo root included.
        var recorded: [String] = []
        AgentSpawner.onHeadlessRefusal = {
            recorded = AgentRegistry.load().map { AgentRegistry.runDirectory($0.runID) }
        }
        let spawner = Store()
        _ = try? await spawner.spawnTracked(kind: "review", label: "x", prURL: nil, prNumber: nil,
                                            prompt: "p", source: "panel",
                                            terminal: spawner.terminal)
        AgentSpawner.onHeadlessRefusal = nil
        check("a spawn records the repo root as the folder its agent starts in",
              recorded == [dev.appendingPathComponent("root").path])

        guard let tmux = TerminalFocus.binary else {
            print("SKIP — no tmux, so no pane to answer in")
            print("\nFIRSTRUN TEST \(pass ? "OK" : "FAILED")")
            return pass
        }
        writeConfig([("Personal", personal), ("Work", work), ("Fresh", fresh)])
        await ticks(tmux: tmux, scratch: scratch, dev: dev, check: check)

        print("\nFIRSTRUN TEST \(pass ? "OK" : "FAILED")")
        return pass
    }

    /// One pane per run, each started on a screen file and a key log.
    private struct Pane {
        let session: String, screen: URL, keys: URL
        var pid = 0, tty = ""
        var typed: String { (try? String(contentsOf: keys, encoding: .utf8)) ?? "" }
    }

    @MainActor
    private static func ticks(tmux: String, scratch: URL, dev: URL,
                              check: (String, Bool) -> Void) async {
        let fm = FileManager.default
        // Short: a socket path is capped near 104 bytes.
        let sockets = "/tmp/diplomat-frt-\(UUID().uuidString.prefix(8))"
        try? fm.createDirectory(atPath: sockets, withIntermediateDirectories: true)
        let saved = ["TMUX", "TMUX_PANE", "TMUX_TMPDIR", "DIPLOMAT_TMUX"].map { ($0, ProcessInfo.processInfo.environment[$0]) }
        unsetenv("TMUX")
        unsetenv("TMUX_PANE")
        setenv("TMUX_TMPDIR", sockets, 1)
        let server = "\(TerminalFocus.sessionPrefix)frt-\(UUID().uuidString.prefix(8))"
        @discardableResult
        func tmuxRun(_ args: [String]) -> String? {
            OpenCodeCLI.run(tmux, ["-L", server] + args, within: 10)
                .map { String(decoding: $0, as: UTF8.self) }
        }
        defer {
            tmuxRun(["kill-server"])
            try? fm.removeItem(atPath: sockets)
            AgentProbes.pinDump(nil)
            for (key, value) in saved {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        // Redraws its screen file whenever it changes, and records raw input: no echo,
        // no line discipline, a carriage return kept as one.
        let script = scratch.appendingPathComponent("pane.sh")
        try? """
            ( prev=; while :; do cur=$(cat "$1"); if [ "$cur" != "$prev" ]; then
                printf '\\033[H\\033[2J%s' "$cur"; prev=$cur; fi; sleep 0.2; done ) &
            stty -echo -icanon -icrnl min 1 time 0
            exec dd bs=1 of="$2" 2>/dev/null
            """.write(to: script, atomically: true, encoding: .utf8)
        func pane(_ name: String, _ screen: String, command: String? = nil) -> Pane {
            var p = Pane(session: name, screen: scratch.appendingPathComponent("\(name).screen"),
                         keys: scratch.appendingPathComponent("\(name).keys"))
            try? screen.write(to: p.screen, atomically: true, encoding: .utf8)
            let shell = command ?? "exec /bin/sh '\(script.path)' '\(p.screen.path)' '\(p.keys.path)'"
            tmuxRun(["new-session", "-d", "-s", name, "-x", "200", "-y", "50", shell])
            let info = (tmuxRun(["display-message", "-p", "-t", "=\(name):", "#{pane_pid} #{pane_tty}"]) ?? "")
                .split(separator: " ").map(String.init)
            if info.count == 2 {
                p.pid = Int(info[0]) ?? 0
                p.tty = AgentProbes.shortTTY(info[1].trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return p
        }

        let now = Date().timeIntervalSince1970
        let work = scratch.appendingPathComponent("work").path
        let fresh = scratch.appendingPathComponent("fresh").path
        func book(_ name: String, account: String?, folder: String?, _ p: Pane) -> String {
            let id = AgentRegistry.newRunID(now: now - 600 + Double(p.pid % 100))
            _ = AgentRegistry.createRun(
                AgentState.RunRecord(runID: id, dispatchedAt: now - 600, kind: "review",
                                     label: name, pid: p.pid, tty: p.tty), prompt: "p")
            AgentRegistry.stageRunner(id, AgentRunner.claude.rawValue)
            if let account { AgentRegistry.stageAccount(id, account) }
            if let folder { AgentRegistry.stageDirectory(id, folder) }
            return id
        }
        let repo = dev.appendingPathComponent("repo").path
        let moved = dev.appendingPathComponent("moved").path
        let cursor = dev.appendingPathComponent("cursor").path
        let half = dev.appendingPathComponent("half").path
        let elsewhere = scratch.appendingPathComponent("elsewhere").path
        let root = dev.appendingPathComponent("root").path
        for d in [repo, moved, cursor, half, elsewhere, root] {
            try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        // Every prompt names its folder as Claude Code does, through its symlinks.
        // Work in a folder ~/.claude trusts the parent of, the path wrapped: answered.
        // The same in one it does not trust: told. ~/.claude's own run in a trusted folder:
        // told, since the prompt says that account does not trust it. Fresh at the setup
        // screen: told. Work in the repo root, booked before spawns recorded it: answered.
        // Work whose `cd` failed, so the prompt asks about /: told. Work with the cursor
        // already on "Yes", where Down would wrap to "No, exit": told. Work whose Enter
        // does not go through after Down did: told. Work at the bypass-permissions warning:
        // told, with the flag that shows it.
        let inherit = pane("inherit", trustScreen(real(repo), wrap: 40))
        let untrusted = pane("untrusted", trustScreen(real(elsewhere)))
        let own = pane("default", trustScreen(real(repo)))
        let setup = pane("setup", setupScreen)
        let atRoot = pane("root", trustScreen(real(root)))
        let lost = pane("moved", trustScreen("/"))
        let onYes = pane("cursor", trustScreen(real(cursor), onYes: true))
        let stuck = pane("half", trustScreen(real(half)))
        let warned = pane("bypass", bypassScreen)
        let all: [Pane] = [inherit, untrusted, own, setup, atRoot, lost, onYes, stuck, warned]
        guard all.allSatisfy({ $0.pid > 0 && !$0.tty.isEmpty }) else {
            check("fixture: nine panes on a private tmux server", false)
            return
        }
        let ids: [String] = [
            book("Auto · inherit", account: work, folder: repo, inherit),
            book("Auto · untrusted", account: work, folder: elsewhere, untrusted),
            book("Auto · default", account: "", folder: repo, own),
            book("Auto · setup", account: fresh, folder: repo, setup),
            book("Auto · root", account: work, folder: nil, atRoot),
            book("Auto · moved", account: work, folder: moved, lost),
            book("Auto · cursor", account: work, folder: cursor, onYes),
            book("Auto · half", account: work, folder: half, stuck),
            book("Auto · bypass", account: work, folder: repo, warned),
        ]
        // Enter fails for one pane, after Down went through.
        let paneID: String = (tmuxRun(["display-message", "-p", "-t", "=half:", "#{pane_id}"]) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let wrapper = scratch.appendingPathComponent("tmux")
        try? """
            #!/bin/sh
            case "$*" in *"send-keys -t \(paneID) Enter"*) exit 1 ;; esac
            exec '\(tmux)' "$@"
            """.write(to: wrapper, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        setenv("DIPLOMAT_TMUX", wrapper.path, 1)
        // Each agent as old as its run, so the pid is adopted as the run's own.
        var agents = all
        func pin() {
            let age = Int(Date().timeIntervalSince1970 - (now - 600))
            let etime = String(format: "%02d:%02d", age / 60, age % 60)
            AgentProbes.pinDump(.present(agents.map { "\($0.pid) \($0.tty) \(etime) claude" }
                .joined(separator: "\n")))
            AgentProbes.resetCache()
        }
        func drawn(_ p: Pane) -> Bool {
            let screen: String = tmuxRun(["capture-pane", "-p", "-t", "=\(p.session):"]) ?? ""
            return screen.contains("Choose") || screen.contains("trust this")
                || screen.contains("Bypass")
        }
        for _ in 0..<50 where !all.allSatisfy(drawn) { usleep(100_000) }
        check("fixture: runs booked without a folder work in the repo root",
              AgentSpawner.repoPath == root)

        let store = Store()
        func feed() -> [String] {
            AuditLog.read(limit: 1000).filter { $0.action == "first-run" }.map(\.detail).sorted()
        }
        pin()
        let pass1 = await store.settleAgents()
        let screens: [AgentActivity.FirstRunScreen?] = ids.map { pass1.tick.states[$0]?.firstRun }
        let expected: [AgentActivity.FirstRunScreen?] = [.trust, .trust, .trust, .setup, .trust,
                                                         .trust, .trust, .trust, .bypass]
        check("each run resolves the screen its pane shows", screens == expected)
        check("every one of them holds a bay of the cap", store.autoTasksMeasured == 9)
        // The answer is two separate presses: Down (ESC [ B), then Enter.
        let answer = "\u{1B}[B\r"
        usleep(300_000)
        check("a trust prompt on another account, in a folder ~/.claude trusts the parent of, is answered",
              inherit.typed == answer)
        check("…and so is one in the repo root, for a run booked before spawns recorded it",
              atRoot.typed == answer)
        check("a folder ~/.claude does not trust, ~/.claude's own run and the setup screen get no keys",
              untrusted.typed.isEmpty && own.typed.isEmpty && setup.typed.isEmpty)
        check("a prompt that asks about another folder than the run's gets no keys",
              lost.typed.isEmpty)
        check("a prompt whose cursor is not on \"No, exit\" gets no keys", onYes.typed.isEmpty)
        let halfTrusted: Bool = feed().contains("Trusted \(half) for account Work, as ~/.claude does")
        check("an Enter that fails after Down is no answer",
              stuck.typed == "\u{1B}[B" && !halfTrusted)
        check("the bypass-permissions warning gets no keys", warned.typed.isEmpty)
        func told(_ name: String, _ folder: String) -> String {
            "Auto · \(name) waits at Claude Code's trust prompt for \(folder) on account Work: "
                + "run CLAUDE_CONFIG_DIR=\(work) claude there once"
        }
        var said: [String] = [
            "Trusted \(repo) for account Work, as ~/.claude does",
            "Trusted \(root) for account Work, as ~/.claude does",
            told("untrusted", elsewhere),
            "Auto · default waits at Claude Code's trust prompt for \(repo) on account "
                + "Personal: run claude there once",
            "Auto · setup waits at Claude Code's first-run setup on account Fresh: "
                + "run CLAUDE_CONFIG_DIR=\(fresh) claude there once",
            told("moved", moved),
            told("cursor", cursor),
            told("half", half),
            "Auto · bypass waits at Claude Code's bypass-permissions warning on account Work: "
                + "run CLAUDE_CONFIG_DIR=\(work) claude --dangerously-skip-permissions there once",
        ]
        said.sort()
        check("the feed says what was answered and what the operator has to run", feed() == said)
        if feed() != said { print(feed().joined(separator: "\n")) }

        // Nothing moved on: the panes still show their screens.
        pin()
        let pass2 = await store.settleAgents()
        usleep(300_000)
        check("a screen still showing next tick is neither answered nor reported again",
              inherit.typed == answer && atRoot.typed == answer && untrusted.typed.isEmpty
                && stuck.typed == "\u{1B}[B" && feed() == said
                && pass2.tick.states[ids[0]]?.firstRun == .trust)

        // The setup screen gives way to the trust prompt, in a folder ~/.claude trusts.
        try? trustScreen(real(repo)).write(to: setup.screen, atomically: true, encoding: .utf8)
        // Past the dump cache (`ApiErrorWatcher.dumpSessionsCached`).
        usleep(5_500_000)
        pin()
        let pass3 = await store.settleAgents()
        usleep(300_000)
        said.append("Trusted \(repo) for account Fresh, as ~/.claude does")
        said.sort()
        check("a run past the setup screen is answered at the trust prompt that follows it",
              pass3.tick.states[ids[3]]?.firstRun == .trust && setup.typed == answer
                && feed() == said)

        check("no keys are pressed in a pane whose screen no longer shows what was decided",
              !TerminalFocus.pressKeys(tty: untrusted.tty, ["Down"], showing: { _ in false })
                && !TerminalFocus.pressKeys(tty: "ttys999", ["Down"], showing: { _ in true })
                && untrusted.typed.isEmpty)

        // The stillness timeout Settings writes reaches the tick: a working screen six
        // minutes still is a wedge under five minutes, and nothing under the default.
        func stillness() async {
            let busy = pane("still", "● Reading files…\n⏵⏵ bypass permissions on · esc to interrupt")
            let id = book("Auto · still", account: work, folder: repo, busy)
            agents.append(busy)
            for _ in 0..<50 where !(tmuxRun(["capture-pane", "-p", "-t", "=still:"]) ?? "")
                .contains("esc to interrupt") { usleep(100_000) }
            usleep(5_500_000)
            pin()
            _ = await store.settleAgents()
            AgentRegistry.update { book in
                book.map { r in
                    var r = r
                    if r.runID == id { r.quietSince = r.quietSince.map { $0 - 360 } }
                    return r
                }
            }
            pin()
            let kept = await store.agentTick()
            store.writesConfig = true
            store.agentQuietMinutes = 1
            store.runDeadlineHours = 100
            store.writesConfig = false
            check("Settings writes the stillness timeout and the deadline's length clamped",
                  AppConfig.agentQuietMinutes == 5 && AppConfig.runDeadline == 72 * 3600
                    && store.agentQuietMinutes == 5 && store.runDeadlineHours == 72)
            pin()
            let cut = await store.agentTick()
            check("a screen still six minutes is no wedge under the default stillness timeout",
                  kept.tick.states[id].map { $0.state == .running && !$0.wedged } == true)
            check("…and is one under the operator's five minutes",
                  cut.tick.states[id]?.wedged == true && cut.tick.reapable.map(\.runID).contains(id))
        }
        await stillness()

        if let claude = ProcessInfo.processInfo.environment["DIPLOMAT_FIRSTRUN_CLAUDE"], !claude.isEmpty {
            // Claude Code itself, signed in nowhere but past its setup.
            let account = scratch.appendingPathComponent("real")
            let folder = dev.appendingPathComponent("real-repo")
            for d in [account, folder] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
            try? JSONSerialization.data(withJSONObject: ["hasCompletedOnboarding": true])
                .write(to: account.appendingPathComponent(".claude.json"))
            let cli = pane("claude", "", command: "cd '\(folder.path)' && CLAUDE_CONFIG_DIR='\(account.path)' "
                           + "exec '\(claude)'")
            let id = book("Auto · claude", account: account.path, folder: folder.path, cli)
            agents.append(cli)
            for _ in 0..<100 where !(tmuxRun(["capture-pane", "-p", "-t", "=claude:"]) ?? "")
                .contains("trust this folder") { usleep(100_000) }
            usleep(5_500_000)
            pin()
            let live = await store.settleAgents()
            func trusted() -> Bool {
                guard let data = try? Data(contentsOf: account.appendingPathComponent(".claude.json")),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let projects = obj["projects"] as? [String: Any] else { return false }
                return projects.contains { key, value in
                    URL(fileURLWithPath: key).resolvingSymlinksInPath().path
                        == folder.resolvingSymlinksInPath().path
                        && (value as? [String: Any])?["hasTrustDialogAccepted"] as? Bool == true
                }
            }
            for _ in 0..<100 where !trusted() { usleep(100_000) }
            check("Claude Code itself takes the answer and records the trust",
                  live.tick.states[id]?.firstRun == .trust && trusted())
            // It writes its state file on the way out, which must land before the
            // scratch directory goes.
            tmuxRun(["kill-session", "-t", "=claude"])
            for _ in 0..<50 where kill(pid_t(cli.pid), 0) == 0 { usleep(100_000) }
        }
    }
}
