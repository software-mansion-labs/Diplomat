import Foundation

/// The process table as `ps` prints it, read into `AgentState.Evidence.processes`. Running
/// `ps` is the caller's.
public enum ProcessTable {
    /// Asks `ps` for `pid tty etime args…` lines.
    ///
    /// `etime` rather than Linux's `etimes`: BSD `ps` has no whole-seconds keyword and
    /// exits non-zero with `keyword not found` when asked for one, so every tick would
    /// resolve `unavailable` and every local run would sit at `unknown` holding its bay.
    public static let psArguments = ["-axo", "pid=,tty=,etime=,command="]

    /// pid → what the process table says about it. A line that does not parse is left out.
    ///
    /// `etime` is what the resolver's pid-adoption guard compares against a run's age;
    /// `isAgent` judges the argv, by default with the same loose "the line mentions a
    /// runner's CLI" test every other scan uses, because a wrapper shell and an agent both
    /// carrying the word is exactly what the age half of the guard is for.
    public static func parse(_ dump: String,
                             isAgent: (_ args: String) -> Bool = AgentRunner.isAgentLine)
        -> [Int: AgentState.ProcInfo] {
        var table: [Int: AgentState.ProcInfo] = [:]
        for line in dump.split(separator: "\n") {
            guard let cols = columns(String(line)), let pid = Int(cols.pid),
                  let elapsed = parseElapsed(cols.elapsed) else { continue }
            table[pid] = AgentState.ProcInfo(tty: cols.tty, elapsed: elapsed,
                                             isAgent: isAgent(cols.args))
        }
        return table
    }

    /// One `ps` line as its four columns. The command is whatever is left, so a path with
    /// spaces in it stays whole.
    public static func columns(_ line: String) -> (pid: String, tty: String, elapsed: String,
                                                   args: String)? {
        let parts = line.split(separator: " ", maxSplits: 3,
                               omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 4 else { return nil }
        // "??" is `ps` for "no controlling terminal", which is not a tty a screen can be
        // read from — the empty string the resolver already treats as "no screen".
        return (parts[0], parts[1] == "??" ? "" : parts[1], parts[2], parts[3])
    }

    /// Parse `ps` etime (`[[dd-]hh:]mm:ss`) into seconds; nil when malformed. `etime` is
    /// used (not `lstart`) because its form is locale-independent.
    public static func parseElapsed(_ s: String) -> TimeInterval? {
        let dayParts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard dayParts.count <= 2 else { return nil }
        let days = dayParts.count == 2 ? Int(dayParts[0]) : 0
        guard let days else { return nil }
        let clock = dayParts.count == 2 ? dayParts[1] : dayParts[0]
        let fields = clock.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count) else { return nil }
        var secs = 0
        for f in fields {
            guard let v = Int(f), v >= 0 else { return nil }
            secs = secs * 60 + v
        }
        return TimeInterval(days * 86_400 + secs)
    }
}
