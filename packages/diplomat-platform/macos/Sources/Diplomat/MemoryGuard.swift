import Darwin
import Foundation
import DiplomatCore

/// Stops the automatic agent whose processes hold the most memory while this machine is
/// under its stop floor (`MemoryFloor`): the dispatch floor keeps more agents from
/// starting, but not the ones already building from taking the Mac to its out-of-memory
/// dialog. Ticks on a queue of its own and closes a stopped run's window on another, so
/// neither a main thread stalled by that same thrash nor a terminal slow to answer can
/// hold it up.
///
/// Only automatic runs from the run book are weighed, a released one included: its agent
/// outlived the run and is still Diplomat's. A panel run is the operator's session. A
/// run's processes are its agent's tree and session (`MemoryFloor.heaviest`), and for an
/// OpenCode 2.x run its tool calls, which run under the shared OpenCode server: a process
/// not OpenCode's own, under one of OpenCode's, whose environment names the run's session,
/// with what it started short of OpenCode's processes, unless an OpenCode process names
/// that session too (`MemoryFloor.toolCalls`). macOS withholds the environment of its own
/// programs (/bin/zsh, xcodebuild), so one that runs a call, as OpenCode's shell does, is
/// not counted, though what it starts is. A stopped run is retired like any run whose
/// agent exited; this only kills it, interrupts its 2.x session and closes its window.
final class MemoryGuard: @unchecked Sendable {
    static let shared = MemoryGuard()

    var interval = 2.0
    /// How long after a stop before another is weighed, so what one freed shows first.
    var cooldown = 60.0
    var deliver: (pid_t, Int32) -> Void = { _ = kill($0, $1) }
    /// Closes a stopped run's window. Called on `tidyQueue`: under the thrash that set off
    /// the stop, an Apple event to a terminal can wait out its two-minute timeout.
    var tidy: (AgentState.RunRecord) -> Void = { _ = Store.closeWindow(of: $0) }
    /// Stops a stopped 2.x run's turn, on `tidyQueue` before `tidy`: OpenCode's shell for
    /// a call is never killed, its environment withheld, and would run the call's next
    /// command.
    var interrupt: (String) -> Void = { OpenCodeProbe.interrupt(sessionID: $0) }

    private let queue = DispatchQueue(label: "com.ignacy.diplomat.memoryguard", qos: .userInitiated)
    private let tidyQueue = DispatchQueue(label: "com.ignacy.diplomat.memoryguard.tidy", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastStop = -Double.infinity

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in _ = self?.tick(now: AppLog.uptime) }
        timer = t
        t.resume()
    }

    /// One look at memory, stopping at most one run: the one it stopped, if any.
    @discardableResult
    func tick(now: Double) -> AgentState.RunRecord? {
        guard now - lastStop >= cooldown, let reading = MemoryFloor.read(), reading.critical
        else { return nil }
        let runs = AgentRegistry.adoptPids(AgentRegistry.load()).filter {
            $0.source == AgentDispatchGate.Source.auto.rawValue
        }
        guard !runs.isEmpty else { return nil }
        let procs = TerminalFocus.processes()
        // Only while the pid is still on the run's tty, so a recycled pid is never killed.
        let candidates = runs.compactMap { r -> (id: String, pid: Int32)? in
            guard let pid = r.pid, !r.tty.isEmpty,
                  procs[pid]?.tty == AgentProbes.shortTTY(r.tty) else { return nil }
            return (r.runID, Int32(pid))
        }
        var table: [Int32: (ppid: Int32, sid: Int32, bytes: UInt64)] = [:]
        for (pid, p) in procs {
            let pid = Int32(pid)
            table[pid] = (Int32(p.ppid), getsid(pid), Self.footprint(pid) ?? 0)
        }
        var sessions: [String: String] = [:]
        for r in runs where candidates.contains(where: { $0.id == r.runID }) {
            if let session = OpenCodeProbe.serviceSession(of: r) { sessions[session] = r.runID }
        }
        var tagged: [String: [Int32]] = [:]
        if !sessions.isEmpty {
            var named: [Int32: String] = [:], opencode: Set<Int32> = []
            for pid in table.keys {
                guard let launch = SingleInstance.launch(of: pid) else { continue }
                named[pid] = launch.environment["OPENCODE_SESSION_ID"]
                if Self.isOpenCode(path: launch.path) { opencode.insert(pid) }
            }
            tagged = MemoryFloor.toolCalls(table: table, sessions: sessions, named: named,
                                           opencode: opencode)
        }
        guard let pick = MemoryFloor.heaviest(runs: candidates, table: table, ownSid: getsid(0),
                                              minBytes: MemoryFloor.minStopBytes, tagged: tagged),
              let record = runs.first(where: { $0.runID == pick.id }) else { return nil }
        // Frozen first, so none can start a process to replace one killed before it. Not
        // this app, should an agent's terminal have started it.
        let pids = pick.pids.filter { $0 != getpid() }
        for pid in pids { deliver(pid, SIGSTOP) }
        for pid in pids { deliver(pid, SIGKILL) }
        lastStop = now
        let who = record.label.isEmpty ? record.runID : record.label
        AuditLog.log("auto", "low-memory-stop",
                     "Stopped \(who): its processes held "
                         + String(format: "%.1f", Double(pick.bytes) / 1e9) + " GB while "
                         + MemoryFloor.describe(reading))
        let close = self.tidy, interrupt = self.interrupt
        let session = OpenCodeProbe.serviceSession(of: record)
        tidyQueue.async {
            if let session { interrupt(session) }
            close(record)
        }
        return record
    }

    /// One of OpenCode's own processes, its service or pty daemon included: "opencode" in
    /// its executable's file name, any case. Not its path: OpenCode's ripgrep is
    /// `~/.cache/opencode/bin/rg`.
    static func isOpenCode(path: String) -> Bool {
        (path as NSString).lastPathComponent.lowercased().contains("opencode")
    }

    /// Physical footprint, which counts compressed memory too: under the pressure this
    /// acts on, much of a build's memory is compressed and its resident size reads small.
    static func footprint(_ pid: Int32) -> UInt64? {
        var info = rusage_info_v2()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return rc == 0 ? info.ri_phys_footprint : nil
    }
}
