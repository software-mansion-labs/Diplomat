import Foundation
import DiplomatCore

/// Headless self-test of prompts whose asset does not load, against a copy of the assets
/// with `conflicts.json`, `review.json` and `issues.json` broken: nothing starts on such
/// a prompt, a sweep of them queues nothing, and the drain goes past one, though not past
/// any other spawn failure. Feed, book, ban list and config are scratch, and the process
/// table pinned; a dispatch that gets past all that meets `AgentSpawner.refuseHeadless`.
///
///   DIPLOMAT_CORE=<those assets> DIPLOMAT_LOST_ASSET_TEST=1 swift run Diplomat
enum LostAssetTest {
    @MainActor
    static func run() async -> Bool {
        var pass = true
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            print("\(ok ? "PASS" : "FAIL") — \(name)\(ok ? "" : " \(detail())")")
            if !ok { pass = false }
        }
        guard (try? CoreAssets.conflicts()) == nil, (try? CoreAssets.review()) == nil,
              (try? CoreAssets.issues()) == nil, let dir = try? CoreAssets.assetsDir() else {
            print("LOST ASSET TEST FAILED — DIPLOMAT_CORE must name assets whose conflicts.json, "
                + "review.json and issues.json do not load")
            return false
        }
        func lost(_ asset: String) -> String {
            "failed to read \(dir.appendingPathComponent(asset).path): "
        }

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-lostasset-\(getpid())")
        defer { try? FileManager.default.removeItem(at: scratch) }
        setenv("DIPLOMAT_AUDIT_DIR", scratch.appendingPathComponent("feed").path, 1)
        setenv("DIPLOMAT_AGENTS_DIR", scratch.appendingPathComponent("agents").path, 1)
        setenv("DIPLOMAT_CONFIG", scratch.appendingPathComponent("config.json").path, 1)
        setenv("DA_BAN_DIR", scratch.appendingPathComponent("bans").path, 1)
        try? FileManager.default.createDirectory(at: scratch.appendingPathComponent("bans"),
                                                 withIntermediateDirectories: true)
        setenv("DIPLOMAT_QUOTA_PROBE", "0", 1)
        setenv(DiskFloor.envOverride, "0", 1)
        AgentProbes.pinDump(.present(""))
        defer { AgentProbes.pinDump(nil) }
        func spawnFailures() -> [String] {
            AuditLog.read().filter { $0.action == "spawn-failed" }.map(\.detail).reversed()
        }

        let store = Store()
        let argent = PRRef.LocalRepo(owner: "software-mansion", repo: "argent",
                                     path: AgentSpawner.repoPath)
        store.pinRoots([argent])
        store.selectedRepo = ""
        store.requestedWork = []
        store.queuedTasks = []
        store.queueAutoRun = true
        store.autoTaskLimit = 5
        store.reviewAllowlistRaw = ""
        func url(_ n: Int) -> String { "https://github.com/software-mansion/argent/pull/\(n)" }
        func review(_ n: Int) -> String {
            var cfg = ReviewConfig(depth: "deep", target: .specific, me: "qt",
                                   specificPR: String(n), specificAuthor: .theirs)
            cfg.home = argent
            return cfg.buildPrompt()
        }

        // 1. The Resolve-conflicts SPAWN.
        var conflict = ConflictConfig(target: .specific, me: "qt", specificPR: "92")
        conflict.home = argent
        let terminals = AgentSpawner.refusedTerminals
        let spawned = await store.dispatchAgent(
            Store.AgentJob(kind: "conflicts", auditAction: "conflicts", label: "Resolve · #92",
                           prompt: conflict.buildPrompt(), prURL: url(92), prNumber: 92),
            source: .panel)
        let why: String
        if case .failed(let msg) = spawned { why = msg } else { why = "" }
        check("a spawn on a prompt that lost conflicts.json fails with that load's error",
              why.hasPrefix("couldn't build the prompt: " + lost("conflicts.json")), "\(spawned)")
        check("…asks for no terminal and books no run",
              AgentSpawner.refusedTerminals == terminals && AgentRegistry.load().isEmpty)
        check("…and says so in the feed",
              spawnFailures() == ["Resolve · #92 failed to spawn: \(why)"], "\(spawnFailures())")

        // 2. The gates come first: a find held by a switched-off monitor is queued.
        store.reviewRequestsEnabled = false
        let held = await store.dispatchAgent(
            Store.AgentJob(kind: "review", auditAction: "review-req", label: "Review-req · #93",
                           prompt: review(93), prURL: url(93), prNumber: 93,
                           counter: .reviewRequests),
            source: .auto)
        check("a find whose prompt lost review.json, held by its switched-off monitor, is queued",
              held == .atCapacity && spawnFailures().count == 1, "\(held)")
        store.reviewRequestsEnabled = true

        // 3. The sweeps.
        store.prs = [31, 32].map {
            OpenPR(number: $0, title: "PR \($0)", url: url($0), isDraft: true, author: "qt",
                   createdAt: Date(), readyForReviewAt: nil, files: [], reviewDecision: nil,
                   reviewThreads: [])
        }
        let swept = store.requestReviewSweep(
            ReviewConfig(depth: "deep", target: .mine, me: "qt", includeDrafts: true, includeReady: false))
        check("a sweep whose prompts lost review.json queues nothing and says which load failed",
              swept.queued == 0 && swept.already == 0
                  && swept.lost?.hasPrefix(lost("review.json")) == true
                  && store.requestedWork.isEmpty && store.queuedTasks.isEmpty, "\(swept)")
        store.issues = [51, 52].map {
            OpenIssue(number: $0, title: "issue \($0)",
                      url: "https://github.com/software-mansion/argent/issues/\($0)",
                      author: "qt", authorAssociation: "MEMBER", createdAt: Date(),
                      updatedAt: Date(), commentCount: 0, assignees: [], labels: [],
                      memberResponded: false)
        }
        let fixes = store.requestIssueSweep(IssueConfig(depth: "deep", me: "qt"))
        check("…and so does one whose prompts lost issues.json",
              fixes.queued == 0 && fixes.already == 0
                  && fixes.lost?.hasPrefix(lost("issues.json")) == true
                  && store.requestedWork.isEmpty && store.queuedTasks.isEmpty, "\(fixes)")

        // 4. The drain. The fixes' prompts read no asset.
        func fix(_ n: Int) -> Store.QueuedAgentTask {
            Store.QueuedAgentTask(
                id: AgentTaskQueue.key(auditAction: "issues", item: "software-mansion/argent#\(n)"),
                job: Store.AgentJob(kind: "issues", auditAction: "issues", label: "Fix · #\(n)",
                                    prompt: "Fix issue #\(n).",
                                    prURL: "https://github.com/software-mansion/argent/issues/\(n)"),
                attemptNumber: 1)
        }
        store.queuedTasks = [
            Store.QueuedAgentTask(
                id: AgentTaskQueue.key(auditAction: "review", item: "software-mansion/argent#31"),
                job: Store.AgentJob(kind: "review", auditAction: "review", label: "Review · #31",
                                    prompt: review(31), prURL: url(31), prNumber: 31),
                attemptNumber: 1),
            fix(421), fix(422),
        ]
        let drainTerminals = AgentSpawner.refusedTerminals
        await store.drainQueuedTasks(snaps: [], closed: [])
        let drained = spawnFailures().dropFirst()
        check("the drain goes past a task whose prompt lost review.json to a whole one behind it",
              drained.count == 2
                  && drained.first?.hasPrefix("Review · #31 failed to spawn: couldn't build the prompt: "
                                              + lost("review.json")) == true
                  && drained.last == "Fix · #421 failed to spawn: "
                      + AgentSpawner.SpawnError.headless.localizedDescription
                  && AgentSpawner.refusedTerminals == drainTerminals + 1, "\(drained)")
        check("…and stops at that one's spawn failure",
              store.queuedTasks.map(\.id) == [fix(422).id], "\(store.queuedTasks.map(\.id))")

        print(pass ? "\nLOST ASSET TEST OK" : "\nLOST ASSET TEST FAILED")
        return pass
    }
}
