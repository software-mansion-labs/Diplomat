import Darwin
import Foundation
import DiplomatCore

/// Headless self-test of the memory floors through their real entry points:
/// `dispatchAgent` against the dispatch floor, and `MemoryGuard` against the stop floor
/// with real processes holding real memory. A floor is set to 101%, which every machine
/// is under, or to 0, which turns it off; feed, book and config are scratch as in
/// `LowDiskTest`. The fake agents are shells on a pty of their own (`script`) whose
/// `python3` children, with an OpenCode 2.x run's build under a stand-in server and the
/// daemon its call leaves to launchd, hold up to 2.4 GiB between them, and map a 1.25 GiB
/// sparse file.
///
///   DIPLOMAT_LOWMEMORY_TEST=1 swift run Diplomat
enum LowMemoryTest {
    final class Checks {
        var pass = true
        func callAsFunction(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            print("\(ok ? "PASS" : "FAIL") — \(name)\(ok ? "" : " \(detail())")")
            if !ok { pass = false }
        }
    }

    @MainActor
    static func run() async -> Bool {
        let check = Checks()
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("diplomat-lowmemory-\(getpid())")
        try? fm.createDirectory(at: scratch.appendingPathComponent("repo"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        setenv("DIPLOMAT_AUDIT_DIR", scratch.appendingPathComponent("feed").path, 1)
        setenv("DIPLOMAT_AGENTS_DIR", scratch.appendingPathComponent("agents").path, 1)
        setenv("DIPLOMAT_CONFIG", scratch.appendingPathComponent("config.json").path, 1)
        setenv("DIPLOMAT_CLAUDE_DIR", scratch.appendingPathComponent("claude").path, 1)
        setenv("DIPLOMAT_REPO", scratch.appendingPathComponent("repo").path, 1)
        setenv("DIPLOMAT_QUOTA_PROBE", "0", 1)
        setenv(DiskFloor.envOverride, "0", 1)
        setenv(MemoryFloor.stopEnvOverride, "0", 1)
        AgentProbes.pinDump(.present(""))
        defer { AgentProbes.pinDump(nil) }

        await dispatch(check)
        setenv(MemoryFloor.envOverride, "0", 1)
        stop(check, scratch: scratch)

        print(check.pass ? "\nLOWMEMORY TEST OK" : "\nLOWMEMORY TEST FAILED")
        return check.pass
    }

    /// Whether `s` is `MemoryFloor.describe` of a reading against `floor`: the
    /// percentage available, or macOS's pressure, is whatever this machine reads.
    static func isReason(_ s: Substring, floor: Int) -> Bool {
        let n = s.prefix { $0.isNumber }
        if !n.isEmpty, String(s.dropFirst(n.count)) == "% of memory available, under the \(floor)% floor" {
            return true
        }
        for level in ["warning", "critical"] {
            let head = "macOS reports \(level) memory pressure ("
            guard s.hasPrefix(head) else { continue }
            let rest = s.dropFirst(head.count)
            let m = rest.prefix { $0.isNumber }
            return !m.isEmpty && String(rest.dropFirst(m.count)) == "% of memory available)"
        }
        return false
    }

    // MARK: the dispatcher

    @MainActor
    private static func dispatch(_ check: Checks) async {
        func setFloor(_ pct: String) { setenv(MemoryFloor.envOverride, pct, 1) }
        func lines() -> [AuditEntry] { AuditLog.read().filter { $0.action == "low-memory" } }
        let store = Store()
        store.prAutofixEnabled = true
        store.reviewRequestsEnabled = true
        store.reviewAllowlistRaw = ""
        store.autoTaskLimit = 1
        store.queueAutoRun = true
        func holdTheBay() {
            AgentRegistry.forget(Set(AgentRegistry.load().map(\.runID)))
            let now = Date().timeIntervalSince1970
            AgentRegistry.createRun(
                AgentState.RunRecord(
                    runID: AgentRegistry.newRunID(now: now), dispatchedAt: now, prNumber: 1,
                    prURL: "https://github.com/software-mansion/argent/pull/1", kind: "review",
                    label: "Auto · Review · #1", source: AgentDispatchGate.Source.auto.rawValue),
                prompt: "")
        }
        func job(_ number: Int) -> Store.AgentJob {
            Store.AgentJob(kind: "review", auditAction: "review-req",
                           label: "Review-req · #\(number)", prompt: "",
                           prURL: "https://github.com/software-mansion/argent/pull/\(number)",
                           prNumber: number, authorLogin: nil,
                           counter: .reviewRequests,
                           attemptStamp: Store.AttemptStamp.unresolvedReview)
        }
        func offer(_ n: Int) async -> Store.DispatchOutcome {
            holdTheBay()
            return await store.dispatchAgent(job(n), source: .auto)
        }
        func queued() -> [String] { store.queuedTasks.map(\.id) }
        func keys(_ ns: [Int]) -> [String] { ns.map { QueueTest.key("review-req", $0) } }

        setFloor("0")
        check("with the floor off, the cap is what holds a job", await offer(2) == .atCapacity)
        check("…and no low-memory line is written", lines().isEmpty)
        store.commitQueue()

        setFloor("101")
        var outcomes: [Store.DispatchOutcome] = []
        for n in [3, 4, 5] { outcomes.append(await offer(n)) }
        check("an auto job is held for memory, ahead of the full bay",
              outcomes == [.lowMemory, .lowMemory, .lowMemory], "\(outcomes)")
        check("nothing was booked beside the agent already up",
              AgentRegistry.load().map(\.prNumber) == [1], "\(AgentRegistry.load().map(\.prNumber))")
        check("nothing was logged as started", !AuditLog.read().contains { $0.action == "review-req" })
        let held = lines()
        check("one low-memory line for the whole episode", held.count == 1, "\(held)")
        let prefix = "Deferring auto work — "
        check("…saying what memory reads against the 101% floor",
              held.first.map { $0.detail.hasPrefix(prefix)
                  && isReason($0.detail.dropFirst(prefix.count), floor: 101) } == true,
              held.first?.detail ?? "none")
        store.commitQueue()
        check("held, not dropped: the jobs are queued", queued() == keys([3, 4, 5]), "\(queued())")
        // With the bay free only memory stands between the drain and a spawn: guarded, so
        // a machine whose memory cannot be read fails here instead of opening a terminal.
        AgentRegistry.forget(Set(AgentRegistry.load().map(\.runID)))
        let drainHeld = MemoryFloor.read()?.low == true
        check("the drain meets low memory with a bay free", drainHeld && AgentRegistry.load().isEmpty)
        if drainHeld { await store.drainQueuedTasks(snaps: [], closed: []) }
        check("the drain stops at the first task memory holds, which waits in its place",
              queued() == keys([3, 4, 5]), "\(queued())")
        store.commitQueue()
        check("…the only one it asked, so the only one its refusal staged",
              queued() == keys([3]), "\(queued())")

        setFloor("0")
        check("with memory back, the job goes through to the cap", await offer(6) == .atCapacity)
        setFloor("101")
        check("a second episode is held again", await offer(7) == .lowMemory)
        check("…and gets a line of its own", lines().count == 2, "\(lines())")
        setenv(DiskFloor.envOverride, "99999999999999999999", 1)
        check("a low disk is named ahead of low memory", await offer(8) == .lowDisk)
        check("…and writes no memory line", lines().count == 2, "\(lines())")
        setenv(DiskFloor.envOverride, "0", 1)
        setFloor("0")
        setenv(MemoryFloor.stopEnvOverride, "101", 1)
        check("under the stop floor alone, a job is held for memory too", await offer(9) == .lowMemory)
        setenv(MemoryFloor.stopEnvOverride, "0", 1)
        await settings(check, store: store, offer: offer)
        AgentRegistry.forget(Set(AgentRegistry.load().map(\.runID)))
    }

    // MARK: the operator's floors

    /// The floors as Settings writes them, read by the core with no override set.
    @MainActor
    private static func settings(_ check: Checks, store: Store,
                                 offer: (Int) async -> Store.DispatchOutcome) async {
        let overrides = [MemoryFloor.envOverride, MemoryFloor.stopEnvOverride]
        let saved = overrides.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        overrides.forEach { unsetenv($0) }
        store.writesConfig = true
        defer {
            store.writesConfig = false
            try? FileManager.default.removeItem(at: AppConfig.url)
            for (key, value) in saved {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        func floors() -> String { String(describing: MemoryFloor.read()) }
        check("with nothing set, the shared defaults",
              store.minFreeMemoryPct == 20 && store.memoryStopPct == 5
                  && MemoryFloor.read()?.floorPct == 20 && MemoryFloor.read()?.stopPct == 5,
              "\(store.minFreeMemoryPct) \(store.memoryStopPct) \(floors())")
        store.minFreeMemoryPct = 95
        store.memoryStopPct = 70
        let file = AppConfig.read()
        func number(_ key: String) -> Double? { (file[key] as? NSNumber)?.doubleValue }
        check("Settings writes each floor clamped to its range",
              store.minFreeMemoryPct == 90 && store.memoryStopPct == 50
                  && number(MemoryFloor.settingKey) == 90 && number(MemoryFloor.stopSettingKey) == 50,
              "\(store.minFreeMemoryPct) \(store.memoryStopPct) \(file)")
        store.minFreeMemoryPct = 30
        store.memoryStopPct = 45
        check("the core reads them, a stop above the dispatch floor in effect at it",
              MemoryFloor.read()?.floorPct == 30 && MemoryFloor.read()?.stopPct == 30, floors())

        func held() -> [AuditEntry] { AuditLog.read().filter { $0.action == "low-memory" } }
        store.minFreeMemoryPct = 0
        store.memoryStopPct = 0
        check("floors set to 0 hold nothing", await offer(20) == .atCapacity)
        store.minFreeMemoryPct = 90
        guard MemoryFloor.read()?.low == true else {
            print("SKIP — this machine reads above a 90% floor, the highest Settings offers")
            return
        }
        let before = held().count
        check("the operator's floor holds an auto job", await offer(21) == .lowMemory)
        let prefix = "Deferring auto work — "
        check("…naming that floor",
              held().count == before + 1 && held().first.map { $0.detail.hasPrefix(prefix)
                  && isReason($0.detail.dropFirst(prefix.count), floor: 90) } == true,
              held().first?.detail ?? "none")
    }

    // MARK: the stop

    /// One fake agent: `/bin/sh` leading a session on a pty of its own, writing its tty and
    /// then its pid where a spawn's shell writes the pid, with one child. With `orphan`, a
    /// subshell first leaves a `sleep` behind, reparented to launchd and in that session,
    /// ignoring the hangup the shell's death sends its group as `nohup` would.
    final class FakeRun {
        let record: AgentState.RunRecord
        let script = Process()
        /// Held open: `script` ends its session when its input does.
        let input = Pipe()
        let orphanPath: String?
        var pid: Int32 = 0
        var child: Int32 = 0
        var orphan: Int32 = 0

        init?(_ n: Int, source: AgentDispatchGate.Source, child: String, orphan: Bool = false) {
            let now = Date().timeIntervalSince1970
            guard let record = AgentRegistry.createRun(AgentState.RunRecord(
                runID: AgentRegistry.newRunID(now: now), dispatchedAt: now, prNumber: n,
                prURL: "https://github.com/software-mansion/argent/pull/\(n)", kind: "review",
                label: "Auto · Review · #\(n)", source: source.rawValue), prompt: "") else { return nil }
            self.record = record
            let dir = AgentRegistry.runDir(record.runID)
            orphanPath = orphan ? dir.appendingPathComponent("orphan").path : nil
            script.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            script.arguments = ["-q", "/dev/null", "/bin/sh", "-c",
                                "tty > '\(dir.appendingPathComponent("tty.txt").path)'; "
                                    + (orphanPath.map { "( trap '' HUP; sleep 600 & echo $! > '\($0)' ); " } ?? "")
                                    + "echo $$ > '\(AgentRegistry.pidPath(record.runID).path)'; "
                                    + "\(child) & wait"]
            script.standardInput = input
            script.standardOutput = FileHandle.nullDevice
            script.standardError = FileHandle.nullDevice
            guard (try? script.run()) != nil else { return nil }
        }

        var pids: [Int32] { [orphan, child, pid].filter { $0 > 0 } }

        /// Fill in the shell's pid, its child and its orphan, and put the shell's tty on the
        /// record.
        func adopt() -> Bool {
            if pid == 0,
               let raw = try? String(contentsOf: AgentRegistry.pidPath(record.runID), encoding: .utf8),
               let n = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               let tty = try? String(contentsOf: AgentRegistry.runDir(record.runID)
                                         .appendingPathComponent("tty.txt"), encoding: .utf8) {
                pid = n
                let id = record.runID
                AgentRegistry.update { book in
                    book.map { r in
                        guard r.runID == id else { return r }
                        var seeded = r
                        seeded.tty = tty.trimmingCharacters(in: .whitespacesAndNewlines)
                        return seeded
                    }
                }
            }
            if pid > 0, child == 0 {
                child = TerminalFocus.processes().first { $0.value.ppid == Int(pid) }.map { Int32($0.key) } ?? 0
            }
            if pid > 0, let orphanPath, orphan == 0,
               let raw = try? String(contentsOfFile: orphanPath, encoding: .utf8) {
                orphan = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            }
            return child > 0 && (orphanPath == nil || orphan > 0)
        }

        func end() {
            for p in pids { kill(p, SIGKILL) }
            if script.isRunning { kill(script.processIdentifier, SIGKILL) }
            script.waitUntilExit()
            try? input.fileHandleForWriting.close()
        }
    }

    static func usage(_ pid: Int32) -> (rss: UInt64, footprint: UInt64) {
        var info = rusage_info_v2()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return rc == 0 ? (info.ri_resident_size, info.ri_phys_footprint) : (0, 0)
    }

    static func alive(_ pid: Int32) -> Bool { pid > 0 && kill(pid, 0) == 0 }

    /// The runs whose window the guard closed, and the sessions it interrupted, from its
    /// tidy queue. Each close waits for `release`, five seconds at most.
    final class Tidied: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []
        private var sessions: [String] = []
        let release = DispatchSemaphore(value: 0)

        func interrupt(_ session: String) {
            lock.lock()
            sessions.append(session)
            lock.unlock()
        }

        var interrupted: [String] { lock.lock(); defer { lock.unlock() }; return sessions }

        func close(_ record: AgentState.RunRecord) {
            _ = release.wait(timeout: .now() + 5)
            lock.lock()
            ids.append(record.runID)
            lock.unlock()
        }

        var all: [String] { lock.lock(); defer { lock.unlock() }; return ids }

        func reached(_ want: [String], interrupted: [String] = []) -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while (all, self.interrupted) != (want, interrupted), Date() < deadline { usleep(50_000) }
            return (all, self.interrupted) == (want, interrupted)
        }
    }

    private static func stop(_ check: Checks, scratch: URL) {
        let mib: UInt64 = 1 << 20
        let mapped = scratch.appendingPathComponent("mapped")
        FileManager.default.createFile(atPath: mapped.path, contents: nil)
        try? FileHandle(forWritingTo: mapped).truncate(atOffset: 1250 * mib)
        func hold(_ mb: Int) -> String {
            "python3 -c \"b = b'x' * (\(mb) << 20); import time; time.sleep(600)\""
        }
        func ready(_ run: FakeRun, footprint: UInt64 = 0, rss: UInt64 = 0) -> Bool {
            let deadline = Date().addingTimeInterval(30)
            func up() -> Bool {
                run.adopt() && usage(run.child).footprint >= footprint && usage(run.child).rss >= rss
            }
            while !up(), Date() < deadline { usleep(100_000) }
            return up()
        }
        // A: the heaviest automatic run, with an orphan in its session. P: the operator's,
        // over the stop's minimum. L: an automatic run whose resident size is a mapped
        // file's, over A's, while its footprint is a few MiB. B, started once A is stopped
        // and then released: one more automatic run over the minimum, which only the
        // cooldown spares.
        var runs = [FakeRun(2, source: .auto, child: hold(1100), orphan: true),
                    FakeRun(4, source: .panel, child: hold(1050)),
                    FakeRun(5, source: .auto, child: "python3 -c \"import mmap, time; "
                        + "f = open('\(mapped.path)', 'rb'); "
                        + "m = mmap.mmap(f.fileno(), 0, prot=mmap.PROT_READ); "
                        + "sum(m[i] for i in range(0, len(m), 16384)); time.sleep(600)\"")]
        defer { for run in runs { run?.end() } }
        guard let a = runs[0], let p = runs[1], let l = runs[2] else {
            check("the fake runs start", false)
            return
        }
        check("the fake runs hold their memory",
              ready(a, footprint: 1090 * mib) && ready(p, footprint: 1040 * mib)
                  && ready(l, rss: 1240 * mib),
              "\([a, p, l].map { ($0.pids, usage($0.child)) })")
        check("…the mapped one resident past the heaviest's footprint, with a footprint of a few MiB",
              usage(l.child).rss > usage(a.child).footprint + 100 * mib
                  && usage(l.child).footprint < 64 * mib, "\(usage(l.child))")
        check("…and the heaviest's orphan out of its tree, in its session",
              TerminalFocus.processes()[Int(a.orphan)]?.ppid == 1 && getsid(a.pid) == a.pid
                  && getsid(a.orphan) == a.pid, "orphan \(a.orphan), shell \(a.pid)")
        // An automatic run whose agent is gone, its pid now P's shell, on another tty.
        let now = Date().timeIntervalSince1970
        AgentRegistry.createRun(AgentState.RunRecord(
            runID: AgentRegistry.newRunID(now: now), dispatchedAt: now, prNumber: 6, kind: "review",
            label: "Auto · Review · #6", pid: Int(p.pid),
            tty: AgentRegistry.load().first { $0.runID == l.record.runID }?.tty ?? ""), prompt: "")

        let tidied = Tidied()
        var signals: [(pid: pid_t, signal: Int32)] = []
        let guardian = MemoryGuard()
        guardian.tidy = tidied.close
        guardian.interrupt = tidied.interrupt
        guardian.deliver = { signals.append(($0, $1)); _ = kill($0, $1) }
        func stops() -> [AuditEntry] { AuditLog.read().filter { $0.action == "low-memory-stop" } }
        func gone(_ run: FakeRun) -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while run.pids.contains(where: alive), Date() < deadline { usleep(50_000) }
            return !run.pids.contains(where: alive)
        }
        func standing(_ runs: [FakeRun]) -> Bool { runs.allSatisfy { $0.pids.allSatisfy(alive) } }
        func ended(_ pid: Int32) -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while alive(pid), Date() < deadline { usleep(50_000) }
            return !alive(pid)
        }

        setenv(MemoryFloor.stopEnvOverride, "0", 1)
        check("above the stop floor nothing is stopped",
              guardian.tick(now: 1000) == nil && stops().isEmpty && standing([a, p, l]))

        setenv(MemoryFloor.stopEnvOverride, "101", 1)
        let started = Date()
        let first = guardian.tick(now: 1000)
        let took = Date().timeIntervalSince(started)
        check("under it the heaviest automatic run is stopped", first?.runID == a.record.runID,
              first?.label ?? "none")
        check("…every process of it, its orphan included", gone(a), "\(a.pids.filter(alive))")
        let frozen = signals.filter { $0.signal == SIGSTOP }.map(\.pid)
        let killed = signals.filter { $0.signal == SIGKILL }.map(\.pid)
        check("…each frozen before any is killed",
              frozen.count == 3 && Set(frozen) == Set(a.pids) && killed.count == 3
                  && Set(killed) == Set(a.pids) && signals.count == 6
                  && signals.prefix(3).allSatisfy { $0.signal == SIGSTOP }, "\(signals)")
        check("…while the mapped and the operator's runs stand", standing([p, l]))
        let lines = stops()
        let head = "Stopped \(a.record.label): its processes held "
        let line = lines.first?.detail ?? ""
        let rest = line.dropFirst(head.count)
        let gb = Double(rest.prefix { $0 != " " }) ?? 0
        let tail = rest.drop { $0 != " " }
        check("one stop line, naming the run, its size and why",
              lines.count == 1 && line.hasPrefix(head) && (1.1...1.3).contains(gb)
                  && tail.hasPrefix(" GB while ")
                  && isReason(tail.dropFirst(" GB while ".count), floor: 101), line)
        check("…without the tick waiting on its window", took < 3, "the tick took \(took) s")
        tidied.release.signal()
        check("…which is closed after", tidied.reached([a.record.runID]), "\(tidied.all)")

        runs.append(FakeRun(3, source: .auto, child: hold(1060)))
        guard let b = runs[3], ready(b, footprint: 1050 * mib) else {
            check("one more fake run holds its memory", false)
            return
        }
        // Released as a run whose PR merged mid-build is: its agent kept on working.
        let (bID, bPid) = (b.record.runID, b.pid)
        AgentRegistry.update { book in
            book.map { r in
                guard r.runID == bID else { return r }
                var released = r
                released.untracked = true
                released.released = true
                released.pid = Int(bPid)
                released.label = ""
                return released
            }
        }
        check("no second stop inside the cooldown",
              guardian.tick(now: 1059) == nil && stops().count == 1 && standing([b, p, l]))
        let second = guardian.tick(now: 1060)
        tidied.release.signal()
        check("past it the next heaviest automatic run is stopped, released as it is",
              second?.runID == bID && gone(b) && standing([p, l]) && stops().count == 2
                  && stops().first?.detail.hasPrefix("Stopped \(bID): ") == true,
              second?.runID ?? "none")
        check("a run whose footprint is under the minimum is never stopped, nor the operator's, "
                  + "nor a pid another tty holds now",
              guardian.tick(now: 1200) == nil && standing([p, l]) && stops().count == 2
                  && tidied.reached([a.record.runID, bID]), "\(tidied.all)")

        let opencodeAt = ["/Users/x/.cache/opencode/bin/opencode-pty/0.6.1-x/opencode-pty",
                          "/Users/x/Library/Application Support/rune-opencode/cli/0.0.0-x/opencode-cli",
                          "/x/OpenCode"]
        let otherAt = ["/Users/x/.cache/opencode/bin/rg", "/bin/zsh"]
        check("OpenCode's processes are told by their executable's file name, any case",
              opencodeAt.allSatisfy(MemoryGuard.isOpenCode) && !otherAt.contains(where: MemoryGuard.isOpenCode))

        // An OpenCode 2.x run: its TUI holds nothing, and its tool calls run under the
        // shared server, a process outside its tree, with the run's session in their
        // environment. The server is an `opencode` link to /bin/bash, run by the link's path:
        // a copy is killed for its signature, and /bin/sh runs bash by bash's path. Its build
        // rewrites its title as node and npm do, NUL-filling the rest of its argv; the daemon
        // its call leaves, reparented to launchd, holds memory too. The server's last sleep
        // is exec'd, as bash 3.2 would fork it and killing the server leave it running.
        let session = "ses_diplomat_lowmemory_\(getpid())"
        let opencode = scratch.appendingPathComponent("opencode")
        let daemonPath = scratch.appendingPathComponent("daemon").path
        try? FileManager.default.createSymbolicLink(atPath: opencode.path, withDestinationPath: "/bin/bash")
        let titled = "import ctypes as c; l = c.CDLL(None); "
            + "l._NSGetArgv.restype = c.POINTER(c.POINTER(c.c_void_p)); "
            + "l._NSGetArgc.restype = c.POINTER(c.c_int); "
            + "a = l._NSGetArgv().contents; n = l._NSGetArgc().contents.value; "
            + "c.memset(a[0], 0, a[n - 1] + len(c.string_at(a[n - 1])) - a[0]); "
            + "c.memmove(a[0], b'build', 5); "
        runs.append(FakeRun(7, source: .auto, child: "sleep 600"))
        let server = Process()
        server.executableURL = opencode
        server.arguments = ["-c", "OPENCODE_SESSION_ID=\(session) python3 -c \"\(titled)"
            + "b = b'x' * (1100 << 20); import time; time.sleep(600)\" & "
            + "( OPENCODE_SESSION_ID=\(session) python3 -c \"import os, time; os.setsid(); "
            + "open('\(daemonPath)', 'w').write(str(os.getpid())); b = b'x' * (256 << 20); "
            + "time.sleep(600)\" & ); wait; exec sleep 600"]
        var build: Int32 = 0, daemon: Int32 = 0
        defer {
            // Looked up here, as a return before the wait below leaves them unknown.
            var left = [(try? String(contentsOfFile: daemonPath, encoding: .utf8)).flatMap(Int32.init) ?? 0]
            if server.isRunning {
                let id = server.processIdentifier
                left += TerminalFocus.processes().filter { $0.value.ppid == Int(id) }.map { Int32($0.key) } + [id]
            }
            for pid in left where pid > 0 { kill(pid, SIGKILL) }
        }
        guard let o = runs[4], (try? server.run()) != nil, ready(o) else {
            check("the OpenCode 2.x run starts", false)
            return
        }
        AgentRegistry.stageRunner(o.record.runID, AgentRunner.opencode.rawValue)
        AgentRegistry.bindSession(o.record.runID, session)
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, build == 0 || usage(build).footprint < 1090 * mib
                || daemon == 0 || usage(daemon).footprint < 250 * mib {
            build = TerminalFocus.processes()
                .first { $0.value.ppid == Int(server.processIdentifier) }.map { Int32($0.key) } ?? 0
            daemon = (try? String(contentsOfFile: daemonPath, encoding: .utf8)).flatMap(Int32.init) ?? 0
            usleep(100_000)
        }
        check("the 2.x run's build holds its memory under the server, its TUI next to none",
              usage(build).footprint >= 1090 * mib && usage(o.child).footprint < 64 * mib,
              "build \(build) \(usage(build)), TUI child \(usage(o.child))")
        let argv = SingleInstance.arguments(of: build) ?? []
        check("…titled, the rest of its argv NUL-filled, and its session read past it",
              argv.count > 1 && argv == ["build"] + Array(repeating: "", count: argv.count - 1)
                  && SingleInstance.environment(of: build)["OPENCODE_SESSION_ID"] == session,
              "argv \(argv), session \(SingleInstance.environment(of: build)["OPENCODE_SESSION_ID"] ?? "none")")
        check("…and the daemon its call left holds memory out of the server's tree, naming the session",
              usage(daemon).footprint >= 250 * mib && TerminalFocus.processes()[Int(daemon)]?.ppid == 1
                  && getsid(daemon) == daemon
                  && SingleInstance.environment(of: daemon)["OPENCODE_SESSION_ID"] == session,
              "daemon \(daemon) \(usage(daemon))")
        signals.removeAll()
        let third = guardian.tick(now: 1300)
        check("…its 2.x session interrupted before its window is closed",
              tidied.reached([a.record.runID, bID], interrupted: [session]),
              "\(tidied.interrupted) \(tidied.all)")
        tidied.release.signal()
        check("an OpenCode 2.x run is stopped by its tool calls' memory, which runs under the server",
              third?.runID == o.record.runID && gone(o) && ended(build) && server.isRunning
                  && standing([p, l]), third?.runID ?? "none")
        check("…its TUI and its build frozen, then killed, and the server and the daemon spared",
              signals.map(\.pid) == [o.child, o.pid, build].sorted() + [o.child, o.pid, build].sorted()
                  && signals.prefix(3).allSatisfy { $0.signal == SIGSTOP } && alive(daemon), "\(signals)")
        let oHead = "Stopped \(o.record.label): its processes held "
        let stopped = stops().first { $0.detail.hasPrefix(oHead) }?.detail ?? ""
        check("…weighed without the daemon",
              (1.1...1.3).contains(Double(stopped.dropFirst(oHead.count).prefix { $0 != " " }) ?? 0),
              stopped)
        check("…with its window closed after",
              tidied.reached([a.record.runID, bID, o.record.runID], interrupted: [session]),
              "\(tidied.all)")
        setenv(MemoryFloor.stopEnvOverride, "0", 1)
    }
}
