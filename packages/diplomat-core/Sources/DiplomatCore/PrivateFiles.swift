import Foundation

/// Owner-only files guarded by an exclusive `flock`: the primitives under Comms' log and
/// state. Directories 0700, files 0600.
public enum PrivateFiles {
    /// `$HOME`, as the daemon and the Linux front-end's `Path.home()` read it, and `/` for an
    /// empty one, as `Path.home()` does: Foundation reads the password database, which a set
    /// `HOME` need not match.
    public static var home: URL {
        ProcessInfo.processInfo.environment["HOME"] == "" ? URL(fileURLWithPath: "/", isDirectory: true) : toolHome
    }

    /// Where Claude Code and OpenCode keep their own files: `$HOME`, an empty one meaning the
    /// password database's, as Bun's `os.homedir()` reads it.
    static var toolHome: URL {
        if let env = ProcessInfo.processInfo.environment["HOME"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static func expandingTilde(_ path: String) -> String {
        if path == "~" { return home.path }
        guard path.hasPrefix("~/") else { return path }
        return home.appendingPathComponent(String(path.dropFirst(2))).path
    }

    /// A Node package's state directory: `$env`, else `~/.diplomat/<name>`, as the package's
    /// own `src/paths.js` resolves it.
    public static func daemonDir(_ name: String, env: String) -> URL {
        if let dir = ProcessInfo.processInfo.environment[env], !dir.isEmpty {
            return URL(fileURLWithPath: expandingTilde(dir))
        }
        return home.appendingPathComponent(".diplomat/\(name)")
    }

    /// `path` as given: `URL(fileURLWithPath:)` alone expands a leading `~` from the password
    /// database.
    static func verbatim(_ path: String) -> URL {
        URL(fileURLWithPath: path.hasPrefix("~") ? "./" + path : path)
    }

    /// Made 0700 even if it already exists: what is in it may be the operator's DMs, and
    /// their home may be readable by other local users.
    static func prepare(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)
    }

    /// `body`'s answer, run while holding `lock` (a 0600 file, made if missing); nil when
    /// the lock cannot be taken, or is held and `wait` is false.
    static func locked<T>(_ lock: URL, wait: Bool = true, _ body: () throws -> T) rethrows -> T? {
        let fd = open(lock.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else { return nil }
        return try body()
    }

    /// `O_APPEND`, so another writer's line is never overwritten; `write(2)`, so a full
    /// disk costs the lines instead of aborting the process. Past `maxBytes` the file
    /// first keeps the newest whole lines that fit in its newest half, and at least its
    /// last line however long. The caller holds the file's
    /// lock: a line appended mid-rotation would land in the replaced file. False when
    /// `data` is not all on disk.
    static func append(_ data: Data, to url: URL, maxBytes: Int) -> Bool {
        rotateIfLarge(url, maxBytes: maxBytes)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        fchmod(fd, 0o600)
        return data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == data.count
    }

    /// Whole or not at all, owner-only: a 0600 temp file renamed over `url`.
    @discardableResult
    static func writeWhole(_ data: Data, to url: URL) -> Bool {
        let tmp = url.path + ".tmp-\(getpid())-\(UUID().uuidString)"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return false }
        let wrote = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        guard wrote == data.count, rename(tmp, url.path) == 0 else {
            unlink(tmp)
            return false
        }
        return true
    }

    private static func rotateIfLarge(_ url: URL, maxBytes: Int) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int, size > maxBytes,
              let data = try? Data(contentsOf: url) else { return }
        let nl = UInt8(ascii: "\n"), start = data.startIndex, end = data.endIndex
        let last = data[start..<(end - 1)].lastIndex(of: nl).map { $0 + 1 } ?? start
        let half = end - data.count / 2
        let cut = half > start && data[half - 1] == nl ? half : data[half...].firstIndex(of: nl).map { $0 + 1 } ?? end
        let keep = min(cut, last)
        guard keep > start else { return }
        writeWhole(Data(data[keep...]), to: url)
    }
}
