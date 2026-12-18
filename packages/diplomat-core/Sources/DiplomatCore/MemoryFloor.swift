import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The memory floors automatic agent work holds to. Below `minFreeMemoryPct` available,
/// or while macOS reports memory pressure, no automatic agent starts; below
/// `memoryStopPct`, or at critical pressure, none starts and the automatic agent whose
/// processes hold the most is stopped. Each is its key in `~/.diplomat/config.json`, else
/// in `assets/config.json`, shared with the Python twin `memfloor.py`;
/// `DIPLOMAT_MIN_FREE_MEMORY_PCT` and `DIPLOMAT_MEMORY_STOP_PCT` override both. A floor
/// of 0, or none, holds nothing, pressure included. While the dispatch floor is on, the
/// stop floor is capped at it.
///
/// Available is `kern.memorystatus_level` on macOS, the percentage its own memory-pressure
/// machinery acts on, and `MemAvailable` of `MemTotal` on Linux, which reports no pressure.
public enum MemoryFloor {
    /// `kern.memorystatus_vm_pressure_level`.
    public enum Pressure: Int, Comparable {
        case normal = 1, warning = 2, critical = 4

        public static func < (a: Pressure, b: Pressure) -> Bool { a.rawValue < b.rawValue }
    }

    public struct Reading: Equatable {
        public let availablePct: Int
        public let pressure: Pressure?
        public let floorPct: Int
        public let stopPct: Int
        /// Automatic work waits: under the stop floor too, wherever the dispatch floor is,
        /// so dispatch never starts an agent the stop would kill.
        public var low: Bool {
            (floorPct > 0 && (availablePct < floorPct || pressure.map { $0 >= .warning } == true))
                || critical
        }
        /// The heaviest automatic agent is stopped.
        public var critical: Bool {
            stopPct > 0 && (availablePct < stopPct || pressure == .critical)
        }

        public init(availablePct: Int, pressure: Pressure?, floorPct: Int, stopPct: Int) {
            self.availablePct = availablePct
            self.pressure = pressure
            self.floorPct = floorPct
            self.stopPct = stopPct
        }
    }

    public static let envOverride = "DIPLOMAT_MIN_FREE_MEMORY_PCT"
    public static let stopEnvOverride = "DIPLOMAT_MEMORY_STOP_PCT"
    /// Same keys as the asset's.
    public static let settingKey = "minFreeMemoryPct"
    public static let stopSettingKey = "memoryStopPct"
    /// A setting outside its range is ignored.
    public static let settingRange = 0...90
    public static let stopSettingRange = 0...50
    /// The least a run's processes hold for it to be stopped: under it, stopping the run
    /// would not free what the machine is short of.
    public static let minStopBytes: UInt64 = 1 << 30

    /// The dispatch floor in percent, or nil when none of the override, the setting and
    /// the asset names one.
    public static func floor(env: [String: String] = ProcessInfo.processInfo.environment,
                             setting: Double? = AgentModel.configNumber(settingKey),
                             asset: Double? = (try? CoreAssets.config())?.minFreeMemoryPct) -> Int? {
        pct(env[envOverride], setting: setting, range: settingRange, asset: asset)
    }

    /// The stop floor in percent, read as `floor` is.
    public static func stopFloor(env: [String: String] = ProcessInfo.processInfo.environment,
                                 setting: Double? = AgentModel.configNumber(stopSettingKey),
                                 asset: Double? = (try? CoreAssets.config())?.memoryStopPct) -> Int? {
        pct(env[stopEnvOverride], setting: setting, range: stopSettingRange, asset: asset)
    }

    private static func pct(_ raw: String?, setting: Double?, range: ClosedRange<Int>,
                            asset: Double?) -> Int? {
        if let raw, !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return Int(raw) ?? .max
        }
        // Available is a whole percentage, so a fractional floor holds from the next one up.
        if let pct = setting, Double(range.lowerBound) <= pct, pct <= Double(range.upperBound) {
            return Int(pct.rounded(.up))
        }
        guard let pct = asset, pct.isFinite, pct >= 0 else { return nil }
        return Int(exactly: pct.rounded(.up)) ?? .max
    }

    /// This machine's memory against both floors; nil when it cannot be read.
    public static func read(env: [String: String] = ProcessInfo.processInfo.environment) -> Reading? {
        #if canImport(Darwin)
        guard let level = sysctlInt("kern.memorystatus_level") else { return nil }
        let pressure = sysctlInt("kern.memorystatus_vm_pressure_level").flatMap(Pressure.init)
        #else
        guard let text = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8),
              let level = availablePct(meminfo: text) else { return nil }
        let pressure: Pressure? = nil
        #endif
        let floorPct = floor(env: env) ?? 0, stopPct = stopFloor(env: env) ?? 0
        return Reading(availablePct: level, pressure: pressure, floorPct: floorPct,
                       stopPct: floorPct > 0 ? min(stopPct, floorPct) : stopPct)
    }

    /// `MemAvailable` as a whole percentage of `MemTotal`, rounded down.
    public static func availablePct(meminfo: String) -> Int? {
        var kib: [String: UInt64] = [:]
        for line in meminfo.split(separator: "\n") {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            guard cols.count >= 2, cols[0].hasSuffix(":"), let n = UInt64(cols[1]) else { continue }
            kib[String(cols[0].dropLast())] = n
        }
        guard let avail = kib["MemAvailable"], let total = kib["MemTotal"], total > 0 else { return nil }
        return Int(avail * 100 / total)
    }

    /// Why work is held or a run stopped: "macOS reports warning memory pressure (12% of
    /// memory available)", or "12% of memory available, under the 20% floor".
    public static func describe(_ r: Reading) -> String {
        if let p = r.pressure, p >= .warning {
            return "macOS reports \(p) memory pressure (\(r.availablePct)% of memory available)"
        }
        return "\(r.availablePct)% of memory available, under the \(r.critical ? r.stopPct : r.floorPct)% floor"
    }

    /// The run whose processes hold the most, if they hold `minBytes` or more: its id,
    /// their bytes and their pids, ascending. A run's processes are its pid, every
    /// descendant of it by `ppid`, and every process in its pid's session unless that
    /// session id is 1 or less or `ownSid`, this app's: what an agent started and left
    /// behind when its parent exited is out of the tree, but keeps the session. `tagged` adds,
    /// by run id, processes outside that tree: an OpenCode 2.x run's tool calls
    /// (`toolCalls`). A run whose pid is not in `table` has none. The first of equally
    /// heavy runs wins.
    public static func heaviest(runs: [(id: String, pid: Int32)],
                                table: [Int32: (ppid: Int32, sid: Int32, bytes: UInt64)],
                                ownSid: Int32,
                                minBytes: UInt64,
                                tagged: [String: [Int32]] = [:]) -> (id: String, bytes: UInt64, pids: [Int32])? {
        var children: [Int32: [Int32]] = [:], sessions: [Int32: [Int32]] = [:]
        for (pid, row) in table {
            children[row.ppid, default: []].append(pid)
            sessions[row.sid, default: []].append(pid)
        }
        var best: (id: String, bytes: UInt64, pids: [Int32])?
        for run in runs {
            guard let root = table[run.pid] else { continue }
            var members: Set<Int32> = [run.pid], pending = [run.pid]
            while let pid = pending.popLast() {
                for child in children[pid] ?? [] where members.insert(child).inserted {
                    pending.append(child)
                }
            }
            if root.sid > 1, root.sid != ownSid { members.formUnion(sessions[root.sid] ?? []) }
            members.formUnion((tagged[run.id] ?? []).filter { table[$0] != nil })
            let bytes = members.reduce(UInt64(0)) { $0 + table[$1]!.bytes }
            guard bytes >= minBytes, best.map({ bytes > $0.bytes }) ?? true else { continue }
            best = (run.id, bytes, members.sorted())
        }
        return best
    }

    /// By run id, an OpenCode 2.x run's tool calls and what they started, pids ascending.
    /// `table` is as in `heaviest`; `sessions` is OpenCode session to run id, `named` pid
    /// to the session its environment names (`OPENCODE_SESSION_ID`), and `opencode`
    /// OpenCode's own processes. A session an OpenCode process names has no calls: a
    /// service a call started names it, and hands it down to what it starts for every
    /// session. Otherwise a tool call of a session names it and has an OpenCode ancestor by
    /// `ppid`, those in between passed over, as macOS withholds the environment of
    /// OpenCode's shell. A call counts with its descendants short of an OpenCode process.
    /// Not counted: what a call left running outside OpenCode, a daemon, and a subagent's
    /// calls, which name the child session.
    public static func toolCalls(table: [Int32: (ppid: Int32, sid: Int32, bytes: UInt64)],
                                 sessions: [String: String], named: [Int32: String],
                                 opencode: Set<Int32>) -> [String: [Int32]] {
        var children: [Int32: [Int32]] = [:]
        for (pid, row) in table { children[row.ppid, default: []].append(pid) }
        let claimed = Set(opencode.compactMap { named[$0] })
        var calls: [String: Set<Int32>] = [:]
        for (pid, session) in named {
            guard let run = sessions[session], let row = table[pid], !claimed.contains(session)
            else { continue }
            var seen: Set<Int32> = [pid], up = row.ppid
            while !opencode.contains(up), let parent = table[up], seen.insert(up).inserted {
                up = parent.ppid
            }
            guard opencode.contains(up) else { continue }
            var members = calls[run] ?? [], pending = [pid]
            members.insert(pid)
            while let p = pending.popLast() {
                for child in children[p] ?? [] where !opencode.contains(child)
                    && members.insert(child).inserted {
                    pending.append(child)
                }
            }
            calls[run] = members
        }
        return calls.mapValues { $0.sorted() }
    }

    #if canImport(Darwin)
    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }
    #endif
}
