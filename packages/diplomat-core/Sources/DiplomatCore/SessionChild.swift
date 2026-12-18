import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// A command in a session of its own, stdin and stderr on /dev/null, so a timeout can kill
/// all it started: an rc can give a job a group of its own (bash's `set -m`), and only a
/// process that calls `setsid` itself leaves the session. The session has no terminal, so an
/// interactive zsh cannot take one and give its jobs groups of their own. `Process` keeps
/// this process's session. The Linux runtime's twin is `promptcore.stop`.
final class SessionChild {
    let pid: pid_t
    /// The wait status once it has exited; -1 when it could not be waited on.
    private(set) var status: Int32?

    /// Nil when it could not be started. `environment`, when given, replaces this
    /// process's own.
    init?(_ executable: String, _ arguments: [String], environment: [String: String]?,
          stdout: Int32) {
        #if canImport(Darwin)
        var attr: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
        #else
        var attr = posix_spawnattr_t()
        var actions = posix_spawn_file_actions_t()
        // glibc's POSIX_SPAWN_SETSID, which its headers declare only under _GNU_SOURCE.
        let flags: Int32 = 0x80
        #endif
        posix_spawnattr_init(&attr)
        posix_spawn_file_actions_init(&actions)
        defer {
            posix_spawnattr_destroy(&attr)
            posix_spawn_file_actions_destroy(&actions)
        }
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attr, &all)
        posix_spawnattr_setsigmask(&attr, &none)
        posix_spawnattr_setflags(&attr, Int16(flags | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        // A profile or rc that reads stdin would otherwise wait on an inherited terminal.
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        #if !canImport(Darwin)
        // What Darwin's POSIX_SPAWN_CLOEXEC_DEFAULT does, but for a descriptor another thread
        // opens before the spawn.
        let open = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? []
        for fd in open.compactMap({ Int32($0) }) where fd > 2 {
            posix_spawn_file_actions_addclose(&actions, fd)
        }
        #endif
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { $0.map { strdup("\($0.key)=\($0.value)") } + [nil] }
        defer { (argv + (envp ?? [])).forEach { free($0) } }
        var pid: pid_t = 0
        // `environ` as it is: ProcessInfo's copy loses bytes that are not UTF-8.
        let spawned = if let envp { posix_spawn(&pid, executable, &actions, &attr, argv, envp) }
                      else { posix_spawn(&pid, executable, &actions, &attr, argv, environ) }
        guard spawned == 0 else { return nil }
        self.pid = pid
    }

    /// Whether it has exited, reaping it if so.
    var hasExited: Bool {
        if status == nil {
            var raw: Int32 = 0
            var reaped: pid_t
            repeat { reaped = waitpid(pid, &raw, WNOHANG) } while reaped == -1 && errno == EINTR
            if reaped == pid { status = raw } else if reaped == -1 { status = -1 }
        }
        return status != nil
    }

    /// SIGKILL to every process in its session, and its own reaping off this thread.
    func killSession() {
        kill(-pid, SIGKILL)
        // A member can fork until it is killed.
        for _ in 0..<50 {
            let left = Self.members(of: pid).filter { $0 != pid }
            if left.isEmpty { break }
            left.forEach { kill($0, SIGKILL) }
            usleep(20_000)
        }
        guard !hasExited else { return }
        let leader = pid
        DispatchQueue.global().async {
            var raw: Int32 = 0
            while waitpid(leader, &raw, 0) == -1 && errno == EINTR {}
        }
    }

    /// The live processes in session `sid`.
    static func members(of sid: pid_t) -> [pid_t] {
        #if canImport(Darwin)
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let listed = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return pids.prefix(Int(max(listed, 0))).filter { $0 > 0 && getsid($0) == sid }
        #else
        // A zombie no init reaps (a container's) is not live.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        return names.compactMap { name in
            guard let pid = pid_t(name),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(name)/stat"))
            else { return nil }
            // Not UTF-8 when the 15-byte name cut a character in two.
            let stat = String(decoding: data, as: UTF8.self)
            guard let paren = stat.lastIndex(of: ")") else { return nil }
            // state, ppid, pgrp, session
            let fields = stat[stat.index(after: paren)...].split(separator: " ")
            guard fields.count >= 4, !["Z", "X"].contains(fields[0]), pid_t(fields[3]) == sid else {
                return nil
            }
            return pid
        }
        #endif
    }
}
