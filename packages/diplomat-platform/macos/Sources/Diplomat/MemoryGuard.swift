import Darwin
import Foundation
import DiplomatCore

/// Stops the automatic agent whose processes hold the most memory while this machine is
/// under its stop floor (`MemoryFloor`): the dispatch floor keeps more agents from
/// starting, but not the ones already building from taking the Mac to its out-of-memory
/// dialog. Ticks on a queue of its own, so a main thread stalled by that same thrash
/// cannot hold it up.
///
/// Only automatic runs from the run book are weighed: a panel run is the operator's
/// session and an untracked agent is nobody's to stop. A stopped run is retired like any
/// run whose agent exited; this only kills it and closes its window.
final class MemoryGuard: @unchecked Sendable {
    static let shared = MemoryGuard()

    var interval = 2.0
    /// How long after a stop before another is weighed, so what one freed shows first.
    var cooldown = 60.0
    /// Closes a stopped run's window. Called on the guard's queue.
    var tidy: (AgentState.RunRecord) -> Void = { _ = Store.closeWindow(of: $0) }

    private let queue = DispatchQueue(label: "com.ignacy.diplomat.memoryguard", qos: .userInitiated)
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
            $0.source == AgentDispatchGate.Source.auto.rawValue && !$0.released && !$0.untracked
        }
        guard !runs.isEmpty else { return nil }
        let procs = TerminalFocus.processes()
        // Only while the pid is still on the run's tty, so a recycled pid is never killed.
        let candidates = runs.compactMap { r -> (id: String, pid: Int32)? in
            guard let pid = r.pid, !r.tty.isEmpty,
                  procs[pid]?.tty == AgentProbes.shortTTY(r.tty) else { return nil }
            return (r.runID, Int32(pid))
        }
        var table: [Int32: (ppid: Int32, bytes: UInt64)] = [:]
        for (pid, p) in procs { table[Int32(pid)] = (Int32(p.ppid), Self.footprint(Int32(pid)) ?? 0) }
        guard let pick = MemoryFloor.heaviest(runs: candidates, table: table,
                                              minBytes: MemoryFloor.minStopBytes),
              let record = runs.first(where: { $0.runID == pick.id }) else { return nil }
        // Not this app, should an agent's terminal have started it.
        for pid in pick.pids where pid != getpid() { kill(pid, SIGKILL) }
        lastStop = now
        let who = record.label.isEmpty ? record.runID : record.label
        AuditLog.log("auto", "low-memory-stop",
                     "Stopped \(who): its processes held "
                         + String(format: "%.1f", Double(pick.bytes) / 1e9) + " GB while "
                         + MemoryFloor.describe(reading))
        tidy(record)
        return record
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
