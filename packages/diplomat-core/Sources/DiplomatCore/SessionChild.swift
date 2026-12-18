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
    /// Whether it exited 0, once it has exited; false when it could not be waited on.
    private(set) var succeeded: Bool?
    private var reaped = false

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

    /// Whether it has exited. It stays unreaped until `reap()`, so its pid goes on naming its
    /// session: no process takes the pid over, and `promptcore.stop` finds the session through
    /// this process's child.
    var hasExited: Bool {
        if succeeded == nil {
            var info = siginfo_t()
            var waited: Int32
            repeat {
                waited = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            } while waited == -1 && errno == EINTR
            if waited == -1 {
                succeeded = false
            } else if info.si_signo == SIGCHLD,
                      // Darwin reports a stopped child too, unasked.
                      [CLD_EXITED, CLD_KILLED, CLD_DUMPED].map({ Int($0) }).contains(Int(info.si_code)) {
                #if canImport(Darwin)
                let status = info.si_status
                #else
                let status = info._sifields._sigchld.si_status
                #endif
                succeeded = Int(info.si_code) == Int(CLD_EXITED) && status == 0
            }
        }
        return succeeded != nil
    }

    /// Whether a process other than it, and one this process may signal, is left in its group.
    var groupHasOthers: Bool {
        Self.members(of: pid, group: pid).contains { $0 != pid && kill($0, 0) == 0 }
    }

    /// SIGKILL to every process in its session.
    func killSession() {
        kill(-pid, SIGKILL)
        // A member can fork until it is killed.
        for _ in 0..<50 {
            let left = Self.members(of: pid).filter { $0 != pid }
            if left.isEmpty { break }
            left.forEach { kill($0, SIGKILL) }
            usleep(20_000)
        }
    }

    /// Reaps it, once: at once when it has exited, else off this thread when it does.
    func reap() {
        guard !reaped else { return }
        reaped = true
        let leader = pid
        let wait = {
            var raw: Int32 = 0
            while waitpid(leader, &raw, 0) == -1 && errno == EINTR {}
        }
        if hasExited { wait() } else { DispatchQueue.global().async(execute: wait) }
    }

    /// The live processes in session `sid`, and in `group` when one is given.
    static func members(of sid: pid_t, group: pid_t? = nil) -> [pid_t] {
        #if canImport(Darwin)
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let listed = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return pids.prefix(Int(max(listed, 0))).filter {
            $0 > 0 && getsid($0) == sid && (group == nil || getpgid($0) == group)
        }
        #else
        // A zombie no init reaps (a container's) is not live.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        return names.compactMap { name in
            guard let pid = pid_t(name),
                  let stat = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(name)/stat")),
                  let paren = stat.lastIndex(of: UInt8(ascii: ")")) else { return nil }
            // state, ppid, pgrp, session, as bytes: the name before them can be any.
            let fields = stat[(paren + 1)...].split(separator: UInt8(ascii: " "))
                .map { String(decoding: $0, as: UTF8.self) }
            guard fields.count >= 4, !["Z", "X"].contains(fields[0]), pid_t(fields[3]) == sid,
                  group == nil || pid_t(fields[2]) == group else { return nil }
            return pid
        }
        #endif
    }
}
