import Foundation

/// First-run daemon setup. When launched from a terminal (`swift run`) and not
/// yet installed, offers to install Diplomat as a login LaunchAgent (via the
/// existing `install/install-autostart.sh`) so it boots on every login. Silent
/// for non-interactive launches (`open`, launchd) and headless self-tests.
enum Daemon {
    static let label = "com.ignacy.diplomat"
    /// Every agent the installers write: the login one, the 06:00 updater, the watchdog.
    static let agentLabels = [label] + scheduledAgents
    /// The ones launchd starts between logins.
    static let scheduledAgents = ["\(label).autoupdate", "\(label).watchdog"]

    static func plist(_ label: String) -> URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var plistPath: String { plist(label).path }
    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: plistPath)
    }

    /// Show the opt-in only on an interactive TTY and only when not already a
    /// daemon. Returns true when an install was kicked off (caller should hand off
    /// / exit; the installed daemon takes over via the singleton).
    @discardableResult
    static func offerInstallIfInteractive() -> Bool {
        guard isatty(STDIN_FILENO) != 0 else { return false }   // not a terminal (open / launchd)
        guard !isInstalled else {
            out("Diplomat: already installed as a login daemon — running this instance for now.\n")
            return false
        }
        out("""

        ┌─ Diplomat setup ─────────────────────────────────────────
        │ Install as a background daemon? This will:
        │   • build Diplomat.app inside this checkout
        │   • delete any Diplomat.app in /Applications or ~/Applications
        │   • add a per-user LaunchAgent so it starts on login
        │   • start it now (it replaces this foreground instance)
        │   • ask macOS for permission to control your terminal (SPAWN)
        └──────────────────────────────────────────────────────────────
        Accept [y/N]
        """)
        guard let line = readLine(strippingNewline: true),
              line.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("y") else {
            out("Skipped — running in the foreground for this session.\n")
            return false
        }
        return install()
    }

    /// Kick off `install/install-autostart.sh` detached (it survives this process
    /// being replaced by the freshly-launched daemon) and return.
    @discardableResult
    static func install() -> Bool {
        guard let script = installScriptPath() else {
            err("Diplomat: install-autostart.sh not found (no checkout at \(RepoPaths.root.path)).\n")
            return false
        }
        out("Installing… (log: /tmp/diplomat-install.log)\n")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        // nohup + background so the orphaned installer keeps running after we exit.
        proc.arguments = ["-c", "nohup /bin/bash \(shq(script)) > /tmp/diplomat-install.log 2>&1 &"]
        do { try proc.run() } catch {
            err("Diplomat: install failed to start: \(error)\n"); return false
        }
        proc.waitUntilExit()   // the outer shell returns immediately after backgrounding
        return true
    }

    /// Adds `DIPLOMAT_BACKGROUND=1` to a login-agent plist an older installer wrote
    /// without it, which would open the window at every login: the 06:00 update never
    /// re-runs the installer. Returns whether it wrote.
    @discardableResult
    static func markLoginStartUnattended(plist url: URL = URL(fileURLWithPath: plistPath)) -> Bool {
        rewrite(url) { dict in
            var env = dict["EnvironmentVariables"] as? [String: String] ?? [:]
            guard env[LaunchMode.backgroundVar] != "1" else { return false }
            env[LaunchMode.backgroundVar] = "1"
            dict["EnvironmentVariables"] = env
            return true
        }
    }

    /// What the agents start a bundle's binary through, as `install/agent-launcher.sh`
    /// makes it: a link to `/usr/bin/env`, outside every checkout.
    static var launcher: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/Diplomat/Diplomat")
    }

    /// Makes `link` a link to `/usr/bin/env`, replacing anything else there. Returns
    /// whether it is one.
    @discardableResult
    static func makeLauncher(_ link: URL = launcher) -> Bool {
        let fm = FileManager.default
        func made() -> Bool { (try? fm.destinationOfSymbolicLink(atPath: link.path)) == "/usr/bin/env" }
        if made() { return true }
        try? fm.removeItem(at: link)
        try? fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/env")
        return made()
    }

    /// A GUI launch's: has every agent start its binary through `launcher`, then loads the
    /// updater and the watchdog again where launchd still holds what their plists named
    /// before, off the calling thread as each can wait a minute. Not the login agent: it
    /// starts only at login, which loads it anew, and a reload would start a second
    /// instance. `done` gets the labels reloaded.
    static func startAgentsThroughLauncher(plist: (String) -> URL = plist, launcher: URL = launcher,
                                           launchctl: @escaping ([String]) -> (status: Int32, out: String) = launchctl,
                                           done: @escaping ([String]) -> Void = { _ in }) {
        rewriteOntoLauncher(plists: agentLabels.map(plist), launcher: launcher)
        let scheduled = scheduledAgents.map { ($0, plist($0)) }
        DispatchQueue.global(qos: .utility).async {
            done(scheduled.filter { reloadIfStale($0.0, plist: $0.1, launchctl: launchctl) }.map(\.0))
        }
    }

    /// Has agent plists an older installer wrote, starting a bundle's binary itself, start
    /// it through `launcher`, by `install/agent-launcher.sh`'s rule: not a path holding `=`,
    /// which env would take for a variable. Not one with a `Program`, which launchd runs
    /// instead. Makes or repairs the link first while any plist is there. Returns the plists
    /// it rewrote.
    @discardableResult
    static func rewriteOntoLauncher(plists: [URL], launcher: URL) -> [URL] {
        let present = plists.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !present.isEmpty, makeLauncher(launcher) else { return [] }
        return present.filter { url in
            rewrite(url) { dict in
                guard dict["Program"] == nil,
                      let args = dict["ProgramArguments"] as? [String], let first = args.first,
                      !first.contains("="),
                      URL(fileURLWithPath: first).pathComponents.suffix(3) == ["Contents", "MacOS", "Diplomat"]
                else { return false }
                dict["ProgramArguments"] = [launcher.path] + args
                return true
            }
        }
    }

    /// Loads an agent again from its plist when launchd still holds the program the plist
    /// named before a rewrite: until the next login, launchd refuses (EX_CONFIG) to start
    /// an agent loaded at login whose plist has changed since. Waits up to `wait` for a
    /// run in progress, which a reload would stop: the updater and the watchdog stay up
    /// for seconds after starting the app that calls this. One still running then is left
    /// to the next GUI launch. Returns whether it reloaded.
    @discardableResult
    static func reloadIfStale(_ label: String, plist url: URL, wait: TimeInterval = 60,
                              launchctl: ([String]) -> (status: Int32, out: String) = launchctl) -> Bool {
        guard let dict = read(url),
              let program = dict["Program"] as? String ?? (dict["ProgramArguments"] as? [String])?.first
        else { return false }
        let domain = "gui/\(getuid())"
        let deadline = Date().addingTimeInterval(wait)
        while true {
            let job = launchctl(["print", "\(domain)/\(label)"])
            let fields = fields(job.out)
            guard job.status == 0, let loaded = fields["\tprogram"], loaded != program,
                  let state = fields["\tstate"] else { return false }
            if state != "running" { break }
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.5)
        }
        _ = launchctl(["bootout", "\(domain)/\(label)"])
        let result = launchctl(["bootstrap", domain, url.path])
        AppLog.log("app", result.status == 0 ? "reloaded \(label)"
                                             : "reload of \(label) failed: \(result.out)")
        return result.status == 0
    }

    // MARK: the agents Settings turns on and off

    /// The login agent, the watchdog and the updater as Settings shows them, read off what
    /// is installed. Linux twin: `startup.Startup`.
    struct Startup: Equatable {
        /// The login agent's plist is there, so the next login starts the app.
        var openAtLogin = false
        /// The watchdog's plist is there and launchd has it loaded.
        var reopenAfterCrash = false
        /// The updater's, likewise.
        var autoUpdate = false
        /// When the updater runs: the installed one's time, else the one last chosen.
        var updateHour = 6
        var updateMinute = 0

        /// The time as `install-autoupdate.sh --at` takes it.
        var updateAt: String { String(format: "%02d:%02d", updateHour, updateMinute) }

        /// Sets the time from `HH:MM`, leaving it where `text` is not one.
        mutating func setUpdateAt(_ text: String?) {
            guard let match = text?.wholeMatch(of: #/(\d{1,2}):(\d{1,2})/#),
                  let hour = Int(match.1), let minute = Int(match.2), hour <= 23, minute <= 59 else { return }
            updateHour = hour
            updateMinute = minute
        }
    }

    /// Where those agents are installed, and the scripts and launchctl that install them:
    /// the live ones, or a self-test's scratch home, copy of `install/` and stand-ins.
    struct Site {
        var home: URL
        var installDir: URL
        /// Put in front of the scripts' PATH.
        var bin: URL?
        var launchctl: ([String]) -> (status: Int32, out: String)

        static var live: Site {
            Site(home: URL(fileURLWithPath: NSHomeDirectory()), installDir: RepoPaths.installDir,
                 bin: nil, launchctl: Daemon.launchctl)
        }

        func plist(_ label: String) -> URL {
            home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        }
    }

    /// What is installed at `site`, the updater's time being `time`'s where it is not.
    static func startup(at site: Site, time: Startup = Startup()) -> Startup {
        func loaded(_ label: String) -> Bool {
            read(site.plist(label)) != nil && site.launchctl(["print", "gui/\(getuid())/\(label)"]).status == 0
        }
        var installed = Startup(openAtLogin: read(site.plist(label)) != nil,
                                reopenAfterCrash: loaded("\(label).watchdog"),
                                autoUpdate: loaded("\(label).autoupdate"),
                                updateHour: time.updateHour, updateMinute: time.updateMinute)
        if installed.autoUpdate,
           let at = read(site.plist("\(label).autoupdate"))?["StartCalendarInterval"] as? [String: Any],
           let hour = at["Hour"] as? Int, let minute = at["Minute"] as? Int {
            installed.setUpdateAt("\(hour):\(minute)")
        }
        return installed
    }

    /// Installs and removes agents at `site` through the scripts in its `install/` until
    /// what is installed is `want`. Returns what is installed then, and what each script
    /// that failed said, a line each ("" when none did).
    static func applyStartup(_ want: Startup, at site: Site) -> (Startup, String) {
        let have = startup(at: site, time: want)
        var runs: [[String]] = []
        if want.openAtLogin != have.openAtLogin {
            runs.append([want.openAtLogin ? "install-login-entry.sh" : "uninstall-login-entry.sh"])
        }
        if want.reopenAfterCrash != have.reopenAfterCrash {
            runs.append([want.reopenAfterCrash ? "install-watchdog.sh" : "uninstall-watchdog.sh"])
        }
        if want.autoUpdate, !have.autoUpdate || have.updateAt != want.updateAt {
            runs.append(["install-autoupdate.sh", "--at=\(want.updateAt)"])
        } else if !want.autoUpdate, have.autoUpdate {
            runs.append(["uninstall-autoupdate.sh"])
        }
        let failed = runs.compactMap { runScript($0[0], Array($0.dropFirst()), at: site) }
        return (startup(at: site, time: want), failed.joined(separator: "\n"))
    }

    /// Runs `install/<name>` at `site`: nil once it exits 0, else its name and the last
    /// line it said.
    private static func runScript(_ name: String, _ args: [String], at site: Site,
                                  timeout: TimeInterval = 120) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [site.installDir.appendingPathComponent(name).path] + args
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = site.home.path
        if let bin = site.bin { env["PATH"] = bin.path + ":" + (env["PATH"] ?? "/usr/bin:/bin") }
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let started = Date()
        do { try p.run() } catch { return "\(name): \(error.localizedDescription)" }
        let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let said = out.fileHandleForReading.readDataToEndOfFile()
        let complained = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        if p.terminationReason == .uncaughtSignal, Date().timeIntervalSince(started) >= timeout {
            return "\(name): no answer in \(Int(timeout)) s"
        }
        guard p.terminationStatus != 0 else { return nil }
        let lines = [complained, said].lazy.map { String(decoding: $0, as: UTF8.self) }
            .map { $0.split(whereSeparator: \.isNewline) }.first { !$0.isEmpty }
        return "\(name): \(lines?.last.map(String.init) ?? "exit \(p.terminationStatus)")"
    }

    /// `launchctl print`'s `key = value` lines, keyed with their indent: the job's own
    /// are indented once (`\tstate`), a nested block's further.
    private static func fields(_ printed: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in printed.split(separator: "\n") {
            guard let eq = line.range(of: " = ") else { continue }
            fields[String(line[..<eq.lowerBound])] = String(line[eq.upperBound...])
        }
        return fields
    }

    private static func launchctl(_ args: [String]) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static func read(_ url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
    }

    /// Writes the plist at `url` back when `edit` changed it.
    private static func rewrite(_ url: URL, _ edit: (inout [String: Any]) -> Bool) -> Bool {
        guard var dict = read(url), edit(&dict),
              let out = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        else { return false }
        // To the file a symlink names: an atomic write replaces the link itself.
        return (try? out.write(to: url.resolvingSymlinksInPath(), options: .atomic)) != nil
    }

    private static func installScriptPath() -> String? {
        let p = RepoPaths.installDir.appendingPathComponent("install-autostart.sh").path
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }

    private static func shq(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    private static func out(_ s: String) { try? FileHandle.standardOutput.write(contentsOf: Data(s.utf8)) }
    private static func err(_ s: String) { try? FileHandle.standardError.write(contentsOf: Data(s.utf8)) }
}
