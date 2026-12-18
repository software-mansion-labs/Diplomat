import Foundation

/// Self-test of what the Update section and the 06:00 run compare with upstream, and of
/// how a rebuild ends - `DIPLOMAT_UPDATE_TEST=1`.
///
/// A scratch checkout and its origin, real git: `SelfUpdate.check` measures the build
/// it is handed, so a merge whose rebuild failed still reads as behind and the next
/// 06:00 run builds again. That run's build, launch and log are fixtures. The rebuild
/// itself runs a stand-in `build-app.sh` through a login bash under a scratch HOME.
///
///     DIPLOMAT_UPDATE_TEST=1 swift run Diplomat
///
/// Starts no process but git and that bash, kills what its profile starts, and removes
/// the scratch directory.
enum UpdateTest {
    static func run() -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") {
            if cond { print("  ok    \(name)") }
            else { print("  FAIL  \(name) \(detail())"); failures.append(name) }
        }

        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("diplomat-update-\(getpid())")
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let origin = scratch.appendingPathComponent("origin.git")
        let seed = scratch.appendingPathComponent("seed")
        let checkout = scratch.appendingPathComponent("checkout")
        func git(_ args: [String], in dir: URL) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir.path, "-c", "user.name=update", "-c", "user.email=update@localhost"] + args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            try? p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func push(_ readme: String) {
            try? readme.write(to: seed.appendingPathComponent("README"), atomically: true, encoding: .utf8)
            _ = git(["add", "-A"], in: seed)
            _ = git(["commit", "-qm", readme], in: seed)
            _ = git(["push", "-q", "origin", "HEAD:main"], in: seed)
        }
        _ = git(["init", "-q", "--bare", "-b", "main", origin.path], in: scratch)
        _ = git(["init", "-q", "-b", "main", seed.path], in: scratch)
        _ = git(["remote", "add", "origin", origin.path], in: seed)
        push("v1")
        _ = git(["clone", "-q", origin.path, checkout.path], in: scratch)
        setenv("DIPLOMAT_SELF_REPO", checkout.path, 1)
        let v1 = git(["rev-parse", "HEAD"], in: checkout)
        let short1 = git(["rev-parse", "--short", "HEAD"], in: checkout)

        print("the build, against upstream")
        var r = SelfUpdate.check(built: v1)
        check("a build of the checkout's HEAD is up to date",
              r.error == nil && r.behind == 0 && r.ahead == 0 && r.commit == short1, "\(r)")
        push("v2")
        r = SelfUpdate.check(built: v1)
        check("upstream moving on puts it behind", r.behind == 1 && r.commit == short1, "\(r)")
        let merged = (try? SelfUpdate.pull()) ?? ""
        let v2 = git(["rev-parse", "HEAD"], in: checkout)
        check("the merge lands", v2 == git(["rev-parse", "HEAD"], in: seed) && v2.hasPrefix(merged)
              && !merged.isEmpty, merged)
        r = SelfUpdate.check(built: v1)
        check("a build older than the merged checkout is still behind",
              r.error == nil && r.behind == 1 && r.ahead == 0 && r.commit == short1, "\(r)")
        r = SelfUpdate.check(built: nil)
        check("unbundled, the build is the checkout's HEAD",
              r.behind == 0 && r.commit.map { v2.hasPrefix($0) } == true, "\(r)")

        /// A 06:00 run over the real checkout with the app built at `built`.
        final class Job {
            var rebuilds = 0
            var lines: [String] = []
            func host(built: String) -> SelfUpdate.Host {
                var h = SelfUpdate.Host()
                h.disk = { nil }
                h.check = { SelfUpdate.check(built: built) }
                h.rebuild = {
                    self.rebuilds += 1
                    throw SelfUpdate.UpdateError(message: "build-app.sh: exit 1")
                }
                h.appRunning = { true }
                h.launch = {}
                h.log = { self.lines.append($0) }
                return h
            }
        }
        print("06:00: a rebuild that failed is tried again")
        let retry = Job()
        let code = SelfUpdate.runScheduled(retry.host(built: v1))
        check("a build older than the checkout is rebuilt", retry.rebuilds == 1 && code == 1,
              "\(retry.lines)")
        check("…and the log names the build it started from",
              retry.lines.first == "1 behind at \(short1) — merging origin/main", "\(retry.lines)")
        let current = Job()
        _ = SelfUpdate.runScheduled(current.host(built: v2))
        check("a build of upstream is left alone", current.rebuilds == 0
              && current.lines.first?.hasPrefix("up to date at ") == true, "\(current.lines)")

        print("the build, under a login profile that holds its output")
        let home = scratch.appendingPathComponent("home")
        let install = checkout.appendingPathComponent("packages/diplomat-platform/macos/install")
        try? fm.createDirectory(at: home, withIntermediateDirectories: true)
        try? fm.createDirectory(at: install, withIntermediateDirectories: true)
        let profile = home.appendingPathComponent(".bash_profile")
        let jobs = scratch.appendingPathComponent("jobs")
        let built = scratch.appendingPathComponent("built")
        let buildScript = install.appendingPathComponent("build-app.sh")
        func stub(_ body: String) {
            try? "#!/bin/sh\n\(body)\n".write(to: buildScript, atomically: true, encoding: .utf8)
            chmod(buildScript.path, 0o755)
        }
        let builds = "touch '\(built.path)'"
        stub(builds)
        let realHome = ProcessInfo.processInfo.environment["HOME"]
        setenv("HOME", home.path, 1)
        defer { if let realHome { setenv("HOME", realHome, 1) } else { unsetenv("HOME") } }
        /// The profile's shell and the job it started.
        func recorded() -> [Int32] {
            ((try? String(contentsOf: jobs, encoding: .utf8)) ?? "")
                .split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        }
        func rebuild(timeout: TimeInterval) -> (error: String?, seconds: TimeInterval) {
            try? fm.removeItem(at: built)
            let started = Date()
            do {
                try SelfUpdate.rebuild(timeout: timeout)
                return (nil, Date().timeIntervalSince(started))
            } catch {
                return (error.localizedDescription, Date().timeIntervalSince(started))
            }
        }

        try? "sleep 30 &\necho $$ $! > '\(jobs.path)'\n".write(to: profile, atomically: true, encoding: .utf8)
        let held = rebuild(timeout: 20)
        if let job = recorded().last { kill(job, SIGKILL) }
        check("a build is done once it exits, though a job its profile started holds the output",
              held.error == nil && held.seconds < 10 && fm.fileExists(atPath: built.path), "\(held)")
        stub("echo 'Building release…'\necho \"x.swift:1:8: error: no such module 'X'\"\n"
             + "echo 'warning: unused'\nexit 1")
        let failed = rebuild(timeout: 20)
        if let job = recorded().last { kill(job, SIGKILL) }
        check("…and a failed one names its compiler error",
              failed.error == "build-app.sh: x.swift:1:8: error: no such module 'X'", "\(failed)")
        stub("echo 'Building release…'\necho 'assemble-app.sh: swap failed' >&2\nexit 1")
        let unswapped = rebuild(timeout: 20)
        if let job = recorded().last { kill(job, SIGKILL) }
        check("…or, without one, the last line it printed",
              unswapped.error == "build-app.sh: assemble-app.sh: swap failed", "\(unswapped)")
        stub(builds)

        let staged = scratch.appendingPathComponent("staged")
        let cleared = scratch.appendingPathComponent("cleared")
        let assemble = scratch.appendingPathComponent("assemble")
        try? "#!/bin/bash\ntrap \"mv '\(staged.path)' '\(cleared.path)'\" EXIT\ntouch '\(staged.path)'\nsleep 30\n"
            .write(to: assemble, atomically: true, encoding: .utf8)
        chmod(assemble.path, 0o755)
        try? "".write(to: profile, atomically: true, encoding: .utf8)
        stub("'\(assemble.path)'")
        let stopped = rebuild(timeout: 2)
        check("a build given up on at the timeout runs its scripts' exit traps",
              stopped.error == "build-app.sh timed out after 2s" && fm.fileExists(atPath: cleared.path)
                  && !fm.fileExists(atPath: staged.path), "\(stopped)")
        stub(builds)

        try? "trap '' TERM\nsleep 30 &\necho $$ $! > '\(jobs.path)'\nwait\n"
            .write(to: profile, atomically: true, encoding: .utf8)
        let hung = rebuild(timeout: 2)
        let pids = recorded()
        let deadline = Date().addingTimeInterval(5)
        while pids.contains(where: { kill($0, 0) == 0 }), Date() < deadline { usleep(50_000) }
        let left = pids.filter { kill($0, 0) == 0 }
        left.forEach { kill($0, SIGKILL) }
        check("a profile that hangs and ignores a terminate is given up on at the timeout",
              hung.error == "build-app.sh timed out after 2s" && hung.seconds < 15
                  && !fm.fileExists(atPath: built.path), "\(hung)")
        check("…and killed with the job it started", pids.count == 2 && left.isEmpty,
              "\(pids), left \(left)")

        print(failures.isEmpty ? "\nUPDATE TEST OK" : "\nUPDATE TEST FAILED: \(failures.count)")
        return failures.isEmpty
    }
}
