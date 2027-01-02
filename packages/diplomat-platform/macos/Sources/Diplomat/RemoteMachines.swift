import Foundation
import DiplomatCore

/// Bridge to the remote-machines MCP (`packages/remote-machines`): a viewer of its daemon's
/// snapshot and history, a driver of its installer, and the writer of the operator's
/// exclusions and notes, which the daemon reads from config.json.
enum RemoteMachines {
    static let package = NodePackage.remoteMachines

    static var stateURL: URL { package.baseDir.appendingPathComponent("state.json") }
    static var historyURL: URL { package.baseDir.appendingPathComponent("history.json") }

    static func readState() -> MachinesSnapshot? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(MachinesSnapshot.self, from: data)
    }

    static func readHistory() -> MachineHistory? {
        guard let data = try? Data(contentsOf: historyURL) else { return nil }
        return try? JSONDecoder().decode(MachineHistory.self, from: data)
    }

    static func readCleanups() -> MachineCleanups? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(MachineCleanups.self, from: data)
    }

    /// Take one due cleanup, for the caller alone: its agent's prompt, or nil when it is not
    /// due or the daemon does not answer.
    static func takeCleanup(_ manifest: String) -> String? {
        guard case .reply(let r) = package.send(MachineCleanups.takeEndpoint, body: ["id": manifest],
                                                timeoutSecs: 10),
              (200..<300).contains(r.status) else { return nil }
        return r.json?["prompt"]?.string
    }

    enum Scanned: Equatable {
        case done
        case failed(String)
        case unreachable
    }

    static func scan() -> Scanned {
        switch package.send(MachinesScan.endpoint, body: MachinesScan.body,
                            timeoutSecs: MachinesScan.timeoutSecs) {
        case .unreachable: return .unreachable
        case .unanswered: return .failed(MachinesScan.unanswered)
        case .reply(let r): return refusal(r).map(Scanned.failed) ?? .done
        }
    }

    /// Why the daemon did not cancel the job, or nil when it did.
    static func cancel(_ job: String) -> String? {
        switch package.send(MachineJob.cancelEndpoint, body: ["id": job],
                            timeoutSecs: MachineJob.cancelTimeoutSecs) {
        case .unreachable, .unanswered: return MachinesScan.unanswered
        case .reply(let r): return refusal(r)
        }
    }

    private static func refusal(_ r: DaemonReply) -> String? {
        (200..<300).contains(r.status) ? nil : r.json?["error"]?.string ?? "HTTP \(r.status)"
    }

    /// Whether a daemon answers on the socket at all, whatever the status.
    static func listening() -> Bool { package.send("health", timeoutSecs: 2) != .unreachable }

    // MARK: installer (blocking — call off the main thread)

    static var ready: Bool { package.packageAvailable && NodePackage.resolveNode() != nil }

    static func check() -> AllocatorInstall { package.runInstaller("--check") }
    static func install() -> AllocatorInstall { package.runInstaller("--install") }
    static func uninstall() -> AllocatorInstall { package.runInstaller("--uninstall") }
    static func startDaemon() -> AllocatorInstall { package.runInstaller("--start-daemon") }
    static func restartDaemon() -> AllocatorInstall { package.runInstaller("--restart-daemon") }

    // MARK: exclusions

    /// Applies `action` to config.json, writing only the keys it changes, and says whether
    /// they all landed.
    static func applyExclusion(_ action: MachineExclusions.Action, target: String,
                               names: [String], now: Date) -> Bool {
        let current = MachineExclusions(config: AppConfig.read())
        let next = current.applying(action, target: target, names: names, now: now)
        return next.edits(from: current).allSatisfy(AppConfig.update)
    }

    /// Writes the operator's note on `machine` and says whether it landed.
    static func applyNote(_ text: String, on machine: RemoteMachine, target: String) -> Bool {
        AppConfig.update { MachineNotes.setting(text, on: machine, target: target, in: $0) }
    }
}
