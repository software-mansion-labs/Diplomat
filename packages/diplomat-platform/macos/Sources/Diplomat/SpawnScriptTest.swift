import Foundation
import DiplomatCore

/// Self-test for everything about a spawn that can be decided without one —
/// `DIPLOMAT_SPAWN_SCRIPT_TEST=1`.
///
/// `DIPLOMAT_SPAWN_FOCUS_TEST` and `DIPLOMAT_TRACK_TEST` prove the same contracts against
/// real windows, but both need a GUI session and Automation consent, so CI cannot host
/// them. This reads the generated AppleScript instead, which needs neither and still pins
/// the properties that would silently take a terminal out of service: which window a
/// restore names, how each app's window id is addressed, and which terminal a spawn
/// resolves to.
///
///     DIPLOMAT_SPAWN_SCRIPT_TEST=1 swift run Diplomat
///
/// Opens no window. The tmux sessions it starts are its own, and end with it. Exit code is
/// pass/fail, so CI can gate on it.
/// Run it a second time with `DIPLOMAT_TMUX` pointed at nothing to take the other arm of
/// the terminal ladder — the machine without tmux, where Ghostty must not be chosen.
enum SpawnScriptTest {
    static func run() -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ cond: Bool, _ detail: String = "") {
            if cond { print("  ok    \(name)") }
            else { print("  FAIL  \(name) \(detail)"); failures.append(name) }
        }

        func script(_ term: SpawnTerminal, restore: String?) -> String {
            AgentSpawner.appleScript(for: term, shellCommand: "echo hi", restoreFocusTo: restore)
        }

        print("spawn script: who the restore names")

        for term in SpawnTerminal.allCases {
            let capture = term == .iterm
                ? "set _prev to id of current window"
                : "set _prev to id of front window"
            let reselect: String
            let creates: String
            switch term {
            case .ghostty:
                reselect = "activate window (first window whose id is _prev)"
                creates = "new window with configuration"
            case .iterm:
                reselect = "select (first window whose id is _prev)"
                creates = "create window with default profile"
            case .terminal:
                reselect = "set frontmost of _pw to true"
                creates = "do script \"\""
            }

            // Foreground: the operator asked to land in the new window, so nothing is
            // restored and no window is named.
            let fg = script(term, restore: nil)
            check("\(term.title) foreground activates the terminal", fg.contains("activate"))
            check("\(term.title) foreground restores nothing", !fg.contains("_prev"))

            // Another app: activating it is the whole restore — it owns no window here.
            let cross = script(term, restore: "com.apple.finder")
            check("\(term.title) cross-app activates the target app",
                  cross.contains("tell application id \"com.apple.finder\" to activate"))
            check("\(term.title) cross-app names no window", !cross.contains("_prev"))

            // The terminal itself: activating it lands on the window the spawn just
            // made, so the operator's window has to be named to come back.
            let same = script(term, restore: term.bundleID)
            check("\(term.title) same-app captures the front window", same.contains(capture))
            check("\(term.title) same-app re-selects it", same.contains(reselect))
            // Captured BEFORE the spawn's own window exists — after it, the id is the
            // agent's window and the restore is a no-op that still reads like one.
            let capturedAt = same.range(of: capture)?.lowerBound
            let createdAt = same.range(of: creates)?.lowerBound
            check("\(term.title) same-app captures before it creates",
                  capturedAt != nil && createdAt != nil && capturedAt! < createdAt!)

        }

        // The window a run is raised and reaped by. Ghostty's id is an opaque string
        // ("tab-group-6000023ec120"), so it is addressed as one; iTerm's and Terminal's
        // are numbers and `window id 999` is how those two take it. Getting this wrong
        // is an AppleScript syntax error at reap time, on a run nobody is watching.
        print("\nwindow scripts: how each app's id is addressed")
        let ghostFocus = AgentWindows.focusScript(term: .ghostty, windowID: "tab-group-1",
                                                  sessionID: "diplomat-abc")
        check("Ghostty focus quotes the id and raises by it",
              ghostFocus.contains("first window whose id is \"tab-group-1\"")
                && ghostFocus.contains("activate window"))
        let ghostClose = AgentWindows.closeScript(term: .ghostty, windowID: "tab-group-1")
        // `close` closes a SURFACE in Ghostty's dictionary and refuses a window found by
        // walking `windows` (-1708); `close window` on a resolved specifier is the verb.
        check("Ghostty close uses the window verb on a resolved specifier",
              ghostClose.contains("close window (first window whose id is \"tab-group-1\")")
                && !ghostClose.contains("repeat with w in windows"))
        // The specifier errors outright when nothing matches, where walking simply
        // matches nothing — so this one needs the `try` the other two do not.
        check("…and a window already gone is not a failed reap", ghostClose.contains("try"))
        for term in [SpawnTerminal.iterm, .terminal] {
            check("\(term.title) addresses its numeric window id bare",
                  AgentWindows.focusScript(term: term, windowID: "999", sessionID: "S")
                    .contains("window id 999"))
        }

        // Ghostty raises a new window asynchronously and finishes after the script that
        // made it has moved on, so a restore issued straight away is overtaken and the
        // background spawn ends up frontmost — the focus theft the restore exists to
        // prevent. iTerm and Terminal are the other way round on purpose (their window is
        // up by the time the call returns, and their restore goes BEFORE the five-second
        // input settle so focus is gone for a blink rather than for the whole of it), so
        // this is Ghostty's alone.
        let ghostBG = AgentSpawner.appleScript(for: .ghostty, shellCommand: "echo hi",
                                               restoreFocusTo: "com.apple.finder")
        let waitsAt = ghostBG.range(of: "delay ")?.lowerBound
        let restoresAt = ghostBG.range(of: "tell application id")?.lowerBound
        check("a background Ghostty spawn waits for its window before handing focus back",
              waitsAt != nil && restoresAt != nil && waitsAt! < restoresAt!)
        check("…and a foreground one waits for nothing, having been asked to land there",
              !AgentSpawner.appleScript(for: .ghostty, shellCommand: "echo hi")
                  .contains("delay "))

        // What a Ghostty window is actually told to run. Every layer here is load-bearing:
        // tmux is the only reader its agents have, the name is what finds and ends the
        // run, and the launcher file is what the prompt's quoting survives.
        print("\nghostty command: tmux, a named session, a staged file")
        let launcher = "/var/folders/t/diplomat-launch-1.sh"
        let cmd = AgentSpawner.tmuxCommand(session: "diplomat-abc", launcher: launcher,
                                           tmux: "/opt/homebrew/bin/tmux")
        check("it opens a tmux session by name on the staged file",
              cmd.contains("new-session -s 'diplomat-abc'") && cmd.contains("'\(launcher)'"))
        // A bare `tmux` inside the pane reaches whichever server `$TMUX` names, so an
        // agent's `kill-server` there must reach only this run's.
        check("…on a server of its own, labelled with the session's name",
              cmd.hasPrefix("'/opt/homebrew/bin/tmux' -L 'diplomat-abc' new-session "))
        // Handed "$SHELL", not run under it: the staged file invokes an interactive login
        // shell itself, and on a box whose zshrc execs tmux, one outside that one nests a
        // second server.
        check("…under /bin/sh, not the login shell",
              cmd.hasSuffix(" /bin/sh '\(launcher)' \"$SHELL\""), cmd)
        check("the session name is one a reap can recognise as ours",
              AgentSpawner.tmuxSession().hasPrefix(TerminalFocus.sessionPrefix))

        // The window's title, which is what ties a Ghostty window to the agent in it once
        // the run's handle is gone: no tty is on offer, and retirement deletes that handle
        // while the agent goes on working.
        let staged = AgentSpawner.tmuxLauncher(command: "run-the-agent",
                                               session: "diplomat-abc",
                                               tmux: "/opt/homebrew/bin/tmux")
        check("the staged file titles its window after the session",
              staged.contains("set-option set-titles on")
                && staged.contains("set-option set-titles-string 'diplomat-abc'"))
        // Without `-g`, which would retitle every session on the server rather than this one.
        check("…for its own session and no other", !staged.contains(" -g "))
        // Titled first, or the window wears the old name for the whole life of the agent
        // being looked for.
        let titledAt = staged.range(of: "set-titles on")?.lowerBound
        let agentAt = staged.range(of: "run-the-agent")?.lowerBound
        check("…before the agent it is staging",
              titledAt != nil && agentAt != nil && titledAt! < agentAt!)
        check("a handle-less raise addresses that title",
              TerminalFocus.ghosttyRaiseScript(session: "diplomat-abc")
                .contains("first window whose name is \"diplomat-abc\""))
        // The reap's half of the same lookup, held to what `AgentWindows.closeScript` is
        // held to: `close` closes a surface, so the window verb is the one that shuts a
        // window, and the specifier errors when the operator already has.
        let byTitle = TerminalFocus.ghosttyCloseScript(session: "diplomat-abc")
        check("…and a handle-less reap shuts that window by the same title",
              byTitle.contains("close window (first window whose name is \"diplomat-abc\")")
                && byTitle.contains("try"))

        // A headless spawn runs the Ghostty command with no window to run it in.
        print("\nwindowless spawn: the same session, detached, and a window only on a click")
        let detached = AgentSpawner.tmuxCommand(session: "diplomat-abc", launcher: launcher,
                                                detached: true, tmux: "/opt/homebrew/bin/tmux")
        check("it is the Ghostty command with the session detached",
              detached.hasPrefix(cmd.replacingOccurrences(of: "new-session -s",
                                                           with: "new-session -d -s") + " "),
              detached)
        check("…on a server that ends nothing for want of a client",
              detached.hasSuffix(" \\; set-option -t '=diplomat-abc:' destroy-unattached off"
                                 + " \\; set-option -s exit-unattached off"), detached)
        check("…and the Ghostty command opens one attached", !cmd.contains(" -d "))
        check("headless is asked for and tmux decides",
              !AgentSpawner.detaches(false)
                  && AgentSpawner.detaches(true) == TerminalFocus.tmuxAvailable)
        check("a click attaches to the run's own server by its socket and the session's exact name",
              AgentSpawner.attachCommand(.init(name: "diplomat-abc", server: "diplomat-abc"),
                                         socketDirectory: "/private/tmp/tmux-501",
                                         tmux: "/opt/homebrew/bin/tmux")
                  == "env -u TMUX '/opt/homebrew/bin/tmux' -S '/private/tmp/tmux-501/diplomat-abc' "
                  + "attach-session -t '=diplomat-abc'")
        check("…and to the default server for a session an older build opened there",
              AgentSpawner.attachCommand(.init(name: "diplomat-abc"),
                                         socketDirectory: "/private/tmp/tmux-501", tmux: "tmux")
                  == "env -u TMUX 'tmux' -S '/private/tmp/tmux-501/default' "
                  + "attach-session -t '=diplomat-abc'")
        check("a spawn that opened no window says so when it never starts",
              AgentSpawner.SpawnError.neverStarted(terminal: nil, waited: 20).errorDescription
                  == "tmux opened a session but never ran the command (no pid file after 20s)")
        if TerminalFocus.tmuxAvailable {
            // The reap of a headless run is its handle's close, which has no window id to
            // go by: a close that stopped at that would leave the agent running.
            let name = AgentSpawner.tmuxSession()
            _ = OpenCodeCLI.run(TerminalFocus.binary!, ["-L", name, "new-session", "-d", "-s",
                                                        name, "sleep 60"], within: 10)
            let alive = { TerminalFocus.panes().values.contains { $0.session.name == name } }
            let up = alive()
            let closed = AgentWindows.close(.init(terminal: AgentWindows.detached, windowID: "",
                                                  sessionID: name))
            check("closing a headless run's handle ends its session",
                  up && closed && !alive(), "up \(up), closed \(closed), alive \(alive())")
            hostileConfig(check)
            operatorTmux(check)
            startupPrompts(check)
        }
        operatorShell(check)

        // Which terminal a spawn lands on. Ghostty leads because its window is created
        // WITH its command and so cannot drop one — but only where tmux can read the
        // screen, since a run nothing can watch holds its bay until a human closes it.
        print("\nterminal ladder: tmux is what makes Ghostty offerable")
        check("Ghostty leads the fallback order",
              SpawnTerminal.allCases.map(\.rawValue) == ["ghostty", "iterm", "terminal"])
        check("only Ghostty can ever be installed-but-undriveable",
              SpawnTerminal.iterm.unavailableReason == nil
                && SpawnTerminal.terminal.unavailableReason == nil)
        if TerminalFocus.tmuxAvailable {
            check("with tmux, nothing holds Ghostty back",
                  SpawnTerminal.ghostty.unavailableReason == nil
                    && SpawnTerminal.ghostty.isUsable == SpawnTerminal.ghostty.isInstalled)
        } else {
            check("without tmux, Ghostty gives a reason instead of a window",
                  SpawnTerminal.ghostty.unavailableReason != nil
                    && !SpawnTerminal.ghostty.isUsable)
            check("…and a spawn that asked for it resolves past it",
                  AgentSpawner.resolved(.ghostty) != .ghostty)
        }
        check("an unusable preference never resolves to itself",
              SpawnTerminal.allCases.allSatisfy {
                  $0.isUsable || AgentSpawner.resolved($0) != $0
              })

        // The exit-code sentinel, run for real against a directory that is not there.
        // Retirement deletes a run's directory while its agent sits at its prompt, so
        // this write lands on a gone path every time the operator finally exits — and
        // this string is typed into their own login shell, which on a Mac is zsh.
        print("\nexit sentinel: best-effort against a deleted run directory")
        for shell in ["/bin/sh", "/bin/zsh", "/bin/bash"] {
            guard FileManager.default.isExecutableFile(atPath: shell) else { continue }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: shell)
            p.arguments = ["-c", "false; " + AgentSpawner.sentinel("/nonexistent/gone/done")]
            let err = Pipe()
            p.standardError = err
            p.standardOutput = Pipe()
            try? p.run()
            let noise = err.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            check("\(shell) says nothing and exits 0 when the directory is gone",
                  noise.isEmpty && p.terminationStatus == 0,
                  String(data: noise, encoding: .utf8) ?? "")
        }
        // The other half: guarding the write must not stop it happening. `false` stands
        // in for an agent that exited 1, and 1 is what the ledger prices from.
        let landing = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-sentinel-\(UUID().uuidString)")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", "false; " + AgentSpawner.sentinel(landing.path)]
        try? p.run()
        p.waitUntilExit()
        check("…and still records the agent's own exit code where it can",
              (try? String(contentsOf: landing, encoding: .utf8)) == "1")
        try? FileManager.default.removeItem(at: landing)

        // The wait that decides whether a spawn started at all. It reads the pid file
        // the run writes for itself, so no terminal's way of failing can answer it.
        print("\nstart wait: the pid file, and only the pid file")
        let pidDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-startwait-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: pidDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: pidDir) }
        let absent = pidDir.appendingPathComponent("never").path

        var t0 = Date()
        check("a file that never lands is refused", !AgentSpawner.started(absent, by: t0 + 0.4))
        let waited = Date().timeIntervalSince(t0)
        // Both halves: giving up early would refuse a slow but working spawn, and
        // overrunning would leave the tick to retire the run out from under this.
        check("…after waiting out the deadline and not past it",
              waited >= 0.4 && waited < 2, "waited \(waited)s")

        let landed = pidDir.appendingPathComponent("pid")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            try? "4242".write(to: landed, atomically: true, encoding: .utf8)
        }
        t0 = Date()
        check("a file that lands mid-wait is accepted",
              AgentSpawner.started(landed.path, by: t0 + 30))
        // The ordinary spawn is this case, so a wait that ran to its deadline anyway
        // would put twenty seconds between every click and its window.
        check("…and returns when it lands, not when the deadline does",
              Date().timeIntervalSince(t0) < 2, "\(Date().timeIntervalSince(t0))s")

        // What the operator is told: the terminal, which is the one thing they can
        // change, and the seconds, because failing instantly is a different fault from
        // failing after twenty.
        let why = AgentSpawner.SpawnError
            .neverStarted(terminal: "Ghostty", waited: AgentState.spawnGrace)
            .errorDescription ?? ""
        check("the refusal names the terminal and how long it waited",
              why.contains("Ghostty") && why.contains("\(Int(AgentState.spawnGrace))s"), why)

        // The agent's GitHub token: read by the spawned shell from a Keychain item named
        // in config, so only the NAME is ever in the AppleScript or argv, and a token
        // that cannot be read starts nothing rather than leaving the broad login in place.
        print("\nagent token: read in the shell, and nothing runs without it")
        check("no configured item leaves the spawn without a gate",
              AgentSpawner.tokenExport(keychainItem: "") == nil)
        check("the item is read by `security`, and an empty answer refused",
              AgentSpawner.tokenExport(keychainItem: "diplomat-agent-gh")
                == "GH_TOKEN=$(security find-generic-password -s 'diplomat-agent-gh' -w "
                + "| tr -d '\\000[:space:]') "
                + "&& [ -n \"$GH_TOKEN\" ] && export GH_TOKEN GIT_CONFIG_COUNT=2 "
                + "GIT_CONFIG_KEY_0=credential.https://github.com.helper GIT_CONFIG_VALUE_0= "
                + "GIT_CONFIG_KEY_1=credential.https://github.com.helper "
                + "GIT_CONFIG_VALUE_1='!gh auth git-credential'")
        let tokenDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-token-\(UUID().uuidString)")
        let stubs = tokenDir.appendingPathComponent("bin")
        try? FileManager.default.createDirectory(at: stubs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tokenDir) }
        let dummy = "github_pat_DUMMY_NOT_REAL"
        let seen = tokenDir.appendingPathComponent("seen")
        // Stand-ins, first on PATH: `claude` so no agent can start, `security` so no real
        // Keychain item is needed for the case that finds one.
        func stub(_ name: String, _ body: String) {
            let url = stubs.appendingPathComponent(name)
            try? "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                   ofItemAtPath: url.path)
        }
        let gitSeen = tokenDir.appendingPathComponent("git")
        // The password git would push to github.com with stays in a variable: unless the
        // helper reset works, it is whatever `osxkeychain` holds for the operator.
        stub("claude", """
            printf %s "$GH_TOKEN" > '\(seen.path)'
            pw=$(printf 'protocol=https\\nhost=github.com\\n\\n' \\
                | GIT_TERMINAL_PROMPT=0 git credential fill 2>/dev/null | sed -n 's/^password=//p')
            [ -n "$pw" ] && [ "$pw" = "$GH_TOKEN" ] && : > '\(gitSeen.path)'
            """)
        // What `gh auth git-credential` answers for github.com once `GH_TOKEN` is set.
        stub("gh", """
            [ "$1 $2 $3" = "auth git-credential get" ] || exit 1
            printf 'username=x-access-token\\npassword=%s\\n' "$GH_TOKEN"
            """)
        func runGated(item: String) -> (status: Int32, pid: Bool, done: Bool, seen: String?) {
            for f in ["pid", "done", "seen", "git"] {
                try? FileManager.default.removeItem(at: tokenDir.appendingPathComponent(f))
            }
            let plan = AgentSpawner.SpawnPlan(
                promptFile: tokenDir.appendingPathComponent("prompt.txt"),
                donePath: tokenDir.appendingPathComponent("done").path,
                pidPath: tokenDir.appendingPathComponent("pid").path,
                runner: .claude, port: 0, tokenItem: item)
            let cmd = AgentSpawner.shellCommand(plan)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", cmd]
            // `/bin/sh` as the inner `$SHELL`, with no rc, so nothing of this machine's
            // own shell setup runs.
            p.environment = ["PATH": "\(stubs.path):/usr/bin:/bin", "SHELL": "/bin/sh",
                             "HOME": tokenDir.path, "ENV": "", "GH_TOKEN": "broad"]
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try? p.run()
            p.waitUntilExit()
            let at = { (f: String) in
                FileManager.default.fileExists(atPath: tokenDir.appendingPathComponent(f).path)
            }
            return (p.terminationStatus, at("pid"), at("done"),
                    try? String(contentsOf: seen, encoding: .utf8))
        }
        // The real `security`, asked for an item nobody has.
        let missing = runGated(item: "diplomat-selftest-\(UUID().uuidString)")
        check("an item the Keychain does not hold starts nothing",
              missing.status != 0 && !missing.pid && missing.seen == nil,
              "status \(missing.status), pid \(missing.pid)")
        // No exit sentinel either: that would read as a run that finished.
        check("…and writes no exit sentinel", !missing.done)
        stub("security", "printf '%s\\n' '\(dummy)'")
        let found = runGated(item: "diplomat-agent-gh")
        check("an item it holds reaches the agent as GH_TOKEN, over an inherited one",
              found.seen == dummy && found.pid && found.done,
              "seen \(found.seen ?? "nil")")
        check("…and is what git hands github.com over HTTPS",
              FileManager.default.fileExists(atPath: gitSeen.path))
        stub("security", "printf ''")
        check("an empty item starts nothing", runGated(item: "diplomat-agent-gh").seen == nil)
        stub("security", "printf ' %s \\r\\n' '\(dummy)'")
        check("whitespace around the secret is not part of the token",
              runGated(item: "diplomat-agent-gh").seen == dummy)
        stub("security", "printf ' \\t\\r\\n'")
        check("a whitespace-only item starts nothing",
              runGated(item: "diplomat-agent-gh").seen == nil)
        // What `spawn` asks before any window: the same answers, from this process.
        check("an item the Keychain does not hold is unreadable",
              !AgentSpawner.tokenReadable(keychainItem: "diplomat-selftest-\(UUID().uuidString)"))
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        setenv("PATH", "\(stubs.path):\(path)", 1)
        stub("security", "printf '%s\\n' '\(dummy)'")
        check("an item holding a token is readable",
              AgentSpawner.tokenReadable(keychainItem: "diplomat-agent-gh"))
        // What the real `security` prints for an item stored with an empty secret.
        stub("security", "printf '\\n'")
        check("an item holding an empty secret is unreadable",
              !AgentSpawner.tokenReadable(keychainItem: "diplomat-agent-gh"))
        stub("security", "printf ' \\t\\r\\n'")
        check("an item holding only whitespace is unreadable",
              !AgentSpawner.tokenReadable(keychainItem: "diplomat-agent-gh"))
        stub("security", "printf ' %s \\r\\n' '\(dummy)'")
        check("an item holding a padded token is readable",
              AgentSpawner.tokenReadable(keychainItem: "diplomat-agent-gh"))
        setenv("PATH", path, 1)
        check("…and refusing it names the item",
              AgentSpawner.SpawnError.noToken(item: "diplomat-agent-gh").errorDescription
                == "no agent token in Keychain item 'diplomat-agent-gh'")
        // A run on a repo listed under Other checkouts starts in that checkout.
        let elsewhere = tokenDir.appendingPathComponent("other repo", isDirectory: true)
        try? FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let cwdSeen = tokenDir.appendingPathComponent("cwd")
        stub("claude", "pwd -P > '\(cwdSeen.path)'")
        let moved = Process()
        moved.executableURL = URL(fileURLWithPath: "/bin/sh")
        moved.arguments = ["-c", AgentSpawner.shellCommand(AgentSpawner.SpawnPlan(
            promptFile: tokenDir.appendingPathComponent("prompt.txt"),
            donePath: tokenDir.appendingPathComponent("done").path,
            pidPath: tokenDir.appendingPathComponent("pid").path,
            runner: .claude, port: 0, directory: elsewhere.path))]
        moved.environment = ["PATH": "\(stubs.path):/usr/bin:/bin", "SHELL": "/bin/sh",
                             "HOME": tokenDir.path, "ENV": ""]
        moved.standardOutput = Pipe()
        moved.standardError = Pipe()
        try? moved.run()
        moved.waitUntilExit()
        let cwd = (try? String(contentsOf: cwdSeen, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        check("a run given a checkout starts in it",
              cwd.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
                == elsewhere.resolvingSymlinksInPath(), "cwd \(cwd ?? "nil")")
        // The account a Claude Code run signs in as: set in the inner shell, after the rc
        // that may set it too, as the command just before the agent's.
        print("\nclaude code accounts: what the spawn signs in as")
        let gmail = ClaudeAccount(id: "/x/.claude-gmail", name: "Gmail", dir: "/x/.claude-gmail")
        let personal = ClaudeAccount(id: "", name: "Personal", dir: "/x/.claude")
        func accountLine(_ runner: AgentRunner, _ account: ClaudeAccount?) -> String {
            AgentSpawner.shellCommand(AgentSpawner.SpawnPlan(
                promptFile: URL(fileURLWithPath: "/tmp/p.txt"), donePath: "/tmp/d",
                pidPath: "/tmp/pid", runner: runner, port: 0, account: account))
        }
        let onGmail = accountLine(.claude, gmail)
        let inner = onGmail.range(of: "\"$SHELL\" -i -c '")?.upperBound
        let export = onGmail.range(of: "export CLAUDE_CONFIG_DIR=")
        let claudeAt = onGmail.range(of: "claude \"$(cat ")?.lowerBound
        check("a run on an account exports its directory inside the inner shell, just before the agent",
              inner != nil && export != nil && claudeAt != nil
                && inner! < export!.lowerBound && export!.upperBound < claudeAt!
                && onGmail.contains("LINEAR_TOKEN; export CLAUDE_CONFIG_DIR='\\''/x/.claude-gmail'\\''; claude "),
              onGmail)
        check("…the default account's unsets it",
              accountLine(.claude, personal).contains("LINEAR_TOKEN; unset CLAUDE_CONFIG_DIR; claude "))
        check("…no account configured leaves the line as it was",
              !accountLine(.claude, nil).contains("CLAUDE_CONFIG_DIR"))
        check("…and another runner is not signed in as one",
              !accountLine(.opencode, gmail).contains("CLAUDE_CONFIG_DIR"))
        let configSeen = tokenDir.appendingPathComponent("config-dir")
        stub("claude", "printf %s \"${CLAUDE_CONFIG_DIR-unset}\" > '\(configSeen.path)'")
        // An rc exporting one of its own, which the account has to win over.
        let rc = tokenDir.appendingPathComponent("rc.sh")
        try? "export CLAUDE_CONFIG_DIR=/from-rc\n".write(to: rc, atomically: true, encoding: .utf8)
        func signedInAs(_ account: ClaudeAccount?) -> String? {
            try? FileManager.default.removeItem(at: configSeen)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", AgentSpawner.shellCommand(AgentSpawner.SpawnPlan(
                promptFile: tokenDir.appendingPathComponent("prompt.txt"),
                donePath: tokenDir.appendingPathComponent("done").path,
                pidPath: tokenDir.appendingPathComponent("pid").path,
                runner: .claude, port: 0, account: account))]
            p.environment = ["PATH": "\(stubs.path):/usr/bin:/bin", "SHELL": "/bin/sh",
                             "HOME": tokenDir.path, "ENV": rc.path,
                             "CLAUDE_CONFIG_DIR": "/inherited"]
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try? p.run()
            p.waitUntilExit()
            return try? String(contentsOf: configSeen, encoding: .utf8)
        }
        check("the agent runs on the account, over the rc's", signedInAs(gmail) == "/x/.claude-gmail",
              "saw \(signedInAs(gmail) ?? "nil")")
        let pid = (try? String(contentsOf: tokenDir.appendingPathComponent("pid"), encoding: .utf8)) ?? ""
        check("…and the run's pid file holds the inner shell's pid", Int(pid).map { $0 > 1 } == true,
              "pid file \(pid)")
        check("…on the default directory for the default account", signedInAs(personal) == "unset")
        check("…and on whatever the rc set with none configured", signedInAs(nil) == "/from-rc")
        let plain = AgentSpawner.shellCommand(AgentSpawner.SpawnPlan(
            promptFile: URL(fileURLWithPath: "/tmp/p.txt"), donePath: "/tmp/d",
            pidPath: "/tmp/pid", runner: .claude, port: 0))
        check("a spawn with no item is the command it always was",
              !plain.contains("GH_TOKEN")
                && plain.contains("2>/dev/null; unset DIPLOMAT_SLACK_TOKEN DIPLOMAT_LINEAR_TOKEN; "
                                  + "DISABLE_AUTO_UPDATE=true \"$SHELL\" -i -c "))
        let named = AgentSpawner.appleScript(
            for: .iterm, shellCommand: AgentSpawner.shellCommand(AgentSpawner.SpawnPlan(
                promptFile: URL(fileURLWithPath: "/tmp/p.txt"), donePath: "/tmp/d",
                pidPath: "/tmp/pid", runner: .claude, port: 0, tokenItem: "diplomat-agent-gh")))
        check("the AppleScript names the item it reads",
              named.contains("diplomat-agent-gh"))
        let whyToken = AgentSpawner.SpawnError.neverStarted(
            terminal: "Ghostty", waited: AgentState.spawnGrace, tokenItem: "diplomat-agent-gh")
            .errorDescription ?? ""
        check("a spawn that never started names the item it may have failed on",
              whyToken.contains("Keychain item 'diplomat-agent-gh'"), whyToken)

        // The one-time move of an existing install onto Ghostty. iTerm is what every
        // install reads today, whether that was a decision or a default nobody touched;
        // Terminal.app was picked over an installed iTerm, which is a decision.
        print("\nterminal migration: which stored choices move")
        check("an install on iTerm moves",
              Store.terminalChoiceMigration(stored: "iterm", ghosttyUsable: true) == "ghostty")
        check("a fresh install moves",
              Store.terminalChoiceMigration(stored: nil, ghosttyUsable: true) == "ghostty")
        check("a deliberate Terminal.app stays",
              Store.terminalChoiceMigration(stored: "terminal", ghosttyUsable: true) == nil)
        check("a box that cannot drive Ghostty stays",
              Store.terminalChoiceMigration(stored: "iterm", ghosttyUsable: false) == nil)

        // A self-test reaching a dispatch past a free bay would start a real agent.
        print("\nheadless: which runs may open a terminal")
        let may = AgentSpawner.mayOpenTerminals(in:)
        check("the live app may", may([:]) && may(["DIPLOMAT_QUEUE_TEST": "0"]))
        check("…and the two tests that drive real windows",
              may(["DIPLOMAT_TRACK_TEST": "1"]) && may(["DIPLOMAT_SPAWN_FOCUS_TEST": "1"]))
        check("…but no other self-test, this one included",
              !may(["DIPLOMAT_QUEUE_TEST": "1"]) && !may(["DIPLOMAT_SPAWN_SCRIPT_TEST": "1"])
                  && !may(["DIPLOMAT_RENDER": "panel"]))
        check("…nor one of those run beside another",
              !may(["DIPLOMAT_TRACK_TEST": "1", "DIPLOMAT_COMMS_TEST": "1"]))
        let refusedBefore = AgentSpawner.refusedTerminals
        var refusal: Error?
        do { _ = try AgentSpawner.runSpawn(command: "true", terminal: .terminal) }
        catch { refusal = error }
        check("the terminal launch every windowed spawn shares refuses this run, counted",
              refusal.map { "\($0)" } == "\(AgentSpawner.SpawnError.headless)"
                  && AgentSpawner.refusedTerminals == refusedBefore + 1,
              "got \(refusal.map { "\($0)" } ?? "no error")")
        // A spawn with no window starts an agent all the same.
        var detachedRefusal: Error?
        do {
            _ = try AgentSpawner.spawn(AgentSpawner.SpawnPlan(
                promptFile: URL(fileURLWithPath: "/tmp/p.txt"), donePath: "/tmp/d",
                pidPath: "/tmp/pid", runner: .claude, port: 0), terminal: .terminal, detached: true)
        } catch { detachedRefusal = error }
        check("…and so does a spawn with no window",
              detachedRefusal.map { "\($0)" } == "\(AgentSpawner.SpawnError.headless)"
                  && AgentSpawner.refusedTerminals == refusedBefore + 2,
              "got \(detachedRefusal.map { "\($0)" } ?? "no error")")

        print(failures.isEmpty
              ? "\nSPAWN_SCRIPT_TEST OK"
              : "\nSPAWN_SCRIPT_TEST FAILED  [\(failures.joined(separator: ", "))]")
        return failures.isEmpty
    }

    /// A headless spawn's tmux command, run under an operator's `tmux.conf` that ends what
    /// no client is on, in a socket directory of its own; then the end a run that is over
    /// gets, with no client and with one.
    private static func hostileConfig(_ check: (String, Bool, String) -> Void) {
        let fm = FileManager.default
        // Short: a socket's path is capped at 104 bytes.
        let home = fm.temporaryDirectory.appendingPathComponent("dx-\(UUID().uuidString.prefix(6))")
        try? fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        try? "set -g destroy-unattached on\nset -s exit-unattached on\n"
            .write(to: home.appendingPathComponent(".tmux.conf"), atomically: true, encoding: .utf8)
        let launcher = home.appendingPathComponent("l.sh")
        try? "sleep 60\n".write(to: launcher, atomically: true, encoding: .utf8)
        let prior = ProcessInfo.processInfo.environment["TMUX_TMPDIR"]
        setenv("TMUX_TMPDIR", home.path, 1)
        defer { if let prior { setenv("TMUX_TMPDIR", prior, 1) } else { unsetenv("TMUX_TMPDIR") } }
        let env = ["HOME": home.path, "TMUX_TMPDIR": home.path, "PATH": "/usr/bin:/bin"]
        func spawn() -> String {
            let s = AgentSpawner.tmuxSession()
            _ = OpenCodeCLI.run("/bin/sh", ["-c", AgentSpawner.tmuxCommand(
                session: s, launcher: launcher.path, detached: true)], within: 10, environment: env)
            return s
        }
        func alive(_ s: String) -> Bool {
            usleep(300_000)
            return TerminalFocus.panes().values.contains { $0.session.name == s }
        }

        let lone = spawn()
        check("a headless session outlives a tmux.conf that ends what no client is on",
              alive(lone), lone)
        check("…until its run is over, when it ends with no client on it",
              TerminalFocus.endIfUnattached(lone) && !alive(lone), lone)

        let watched = spawn()
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        client.arguments = ["-q", "/dev/null", TerminalFocus.binary!, "-L", watched,
                            "attach-session", "-t", "=" + watched]
        client.environment = env.merging(["TERM": "xterm-256color"]) { $1 }
        client.standardInput = FileHandle.nullDevice
        client.standardOutput = FileHandle.nullDevice
        try? client.run()
        var attached = false
        for _ in 0..<25 where !attached {
            usleep(200_000)
            attached = TerminalFocus.clients()[.init(name: watched, server: watched)] != nil
        }
        check("a client attaches to it", attached, watched)
        check("…and with a window on it, it is left to that window",
              !TerminalFocus.endIfUnattached(watched) && alive(watched), watched)
        client.terminate()
        client.waitUntilExit()
        // Where the operator may have given its agent more to do.
        check("…and outlives the window going", alive(watched), watched)
        _ = TerminalFocus.killSession(named: watched)
    }

    /// A headless spawn whose shell's rc waits on input before the command: oh-my-zsh's
    /// update prompt, which the command keeps from being asked, and anything else, which
    /// the refusal reads back off the session before ending it.
    private static func startupPrompts(_ check: (String, Bool, String) -> Void) {
        let fm = FileManager.default
        // Short: a socket's path is capped at 104 bytes.
        let home = fm.temporaryDirectory.appendingPathComponent("dx-\(UUID().uuidString.prefix(6))")
        let bin = home.appendingPathComponent("bin")
        try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let agent = bin.appendingPathComponent("claude")
        try? "#!/bin/sh\nsleep 60\n".write(to: agent, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agent.path)
        let rc = home.appendingPathComponent(".zshrc")
        let prior = ProcessInfo.processInfo.environment["TMUX_TMPDIR"]
        setenv("TMUX_TMPDIR", home.path, 1)
        defer { if let prior { setenv("TMUX_TMPDIR", prior, 1) } else { unsetenv("TMUX_TMPDIR") } }
        let env = ["HOME": home.path, "ZDOTDIR": home.path, "TMUX_TMPDIR": home.path,
                   "PATH": "\(bin.path):/usr/bin:/bin", "SHELL": "/bin/zsh"]
        func spawn(_ name: String) -> (session: String, plan: AgentSpawner.SpawnPlan) {
            let plan = AgentSpawner.SpawnPlan(
                promptFile: home.appendingPathComponent("prompt"),
                donePath: home.appendingPathComponent("\(name).done").path,
                pidPath: home.appendingPathComponent("\(name).pid").path,
                runner: .claude, port: 0, directory: home.path)
            let s = AgentSpawner.tmuxSession()
            let launcher = home.appendingPathComponent("\(name).sh")
            try? AgentSpawner.tmuxLauncher(command: AgentSpawner.shellCommand(plan), session: s,
                                           tmux: TerminalFocus.binary!)
                .write(to: launcher, atomically: true, encoding: .utf8)
            _ = OpenCodeCLI.run("/bin/sh", ["-c", AgentSpawner.tmuxCommand(
                session: s, launcher: launcher.path, detached: true)], within: 10, environment: env)
            return (s, plan)
        }

        // Asked the way oh-my-zsh decides to: on a tty, unless the environment says no.
        let omz = "[[ $DISABLE_AUTO_UPDATE == true ]] || "
            + "{ printf '[oh-my-zsh] Would you like to update? [Y/n] '; read -r -k 1 answer; }\n"
        try? omz.write(to: rc, atomically: true, encoding: .utf8)
        let updating = spawn("update")
        check("the agent's shell runs past oh-my-zsh's update prompt",
              AgentSpawner.started(updating.plan.pidPath, by: Date() + 10),
              TerminalFocus.screen(session: updating.session) ?? "unread")
        _ = TerminalFocus.killSession(named: updating.session)

        try? "printf 'Enter passphrase for key: '; read -r answer\n"
            .write(to: rc, atomically: true, encoding: .utf8)
        let asking = spawn("ask")
        var screen = ""
        for _ in 0..<50 where !screen.contains("passphrase") {
            usleep(100_000)
            screen = TerminalFocus.screen(session: asking.session) ?? ""
        }
        let why = AgentSpawner.abandon(.init(terminal: AgentWindows.detached, windowID: "",
                                             sessionID: asking.session),
                                       terminal: nil, plan: asking.plan).errorDescription ?? ""
        check("a spawn whose rc waits on anything else says what its screen showed",
              why == "tmux opened a session but never ran the command (no pid file after "
                + "\(Int(AgentState.spawnGrace))s); its screen showed \"Enter passphrase for key:\"",
              why)
        usleep(300_000)
        check("…read before its session was ended",
              !TerminalFocus.panes().values.contains { $0.session.name == asking.session },
              asking.session)
    }

    /// What iTerm and Terminal type (`AgentSpawner.typedCommand`), typed into a shell an
    /// rc put in the operator's tmux, and into one outside tmux.
    private static func operatorTmux(_ check: (String, Bool, String) -> Void) {
        let fm = FileManager.default
        // Short: a socket's path is capped at 104 bytes.
        let home = fm.temporaryDirectory.appendingPathComponent("dx-\(UUID().uuidString.prefix(6))")
        let bin = home.appendingPathComponent("bin")
        try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let tmux = TerminalFocus.binary!
        let seen = home.appendingPathComponent("seen"), go = home.appendingPathComponent("go")
        // Records the server a bare `tmux` reaches, its own tty and the overrides that
        // server's environment holds, then ends that server.
        try? """
            #!/bin/sh
            printf '%s|%s|%s' "$TMUX" "$(ps -o tty= -p $$ | tr -d ' ')" \
                "$('\(tmux)' show-environment -g 2>/dev/null | grep -c '^DIPLOMAT_')" > '\(seen.path)'
            while [ ! -f '\(go.path)' ]; do sleep 0.1; done
            '\(tmux)' kill-server
            """.write(to: bin.appendingPathComponent("claude"), atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755],
                              ofItemAtPath: bin.appendingPathComponent("claude").path)
        let env = ["HOME": home.path, "TMUX_TMPDIR": home.path, "PATH": "\(bin.path):/usr/bin:/bin",
                   "SHELL": "/bin/sh", "ENV": "", "TERM": "xterm-256color"]
        let prior = ProcessInfo.processInfo.environment
        setenv("TMUX_TMPDIR", home.path, 1)
        unsetenv("TMUX")
        defer {
            if let dir = prior["TMUX_TMPDIR"] { setenv("TMUX_TMPDIR", dir, 1) } else { unsetenv("TMUX_TMPDIR") }
            if let pane = prior["TMUX"] { setenv("TMUX", pane, 1) }
        }
        func op(_ args: [String]) -> String? {
            OpenCodeCLI.run(tmux, args, within: 10, environment: env)
                .map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        defer { _ = op(["kill-server"]) }
        func record() -> [String] {
            var line = ""
            for _ in 0..<50 where line.isEmpty {
                usleep(200_000)
                line = (try? String(contentsOf: seen, encoding: .utf8)) ?? ""
            }
            return line.components(separatedBy: "|")
        }
        guard let typed = try? AgentSpawner.typedCommand(AgentSpawner.shellCommand(AgentSpawner.SpawnPlan(
            promptFile: home.appendingPathComponent("prompt.txt"),
            donePath: home.appendingPathComponent("done").path,
            pidPath: home.appendingPathComponent("pid").path,
            runner: .claude, port: 0, directory: home.path))) else {
            check("an iTerm or Terminal spawn stages its launcher", false, "")
            return
        }
        let launcher = typed.range(of: "/bin/sh '[^']+'", options: .regularExpression)
            .map { String(typed[$0].dropFirst(9).dropLast()) }
        defer { if let launcher { try? fm.removeItem(atPath: launcher) } }

        try? "".write(to: go, atomically: true, encoding: .utf8)
        _ = OpenCodeCLI.run("/bin/sh", ["-u", "-c", typed], within: 10, environment: env)
        let outside = record()
        check("an iTerm or Terminal spawn outside tmux runs its agent in the window's shell, "
              + "`nounset` or not", outside.count == 3 && outside[0] == "", "\(outside)")

        try? fm.removeItem(at: seen)
        try? fm.removeItem(at: go)
        _ = op(["new-session", "-d", "-s", "work", "sleep 60"])
        _ = op(["new-session", "-d", "-s", "window",
                "env \(SlackToken.envVar)=s \(LinearAPI.envVar)=l /bin/sh"])
        _ = op(["send-keys", "-t", "=window:", "-l", typed])
        _ = op(["send-keys", "-t", "=window:", "Enter"])
        let inTmux = record()
        let socket = URL(fileURLWithPath: inTmux[0].components(separatedBy: ",")[0])
        check("…and in the operator's tmux, on a server of its own",
              socket.deletingLastPathComponent().path == TerminalFocus.socketDirectory()
                && socket.lastPathComponent.hasPrefix(TerminalFocus.sessionPrefix), "\(inTmux)")
        check("…started without the overrides the window's shell exports",
              inTmux.count == 3 && inTmux[2] == "0", "\(inTmux)")
        let window = op(["list-panes", "-t", "=window:", "-F", "#{pane_tty}"]).map(AgentProbes.shortTTY)
        let agent = inTmux.count > 1 ? inTmux[1] : ""
        let walk = TerminalFocus.walk(tty: agent, pid: nil, processes: TerminalFocus.processes(),
                                      panes: TerminalFocus.panes(), clients: TerminalFocus.clients())
        check("…which the walk crosses to the window's shell",
              walk.ttys == [agent, window ?? ""], "\(walk.ttys), window \(window ?? "nil")")
        try? "".write(to: go, atomically: true, encoding: .utf8)
        for _ in 0..<50 where TerminalFocus.panes()[agent] != nil { usleep(200_000) }
        let sessions = op(["list-sessions", "-F", "#{session_name}"])
        check("…so its `tmux kill-server` ends no session of the operator's",
              sessions == "window\nwork", sessions ?? "no server")
    }

    /// A spawn's staged file under an operator's `tmux.conf` naming a `default-shell`,
    /// which tmux makes its panes' `$SHELL`: run as tmux runs it, then, where there is a
    /// tmux, by a Ghostty and a headless spawn.
    private static func operatorShell(_ check: (String, Bool, String) -> Void) {
        let fm = FileManager.default
        // Short: a socket's path is capped at 104 bytes.
        let home = fm.temporaryDirectory.appendingPathComponent("dx-\(UUID().uuidString.prefix(6))")
        let bin = home.appendingPathComponent("bin")
        try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let record = home.appendingPathComponent("rec")
        func executable(_ url: URL, _ body: String) {
            try? "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        // Either shell records its own path, then runs the `-c` it is handed; the agent
        // records the `$SHELL` it inherits.
        let windowShell = home.appendingPathComponent("window-shell")
        let defaultShell = home.appendingPathComponent("default-shell")
        for shell in [windowShell, defaultShell] {
            executable(shell, "printf '%s ' \"$0\" >> '\(record.path)'; shift; exec /bin/sh -c \"$2\"")
        }
        executable(bin.appendingPathComponent("claude"), "printf '%s\\n' \"$SHELL\" >> '\(record.path)'")
        try? "set -g default-shell '\(defaultShell.path)'\n"
            .write(to: home.appendingPathComponent(".tmux.conf"), atomically: true, encoding: .utf8)
        let launcher = home.appendingPathComponent("l.sh")
        let env = ["HOME": home.path, "TMUX_TMPDIR": home.path, "PATH": "\(bin.path):/usr/bin:/bin",
                   "SHELL": windowShell.path, "TERM": "xterm-256color"]
        let command = AgentSpawner.shellCommand(AgentSpawner.SpawnPlan(
            promptFile: home.appendingPathComponent("prompt.txt"),
            donePath: home.appendingPathComponent("done").path,
            pidPath: home.appendingPathComponent("pid").path,
            runner: .claude, port: 0, directory: home.path))
        func recorded(_ start: () -> Void) -> String {
            try? fm.removeItem(at: record)
            start()
            var seen = ""
            for _ in 0..<50 where !seen.hasSuffix("\n") {
                usleep(200_000)
                seen = (try? String(contentsOf: record, encoding: .utf8)) ?? ""
            }
            return seen
        }
        let windows = "\(windowShell.path) \(windowShell.path)\n"

        // As tmux execs the file: `$SHELL` its `default-shell`, `$1` what `tmuxCommand`
        // hands it.
        try? AgentSpawner.tmuxLauncher(command: command, session: "diplomat-abc", tmux: "/usr/bin/true")
            .write(to: launcher, atomically: true, encoding: .utf8)
        let staged = recorded {
            _ = OpenCodeCLI.run("/bin/sh", [launcher.path, windowShell.path], within: 10,
                                environment: env.merging(["SHELL": defaultShell.path]) { $1 })
        }
        check("the staged file runs its agent under the $SHELL handed to it, not its pane's",
              staged == windows, staged)

        guard TerminalFocus.tmuxAvailable else { return }
        let prior = ProcessInfo.processInfo.environment["TMUX_TMPDIR"]
        setenv("TMUX_TMPDIR", home.path, 1)
        defer { if let prior { setenv("TMUX_TMPDIR", prior, 1) } else { unsetenv("TMUX_TMPDIR") } }
        for detached in [false, true] {
            let session = AgentSpawner.tmuxSession()
            try? AgentSpawner.tmuxLauncher(command: command, session: session)
                .write(to: launcher, atomically: true, encoding: .utf8)
            let tmux = AgentSpawner.tmuxCommand(session: session, launcher: launcher.path,
                                                detached: detached)
            let window = Process()
            let seen = recorded {
                if detached {
                    _ = OpenCodeCLI.run("/bin/sh", ["-c", tmux], within: 10, environment: env)
                } else {
                    // A Ghostty window's session is attached, so it needs a terminal.
                    window.executableURL = URL(fileURLWithPath: "/usr/bin/script")
                    window.arguments = ["-q", "/dev/null", "/bin/sh", "-c", tmux]
                    window.environment = env
                    window.standardInput = FileHandle.nullDevice
                    window.standardOutput = FileHandle.nullDevice
                    try? window.run()
                }
            }
            _ = TerminalFocus.killSession(named: session)
            if window.isRunning { window.terminate(); window.waitUntilExit() }
            check("\(detached ? "a headless" : "a Ghostty") spawn's agent runs under the window's "
                    + "$SHELL and inherits it, not tmux's default-shell",
                  seen == windows, seen)
        }
    }
}
