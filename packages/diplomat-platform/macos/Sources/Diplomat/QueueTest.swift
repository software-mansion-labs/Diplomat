import Foundation
import DiplomatCore

/// Headless self-test for the queue behind the automatic-task cap, driven by
/// `DIPLOMAT_QUEUE_TEST=1`.
///
/// The *ordering* rules are pure and pinned in `DiplomatCoreSmoke`
/// (`AgentTaskQueue`); what this covers is the wiring around them, which is where
/// a queue silently stops being one: that a refusal is captured rather than
/// dropped, that one unit offered twice in a cycle is one task, that the operator's
/// arrangement survives the poll that rebuilds the list, that work GitHub stops
/// owing falls out of it, and that a switched-off monitor's work — or, with the
/// queue's own switch off, anyone's — is held rather than either run or dropped. And,
/// being the harness with a real book on a pinned machine, that two settles of that
/// book never overlap.
///
/// It reaches the at-capacity branch honestly — a real `dispatchAgent` call against
/// a real cap — and a dispatch that gets past it is refused its terminal
/// (`AgentSpawner.refuseHeadless`), so it never spawns an agent, needs no `gh` auth and
/// no terminal automation, and can run on a CI runner:
///
///   DIPLOMAT_QUEUE_TEST=1 swift run Diplomat
///
/// It reads the ban list, and the refusal it provokes writes an `at-capacity` line —
/// so it points `DIPLOMAT_AUDIT_DIR` at a scratch directory first. `Headless.active`
/// covers UserDefaults, not the shared feed, and a self-test has no business in the
/// operator's activity log. The run book and the process table are stood in for by the
/// same reasoning: a fixture that controls the records but not the evidence they are
/// resolved against is a fixture whose answers depend on what else the developer
/// happens to be running.
enum QueueTest {
    /// The queue key of `verb` on argent's PR or issue `n`, the repo every fixture names.
    static func key(_ verb: String, _ n: Int) -> String {
        AgentTaskQueue.key(auditAction: verb, item: "software-mansion/argent#\(n)")
    }

    /// Returns overall pass/fail so the launcher can exit non-zero — a FAIL that
    /// still exits 0 can't gate anything.
    @discardableResult
    @MainActor
    static func run() async -> Bool {
        let run = QueueTestRun()
        defer { run.finish() }
        run.setUp()
        await run.refusedJobQueued()
        await run.duplicateOffers()
        await run.prOwingMonitors()
        await run.dragOrder()
        await run.staleWorkDropped()
        await run.unownedWorkNotQueued()
        await run.pausedMonitorQueue()
        await run.pausedMonitorFinds()
        await run.queueSwitch()
        run.myPRKinds()
        run.freeSlots()
        await run.startingTask()
        await run.drainRefresh()
        await run.operatorSweeps()
        run.fixIssuesScope()
        await run.settleOverlap()
        await run.bookWriteBack()
        await run.autoReviewAllowlist()
        await run.unansweredRuns()
        await run.pollForwarding()
        await run.multipleRoots()
        run.askRehoming()
        await run.gitLabRoots()
        run.reviewRequestRecords()
        run.selectedRoot()
        run.legacyKeys()
        await run.unresolvedRoots()
        await run.unreadableRoot()
        await run.removedRootDrain()
        await run.waitingReviewRequest()
        await run.unreadMarkers()
        await run.investigationRoots()
        await run.homelessAsks()
        await run.quotedSenderBans()
        await run.headlessDispatch()
        await run.executeNowDuringBayCount()
        await run.failingCI()
        await run.myPRThreadsDepth()
        await run.sharedCIComments()
        await run.reviewThreadPages()
        await run.othersThreads()
        await run.diplomatComments()
        await run.liveExecuteNow()
        await run.githubPollPeriod()
        await run.machineCleanups()
        await run.machineJobs()
        run.scratchFeed()
        return run.pass
    }
}

/// One `QueueTest.run()`: its sections, in the order they run, and the state they share.
/// Sections, not one function: compiling an async function takes memory that grows with
/// its length times its awaits.
private final class QueueTestRun {
    var pass = true
    @Late var feed: URL
    @Late var agents: URL
    @Late var bans: URL
    @Late var machines: URL
    @Late var store: Store
    @Late var argent: PRRef.LocalRepo
    @Late var sweep: ReviewConfig
    @Late var claude: URL
    var realGH: String?
    @Late var rootA: PRRef.LocalRepo
    @Late var rootB: PRRef.LocalRepo
    @Late var none: String
    @Late var heldDir: URL
    @Late var heldLog: URL
    @Late var heldStub: URL
    @Late var heldAsk: (prAutofix: Bool, reviewReqs: Bool)
    @Late var mixed: PRRef.LocalRepo
    @Late var autoRun: Bool
}

@MainActor
private extension QueueTestRun {
    func key(_ verb: String, _ n: Int) -> String { QueueTest.key(verb, n) }

    func check(_ name: String, _ ok: Bool) {
        print("\(ok ? "PASS" : "FAIL") — \(name)")
        if !ok { pass = false }
    }

    /// Stand one automatic agent up, the way a dispatch books it: a record with no
    /// pid yet, which is exactly what a spawn nothing has observed yet looks like —
    /// and which holds a bay of the cap from the moment it is written. Only for
    /// `AgentState.spawnGrace`, though: past it the bay frees, and a section whose
    /// polls may outlast it dates it `ahead` to keep its work queued.
    func bookAgent(_ number: Int, label: String = "", ahead: TimeInterval = 0) {
        let now = Date().timeIntervalSince1970
        AgentRegistry.createRun(
            AgentState.RunRecord(
                runID: AgentRegistry.newRunID(now: now), dispatchedAt: now + ahead,
                prNumber: number,
                prURL: "https://github.com/software-mansion/argent/pull/\(number)",
                kind: "review",
                label: label.isEmpty ? "Auto · Review · #\(number)" : label,
                source: AgentDispatchGate.Source.auto.rawValue),
            prompt: "")
    }

    func emptyBook() { AgentRegistry.forget(Set(AgentRegistry.load().map(\.runID))) }

    func job(_ number: Int, action: String = "review-req", label: String? = nil,
             author: String? = nil,
             counter: Store.AutoCounter? = .reviewRequests, url: String? = nil) -> Store.AgentJob {
        Store.AgentJob(kind: "review", auditAction: action,
                       label: label ?? "Review-req · #\(number)", prompt: "",
                       prURL: url ?? "https://github.com/software-mansion/argent/pull/\(number)",
                       prNumber: number, authorLogin: author,
                       counter: counter,
                       attemptStamp: Store.AttemptStamp.unresolvedReview)
    }

    func offer(_ j: Store.AgentJob, attempt: Int = 1) async -> Store.DispatchOutcome {
        await store.dispatchAgent(j, source: .auto, attemptNumber: attempt)
    }

    func setUp() {
        // Before ANY Store call: the at-capacity branch logs, and `AuditLog.dir` is
        // read per write, so redirecting it here is enough to keep the real feed clean.
        feed = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-queuetest-\(UUID().uuidString)")
        setenv("DIPLOMAT_AUDIT_DIR", feed.path, 1)
        // Same reason, one layer further out: an auto dispatch that is NOT over the cap
        // asks the rate-limit budget, and that probe would otherwise spend the
        // developer's own OAuth token on a live request to Anthropic — and answer
        // differently depending on how much of their window was left when they ran the
        // suite. Off, it reports no reading, which the gate treats as no opinion.
        setenv("DIPLOMAT_QUOTA_PROBE", "0", 1)
        // And the disk and memory floors, or every dispatch here measures the developer's
        // own machine.
        setenv(DiskFloor.envOverride, "0", 1)
        setenv(MemoryFloor.envOverride, "0", 1)
        // And the run book, for the same reason one layer down: every agent this test
        // stands up is a real record, and one written into the operator's book would be
        // an agent their panel draws and their cap holds a bay for.
        agents = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-queuetest-agents-\(UUID().uuidString)")
        setenv("DIPLOMAT_AGENTS_DIR", agents.path, 1)
        // And the shared config, whose Claude Code accounts decide which transcripts the
        // usage scan reads.
        setenv("DIPLOMAT_CONFIG", FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-queuetest-config-\(UUID().uuidString).json").path, 1)
        // And the remote machines, whose overdue uses every poll queues a cleanup for.
        machines = FileManager.default.temporaryDirectory.appendingPathComponent("rm-\(getpid())")
        setenv(NodePackage.remoteMachines.baseEnv, machines.path, 1)
        // And the ban list, which every gate reads.
        bans = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-queuetest-bans-\(UUID().uuidString)")
        setenv("DA_BAN_DIR", bans.path, 1)
        try? FileManager.default.createDirectory(at: bans, withIntermediateDirectories: true)
        // And the machine the book is resolved against. `emptyBook()` below controls the
        // records; it cannot control `ps`, and the cap load is not a fold over records
        // alone — `AgentState.synthesizeUntracked` makes every live agent with no record
        // an occupying `untracked:<pr>` one. So on the machine this is written on, whose
        // ordinary state is agents up, the cap assertions below would count
        // whichever of the developer's own sessions is mid-turn or has an unreadable
        // screen — a verdict the box decides, not the fixture. Present-and-empty, not
        // unavailable: a machine that was looked at and had nothing on it, which is what
        // every assertion here means by a quiet box.
        AgentProbes.pinDump(.present(""))

        store = Store()
        // A headless Store still READS the operator's real settings — pin every one
        // this test's outcome depends on, or a machine with a monitor switched off
        // fails assertions about work that monitor owns.
        argent = PRRef.LocalRepo(owner: "software-mansion", repo: "argent",
                                 path: AgentSpawner.repoPath)
        store.pinRoots([argent])
        store.selectedRepo = ""
        store.prAutofixEnabled = true       // headless-guarded: persists nothing, polls nothing
        store.reviewRequestsEnabled = true
        store.reviewAllowlistRaw = ""       // every review-req offered below carries no author
        store.diplomatCommentsEnabled = false   // its reads have their own section (37)
        store.othersThreadsRoots = [argent.key]  // switched off in its own section (36a)

        // The budget's own knobs come from the shared config file, so an operator who
        // raised their floor would otherwise change what this suite asserts. Left ON
        // deliberately: with the probe off above, every dispatch below runs through the
        // real gate and its fail-open rather than around them.
        store.autoBudgetGate = true
        store.autoBudgetConfidence = AgentDispatchGate.defaultBudgetConfidence
        store.autoBudgetFloorPct = AgentDispatchGate.defaultBudgetFloorPct
        // One automatic agent already up, and a cap of one: every auto job offered
        // below is over the cap, which is the branch under test. (The `ps` scan the
        // count also consults can only add to it, never subtract, so a developer's
        // own live agents can't turn this into a spawn.)
        store.autoTaskLimit = 1
        bookAgent(1)
    }

    func refusedJobQueued() async {
        // 1. A refusal is queued, not dropped — the whole feature rests on the gate
        //    handing the job over instead of returning `.atCapacity` and forgetting it.
        check("an over-cap auto job is refused", await offer(job(2)) == .atCapacity)
        store.commitQueue()
        check("…and lands in the queue rather than vanishing",
              store.queuedTasks.map(\.id) == [key("review-req", 2)])
    }

    func duplicateOffers() async {
        // 2. One unit offered twice in a cycle is one task. The review edge-trigger and
        //    the level-triggered reconciler both reach the same PR in one poll; two
        //    rows for one agent would be a lie about what is pending, and the
        //    reconciler's offer is the one that carries the backoff-aware attempt.
        _ = await offer(job(2))
        _ = await offer(job(2), attempt: 3)
        store.commitQueue()
        check("the same unit offered twice in one cycle is one task",
              store.queuedTasks.count == 1)
        check("…dispatched under the later, backoff-aware attempt number",
              store.queuedTasks.first?.attemptNumber == 3)
        check("which is the label it will run under",
              store.queuedTasks.first.map {
                  AgentDispatchGate.label(source: .auto, core: $0.job.label,
                                          attemptNumber: $0.attemptNumber)
              } == "Auto · Review-req · #2 · retry 3")
    }

    func prOwingMonitors() async {
        // 3. A PR can owe two monitors at once — a conflict and an unaddressed review
        //    are two agents' worth of work, so two rows.
        _ = await offer(job(2))
        _ = await offer(job(2, action: "conflicts", label: "Resolve · #2"))
        _ = await offer(job(4))
        store.commitQueue()
        check("one PR owing two monitors is two tasks",
              store.queuedTasks.map(\.id)
                  == [key("review-req", 2), key("review-req", 4), key("conflicts", 2)])
    }

    func dragOrder() async {
        // …and the conflict fix is last though it was offered second: the band
        // outranks the order the monitors found things in (`AgentTaskQueue.band`).

        // 4. The drag order is the execution order, and it survives the poll that
        //    rebuilds the list — the queue is re-derived from GitHub every cycle, so an
        //    arrangement that didn't outlive one would be undone within 3 minutes.
        store.moveQueuedTask(key("review-req", 4), onto: key("review-req", 2))
        check("a task dragged onto the first row runs first",
              store.queuedTasks.map(\.id)
                  == [key("review-req", 4), key("review-req", 2), key("conflicts", 2)])
        _ = await offer(job(2))
        _ = await offer(job(2, action: "conflicts", label: "Resolve · #2"))
        _ = await offer(job(4))
        store.commitQueue()
        check("…and the next poll re-offers them in that order",
              store.queuedTasks.map(\.id)
                  == [key("review-req", 4), key("review-req", 2), key("conflicts", 2)])
    }

    func staleWorkDropped() async {
        // 5. Work GitHub stops owing drops out. A queue that outlived its evidence
        //    would offer "execute now" on a review that has already been answered.
        _ = await offer(job(4))
        store.commitQueue()
        check("a unit no longer offered leaves the queue",
              store.queuedTasks.map(\.id) == [key("review-req", 4)])
    }

    func unownedWorkNotQueued() async {
        // 6. A refusal queues only a PR monitor's find. Every review ask is PR-scoped
        //    work no monitor owns (`requestedTask`: the Pipeline's carries `.pipeline`,
        //    any other no counter), and the ask list re-offers it every poll
        //    (`offerRequestedWork`), so its refusal stages nothing.
        let reviewAsk = await offer(job(9, action: AgentTaskQueue.reviewAction,
                                        label: "Review · #9", counter: nil))
        store.commitQueue()
        check("work no monitor owns is not queued",
              reviewAsk == .atCapacity && store.queuedTasks.isEmpty)
        let pipelineAsk = await offer(job(10, action: AgentTaskQueue.reviewAction,
                                          label: "Review · #10", counter: .pipeline))
        store.commitQueue()
        check("a refused Pipeline ask is left to the ask list, which re-offers it every poll",
              pipelineAsk == .atCapacity && store.queuedTasks.isEmpty)
    }

    func pausedMonitorQueue() async {
        // 7. A monitor switched off still queues its work — the panel is where the
        //    operator sees what their PRs owe — but nothing automatic starts it. The
        //    drain walks `drainableTasks`, so that list is where the rule lives — a
        //    paused row appearing in it is an agent opening minutes after they
        //    switched that monitor off.
        _ = await offer(job(4))
        _ = await offer(job(6, action: "conflicts", label: "Resolve · #6",
                            counter: .conflicts))
        store.commitQueue()
        check("both monitors on ⇒ both kinds queue",
              store.queuedTasks.map(\.id) == [key("review-req", 4), key("conflicts", 6)])
        check("…and both are the drain's to run",
              store.drainableTasks.map(\.id) == [key("review-req", 4), key("conflicts", 6)])
        store.prAutofixEnabled = false
        check("switching off PR auto-fix keeps its queued work on the list",
              store.queuedTasks.map(\.id) == [key("review-req", 4), key("conflicts", 6)])
        check("…but the drain will no longer start it",
              store.drainableTasks.map(\.id) == [key("review-req", 4)])
    }

    func pausedMonitorFinds() async {
        // 8. A switched-off monitor keeps FINDING work: the poll runs both monitors
        //    either way and the queue is where the off one puts what it found. This is
        //    the toggle's whole meaning now — who starts the work, not whether it is
        //    known — so a poll that skipped the off monitor would empty its rows.
        _ = await offer(job(4))
        _ = await offer(job(6, action: "conflicts", label: "Resolve · #6",
                            counter: .conflicts))
        store.commitQueue()
        check("a paused monitor's find is queued, not dropped",
              store.queuedTasks.map(\.id) == [key("review-req", 4), key("conflicts", 6)])
        store.reviewRequestsEnabled = false
        check("with both monitors off, nothing is the drain's to run",
              store.drainableTasks.isEmpty)
        check("…and the rows stay, for \"execute now\"",
              store.queuedTasks.count == 2)

        // Room on the device is not permission. With slots free and the monitor off,
        // the job must still be held — the alternative is an agent launching from a
        // monitor the operator switched off, which is the one thing the toggle buys.
        store.autoTaskLimit = 3     // one auto agent up ⇒ two slots free
        check("a paused monitor's job is held even with the device idle",
              await offer(job(8, action: "conflicts", label: "Resolve · #8",
                              counter: .conflicts)) == .atCapacity)
        store.autoTaskLimit = 1
    }

    func queueSwitch() async {
        // 8b. The switch over the queue itself, which is what neither monitor toggle
        //     can be: neither speaks for a review the operator asked for, so without
        //     this one nothing stops a fifty-PR sweep emptying into agents a bay at
        //     a time.
        store.prAutofixEnabled = true
        store.reviewRequestsEnabled = true
        store.queueAutoRun = false
        check("a switched-off queue is nothing the drain may run, both monitors on",
              store.drainableTasks.isEmpty)
        check("…and its rows stay, for \"execute now\"", store.queuedTasks.count == 2)
        // It holds at the DISPATCH too, not only at the drain: this offer meets a free
        // bay, so without that hold it would start without ever reaching the queue.
        store.autoTaskLimit = 3
        check("…and a find that meets a free bay is held rather than started",
              await offer(job(8, action: "conflicts", label: "Resolve · #8",
                              counter: .conflicts)) == .atCapacity)
        store.autoTaskLimit = 1
        store.queueAutoRun = true
        check("switched back on, the queue is the drain's again",
              store.drainableTasks.map(\.id) == [key("review-req", 4), key("conflicts", 6)])
    }

    func myPRKinds() {
        // 8c. "Fix my PRs" kind by kind.
        let kinds: [(counter: Store.AutoCounter, on: ReferenceWritableKeyPath<Store, Bool>)] = [
            (.conflicts, \.prAutofixConflicts), (.ci, \.prAutofixCI), (.myReviews, \.prAutofixThreads)]
        let all = kinds.map(\.counter)
        check("every kind is on by default", !all.contains { store.isPaused($0) })
        for (counter, on) in kinds {
            store[keyPath: on] = false
            let alone = all.filter { store.isPaused($0) } == [counter] && !store.isPaused(.reviewRequests)
            store.prAutofixEnabled = false
            store[keyPath: on] = true
            check("\(counter) switched off holds that kind alone, and the whole switch off holds every kind",
                  alone && all.allSatisfy { store.isPaused($0) })
            store.prAutofixEnabled = true
        }
        store.prAutofixConflicts = false
        check("a queued conflict fix stays listed but is no longer the drain's to start",
              store.queuedTasks.map(\.id) == [key("review-req", 4), key("conflicts", 6)]
                  && store.drainableTasks.map(\.id) == [key("review-req", 4)])
        store.prAutofixConflicts = true
        check("…and is again once its kind is back on",
              store.drainableTasks.map(\.id) == [key("review-req", 4), key("conflicts", 6)])
    }

    func freeSlots() {
        // 9. The empty slots the panel draws under the tasks. The seeded agent is up
        //    against a cap of one, so this device has no room; the panel must not
        //    offer a bay the gate would refuse to fill.
        store.pinAutoTasksMeasured(1)
        check("a device at its cap draws no free slots", store.freeAutoSlots == 0)
        store.autoTaskLimit = 3
        check("raising the cap opens the slots it added", store.freeAutoSlots == 2)
        store.pinAutoTasksMeasured(0)
        check("an idle device is all free slots", store.freeAutoSlots == 3)
        // Reachable two ways: an untracked agent counts as automatic, and the cap can
        // be lowered under agents that are already running.
        store.pinAutoTasksMeasured(5)
        check("more agents up than the cap allows is zero slots, never negative",
              store.freeAutoSlots == 0)
    }

    func startingTask() async {
        // 10. Starting a task takes seconds - a `ps` scan, an AppleScript
        //    terminal - and for all of them it belongs to neither list.
        //    Held in neither, "execute now" reads as the click DELETING the row: it
        //    goes on the press, and a session appears in its place later, which is
        //    indistinguishable from a task that was dropped.
        //
        //    The cap is one again with one agent up, so every offer below queues. The
        //    commit is what clears section 8's last offer, which was deliberately left
        //    staged: uncommitted, it would land in the first commit this section makes.
        store.autoTaskLimit = 1
        store.prAutofixEnabled = true
        store.reviewRequestsEnabled = true
        store.commitQueue()
        bookAgent(1)
        func offerBoth() async {
            _ = await offer(job(4))
            _ = await offer(job(6, action: "conflicts", label: "Resolve · #6",
                                counter: .conflicts))
        }
        await offerBoth()
        store.commitQueue()
        check("two tasks queued, ready to start",
              store.queuedTasks.map(\.id) == [key("review-req", 4), key("conflicts", 6)])
        let starting = store.queuedTasks[0]
        store.beginStarting(starting)
        check("a task being started leaves the queue…",
              store.queuedTasks.map(\.id) == [key("conflicts", 6)])
        check("…for the band that keeps it a row while it spawns",
              store.startingTasks.map(\.id) == [key("review-req", 4)])
        check("…and the drain no longer sees it either",
              store.drainableTasks.map(\.id) == [key("conflicts", 6)])

        // The work stays owed until the spawn answers and the attempt is recorded, so
        // a poll committing mid-dispatch re-offers it. Published as queued as well, it
        // would be two rows for one task — the second promising a start that is
        // already under way.
        await offerBoth()
        store.commitQueue()
        check("a poll landing mid-dispatch does not put the row back in the queue",
              store.queuedTasks.map(\.id) == [key("conflicts", 6)])
        check("…and it is still starting", store.startingTasks.map(\.id) == [key("review-req", 4)])

        // A start that comes to nothing is re-offered by the next poll, so its key has
        // to keep its PLACE in the arrangement, rather than coming back at the end of a
        // queue the operator ordered by hand.
        store.endStarting(starting.id)
        check("the spawn answering ends the starting band", store.startingTasks.isEmpty)
        await offerBoth()
        store.commitQueue()
        check("a start that did not take comes back where it was, not at the back",
              store.queuedTasks.map(\.id) == [key("review-req", 4), key("conflicts", 6)])

        // Whatever else rewrote the arrangement while it was starting: a drag, an ask, a
        // poll whose offer of the starting work was answered in flight.
        let four = key("review-req", 4), five = key("review-req", 5), eight = key("review-req", 8)
        let writers: [(String, () async -> Void)] = [
            ("a drag", { self.store.moveQueuedTask(eight, onto: five) }),
            ("an ask", {
                self.store.requestOne(Store.RequestedWork(
                    number: 9, url: "https://github.com/software-mansion/argent/pull/9",
                    author: "", config: .review(ReviewConfig(
                        depth: "deep", target: .mine, me: "alice",
                        includeDrafts: true, includeReady: false).forPR(9))))
            }),
            ("a poll that did not offer it", {
                _ = await self.offer(self.job(5))
                _ = await self.offer(self.job(8))
                self.store.commitQueue()
            }),
        ]
        for (what, write) in writers {
            for n in [4, 5, 8] { _ = await offer(job(n)) }
            store.commitQueue()
            store.moveQueuedTaskToFront(four)
            store.beginStarting(store.queuedTasks[0])
            await write()
            store.endStarting(four)
            for n in [4, 5, 8] { _ = await offer(job(n)) }
            store.commitQueue()
            check("…and after \(what) meanwhile",
                  store.queuedTasks.map(\.id) == [four, eight, five])
        }
        store.requestedWork = []

        // Its bay is spoken for from the moment it starts. Drawn free, the panel would
        // stand a row that is launching next to the empty slot it is launching into —
        // one row more than the cap allows. (Raised after the offers above: with room
        // to spare they would spawn rather than queue. Re-pinned too — every offer
        // re-measures, and the `ps` scan behind that is the developer's own machine.)
        store.autoTaskLimit = 3
        store.pinAutoTasksMeasured(1)
        check("one agent up under a cap of three leaves two bays", store.freeAutoSlots == 2)
        store.beginStarting(store.queuedTasks[0])
        check("…and a task starting takes one of them", store.freeAutoSlots == 1)
        store.endStarting(key("review-req", 4))

        // The `ps` count and the rows are each a lower bound on what is running, and a
        // starting task is outside BOTH — nothing has registered its spawn anywhere. So
        // it is added to the higher of them rather than counted among them: one agent
        // alive with no row behind it (the applet restart the measurement is there for)
        // is enough to put `ps` ahead, and folded in there the starting task would
        // vanish into the same number and hand its bay back as free.
        store.pinAutoTasksMeasured(2)
        check("a `ps` count ahead of the rows is what the bays are drawn from",
              store.freeAutoSlots == 1)
        let unrowed = store.queuedTasks[0]
        store.beginStarting(unrowed)
        check("…and a task starting takes one on top of it, not one of it",
              store.freeAutoSlots == 0)
        store.endStarting(unrowed.id)

        // The whole click, honestly. #7 is queued, and by the time the operator gets to
        // it an agent is already on that PR: the dispatch is refused, and a refusal
        // that left its row starting would be a task spinning at a spawn that will
        // never answer.
        store.autoTaskLimit = 1
        _ = await offer(job(7))
        store.commitQueue()
        check("#7 is queued", store.queuedTasks.map(\.id) == [key("review-req", 7)])
        bookAgent(7, label: "Auto · Review-req · #7")
        await store.executeQueuedTask(key("review-req", 7))
        check("a refused start leaves no row spinning behind it",
              store.startingTasks.isEmpty && store.queuedTasks.isEmpty)
        check("…and says why nothing opened",
              store.error?.contains("already on this PR") == true)
        store.error = nil
    }

    func drainRefresh() async {
        // 12. The refresh the drain makes before it starts anything. A queued task
        //    carries the verdict of the poll that staged it, and by the time a bay
        //    frees an agent working the same branch has been and gone — so the list is
        //    re-checked against THIS cycle's fetch, and work already done leaves it
        //    instead of spawning. (At capacity throughout, so the drain refreshes and
        //    then returns without starting anything.)
        store.autoTaskLimit = 1
        store.prAutofixEnabled = true
        store.reviewRequestsEnabled = true
        bookAgent(1)
        _ = await offer(job(21, action: "conflicts", label: "Resolve · #21",
                            counter: .conflicts))
        _ = await offer(job(22, action: "conflicts", label: "Resolve · #22",
                            counter: .conflicts))
        _ = await offer(job(23))
        store.commitQueue()
        check("three tasks queued, two of them conflict fixes",
              store.queuedTasks.map(\.id)
                  == [key("review-req", 23), key("conflicts", 21), key("conflicts", 22)])
        func snap(_ number: Int, mergeable: String, iOwe: Int = 0) -> PRSnapshot {
            PRSnapshot(number: number, title: "t",
                       url: "https://github.com/software-mansion/argent/pull/\(number)",
                       isDraft: false, mergeable: mergeable, reviewDecision: "",
                       threadsUnresolved: 0, threadsIOwe: iOwe, headSha: "")
        }
        // #21 is still conflicting; #22 came out of conflict while it waited.
        await store.drainQueuedTasks(snaps: [snap(21, mergeable: "CONFLICTING"),
                                             snap(22, mergeable: "MERGEABLE")],
                                     closed: [])
        check("a conflict fix the branch no longer needs leaves the list",
              store.queuedTasks.map(\.id) == [key("review-req", 23), key("conflicts", 21)])
        check("…and one it still needs keeps its place",
              store.queuedTasks.contains { $0.id == key("conflicts", 21) })
        // A review requested of me is not in that fetch at all. Read as answered, every
        // review request on the panel would vanish the first time the drain ran.
        check("a review request is not retired by a fetch that cannot see it",
              store.queuedTasks.contains { $0.id == key("review-req", 23) })
        // What does retire it is its PR leaving the open state — the one answer that
        // reaches a verb the my-PRs fetch cannot speak for. #21 stays: it is the
        // arrangement, not the closure, that decides the rest of the list.
        await store.drainQueuedTasks(snaps: [snap(21, mergeable: "CONFLICTING")],
                                     closed: ["software-mansion/argent#23"])
        check("…and one whose PR has closed leaves the list all the same",
              store.queuedTasks.map(\.id) == [key("conflicts", 21)])
        emptyBook()
        store.queuedTasks = []
    }

    func operatorSweeps() async {
        // 14. The work asked for. A whose-PRs sweep is queued one PR at a time — and a
        //    Fix-issues scope one ISSUE at a time — rather than handed to a single agent,
        //    and like every ask these are queued tasks nothing on GitHub would
        //    re-offer, so the list that remembers the ask has to survive a commit and
        //    the dispatch that answers one has to take it off. (Seeded empty: a headless
        //    Store reads the operator's real list, and a developer mid-sweep would
        //    otherwise fail every count below.)
        //
        //    The band, the key and the arrangement are pinned in DiplomatCoreSmoke; what
        //    is here is the wiring those rules hang off.
        store.requestedWork = []
        store.queuedTasks = []
        func openPR(_ number: Int, author: String = "alice", draft: Bool = true) -> OpenPR {
            OpenPR(number: number, title: "PR \(number)",
                   url: "https://github.com/software-mansion/argent/pull/\(number)",
                   isDraft: draft, author: author, createdAt: Date(),
                   readyForReviewAt: nil, files: [], reviewDecision: nil, reviewThreads: [])
        }
        store.prs = [openPR(31), openPR(32), openPR(33, draft: false), openPR(34, author: "bob")]
        sweep = ReviewConfig(depth: "deep", target: .mine, me: "alice",
                             includeDrafts: true, includeReady: false)
        let fanOut = store.requestReviewSweep(sweep)
        check("a sweep queues one review per PR in scope, not one agent for all",
              fanOut.queued == 2 && fanOut.already == 0
                  && store.queuedTasks.map(\.id) == [key("review", 31), key("review", 32)])
        check("…each scoped to its own PR",
              store.queuedTasks.map(\.job.prNumber) == [31, 32])
        check("…owned by no monitor, so no toggle pauses it and no counter counts it",
              store.queuedTasks.allSatisfy {
                  $0.job.counter == nil && $0.job.ledgerKey.isEmpty && !store.isPaused($0.job.counter)
              })
        check("…and labelled as the operator's own, not as a monitor's find",
              store.queuedTasks.first.map {
                  AgentDispatchGate.label(source: .auto, core: $0.job.label,
                                          attemptNumber: $0.attemptNumber,
                                          requested: $0.job.requested)
              } == "Review · #31 · deep")
        check("…whose ban refusal says sweeping again re-asks for it, also once read back "
              + "after a restart",
              store.queuedTasks.map { Store.banRemedy($0.job) }
                  == Array(repeating: "the ask is dropped, sweep again to re-queue it", count: 2)
                  && Store.decodeRequestedWork(try? JSONEncoder().encode(store.requestedWork),
                                               configured: "").map(\.swept) == [true, true])

        // Sweeping again over an overlapping scope adds only what is new: the queue is
        // keyed by PR, so a second ask would be one row that dispatches twice.
        var wider = sweep
        wider.includeReady = true
        let again = store.requestReviewSweep(wider)
        check("a second sweep asks only for what is not already queued",
              again.queued == 1 && again.already == 2)

        // Nothing on GitHub says a PR was swept, so the ask itself is what re-offers
        // these — a commit built from the monitors alone would empty the panel of them.
        store.offerRequestedWork()
        store.commitQueue()
        check("a poll re-offers every ask nothing has started",
              store.queuedTasks.map(\.id) == [key("review", 31), key("review", 32), key("review", 33)])

        // …and the band puts them behind what GitHub is already owed, ahead of the
        // conflict fix another agent's run may make unnecessary. Back over the cap
        // first: a sweep queues without asking it, but a monitor's find reaches the
        // queue only by being refused, and the section above left the bay free.
        emptyBook()
        bookAgent(1)
        _ = await offer(job(35))
        _ = await offer(job(36, action: "conflicts", label: "Resolve · #36",
                            counter: .conflicts))
        store.offerRequestedWork()
        store.commitQueue()
        check("a requested review waits behind a monitor's find and ahead of a conflict fix",
              store.queuedTasks.map(\.id)
                  == [key("review-req", 35), key("review", 31), key("review", 32),
                      key("review", 33), key("conflicts", 36)])

        // Cancel is the way out of an ask the sweep should never have caught — nothing
        // GitHub does retires one while its PR is open, so a mis-aimed sweep would
        // otherwise be a day of agents nobody can call off.
        store.cancelRequestedWork(key("review", 32))
        store.offerRequestedWork()
        store.commitQueue()
        check("a cancelled ask does not come back on the next poll",
              store.requestedWork.map(\.number) == [31, 33]
                  && !store.queuedTasks.contains { $0.id == key("review", 32) })
        // Cancel refuses a row no ask stands behind. The monitor's find has to be
        // offered again to be in the queue at all: the commit above rebuilt it from
        // that cycle's offers, and that cycle offered only the asks.
        _ = await offer(job(35))
        store.offerRequestedWork()
        store.commitQueue()
        store.cancelRequestedWork(key("review-req", 35))
        check("…and a monitor's row is not cancellable at all",
              store.queuedTasks.contains { $0.id == key("review-req", 35) })

        // The other way out, and the only one nobody pressed: #33 landed while it
        // waited. The ask has to go with the row — the row is rebuilt from the ask on
        // every poll, so a list that kept it would offer the same review straight back.
        // (Still at capacity, so the drain sweeps and then returns without spawning.)
        await store.drainQueuedTasks(snaps: [], closed: ["software-mansion/argent#33"])
        check("a swept PR that landed before its turn takes its ask with it",
              store.requestedWork.map(\.number) == [31]
                  && !store.queuedTasks.contains { $0.id == key("review", 33) })
        store.offerRequestedWork()
        store.commitQueue()
        check("…so the next poll has nothing left to offer for it",
              !store.queuedTasks.contains { $0.id == key("review", 33) })

        // The dispatch is what answers an ask. #31's PR gains an agent, so the dispatch
        // is refused and the ask stands; a refusal that dropped it would silently
        // abandon the review.
        bookAgent(31)
        await store.executeQueuedTask(key("review", 31))
        check("an ask refused because the PR is busy is still asked for",
              store.requestedWork.map(\.number) == [31])
        store.error = nil
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
    }

    func fixIssuesScope() {
        // 15. A Fix-issues scope is the same fan-out over the other numbering space.
        //    What is worth pinning here is that the two never collide: issue #31 and
        //    PR #31 are unrelated work, and only the queue verb says which a row is.
        func openIssue(_ number: Int, author: String = "alice",
                       assignees: [String] = []) -> OpenIssue {
            OpenIssue(number: number, title: "issue \(number)",
                      url: "https://github.com/software-mansion/argent/issues/\(number)",
                      author: author, authorAssociation: "MEMBER", createdAt: Date(),
                      updatedAt: Date(), commentCount: 0, assignees: assignees,
                      labels: [], memberResponded: false)
        }
        store.issues = [openIssue(31), openIssue(41), openIssue(42, assignees: ["bob"])]
        let issueFanOut = store.requestIssueSweep(IssueConfig(depth: "deep", me: "alice"))
        check("a scope queues one fix per unclaimed issue, not one agent for all",
              issueFanOut.queued == 2 && issueFanOut.already == 0
                  && store.queuedTasks.map(\.id) == [key("issues", 31), key("issues", 41)])
        check("…each labelled as the operator's own fix of that one issue",
              store.queuedTasks.map(\.job.label) == ["Issues · #31 · deep",
                                                     "Issues · #41 · deep"]
                  && store.queuedTasks.allSatisfy(\.job.requested))
        check("…whose ban refusal says sweeping again re-asks for it",
              store.queuedTasks.map { Store.banRemedy($0.job) }
                  == Array(repeating: "the ask is dropped, sweep again to re-queue it", count: 2))
        check("…and none of them PR-scoped, so issue #31 cannot dedup against PR #31, each "
              + "carrying its issue's link: \(store.queuedTasks.map(\.job.prURL))",
              store.queuedTasks.allSatisfy { $0.job.prNumber == nil && $0.job.item == nil }
                  && store.queuedTasks.map(\.job.prURL) == [31, 41].map {
                      "https://github.com/software-mansion/argent/issues/\($0)"
                  })

        // The two asks live in one list, told apart by their key alone — so a review of
        // PR #31 queued alongside is a second row, and cancelling one leaves the other.
        _ = store.requestReviewSweep(ReviewConfig(depth: "deep", target: .mine, me: "alice",
                                                  includeDrafts: true, includeReady: false))
        check("a review of the PR with the same number is a row of its own",
              store.requestedWork.map(\.key).sorted()
                  == [key("issues", 31), key("issues", 41), key("review", 31), key("review", 32)])
        store.cancelRequestedWork(key("issues", 31))
        check("…and cancelling the fix leaves the review of that number standing",
              store.requestedWork.map(\.key).sorted()
                  == [key("issues", 41), key("review", 31), key("review", 32)])
        store.requestedWork = []
        store.queuedTasks = []
        store.issues = []
        store.prs = []
    }

    func settleOverlap() async {
        // 16. Settles do not overlap: the tick is a suspension point, and a settle
        //     arriving across it would retire the same finished run again. The display
        //     refresh yields to one under way; every other caller waits for it. The
        //     first settle is held past its tick, so what the refresh meets is under way
        //     by construction: a yield to the scheduler does not order two tasks.
        emptyBook()
        let over = AgentRegistry.createRun(
            AgentState.RunRecord(
                runID: AgentRegistry.newRunID(now: Date().timeIntervalSince1970),
                dispatchedAt: Date().timeIntervalSince1970 - 600, prNumber: 21,
                prURL: "https://github.com/software-mansion/argent/pull/21",
                kind: "review", label: "Auto · Review · #21",
                source: AgentDispatchGate.Source.auto.rawValue, pid: 4242),
            prompt: "")!
        let reached = Latch(), released = Latch(), raced = Latch()
        Store.settleGate = {
            if reached.isOpen { raced.open() } else { reached.open() }
            await released.wait()
        }
        let settle = Task { await store.settleAgents() }
        await reached.wait()
        // Through a task with a deadline: a refresh that waits behind the settle instead
        // of yielding to it is a failure here, not a hang.
        let refreshed = Latch()
        Task { await store.refreshAutoTaskCount(); refreshed.open() }
        let yielded = await refreshed.opened(within: 2)
        check("a display refresh yields to the settle under way",
              yielded && AgentRegistry.load().map(\.runID) == [over.runID])
        // The gate is still up, so a second settle that ticked past the first would
        // reach it.
        let second = Task { await store.settleAgents() }
        let overlapped = await raced.opened(within: 2)
        check("a settle arriving while one is under way does not tick until it ends", !overlapped)
        Store.settleGate = nil
        released.open()
        _ = await (settle.value, second.value)
        let retired = AuditLog.read().filter {
            $0.action == "retire" && $0.detail.hasPrefix("Auto · Review · #21")
        }
        check("a settle arriving while one is under way waits, so a finished run is retired once",
              retired.count == 1 && AgentRegistry.load().isEmpty)
    }

    func bookWriteBack() async {
        // 17. The write-back merges into the book on disk rather than replacing it with
        //     the tick's copy. A spawn that registered while the tick resolved is in the
        //     book and not in the copy, so the copy written back is an agent nothing
        //     counts: a bay of the cap the machine can spend twice.
        bookAgent(21)
        let ticked = Latch(), written = Latch()
        Store.settleGate = { ticked.open(); await written.wait() }
        let across = Task { await store.settleAgents() }
        await ticked.wait()
        bookAgent(22)
        Store.settleGate = nil
        written.open()
        await across.value
        check("a run registered while the tick resolved is in the book after the write-back",
              AgentRegistry.load().compactMap(\.prNumber) == [21, 22])
    }

    func autoReviewAllowlist() async {
        // 18. The auto-review allowlist, from the line the operator types to the verdict
        //    the gate returns — the setting is blank for every other section here, and
        //    that state is what those sections rest on.
        //
        //    Every offer below is over the cap, so `.atCapacity` is what "the list did
        //    not hold this" looks like: the two verdicts are what tell the author test
        //    apart from the bay test, and the allowlist outranking capacity is what
        //    makes them distinguishable at all.
        emptyBook()
        bookAgent(1)
        store.autoTaskLimit = 1
        store.queuedTasks = []
        check("a blank list holds nobody — an unknown author is refused for the bay",
              await offer(job(51, author: "bob")) == .atCapacity)
        // Blank is everyone, and blank is what an applet that has never seen this row
        // reads — the default lives in the defaults load, not in the property, so it
        // takes a Store built with the key absent to pin it.
        let storedRaw = UserDefaults.standard.string(forKey: "reviewAllowlistRaw")
        UserDefaults.standard.removeObject(forKey: "reviewAllowlistRaw")
        check("an applet that has never seen the setting reviews everyone",
              Store().reviewAllowlist.isEmpty)
        if let storedRaw { UserDefaults.standard.set(storedRaw, forKey: "reviewAllowlistRaw") }

        store.reviewAllowlistRaw = "alice, @carol"
        check("with a list set, an author outside it is held for the list instead",
              await offer(job(52, author: "bob")) == .notAllowed)
        check("…and one on it is still only ever held for the bay",
              await offer(job(53, author: "ALICE")) == .atCapacity)
        check("…including through the @ the operator may have typed",
              await offer(job(54, author: "carol")) == .atCapacity)
        // The counter is the whole test. The list speaks for the review monitor's finds
        // and nothing else, so the same author's conflict fix runs — and so does a
        // sweep, which an `source == .auto` test would wrongly have caught.
        check("a conflict fix by an unlisted author is not the list's to hold",
              await offer(job(55, action: "conflicts", label: "Resolve · #55",
                              author: "bob", counter: .conflicts)) == .atCapacity)
        check("…nor is work no monitor owns",
              await offer(job(56, action: AgentTaskQueue.reviewAction, label: "Review · #56",
                              author: "bob", counter: nil)) == .atCapacity)
        // A held find is dropped, not queued: nothing re-offers it while the list
        // stands, so a row would promise an "execute now" the gate refuses again.
        store.commitQueue()
        check("the held find left no row behind it",
              !store.queuedTasks.contains { $0.id == key("review-req", 52) })
        store.reviewAllowlistRaw = ""
        store.queuedTasks = []
        emptyBook()
    }

    func unansweredRuns() async {
        // 19. A finished run is a finished task only if its agent answered. One whose
        //     transcript holds its prompt and then an interrupt spent nothing and did
        //     nothing, so retiring it leaves its ledger entry open. Twin of
        //     test_telemetry.py's never-answered test.
        claude = feed.appendingPathComponent("claude")
        setenv("DIPLOMAT_CLAUDE_DIR", claude.path, 1)
        func transcript(_ name: String, _ records: [String]) {
            let file = claude.appendingPathComponent("projects/q/\(name)")
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? (records.joined(separator: "\n") + "\n")
                .write(to: file, atomically: true, encoding: .utf8)
        }
        /// One content block of an assistant message, carrying the whole message's usage.
        func block(_ id: String, _ tokens: Int) -> String {
            #"{"type":"assistant","cwd":"/x","message":{"id":"\#(id)","usage":{"input_tokens":\#(tokens),"output_tokens":0,"cache_creation_input_tokens":0}}}"#
        }
        transcript("cut.jsonl", [#"{"type":"user","message":{"content":"price #31"}}"#,
                                 #"{"type":"user","message":{"content":"[Request interrupted by user]"}}"#])
        transcript("ran.jsonl", [#"{"type":"user","message":{"content":"price #32"}}"#,
                                 #"{"type":"assistant","cwd":"/x","message":{"usage":{"input_tokens":700,"output_tokens":0,"cache_creation_input_tokens":0}}}"#])
        transcript("swarm.jsonl", [#"{"type":"user","message":{"content":"price #33"}}"#,
                                   block("m1", 700), block("m1", 700)])
        transcript("swarm/subagents/agent-a.jsonl", [block("m2", 8), block("m2", 300)])
        transcript("swarm/subagents/workflows/wf/agent-b.jsonl", [block("m3", 50)])
        for n in [31, 32, 33] {
            AgentRegistry.createRun(
                AgentState.RunRecord(
                    runID: AgentRegistry.newRunID(now: Date().timeIntervalSince1970),
                    dispatchedAt: Date().timeIntervalSince1970 - 600, prNumber: n,
                    kind: "review", label: "Auto · Review · #\(n)",
                    ledgerKey: "review:q#\(n)@aa", pid: 4242),
                prompt: "price #\(n)")
        }
        _ = await store.settleAgents()
        let settled = Dictionary(TelemetryLog.load().tasks.map { ($0.key, $0) },
                                 uniquingKeysWith: { a, _ in a })
        check("a retired run whose agent never answered is not a finished task",
              AgentRegistry.load().isEmpty && settled["review:q#31@aa"] == nil)
        check("…while one that answered is, priced from its transcript",
              settled["review:q#32@aa"]?.tokens == 700)
        check("…each message once, and its subagents' transcripts with it",
              settled["review:q#33@aa"]?.tokens == 1050)
        func spent() -> Double { let t = UsageScan.totals(); return t.repo + t.other }
        let seeded = spent()
        transcript("live.jsonl", [block("m4", 300)])
        let oneBlock = spent(), unchanged = spent()
        transcript("live.jsonl", [block("m4", 300), block("m4", 300), block("m5", 40)])
        let moreBlocks = spent()
        transcript("live.jsonl", [block("m5", 42)])
        check("a message split across scans is counted once",
              oneBlock - seeded == 300 && unchanged == oneBlock && moreBlocks - oneBlock == 40)
        check("…and a truncated transcript forgets the message it ended on",
              spent() - moreBlocks == 42)
        unsetenv("DIPLOMAT_CLAUDE_DIR")
    }

    func pollForwarding() async {
        // 20. A freed bay, or an ask, brings the next poll forward: the queue drains only
        //     at the top of one. Never sooner than the floor after the last poll started,
        //     and one poll for every bay that frees while it waits. ↻ too, floor or not.
        //     `gh` is a stand-in that logs each call and names no login, so a poll stops
        //     at its viewer read and every line it logs is one poll. From the sixth poll
        //     on it answers half a second late, as a loaded runner's `gh` does, so a poll
        //     outlives the check that saw it start.
        let ghLog = feed.appendingPathComponent("gh.log")
        let ghStub = feed.appendingPathComponent("gh")
        let ghHold = feed.appendingPathComponent("gh.hold")
        try? "#!/bin/sh\necho call >> '\(ghLog.path)'\nwhile [ -e '\(ghHold.path)' ]; do sleep 0.05; done\n[ $(wc -l < '\(ghLog.path)') -lt 6 ] || sleep 0.5\necho '{\"data\":{\"viewer\":{\"login\":\"\"}}}'\n"
            .write(to: ghStub, atomically: true, encoding: .utf8)
        chmod(ghStub.path, 0o755)
        realGH = ProcessInfo.processInfo.environment["DIPLOMAT_GH"]
        setenv("DIPLOMAT_GH", ghStub.path, 1)
        func polls() -> Int {
            ((try? String(contentsOf: ghLog, encoding: .utf8)) ?? "")
                .split(separator: "\n").count
        }
        /// When the poll count reached `n`, or nil if it had not inside `seconds`.
        func pollNumber(_ n: Int, within seconds: Double) async -> Date? {
            let deadline = Date().addingTimeInterval(seconds)
            while polls() < n, Date() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return polls() >= n ? Date() : nil
        }
        func ask(_ number: Int) {
            store.requestOne(Store.RequestedWork(
                number: number, url: "https://github.com/software-mansion/argent/pull/\(number)",
                author: "", config: .review(sweep.forPR(number))))
        }
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        store.usernameOverride = ""
        store.queueAutoRun = true
        store.autoTaskLimit = 3
        let floor: TimeInterval = 3
        store.earlyPollFloor = floor
        store.pollsEarly = true
        for n in 61...63 { bookAgent(n) }
        _ = await store.settleAgents()
        ask(64)
        check("an ask with no bay free brings no poll forward",
              await pollNumber(1, within: 1) == nil)

        /// Frees the three bays, one settle each, while poll `n` is held at its viewer read,
        /// so all three free while the poll they bring forward waits, however long the
        /// settles take. Returns when the held poll has ended.
        func freeBays(holdingPoll n: Int) async -> Date {
            FileManager.default.createFile(atPath: ghHold.path, contents: nil)
            let held = Task { await store.runAutofixPollOnce() }
            _ = await pollNumber(n, within: floor)
            // Each agent ends the way a real one does - its process gone, past the spawn
            // grace - and is retired by the settle that sees it.
            for _ in 61...63 {
                guard let run = AgentRegistry.load().first(where: { $0.pid == nil }) else { break }
                AgentRegistry.update {
                    $0.map { r in
                        guard r.runID == run.runID else { return r }
                        var gone = r
                        gone.pid = 4242
                        gone.dispatchedAt -= 600
                        return gone
                    }
                }
                _ = await store.settleAgents()
            }
            try? FileManager.default.removeItem(at: ghHold)
            await held.value
            return Date()
        }
        let started = Date()
        let heldEnded = await freeBays(holdingPoll: 1)
        check("three bays freed and their runs retired",
              AgentRegistry.load().isEmpty && store.autoTasksMeasured == 0)
        let early = await pollNumber(2, within: floor + 3)
        check("a freed bay brings the next poll forward to the floor",
              early.map { $0.timeIntervalSince(started) >= floor } == true)
        // Or to the held poll's end, where the settles outlast the floor.
        let due = max(started.addingTimeInterval(floor), heldEnded)
        check("…not to the loop's interval",
              early.map { $0.timeIntervalSince(due) < 3 } == true)
        check("three bays freed while it waited are one poll, not three",
              await pollNumber(3, within: 2 * floor + 1) == nil)
        let tick = Date().addingTimeInterval(store.secondsUntilPoll(gap: store.autofixPollInterval))
        check("the loop's next tick is an interval after that poll, not after the one before",
              early.map { abs(tick.timeIntervalSince($0) - store.autofixPollInterval) < 1 } == true)

        // A loaded machine's settles outlast the floor.
        for n in 61...63 { bookAgent(n) }
        _ = await store.settleAgents()
        Store.settleGate = { try? await Task.sleep(nanoseconds: UInt64(floor / 2 * 1_000_000_000)) }
        _ = await freeBays(holdingPoll: 3)
        Store.settleGate = nil
        let slowEarly = await pollNumber(4, within: floor + 3)
        let slowSecond = await pollNumber(5, within: floor + 1)
        check("three bays freed while it waited are one poll even when their settles outlast the floor",
              AgentRegistry.load().isEmpty && slowEarly != nil && slowSecond == nil)

        // The ask arriving with room is the other trigger. The last poll started over a
        // floor ago, so nothing holds it.
        let asked = Date()
        ask(65)
        let forAsk = await pollNumber(5, within: 2)
        check("an ask with a bay free brings the next poll forward",
              forAsk.map { $0.timeIntervalSince(asked) < 2 } == true)

        // So is the operator raising the cap over a machine that is full.
        bookAgent(66)
        _ = await store.settleAgents()
        store.autoTaskLimit = 1
        ask(67)
        let raised = Date()
        store.autoTaskLimit = 2
        let forLimit = await pollNumber(6, within: floor + 2)
        check("a raised cap brings the next poll forward",
              forLimit.map { $0.timeIntervalSince(raised) < floor + 2 } == true)

        // ↻ waits for no floor: the sixth poll started under one ago, and is still running.
        store.earlyPollFloor = 10
        let pressed = Date()
        store.pollByHand()
        let byHand = await pollNumber(7, within: 6)
        check("↻ brings the next poll forward to the end of the one running, not to the floor",
              byHand.map { $0.timeIntervalSince(pressed) < 5 } == true)
        // It waits that one out rather than bouncing off it: it may have read the forge
        // before the ask ↻ is for.
        while store.secondsUntilPoll(gap: 0) > 0 { try? await Task.sleep(nanoseconds: 50_000_000) }
        FileManager.default.createFile(atPath: ghHold.path, contents: nil)
        let heldAtPress = Task { await store.runAutofixPollOnce() }
        _ = await pollNumber(8, within: floor)
        // Apart, or two waiters would wake together and one bounce off the other's poll.
        store.pollByHand()
        try? await Task.sleep(nanoseconds: 500_000_000)
        store.pollByHand()
        try? FileManager.default.removeItem(at: ghHold)
        await heldAtPress.value
        check("↻ during a poll polls again after it",
              await pollNumber(9, within: 3) != nil)
        check("…once for two presses", await pollNumber(10, within: 3) == nil)

        store.pollsEarly = false
        // Its last poll would otherwise run on into the next section's roots and `gh`.
        while store.secondsUntilPoll(gap: 0) > 0 { try? await Task.sleep(nanoseconds: 50_000_000) }
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }
    }

    func multipleRoots() async {
        // 21. Two repo roots. One poll reads both, and the same number in each is two
        //     pieces of work: two queue rows, two ledger entries, each run in its own
        //     checkout. `gh` is a stand-in answering per repo: one PR number conflicting in both,
        //     and another one's review asked in both.
        rootA = PRRef.LocalRepo(owner: "o1", repo: "alpha", path: feed.appendingPathComponent("alpha").path)
        rootB = PRRef.LocalRepo(owner: "o2", repo: "beta", path: feed.appendingPathComponent("beta").path)
        store.pinRoots([rootA, rootB])
        store.selectedRepo = ""
        let multiLog = feed.appendingPathComponent("gh-multi.log")
        let multiStub = feed.appendingPathComponent("gh-multi")
        func monitorPR(_ slug: String, _ sha: String) -> String {
            #"{"data":{"search":{"nodes":[{"number":90007,"title":"t","url":"https://github.com/\#(slug)/pull/90007","isDraft":false,"mergeable":"CONFLICTING","reviewDecision":"","headRefOid":"\#(sha)","reviewThreads":{"nodes":[]}}]}}}"#
        }
        func requested(_ slug: String, _ sha: String) -> String {
            #"{"data":{"search":{"nodes":[{"number":90005,"title":"t","url":"https://github.com/\#(slug)/pull/90005","author":{"login":"qt-outsider"},"authorAssociation":"NONE","headRefOid":"\#(sha)"}]}}}"#
        }
        none = #"{"data":{"search":{"nodes":[]}}}"#
        let stubScript = """
            #!/bin/sh
            echo "$*" | grep -o 'q=repo:[^ ]* [^ ]*' >> '\(multiLog.path)'
            case "$*" in
              *"q=repo:o1/alpha author:"*) echo '\(monitorPR("o1/alpha", "a7"))' ;;
              *"q=repo:o2/beta author:"*) echo '\(monitorPR("o2/beta", "b7"))' ;;
              *"q=repo:o1/alpha review-requested:"*) echo '\(requested("o1/alpha", "a5"))' ;;
              *"q=repo:o2/beta review-requested:"*) echo '\(requested("o2/beta", "b5"))' ;;
              *"is:closed"*) echo '\(none)' ;;
              *) echo '{"data":{"viewer":{"login":"alice"}}}' ;;
            esac
            """
        try? stubScript.write(to: multiStub, atomically: true, encoding: .utf8)
        chmod(multiStub.path, 0o755)
        setenv("DIPLOMAT_GH", multiStub.path, 1)
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        store.usernameOverride = "alice"
        store.autoTaskLimit = 1
        bookAgent(90, ahead: 86_400)
        _ = await store.settleAgents()
        await store.runAutofixPollOnce()
        let multiAsked = ((try? String(contentsOf: multiLog, encoding: .utf8)) ?? "")
        check("one poll asks every root for my PRs, closed PRs and review requests",
              multiAsked.split(separator: "\n").map(String.init).sorted()
                  == ["o1/alpha author:alice", "o2/beta author:alice",
                      "o1/alpha is:pr", "o2/beta is:pr",
                      "o1/alpha review-requested:alice", "o2/beta review-requested:alice"]
                      .map { "q=repo:" + $0 }.sorted())
        let rows = Dictionary(store.queuedTasks.map { ($0.id, $0.job) },
                              uniquingKeysWith: { a, _ in a })
        let conflictA = AgentTaskQueue.key(auditAction: "conflicts", item: "o1/alpha#90007")
        let conflictB = AgentTaskQueue.key(auditAction: "conflicts", item: "o2/beta#90007")
        let reviewA = AgentTaskQueue.key(auditAction: "review-req", item: "o1/alpha#90005")
        let reviewB = AgentTaskQueue.key(auditAction: "review-req", item: "o2/beta#90005")
        check("the same number in two roots is two queued rows per verb",
              Set(rows.keys) == [conflictA, conflictB, reviewA, reviewB])
        check("…each working in its own root's checkout",
              rows[conflictA]?.directory == rootA.path && rows[conflictB]?.directory == rootB.path
                  && rows[reviewA]?.directory == rootA.path && rows[reviewB]?.directory == rootB.path)
        check("…its prompt aimed at that root's repo",
              rows[conflictB]?.prompt.contains("o2/beta") == true
                  && rows[conflictB]?.prompt.contains("o1/alpha") == false)
        check("…and labelled with the repo, there being more than one root",
              rows[conflictA]?.label == "Resolve · alpha#90007" && rows[conflictB]?.label == "Resolve · beta#90007")
        let pending = Set(TelemetryLog.load().tasks
            .filter { $0.queuedAt != nil && $0.clearedAt == nil }.map(\.key))
        let owedKeys = [
            AutofixWork.ledgerKey(kind: AutofixWork.kindConflicts,
                                  prURL: "https://github.com/o1/alpha/pull/90007", headSha: "a7"),
            AutofixWork.ledgerKey(kind: AutofixWork.kindConflicts,
                                  prURL: "https://github.com/o2/beta/pull/90007", headSha: "b7"),
            AutofixWork.ledgerKey(kind: AutofixWork.kindReviewReq,
                                  prURL: "https://github.com/o1/alpha/pull/90005", headSha: "a5"),
            AutofixWork.ledgerKey(kind: AutofixWork.kindReviewReq,
                                  prURL: "https://github.com/o2/beta/pull/90005", headSha: "b5"),
        ]
        check("the ledger holds every root's owed work, none cleared by another root's read",
              owedKeys.allSatisfy { pending.contains($0) })
        store.queuedTasks = []
        emptyBook()
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }
    }

    func askRehoming() {
        // 23. An ask is re-homed from its repo each time it is offered, and dropped (said
        //     in the feed) once that repo is no longer a root.
        var rootSweep = ReviewConfig(depth: "deep", target: .mine, me: "alice",
                                     includeDrafts: true, includeReady: false)
        rootSweep.home = rootB
        store.requestOne(Store.RequestedWork(number: 9, url: "https://github.com/o2/beta/pull/9",
                                             author: "", config: .review(rootSweep.forPR(9))))
        rootSweep.home = rootA
        store.requestOne(Store.RequestedWork(number: 9, url: "https://github.com/o1/alpha/pull/9",
                                             author: "", config: .review(rootSweep.forPR(9))))
        let askA = AgentTaskQueue.key(auditAction: "review", item: "o1/alpha#9")
        let askB = AgentTaskQueue.key(auditAction: "review", item: "o2/beta#9")
        check("an ask on each root's #9 is a row of its own, working in that root",
              store.queuedTasks.map(\.id).sorted() == [askA, askB]
                  && store.queuedTasks.first { $0.id == askB }?.job.directory == rootB.path)
        store.pinRoots([rootA], complete: false)
        store.offerRequestedWork()
        store.commitQueue()
        check("while a root path fails to resolve, an ask in a repo missing from the roots "
              + "is kept but not offered",
              store.requestedWork.map(\.key).sorted() == [askA, askB].sorted()
                  && store.queuedTasks.map(\.id) == [askA])
        store.pinRoots([rootA])
        store.offerRequestedWork()
        let feedText = (try? String(contentsOf: feed.appendingPathComponent("audit.jsonl"),
                                    encoding: .utf8))?
            .replacingOccurrences(of: "\\/", with: "/") ?? ""
        check("removing a root drops its asks and keeps the others'",
              store.requestedWork.map(\.key) == [askA])
        check("…and says so in the feed",
              feedText.contains(" - o2/beta is no longer a repo root, not run"))
        store.pinRoots([rootA, rootB])
        store.requestedWork = []
        store.queuedTasks = []
    }

    func glabAnswers(_ s: String) {
        try? s.write(to: feed.appendingPathComponent("glab-out"), atomically: true, encoding: .utf8)
    }

    func gitLabRoots() async {
        // 24a. "Me" in a GitLab root: glab's user on its host, cached only once read.
        let glabStub = feed.appendingPathComponent("glab")
        let glabCalls = feed.appendingPathComponent("glab-calls")
        // A merge-status recheck answers from glab-rest, logging its path; the rest from glab-out.
        try? ("#!/bin/sh\necho x >> '\(glabCalls.path)'\n"
              + "case \"$*\" in *with_merge_status_recheck*) echo \"$3 $4\" >> '\(feed.path)/glab-rechecks'\n"
              + "  cat '\(feed.path)/glab-rest'; exit \"$(cat '\(feed.path)/glab-rest-code')\" ;; esac\n"
              + "printf '%s\\n' \"$@\" > '\(feed.path)/glab-argv'\n"
              + "cat '\(feed.path)/glab-out'\nexit 0\n")
            .write(to: glabStub, atomically: true, encoding: .utf8)
        chmod(glabStub.path, 0o755)
        setenv("DIPLOMAT_GLAB", glabStub.path, 1)
        func glabCallCount() -> Int {
            ((try? String(contentsOf: glabCalls, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        func meIn(_ root: PRRef.LocalRepo) async -> String {
            do { return try await store.me(for: root) }
            catch { return "error: \((error as? LocalizedError)?.errorDescription ?? "\(error)")" }
        }
        glabAnswers(#"{"data":{"currentUser":null}}"#)
        let onGitLab = PRRef.LocalRepo(owner: "g/sub", repo: "p", path: "", host: "gitlab.example.com")
        let signedOut = await meIn(onGitLab)
        check("a GitLab host glab is not signed in to has no me: \(signedOut)",
              signedOut == "error: not signed in to gitlab.example.com"
                && store.knownMe(for: onGitLab).isEmpty)
        glabAnswers(#"{"data":{"currentUser":{"username":"gl-me"}}}"#)
        let glFirst = await meIn(onGitLab)
        let glSecond = await meIn(PRRef.LocalRepo(owner: "x", repo: "y", path: "", host: "gitlab.example.com"))
        check("…once signed in, glab's user, asked once per host: \(glFirst) \(glabCallCount())",
              glFirst == "gl-me" && glSecond == "gl-me" && glabCallCount() == 2
                && store.knownMe(for: onGitLab) == "gl-me")
        let overrideBefore = store.usernameOverride
        store.usernameOverride = "alice"
        check("…while a GitHub root's me stays the GitHub one",
              await meIn(rootA) == "alice" && store.knownMe(for: rootA) == "alice"
                && store.knownMe(for: nil) == "alice")
        // A link to a GitLab item from the GitHub root shown runs as glab's user; a sweep as
        // the shown root's me.
        let rootsBefore = store.roots
        store.pinRoots([rootA, onGitLab])
        let mrLink = "https://gitlab.example.com/g/sub/p/-/merge_requests/3"
        let wizardMes = [store.wizardRun(ReviewConfig(target: .specific, specificPR: mrLink)).me,
                         store.wizardRun(IssueConfig(target: .specific, specificIssue: "g/sub/p#4")).me,
                         store.wizardRun(ConflictConfig(target: .specific, specificPR: mrLink)).me,
                         store.wizardRun(ReviewConfig(target: .mine, specificPR: mrLink)).me]
        check("…and a wizard's run takes the me of the root it targets: \(wizardMes)",
              store.selectedRoot == rootA && wizardMes == ["gl-me", "gl-me", "gl-me", "alice"])
        store.pinRoots(rootsBefore)
        store.usernameOverride = overrideBefore

        // 24a'. The monitors' GitLab reads, on the shared parity fixtures.
        let fixtures = (try? CoreAssets.assetsDir())?.deletingLastPathComponent()
            .appendingPathComponent("Tests/fixtures/gitlab")
        func fixture(_ name: String) -> String {
            fixtures.flatMap { try? String(contentsOf: $0.appendingPathComponent(name), encoding: .utf8) } ?? ""
        }
        func searchNodes(_ name: String) -> Int {
            let obj = (try? JSONSerialization.jsonObject(with: Data(fixture(name).utf8))) as? [String: Any]
            let search = (obj?["data"] as? [String: Any])?["search"] as? [String: Any]
            return (search?["nodes"] as? [Any])?.count ?? -1
        }
        func glabArgv() -> [String] {
            ((try? String(contentsOf: feed.appendingPathComponent("glab-argv"), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
        let rechecks = feed.appendingPathComponent("glab-rechecks")
        func glabRest(_ s: String, code: Int = 0) {
            try? s.write(to: feed.appendingPathComponent("glab-rest"), atomically: true, encoding: .utf8)
            try? "\(code)".write(to: feed.appendingPathComponent("glab-rest-code"), atomically: true,
                                 encoding: .utf8)
            try? FileManager.default.removeItem(at: rechecks)
        }
        func recheckCalls() -> [String] {
            ((try? String(contentsOf: rechecks, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let graphqlOnly = ((try? AutofixMonitor.parse(GitLab.monitorPRs(Data(fixture("monitor-prs.input.json").utf8)),
                                                       othersThreads: true))
            ?? []).map { ($0.number, $0.mergeable) }
        let unchecked = graphqlOnly.filter { $0.1 == "UNKNOWN" }.map(\.0)
        glabRest(#"{"iid":0,"has_conflicts":true,"detailed_merge_status":"conflict"}"#)
        glabAnswers(fixture("monitor-prs.input.json"))
        let snaps = (try? await AutofixMonitor.fetchSnapshots(root: onGitLab, me: "gl-me", othersThreads: true)) ?? []
        check("a GitLab root's open merge requests are snapshotted: \(snaps.count)",
              !snaps.isEmpty && snaps.count == searchNodes("monitor-prs.expected.json")
                && glabArgv().contains("path=g/sub/p") && glabArgv().contains("author=gl-me"))
        // GitLab checks a merge status only when asked, and no GraphQL read asks.
        check("…each one GitLab has not checked read again through the REST read that rechecks "
              + "it, whose definite answer stands: \(recheckCalls()) \(snaps.map { "\($0.number) \($0.mergeable)" })",
              !unchecked.isEmpty
                && recheckCalls() == unchecked.map {
                    "gitlab.example.com projects/g%2Fsub%2Fp/merge_requests/\($0)?with_merge_status_recheck=true"
                }
                && snaps.map { ($0.number, $0.mergeable) }.elementsEqual(graphqlOnly.map {
                    ($0.0, $0.1 == "UNKNOWN" ? "CONFLICTING" : $0.1)
                }, by: { $0 == $1 }))
        glabRest(#"{"iid":0,"has_conflicts":false,"detailed_merge_status":"checking"}"#)
        let stillChecking = (try? await AutofixMonitor.fetchSnapshots(root: onGitLab, me: "gl-me", othersThreads: true)) ?? []
        glabRest("", code: 1)
        let recheckFailed = (try? await AutofixMonitor.fetchSnapshots(root: onGitLab, me: "gl-me", othersThreads: true)) ?? []
        check("…while one still checking, or whose recheck fails, reads unknown, the root read all the same",
              [stillChecking, recheckFailed].allSatisfy {
                  $0.map { ($0.number, $0.mergeable) }.elementsEqual(graphqlOnly, by: { $0 == $1 })
              } && recheckCalls().count == unchecked.count)
        glabAnswers(fixture("closed-prs.input.json"))
        let closedMRs = (try? await AutofixMonitor.fetchClosedPRs(root: onGitLab)) ?? []
        check("…its closed ones keyed by its host and nested slug: \(closedMRs.sorted())",
              !closedMRs.isEmpty && closedMRs.count == searchNodes("closed-prs.expected.json")
                && closedMRs.allSatisfy { $0.hasPrefix("gitlab.example.com/g/sub/p#") })
        glabAnswers(fixture("review-requests.input.json"))
        let asks = (try? await AutofixMonitor.fetchReviewRequests(root: onGitLab, me: "gl-me",
                                                                 includeFiles: true)) ?? []
        check("…and its review requests: \(asks.count)",
              !asks.isEmpty && asks.count == searchNodes("review-requests.expected.json")
                && glabArgv().contains("reviewer=gl-me") && glabArgv().contains("withFiles=true"))
        glabAnswers(fixture("review-requests-window.input.json"))
        let windowed = (try? await AutofixMonitor.fetchReviewRequests(root: onGitLab, me: "carol")) ?? []
        check("…a request no note in the window names dates from its oldest note, so my comment "
              + "there answers it, and from the merge request with no notes: "
              + "\(windowed.map { "\($0.number) \($0.requestedAt ?? "nil") \($0.oweReview)" })",
              windowed.map(\.number) == [31, 30]
                && windowed.map(\.requestedAt) == ["2026-11-06T08:00:00Z", "2026-11-02T07:00:00Z"]
                && windowed.map(\.oweReview) == [false, true])
        glabAnswers(#"{"data":{"project":{"mergeRequest":{"state":"merged","author":null}}}}"#)
        let landed = await AgentProbes.mergedPRs(["gitlab.example.com/g/sub/p#7"], roots: [rootA, onGitLab])
        check("a GitLab root's merged merge request is asked of glab on its host",
              { if case .present(let s) = landed { return s == ["gitlab.example.com/g/sub/p#7"] }; return false }()
                && glabArgv().contains("gitlab.example.com")
                && glabArgv().contains("iid=7"))
        // gh and glab both answer MERGED, so any wrong ask shows.
        let mergedGH = feed.appendingPathComponent("gh-merged")
        let ghArgv = feed.appendingPathComponent("gh-argv")
        try? ("#!/bin/sh\nprintf '%s ' \"$@\" >> '\(ghArgv.path)'\necho >> '\(ghArgv.path)'\n"
              + "echo '{\"state\":\"MERGED\"}'\n").write(to: mergedGH, atomically: true, encoding: .utf8)
        chmod(mergedGH.path, 0o755)
        let ghBefore = ProcessInfo.processInfo.environment["DIPLOMAT_GH"]
        setenv("DIPLOMAT_GH", mergedGH.path, 1)
        let callsBefore = glabCallCount()
        let strayKey = await AgentProbes.mergedPRs(["gitlab.example.com/g/gone#7", "localhost/g/gone#7",
                                                    "o/gone#7"], roots: [rootA])
        if let ghBefore { setenv("DIPLOMAT_GH", ghBefore, 1) } else { unsetenv("DIPLOMAT_GH") }
        let ghAsked = ((try? String(contentsOf: ghArgv, encoding: .utf8)) ?? "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        check("…while a GitLab key no root has, a dotless host's too, is asked of no host, so it "
              + "is never merged; a GitHub one is asked of GitHub: \(strayKey) \(ghAsked)",
              { if case .present(let s) = strayKey { return s == ["o/gone#7"] }; return false }()
                && glabCallCount() == callsBefore
                && ghAsked == ["pr view 7 --repo o/gone --json state"])

        // 24a''. An unchecked GitLab merge request keeps its queued conflict fix (GitLab
        //        has not looked yet); a GitHub PR's UNKNOWN drops it.
        store.pinRoots([rootA, onGitLab])
        store.requestedWork = []
        store.queuedTasks = []
        store.prAutofixEnabled = true
        store.autoTaskLimit = 1
        bookAgent(1)
        let mrURL = "https://gitlab.example.com/g/sub/p/-/merge_requests/8"
        let alphaURL = "https://github.com/o1/alpha/pull/8"
        _ = await offer(job(8, action: "conflicts", label: "Resolve · p#8", counter: .conflicts, url: mrURL))
        _ = await offer(job(8, action: "conflicts", label: "Resolve · alpha#8", counter: .conflicts,
                            url: alphaURL))
        store.commitQueue()
        let mrFix = AgentTaskQueue.key(auditAction: "conflicts", item: "gitlab.example.com/g/sub/p#8")
        let alphaFix = AgentTaskQueue.key(auditAction: "conflicts", item: "o1/alpha#8")
        func unknown(_ url: String) -> PRSnapshot {
            PRSnapshot(number: 8, title: "t", url: url, isDraft: false, mergeable: "UNKNOWN",
                       reviewDecision: "", threadsUnresolved: 0)
        }
        func fixes() -> Set<String> { Set(store.queuedTasks.map(\.id)).intersection([mrFix, alphaFix]) }
        let queuedBoth = fixes() == [mrFix, alphaFix]
        await store.drainQueuedTasks(snaps: [unknown(mrURL), unknown(alphaURL)], closed: [],
                                     read: [rootA, onGitLab])
        check("a conflict fix on a GitLab merge request reading unchecked stays queued, one on a "
              + "GitHub PR reading UNKNOWN leaves: \(store.queuedTasks.map(\.id))",
              queuedBoth && fixes() == [mrFix])
        // The cycle's commit keeps what the cycle offered.
        let otherMR = "https://gitlab.example.com/g/sub/p/-/merge_requests/9"
        let otherFix = AgentTaskQueue.key(auditAction: "conflicts", item: "gitlab.example.com/g/sub/p#9")
        let cycle = [unknown(mrURL), unknown(alphaURL),
                     PRSnapshot(number: 9, title: "t", url: otherMR, isDraft: false, mergeable: "UNKNOWN",
                                reviewDecision: "", threadsUnresolved: 0)]
        await store.reconcileMyConflicts(snaps: cycle, now: Date())
        store.commitQueue()
        check("…and through the cycle's commit, while an unchecked merge request with no fix queued "
              + "gets none: \(store.queuedTasks.map(\.id))",
              fixes() == [mrFix] && !store.queuedTasks.contains { $0.id == otherFix })
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        store.pinRoots([rootA, rootB])
        unsetenv("DIPLOMAT_GLAB")
    }

    func reviewRequestRecords() {
        // 24b. A review-request record outlives a poll its root's path failed to resolve
        //      for: o/other#7's run concluded long ago and the request is still owed.
        //      A poll of o/r alone keeps what `retainedReviewReqAttempts` returns; the
        //      next poll, of both roots, decides on that.
        let polledR = PRRef.LocalRepo(owner: "o", repo: "r", path: "/src/r")
        let reqAt = "2026-11-01T10:00:00Z"
        let concludedRec = ReviewAttempt(
            requestedAt: reqAt,
            lastDispatchedAt: Date().addingTimeInterval(-ReviewReconcile.retryMaxBackoff - 600),
            attempts: 1, concludedAt: Date().addingTimeInterval(-ReviewReconcile.retryMaxBackoff))
        func afterTwoPolls(middleComplete: Bool) -> ReviewReconcile.Decision {
            let kept = Store.retainedReviewReqAttempts(["o/other#7": concludedRec], owed: [:],
                                                       polled: [polledR], complete: middleComplete,
                                                       now: Date())
            return ReviewReconcile.decide(prior: kept["o/other#7"], stamp: reqAt, inFlight: false,
                                          banned: false, now: Date())
        }
        check("a concluded review request in a root that failed to resolve for a poll is not reviewed again",
              afterTwoPolls(middleComplete: false) == .skipConcluded)
        check("…while one in a root gone from a complete set of roots is dropped",
              afterTwoPolls(middleComplete: true) == .dispatch(attemptNumber: 1))
        check("…and one in a polled root that no longer owes it is dropped, resolved or not",
              Store.retainedReviewReqAttempts(["o/r#7": concludedRec], owed: [:], polled: [polledR],
                                              complete: false, now: Date()).isEmpty)
    }

    func selectedRoot() {
        // 25. The selected root decides which lists the right column reads.
        func rootPR(_ root: PRRef.LocalRepo, _ number: Int) -> OpenPR {
            OpenPR(number: number, title: "PR \(number)",
                   url: "https://github.com/\(root.slug)/pull/\(number)",
                   isDraft: true, author: "alice", createdAt: Date(),
                   readyForReviewAt: nil, files: [], reviewDecision: nil, reviewThreads: [])
        }
        store.seedPanelLists(key: "o1/alpha", prs: [rootPR(rootA, 1)], issues: [])
        store.seedPanelLists(key: "o2/beta", prs: [rootPR(rootB, 2), rootPR(rootB, 3)], issues: [])
        check("with none chosen, the panel shows the primary root's PRs",
              store.prs.map(\.url) == ["https://github.com/o1/alpha/pull/1"])
        store.selectedRepo = "o2/beta"
        check("choosing a root shows its PRs",
              store.selectedRoot == rootB && store.prs.map(\.number) == [2, 3])
        let swept = store.requestReviewSweep(ReviewConfig(depth: "deep", target: .mine, me: "alice",
                                                          includeDrafts: true, includeReady: false))
        check("…and a sweep asks for that root's PRs",
              swept.queued == 2 && store.requestedWork.map(\.key)
                  == [AgentTaskQueue.key(auditAction: "review", item: "o2/beta#2"),
                      AgentTaskQueue.key(auditAction: "review", item: "o2/beta#3")])
        store.selectedRepo = "o9/gone"
        check("a chosen root that is gone reads as the primary",
              store.selectedRoot == rootA && store.prs.map(\.number) == [1])
        let twinGH = PRRef.LocalRepo(owner: "acme", repo: "widget",
                                     path: feed.appendingPathComponent("gh-widget").path)
        let twinGL = PRRef.LocalRepo(owner: "acme", repo: "widget",
                                     path: feed.appendingPathComponent("gl-widget").path,
                                     host: "gitlab.example.com")
        let twinMR = "https://gitlab.example.com/acme/widget/-/merge_requests/7"
        store.requestedWork = []
        store.queuedTasks = []
        store.pinRoots([rootA, twinGH, twinGL])
        store.seedPanelLists(key: twinGH.key, prs: [rootPR(twinGH, 7)], issues: [])
        store.seedPanelLists(key: twinGL.key, prs: [OpenPR(number: 7, title: "MR 7", url: twinMR,
                                                           isDraft: true, author: "alice", createdAt: Date(),
                                                           readyForReviewAt: nil, files: [],
                                                           reviewDecision: nil, reviewThreads: [])],
                             issues: [])
        store.selectedRepo = twinGL.key
        check("a GitLab root of a GitHub root's slug is chosen by its key, and shows its own list",
              store.selectedRoot == twinGL && store.prs.map(\.url) == [twinMR])
        let twinSwept = store.requestReviewSweep(ReviewConfig(depth: "deep", target: .mine, me: "alice",
                                                              includeDrafts: true, includeReady: false))
        store.selectedRepo = twinGH.key
        let ghSwept = store.requestReviewSweep(ReviewConfig(depth: "deep", target: .mine, me: "alice",
                                                            includeDrafts: true, includeReady: false))
        let twinKeys = ["review:gitlab.example.com/acme/widget#7", "review:acme/widget#7"]
        check("…each of the two asks for its own PR of one number, run in its own checkout: "
              + "\(twinSwept.queued) \(ghSwept.queued) \(store.requestedWork.map(\.key)) "
              + "\(store.queuedTasks.map { "\($0.id) \($0.job.directory ?? "nil")" })",
              twinSwept.queued == 1 && ghSwept.queued == 1 && store.selectedRoot == twinGH
                  && store.requestedWork.map(\.key) == twinKeys
                  && twinKeys.map { key in store.queuedTasks.first { $0.id == key }?.job.directory }
                      == [twinGL.path, twinGH.path])
        check("…and the picker names the GitLab one by its host",
              store.roots.map { PRRef.rootLabel($0, roots: store.roots) }
                  == ["o1/alpha", "acme/widget", "gitlab.example.com/acme/widget"])
        store.pinRoots([rootA, rootB])
        store.selectedRepo = ""
        store.requestedWork = []
        store.queuedTasks = []
    }

    func legacyKeys() {
        // 26. What a one-repo build stored by bare number reads as the primary root's.
        check("a legacy bare-number key reads as the primary's item, a keyed one as itself",
              Store.migrated(["5": 1, "o2/beta#6": 2], primary: "o1/alpha")
                  == ["o1/alpha#5": 1, "o2/beta#6": 2])
        check("…and an already-keyed entry wins over its legacy twin",
              Store.migrated(["5": 1, "o1/alpha#5": 9], primary: "o1/alpha") == ["o1/alpha#5": 9])
        let legacyAsks = [
            Store.RequestedWork(number: 4, url: "https://github.com/o1/alpha/pull/4",
                                author: "", config: .review(sweep.forPR(4))),
            Store.RequestedWork(number: 5, url: "https://github.com/O2/Beta/pull/5",
                                author: "", config: .review(sweep.forPR(5))),
            Store.RequestedWork(number: 6, url: "", author: "", config: .review(sweep.forPR(6))),
        ]
        var legacyJSON = (try? JSONSerialization.jsonObject(
            with: JSONEncoder().encode(legacyAsks))) as? [[String: Any]] ?? []
        legacyJSON = legacyJSON.map { var e = $0; e["repo"] = nil; return e }
        let decoded = Store.decodeRequestedWork(
            try? JSONSerialization.data(withJSONObject: legacyJSON), configured: "O1/Alpha")
        check("an ask stored without its repo is its link's, else the configured repo's",
              decoded.map(\.repo) == ["o1/alpha", "o2/beta", "o1/alpha"]
                  && decoded.first?.key == AgentTaskQueue.key(auditAction: "review", item: "o1/alpha#4"))
    }

    func unreadLines() -> [(action: String, detail: String)] {
        let text = (try? String(contentsOf: feed.appendingPathComponent("audit.jsonl"),
                                encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let action = obj["action"] as? String, action.hasPrefix("root-read-"),
                  let detail = obj["detail"] as? String else { return nil }
            return (action, detail)
        }
    }

    func unresolvedRoots() async {
        // 27. Several root paths none of which resolved: the one root is a guess, so the
        //     monitor poll stands down before any fetch.
        let rootsLog = feed.appendingPathComponent("gh-roots.log")
        let rootsStub = feed.appendingPathComponent("gh-roots")
        try? """
            #!/bin/sh
            echo "$*" >> '\(rootsLog.path)'
            case "$*" in
              *"q=repo:"*) echo '\(none)' ;;
              *) echo '{"data":{"viewer":{"login":"alice"}}}' ;;
            esac
            """.write(to: rootsStub, atomically: true, encoding: .utf8)
        chmod(rootsStub.path, 0o755)
        setenv("DIPLOMAT_GH", rootsStub.path, 1)
        store.requestedWork = []
        store.queuedTasks = []
        store.autofixPollError = nil
        let guessedMessage = "no repo root in Settings resolves to a GitHub or GitLab checkout"
        let (cfgOwner, cfgRepo) = CoreAssets.repoCoordinates()
        let configuredRoot = PRRef.LocalRepo(owner: cfgOwner.uppercased(), repo: cfgRepo,
                                             path: feed.appendingPathComponent("configured").path)
        store.pinRoots([configuredRoot], complete: false, primary: false, guessed: true)
        await store.runAutofixPollOnce()
        let guessedAsked = (try? String(contentsOf: rootsLog, encoding: .utf8)) ?? ""
        check("no root path resolving stands the monitor poll down, fetching nothing",
              store.autofixPollError == guessedMessage && !guessedAsked.contains("q=repo:")
                  && store.queuedTasks.isEmpty)
        store.autofixPollError = nil
        store.requestedWork = []
        store.queuedTasks = []
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }
        store.pinRoots([argent])
    }

    func heldAnswer(_ what: String, _ repo: String, _ json: String?) {
        let file = heldDir.appendingPathComponent("\(what)-\(repo).json")
        if let json { try? json.write(to: file, atomically: true, encoding: .utf8) }
        else { try? FileManager.default.removeItem(at: file) }
    }

    func heldFail(_ what: String, _ repo: String, _ on: Bool) {
        let flag = heldDir.appendingPathComponent("fail-\(what)-\(repo)").path
        if on { FileManager.default.createFile(atPath: flag, contents: Data()) }
        else { try? FileManager.default.removeItem(atPath: flag) }
    }

    func requestedPR(_ slug: String, _ number: Int) -> String {
        #"{"data":{"search":{"nodes":[{"number":\#(number),"title":"t","url":"https://github.com/\#(slug)/pull/\#(number)","author":{"login":"qt-outsider"},"authorAssociation":"NONE","headRefOid":"r\#(number)"}]}}}"#
    }

    func heldRecords<V: Decodable>(_ key: String, as: V.Type) -> [String: V] {
        store.headlessJSON?[key].flatMap { try? JSONDecoder().decode([String: V].self, from: $0) } ?? [:]
    }

    func unreadableRoot() async {
        // 28. A root whose PRs or review requests gh cannot read holds only its own work:
        //     its rows, fingerprints and attempt records stand untouched, as for a root
        //     that failed to resolve, and only a read failing in every root fails the
        //     poll. `gh` answers each root's search from a file, or fails it while a
        //     `fail-<what>-<repo>` flag exists. At capacity, so finds queue.
        heldDir = feed.appendingPathComponent("gh-held")
        try? FileManager.default.createDirectory(at: heldDir, withIntermediateDirectories: true)
        heldLog = heldDir.appendingPathComponent("log")
        heldStub = heldDir.appendingPathComponent("gh")
        try? """
            #!/bin/sh
            echo "$*" | grep -o 'q=repo:[^ ]* [^ ]*' >> '\(heldLog.path)'
            case "$*" in "api repos/"*"/issues/"*"/comments --paginate")
              n=$(echo "$*" | cut -d/ -f5)
              echo "pr-comments-$n" >> '\(heldLog.path)'
              if [ -f '\(heldDir.path)'/fail-pr-comments ]; then echo 'HTTP 502: Bad Gateway' >&2; exit 1; fi
              if [ -f '\(heldDir.path)'/pr-comments-$n.json ]; then cat '\(heldDir.path)'/pr-comments-$n.json
              else echo '[]'; fi
              exit 0 ;;
            esac
            case "$1 $2" in "pr comment")
              printf '%s\\0' "$@" >> '\(heldDir.path)'/posted; printf '\\0' >> '\(heldDir.path)'/posted
              if [ -f '\(heldDir.path)'/fail-pr-comment ]; then echo 'HTTP 502: Bad Gateway' >&2; exit 1; fi
              exit 0 ;;
            esac
            case "$*" in "api repos/"*"/comments?"*)
              args="$*"; rest=${args#api repos/}
              list="$(echo "$rest" | cut -d/ -f2)-$(echo "$rest" | cut -d/ -f3)"
              since=$(echo "$rest" | grep -o 'since=[^&]*')
              echo "comments-$list $since" >> '\(heldLog.path)'
              if [ -f '\(heldDir.path)'/fail-comments-$list ]; then echo 'HTTP 502: Bad Gateway' >&2; exit 1; fi
              if [ -f "\(heldDir.path)/comments-$list@${since#since=}.json" ]; then cat "\(heldDir.path)/comments-$list@${since#since=}.json"
              elif [ -f '\(heldDir.path)'/comments-$list.json ]; then cat '\(heldDir.path)'/comments-$list.json
              else echo '[]'; fi
              exit 0 ;;
            esac
            case "$*" in *"nodes(ids:"*)
              echo "verify $(echo "$*" | grep -o 'ids.]=[^ ]*' | paste -sd ' ' -)" >> '\(heldLog.path)'
              if [ -f '\(heldDir.path)'/fail-verify ]; then echo 'HTTP 502: Bad Gateway' >&2; exit 1; fi
              cat '\(heldDir.path)'/verify.json; exit 0 ;;
            esac
            case "$*" in *"addReaction"*)
              echo "react $(echo "$*" | grep -o ' id=[^ ]*' | sed 's/^ id=//')" >> '\(heldDir.path)'/react-log
              while [ -e '\(heldDir.path)'/hold-react ]; do sleep 0.05; done
              if [ -f '\(heldDir.path)'/fail-react ]; then echo 'HTTP 502: Bad Gateway' >&2; exit 1; fi
              echo '{"data":{"addReaction":{"reaction":{"content":"EYES"}}}}'; exit 0 ;;
            esac
            case "$*" in *"ref=refs/heads/"*)
              name=$(echo "$*" | grep -o ' name=[A-Za-z]*' | sed 's/^ name=//')
              echo "base-$name $(echo "$*" | grep -o 'owner=[^ ]*') $(echo "$*" | grep -o 'ref=refs/heads/[^ ]*')" >> '\(heldLog.path)'
              if [ -f '\(heldDir.path)'/fail-base-$name ]; then echo 'HTTP 502: Bad Gateway' >&2; exit 1; fi
              if [ -f '\(heldDir.path)'/base-$name.json ]; then cat '\(heldDir.path)'/base-$name.json
              else echo '{"data":{"repository":{"ref":null}}}'; fi
              exit 0 ;;
            esac
            case "$*" in *"reviewThreads(first: 100, after:"*)
              name=$(echo "$*" | grep -o ' name=[A-Za-z]*' | sed 's/^ name=//')
              after=$(echo "$*" | grep -o ' after=[^ ]*' | sed 's/^ after=//')
              echo "threads-$name $(echo "$*" | grep -o 'owner=[^ ]*') $(echo "$*" | grep -o 'number=[0-9]*') after=$after" >> '\(heldLog.path)'
              if [ -f '\(heldDir.path)'/fail-threads-$name ]; then echo 'HTTP 502: Bad Gateway' >&2; exit 1; fi
              cat '\(heldDir.path)'/threads-$name-$after.json
              exit 0 ;;
            esac
            for slug in o1/alpha o2/beta O2/Beta software-mansion/argent; do
              for what in author review-requested; do
                case "$*" in *"q=repo:$slug $what:"*)
                  name=${slug#*/}
                  if [ -f '\(heldDir.path)'/fail-$what-$name ]; then
                    echo 'HTTP 422: The listed users and repositories cannot be searched' >&2; exit 1
                  fi
                  if [ -f '\(heldDir.path)'/$what-$name.json ]; then cat '\(heldDir.path)'/$what-$name.json
                  else echo '\(none)'; fi
                  exit 0 ;;
                esac
              done
            done
            case "$*" in *"q=repo:"*) echo '\(none)' ;; *) echo '{"data":{"viewer":{"login":"alice"}}}' ;; esac
            """.write(to: heldStub, atomically: true, encoding: .utf8)
        chmod(heldStub.path, 0o755)
        func conflictingPR(_ slug: String, _ number: Int, _ sha: String) -> String {
            #"{"data":{"search":{"nodes":[{"number":\#(number),"title":"t","url":"https://github.com/\#(slug)/pull/\#(number)","isDraft":false,"mergeable":"CONFLICTING","reviewDecision":"","headRefOid":"\#(sha)","reviewThreads":{"nodes":[]}}]}}}"#
        }
        heldAsk = (prAutofix: store.prAutofixEnabled, reviewReqs: store.reviewRequestsEnabled)
        store.prAutofixEnabled = true
        store.reviewRequestsEnabled = true
        store.headlessJSON = [:]
        store.pinRoots([rootA, rootB])
        store.requestedWork = []
        store.queuedTasks = []
        store.autofixPollError = nil
        emptyBook()
        store.autoTaskLimit = 1
        bookAgent(90, ahead: 86_400)
        _ = await store.settleAgents()
        setenv("DIPLOMAT_GH", heldStub.path, 1)
        heldAnswer("author", "alpha", conflictingPR("o1/alpha", 90007, "a7"))
        heldAnswer("author", "beta", conflictingPR("o2/beta", 90007, "b7"))
        await store.runAutofixPollOnce()
        let heldRow = AgentTaskQueue.key(auditAction: "conflicts", item: "o2/beta#90007")
        let heldPrint = heldRecords("autofixFingerprints", as: PRFingerprint.self)["o2/beta#90007"]
        check("both roots' conflicts queue while both read",
              Set(store.queuedTasks.map(\.id)).isSuperset(of: [
                  AgentTaskQueue.key(auditAction: "conflicts", item: "o1/alpha#90007"), heldRow])
                  && heldPrint != nil)
        let record = ReviewAttempt(requestedAt: "b7",
                                   lastDispatchedAt: Date(), attempts: 1)
        store.headlessJSON?["myConflictAttempts"] = try? JSONEncoder().encode(["o2/beta#90007": record])
        store.headlessJSON?["myReviewAttempts"] = try? JSONEncoder().encode(["o2/beta#90007": record])
        // A concluded run whose request is still owed: dropping its record reviews again.
        let concludedLongAgo = ReviewAttempt(
            requestedAt: "2026-01-02T00:00:00Z",
            lastDispatchedAt: Date().addingTimeInterval(-ReviewReconcile.retryMaxBackoff - 600),
            attempts: 1, concludedAt: Date().addingTimeInterval(-ReviewReconcile.retryMaxBackoff - 60))
        store.headlessJSON?["reviewReqAttempts"] = try? JSONEncoder().encode(["o2/beta#90006": concludedLongAgo])
        heldFail("author", "beta", true)
        heldAnswer("author", "alpha", conflictingPR("o1/alpha", 90008, "a8"))
        let heldLinesBefore = unreadLines().count
        try? FileManager.default.removeItem(at: heldLog)
        await store.runAutofixPollOnce()
        await store.runAutofixPollOnce()
        let heldAsked = (try? String(contentsOf: heldLog, encoding: .utf8)) ?? ""
        check("one root's unreadable PRs fail no poll", store.autofixPollError == nil)
        check("…its queued row stands, and the other root's new conflict queues",
              store.queuedTasks.map(\.id).contains(heldRow)
                  && store.queuedTasks.map(\.id).contains(
                      AgentTaskQueue.key(auditAction: "conflicts", item: "o1/alpha#90008")))
        check("…its fingerprint and both attempt records are kept",
              heldRecords("autofixFingerprints", as: PRFingerprint.self)["o2/beta#90007"] == heldPrint
                  && heldRecords("myConflictAttempts", as: ReviewAttempt.self)["o2/beta#90007"] == record
                  && heldRecords("myReviewAttempts", as: ReviewAttempt.self)["o2/beta#90007"] == record)
        check("…its review requests are not asked, the other root's are",
              heldAsked.contains("q=repo:o1/alpha review-requested:")
                  && !heldAsked.contains("q=repo:o2/beta review-requested:"))
        check("…and its review-request records are kept",
              heldRecords("reviewReqAttempts", as: ReviewAttempt.self)["o2/beta#90006"] == concludedLongAgo)
        let heldFailed = unreadLines().dropFirst(heldLinesBefore)
        check("…and it is logged once for the streak, naming the root and why",
              heldFailed.map(\.action) == ["root-read-failed"]
                  && heldFailed.first?.detail.hasPrefix("PRs of o2/beta unreadable, its work waits: ") == true
                  && heldFailed.first?.detail.contains("cannot be searched") == true)
        // A free bay and a disk below its floor, the first low-disk spell: a row the
        // drain tried would log it. Nothing spawns past the disk floor.
        heldAnswer("author", "alpha", nil)
        setenv(DiskFloor.envOverride, "99999999999999999999", 1)
        if Store.agentDisk()?.low == true {
            let lowDiskBefore = feedDetails("low-disk").count
            store.autoTaskLimit = 2
            await store.runAutofixPollOnce()
            check("…and the drain does not start it while a bay is free",
                  store.queuedTasks.map(\.id).contains(heldRow)
                      && feedDetails("low-disk").count == lowDiskBefore)
            store.autoTaskLimit = 1
        } else {
            check("the disk floor holds every dispatch for the drain check", false)
        }
        setenv(DiskFloor.envOverride, "0", 1)
        heldFail("author", "alpha", true)
        try? FileManager.default.removeItem(at: heldLog)
        await store.runAutofixPollOnce()
        let outageAsked = (try? String(contentsOf: heldLog, encoding: .utf8)) ?? ""
        check("my PRs unreadable in every root fail the poll",
              store.autofixPollError?.contains("cannot be searched") == true)
        check("…and every root's review requests are still asked",
              outageAsked.contains("q=repo:o1/alpha review-requested:")
                  && outageAsked.contains("q=repo:o2/beta review-requested:"))
        heldFail("author", "alpha", false)
        heldFail("author", "beta", false)
        heldAnswer("author", "beta", nil)
        store.autofixPollError = nil
        store.queuedTasks = []

        // The review-request twin, its reads failing while the PRs read.
        heldAnswer("review-requested", "beta", requestedPR("o2/beta", 90010))
        let heldReq = AgentTaskQueue.key(auditAction: "review-req", item: "o2/beta#90010")
        let heldReqLedger = AutofixWork.ledgerKey(kind: AutofixWork.kindReviewReq,
                                                  prURL: "https://github.com/o2/beta/pull/90010",
                                                  headSha: "r90010")
        try? Data(#"{"banned":[{"login":"qt-outsider"}]}"#.utf8).write(to: BanList.fileURL)
        store.refreshBanList()
        await store.runAutofixPollOnce()
        let owedBanned = store.unaddressedReviews
        try? Data("{".utf8).write(to: BanList.fileURL)
        await store.runAutofixPollOnce()
        check("an unreadable ban list holds a review request in the queue, recording no attempt",
              store.queuedTasks.map(\.id).contains(heldReq)
                  && heldRecords("reviewReqAttempts", as: ReviewAttempt.self)["o2/beta#90010"] == nil)
        check("…and the ledger and owed count stand as a ban on its author left them",
              !TelemetryLog.load().tasks.contains { $0.key == heldReqLedger }
                  && store.unaddressedReviews == owedBanned)
        heldAnswer("review-requested", "beta", requestedPR("o2/beta", 90010)
            .replacingOccurrences(of: "]}}}", with: #",{"number":90011,"title":"t","url":"https://github.com/o2/beta/pull/90011","author":{"login":"qt-newcomer"},"authorAssociation":"NONE","headRefOid":"r90011"}]}}}"#))
        await store.runAutofixPollOnce()
        let newcomerLedger = AutofixWork.ledgerKey(kind: AutofixWork.kindReviewReq,
                                                   prURL: "https://github.com/o2/beta/pull/90011",
                                                   headSha: "r90011")
        check("…while one first owed meanwhile, by an author the last list read leaves in, is queued in the ledger",
              TelemetryLog.load().tasks.contains { $0.key == newcomerLedger && $0.queuedAt != nil })
        heldAnswer("review-requested", "beta", requestedPR("o2/beta", 90010))
        try? Data(#"{"banned":[{"login":"qt-outsider"}]}"#.utf8).write(to: BanList.fileURL)
        chmod(BanList.dir.path, 0o600)
        let unsearchable = BanList.readFile().isUnreadable
        chmod(BanList.dir.path, 0o700)
        check("a ban list in a directory that cannot be searched cannot be read, not empty", unsearchable)
        try? FileManager.default.removeItem(at: BanList.fileURL)
        await store.runAutofixPollOnce()
        check("a root's review request queues while it reads",
              store.queuedTasks.map(\.id).contains(heldReq))
        store.headlessJSON?["reviewReqAttempts"] = try? JSONEncoder().encode(["o2/beta#90006": concludedLongAgo])
        heldAnswer("review-requested", "alpha", requestedPR("o1/alpha", 90009))
        heldFail("review-requested", "beta", true)
        await store.runAutofixPollOnce()
        check("one root's unreadable review requests fail no poll, the other root's queue",
              store.autofixPollError == nil && store.queuedTasks.map(\.id).contains(
                  AgentTaskQueue.key(auditAction: "review-req", item: "o1/alpha#90009")))
        check("…and its concluded record is kept",
              heldRecords("reviewReqAttempts", as: ReviewAttempt.self)["o2/beta#90006"] == concludedLongAgo)
        check("…and its queued review request stands, that root being held",
              store.queuedTasks.map(\.id).contains(heldReq))
        check("…logged as that root's review requests",
              unreadLines().last?.action == "root-read-failed"
                  && unreadLines().last?.detail.hasPrefix("Review requests of o2/beta unreadable, its work waits: ")
                      == true)
        heldFail("review-requested", "alpha", true)
        await store.runAutofixPollOnce()
        check("review requests unreadable in every root fail the poll",
              store.autofixPollError?.contains("cannot be searched") == true)

        // A root's slug is cased as its remote spells it; item keys are lowercase.
        heldFail("review-requested", "alpha", false)
        heldFail("review-requested", "beta", false)
        heldAnswer("review-requested", "alpha", nil)
        heldAnswer("review-requested", "beta", nil)
        mixed = PRRef.LocalRepo(owner: "O2", repo: "Beta", path: rootB.path)
        store.pinRoots([rootA, mixed])
        store.autofixPollError = nil
        store.queuedTasks = []
        heldAnswer("author", "Beta", conflictingPR("O2/Beta", 90011, "m1"))
        await store.runAutofixPollOnce()
        let mixedRow = AgentTaskQueue.key(auditAction: "conflicts", item: "o2/beta#90011")
        check("a mixed-case root's conflict queues while it reads",
              store.queuedTasks.map(\.id).contains(mixedRow))
        store.headlessJSON?["reviewReqAttempts"] = try? JSONEncoder().encode(["o2/beta#90006": concludedLongAgo])
        heldFail("author", "Beta", true)
        await store.runAutofixPollOnce()
        check("a held root is known whatever its slug's case: its row stands, its records are kept",
              store.autofixPollError == nil && store.queuedTasks.map(\.id).contains(mixedRow)
                  && heldRecords("reviewReqAttempts", as: ReviewAttempt.self)["o2/beta#90006"]
                      == concludedLongAgo)
        var mixedAsk = ReviewConfig(depth: "deep", target: .mine, me: "alice",
                                    includeDrafts: true, includeReady: false)
        mixedAsk.home = mixed
        store.requestOne(Store.RequestedWork(number: 90012, url: "https://github.com/O2/Beta/pull/90012",
                                             author: "", config: .review(mixedAsk.forPR(90012))))
        let mixedAskKey = AgentTaskQueue.key(auditAction: "review", item: "o2/beta#90012")
        let mixedAskQueued = store.queuedTasks.map(\.id).contains(mixedAskKey)
        await store.drainQueuedTasks(snaps: [], closed: ["o2/beta#90012"], read: [rootA, mixed])
        check("…and a read one is priced whatever its case",
              mixedAskQueued && !store.queuedTasks.map(\.id).contains(mixedAskKey))
        heldFail("author", "Beta", false)
        heldAnswer("author", "Beta", nil)
    }

    // 29. The drain starts nothing in a root just taken out of Settings: it runs at
    //     the top of the poll, before the offer and the commit drop its rows. A free
    //     bay and a disk below its floor, so a task the drain tried would write a
    //     low-disk line instead of spawning.
    func feedDetails(_ action: String) -> [String] {
        let text = (try? String(contentsOf: feed.appendingPathComponent("audit.jsonl"),
                                encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  obj["action"] as? String == action else { return nil }
            return obj["detail"] as? String
        }
    }

    func removedRootDrain() async {
        store.pinRoots([rootA, rootB])
        store.requestedWork = []
        store.queuedTasks = []
        store.autofixPollError = nil
        heldAnswer("review-requested", "beta", requestedPR("o2/beta", 7))
        autoRun = store.queueAutoRun
        store.queueAutoRun = false
        var goneIssue = IssueConfig(target: .contributors, me: "alice")
        goneIssue.home = rootB
        store.requestOne(Store.RequestedWork(number: 11, url: "https://github.com/o2/beta/issues/11",
                                             author: "outsider11", config: .issues(goneIssue.forIssue(11)),
                                             repo: "o2/beta"))
        await store.runAutofixPollOnce()
        check("an ask and a review request in a root queue while the queue is off",
              Set(store.queuedTasks.map(\.id)) == [
                  AgentTaskQueue.key(auditAction: "issues", item: "o2/beta#11"),
                  AgentTaskQueue.key(auditAction: "review-req", item: "o2/beta#7")])
        store.pinRoots([rootA])
        store.queueAutoRun = true
        setenv(DiskFloor.envOverride, "99999999999999999999", 1)
        if Store.agentDisk()?.low == true {
            let lowDiskBefore = feedDetails("low-disk").count
            store.autoTaskLimit = 2
            await store.runAutofixPollOnce()
            store.autoTaskLimit = 1
            check("the drain starts nothing in a root just taken out of Settings",
                  feedDetails("low-disk").count == lowDiskBefore)
            check("…its rows and its ask are dropped, and said",
                  store.queuedTasks.isEmpty && store.requestedWork.isEmpty
                      && feedDetails("queue-drop").last?
                          .hasSuffix("o2/beta is no longer a repo root, not run") == true)
        } else {
            check("the disk floor holds every dispatch for the removed-root check", false)
        }
        setenv(DiskFloor.envOverride, "0", 1)
        store.queueAutoRun = autoRun
        heldAnswer("review-requested", "beta", nil)
    }

    func waitingReviewRequest() async {
        // 30. A queued review request waits while its root's review requests stay
        //     unreadable: the hold its failed read gives it lasts a cycle, the marker
        //     the whole streak. A mixed-case root, item keys being lowercase.
        store.pinRoots([rootA, mixed])
        store.requestedWork = []
        store.queuedTasks = []
        store.autofixPollError = nil
        store.queueAutoRun = false
        heldAnswer("review-requested", "Beta", requestedPR("O2/Beta", 7))
        await store.runAutofixPollOnce()
        let waitingReq = AgentTaskQueue.key(auditAction: "review-req", item: "o2/beta#7")
        check("a mixed-case root's review request queues while the queue is off",
              store.queuedTasks.map(\.id).contains(waitingReq))
        heldFail("review-requested", "Beta", true)
        await store.runAutofixPollOnce()
        check("…and stands while that root's review requests are unreadable",
              store.queuedTasks.map(\.id).contains(waitingReq))
        store.queueAutoRun = true
        setenv(DiskFloor.envOverride, "99999999999999999999", 1)
        if Store.agentDisk()?.low == true {
            let lowDiskBefore = feedDetails("low-disk").count
            store.autoTaskLimit = 2
            await store.runAutofixPollOnce()
            check("…and a later cycle's drain does not start it while the read still fails",
                  store.queuedTasks.map(\.id).contains(waitingReq)
                      && feedDetails("low-disk").count == lowDiskBefore)
            heldFail("review-requested", "Beta", false)
            await store.runAutofixPollOnce()
            check("…until the read succeeds again, when it is dispatched",
                  feedDetails("low-disk").count == lowDiskBefore + 1
                      && store.queuedTasks.map(\.id).contains(waitingReq))
            heldFail("review-requested", "Beta", true)
            await store.runAutofixPollOnce()
            check("…and stands when the drain is refused it and the read fails again after",
                  store.queuedTasks.map(\.id).contains(waitingReq))
            heldFail("review-requested", "Beta", false)
            await store.runAutofixPollOnce()
            heldAnswer("review-requested", "Beta", nil)
            await store.runAutofixPollOnce()
            check("…and its refusal keeps no row its monitor stopped offering",
                  !store.queuedTasks.map(\.id).contains(waitingReq))
            store.autoTaskLimit = 1
        } else {
            check("the disk floor holds every dispatch for the waiting-request check", false)
        }
        setenv(DiskFloor.envOverride, "0", 1)
        store.queueAutoRun = autoRun
        heldFail("review-requested", "Beta", false)
        heldAnswer("review-requested", "Beta", nil)
        store.queuedTasks = []
    }

    func unreadMarkers() async {
        // 31. A root taken out of Settings loses its unread markers, so added back it
        //     logs its next failed read.
        func requestsUnread() -> Int {
            feedDetails("root-read-failed").filter { $0.hasPrefix("Review requests of O2/Beta unreadable") }.count
        }
        let unreadBefore = requestsUnread()
        heldFail("review-requested", "Beta", true)
        await store.runAutofixPollOnce()
        await store.runAutofixPollOnce()
        check("a mixed-case root's failed read is logged once while it stays a root",
              requestsUnread() == unreadBefore + 1)
        store.pinRoots([rootA])
        await store.runAutofixPollOnce()
        store.pinRoots([rootA, mixed])
        await store.runAutofixPollOnce()
        check("a root's failed read is logged again once it is taken out and added back",
              requestsUnread() == unreadBefore + 2)
        heldFail("review-requested", "Beta", false)
        await store.runAutofixPollOnce()
    }

    func investigationRoots() async {
        // 32. An investigation, about no repo's item, is never outside the roots read.
        store.requestedWork = []
        store.queuedTasks = []
        let invNumber = 9_100_001
        let investigation = InvestigateConfig(
            number: invNumber, messageID: "qt-inv", sender: "qt", channel: "qt", permalink: "",
            text: "t", summary: "s", reportPath: feed.appendingPathComponent("inv.md").path,
            owner: "O2", repo: "Beta")
        store.requestOne(Store.RequestedWork(number: invNumber, url: "", author: "",
                                             config: .investigate(investigation), repo: "o2/beta"))
        let invKey = AgentTaskQueue.key(auditAction: InvestigateConfig.kind, item: String(invNumber))
        let invQueued = store.queuedTasks.map(\.id) == [invKey]
        store.queueAutoRun = true
        // Tried past a free bay, it fails at the terminal no self-test may open
        // (`AgentSpawner.refuseHeadless`), which takes it off the list.
        store.autoTaskLimit = 2
        await store.drainQueuedTasks(snaps: [], closed: [], read: [rootA, mixed])
        store.autoTaskLimit = 1
        check("the drain tries an investigation whatever roots it read",
              invQueued && store.queuedTasks.isEmpty)
    }

    func homelessAsks() async {
        // 33. An investigation, or an ask stored without its home, would still run in the
        //     primary root: one whose repo left the roots is neither started nor kept, and
        //     its drop is said.
        store.pinRoots([rootA, mixed])
        store.requestedWork = []
        store.queuedTasks = []
        let goneNumber = 9_100_002
        let goneInvestigation = InvestigateConfig(
            number: goneNumber, messageID: "qt-inv2", sender: "qt", channel: "qt", permalink: "",
            text: "t", summary: "s", reportPath: feed.appendingPathComponent("inv2.md").path,
            owner: "o2", repo: "beta")
        store.requestOne(Store.RequestedWork(number: goneNumber, url: "", author: "",
                                             config: .investigate(goneInvestigation), repo: "o2/beta"))
        let goneInvKey = AgentTaskQueue.key(auditAction: InvestigateConfig.kind, item: String(goneNumber))
        store.pinRoots([rootA])
        store.autoTaskLimit = 2
        await store.drainQueuedTasks(snaps: [], closed: [], read: [rootA])
        store.autoTaskLimit = 1
        check("the drain starts no investigation asked in a root just taken out",
              store.queuedTasks.map(\.id) == [goneInvKey])
        let homeless = ReviewConfig(depth: "deep", target: .mine, me: "alice",
                                    includeDrafts: true, includeReady: false)
        store.requestedWork.append(Store.RequestedWork(
            number: 90013, url: "https://github.com/o2/beta/pull/90013", author: "",
            config: .review(homeless.forPR(90013)), repo: "o2/beta"))
        let dropsBefore = feedDetails("queue-drop").count
        store.offerRequestedWork()
        store.commitQueue()
        let goneDrops = feedDetails("queue-drop").dropFirst(dropsBefore)
        check("…and the offer drops it and an ask stored without its home, saying so",
              store.requestedWork.isEmpty && store.queuedTasks.isEmpty && goneDrops.count == 2
                  && goneDrops.allSatisfy { $0.hasSuffix(" - o2/beta is no longer a repo root, not run") })
        let legacyNumber = 9_100_003
        let legacyInvestigation = InvestigateConfig(
            number: legacyNumber, messageID: "qt-inv3", sender: "qt", channel: "qt", permalink: "",
            text: "t", summary: "s", reportPath: feed.appendingPathComponent("inv3.md").path,
            owner: "o2", repo: "beta")
        store.requestOne(Store.RequestedWork(number: legacyNumber, url: "", author: "",
                                             config: .investigate(legacyInvestigation)))
        store.offerRequestedWork()
        store.commitQueue()
        let legacyInvKey = AgentTaskQueue.key(auditAction: InvestigateConfig.kind, item: String(legacyNumber))
        check("…but one stored naming no repo runs in the primary root, kept",
              store.requestedWork.map(\.key) == [legacyInvKey]
                  && store.queuedTasks.map(\.id) == [legacyInvKey]
                  && feedDetails("queue-drop").count == dropsBefore + 2)
    }

    func quotedSenderBans() async {
        // 33b. A Comms investigation's prompt quotes each message of its conversation, so a
        //      ban of any sender it quotes refuses it at dispatch, not only of the newest's.
        store.requestedWork = []
        store.queuedTasks = []
        func ask(_ number: Int, quoting older: String) -> String {
            func part(_ id: String, _ n: Int) -> InvestigateConfig.Part {
                InvestigateConfig.Part(sender: id, senderID: id, ts: CommsTS.string(n), permalink: "",
                                       text: "t")
            }
            let cfg = InvestigateConfig(
                number: number, messageID: "qt-inv-\(number)", sender: "U0QTANNA", senderID: "U0QTANNA",
                channel: "qt", permalink: "", text: "t",
                parts: [part(older, number - 1), part("U0QTANNA", number)], summary: "s",
                reportPath: feed.appendingPathComponent("\(number).md").path,
                owner: rootA.owner, repo: rootA.repo)
            store.requestOne(Store.RequestedWork(number: number, url: "", author: cfg.banLogin,
                                                 config: .investigate(cfg), repo: rootA.key))
            return AgentTaskQueue.key(auditAction: InvestigateConfig.kind, item: String(number))
        }
        let quotesBanned = ask(9_100_004, quoting: "U0QTMAL")
        let quotesNoBan = ask(9_100_005, quoting: "U0QTCAROL")
        try? Data(#"{"banned":[{"login":"slack:U0QTMAL"}]}"#.utf8).write(to: BanList.fileURL)
        let skipsBefore = feedDetails("ban-skip").count
        // Held by the queue's switch, one the ban gate passes queues rather than spawns.
        let wasAutoRun = store.queueAutoRun
        store.queueAutoRun = false
        var outcomes: [Store.DispatchOutcome] = []
        for key in [quotesBanned, quotesNoBan] {
            guard let task = store.queuedTasks.first(where: { $0.id == key }) else { continue }
            outcomes.append(await store.dispatchAgent(task.job, source: .auto))
        }
        store.queueAutoRun = wasAutoRun
        let skips = feedDetails("ban-skip").dropFirst(skipsBefore)
        check("a queued investigation quoting a since-banned sender who did not write its newest "
              + "message is refused at dispatch, one quoting no banned sender is not: \(outcomes)",
              outcomes == [.banned, .atCapacity])
        check("…saying a sender it quotes is banned: \(Array(skips))",
              skips.count == 1
                  && skips.first?.hasSuffix("a sender it quotes is banned (the ask is dropped)") == true)
        try? FileManager.default.removeItem(at: BanList.fileURL)
        store.requestedWork = []
        store.queuedTasks = []
    }

    func headlessDispatch() async {
        // 34. Past a free bay a dispatch reaches the terminal, which no self-test may
        //     open (`AgentSpawner.refuseHeadless`): it fails, counted, and no agent runs.
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        store.queueAutoRun = true
        store.autoTaskLimit = 1
        let refusedBefore = AgentSpawner.refusedTerminals
        let freeBay = await store.dispatchAgent(job(91, author: "qt-outsider", counter: nil),
                                                source: .auto)
        // A terminal answers its AppleScript before the agent's shell starts.
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        probe.arguments = ["-f", agents.path]
        let found = Pipe()
        probe.standardOutput = found
        try? probe.run()
        probe.waitUntilExit()
        let spawned = String(decoding: found.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").count
        check("a dispatch past a free bay fails, its terminal refused once, and starts no agent",
              freeBay == .failed(AgentSpawner.SpawnError.headless.localizedDescription)
                  && AgentSpawner.refusedTerminals == refusedBefore + 1 && spawned == 0
                  && AgentRegistry.load().isEmpty)
        // A prompt whose build lost an asset never reaches it. This process has read its
        // assets already, so queries that do not exist stand in for a broken one.
        var lostLoad = ""
        func lostPrompt() -> String {
            for query in ["qt-no-such-query", "qt-no-such-query-either"] {
                do { _ = try CoreAssets.graphql(query) } catch where lostLoad.isEmpty {
                    lostLoad = (error as? CoreAssets.CoreError)?.message ?? ""
                } catch {}
            }
            return "partial"
        }
        let (terminalsLost, failedLost) = (AgentSpawner.refusedTerminals, feedDetails("spawn-failed").count)
        let lost = await store.dispatchAgent(
            Store.AgentJob(kind: "conflicts", auditAction: "conflicts", label: "Resolve · #92",
                           prompt: lostPrompt(),
                           prURL: "https://github.com/software-mansion/argent/pull/92", prNumber: 92),
            source: .panel)
        let lostWhy = "couldn't build the prompt: \(lostLoad)"
        check("a prompt that lost an asset fails with its first failed load, asks for no terminal and books no run",
              !lostLoad.isEmpty && lost == .failed(lostWhy)
                  && AgentSpawner.refusedTerminals == terminalsLost && AgentRegistry.load().isEmpty
                  && feedDetails("spawn-failed").dropFirst(failedLost) == ["Resolve · #92 failed to spawn: \(lostWhy)"])
        var whole = ConflictConfig(target: .specific, me: "qt", specificPR: "93")
        whole.home = argent
        func wholeAmidLoss() -> String {
            let elsewhere = DispatchSemaphore(value: 0)
            Task.detached { _ = try? CoreAssets.graphql("qt-no-such-query-elsewhere"); elsewhere.signal() }
            elsewhere.wait()
            return whole.buildPrompt()
        }
        let wholeOutcome = await store.dispatchAgent(
            Store.AgentJob(kind: "conflicts", auditAction: "conflicts", label: "Resolve · #93",
                           prompt: wholeAmidLoss(),
                           prURL: "https://github.com/software-mansion/argent/pull/93", prNumber: 93),
            source: .panel)
        check("…while a whole prompt built after it, as another task lost an asset, goes on to the terminal",
              wholeOutcome == .failed(AgentSpawner.SpawnError.headless.localizedDescription)
                  && AgentSpawner.refusedTerminals == terminalsLost + 1 && AgentRegistry.load().isEmpty)
        store.queueAutoRun = autoRun
        store.prAutofixEnabled = heldAsk.prAutofix
        store.reviewRequestsEnabled = heldAsk.reviewReqs
        store.headlessJSON = nil
        store.autofixPollError = nil
        store.requestedWork = []
        store.queuedTasks = []
        emptyBook()
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }
        store.pinRoots([argent])
    }

    func executeNowDuringBayCount() async {
        // 34b. The drain's bay count is a suspension, and an "execute now" landing in it
        //      starts the task there and then. An issue fix has no PR for the gate's
        //      in-flight check to catch, so the drain has to find its row gone itself.
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        store.queueAutoRun = true
        store.autoTaskLimit = 8
        store.issues = [OpenIssue(number: 31, title: "issue 31",
                                  url: "https://github.com/software-mansion/argent/issues/31",
                                  author: "alice", authorAssociation: "MEMBER", createdAt: Date(),
                                  updatedAt: Date(), commentCount: 0, assignees: [], labels: [],
                                  memberResponded: false)]
        _ = store.requestIssueSweep(IssueConfig(depth: "deep", me: "alice"))
        let refusedBefore = AgentSpawner.refusedTerminals
        let pressed = store.queuedTasks.first { $0.id == key("issues", 31) }
        // Queued in this order on the main actor: the drain runs to its count, the click
        // runs in it.
        let drain = Task { await self.store.drainQueuedTasks(snaps: [], closed: []) }
        let click = Task { await self.store.executeQueuedTask(self.key("issues", 31)) }
        await drain.value
        await click.value
        check("an issue fix pressed while the drain counts its bays asks for one terminal: "
              + "\(AgentSpawner.refusedTerminals - refusedBefore)",
              AgentSpawner.refusedTerminals == refusedBefore + 1)
        check("…and a drain reaching it once that start has ended takes nothing",
              pressed.map { !store.beginStarting($0) } == true && store.startingTasks.isEmpty)
        store.error = nil
        store.queueAutoRun = autoRun
        store.autoTaskLimit = 1
        store.requestedWork = []
        store.queuedTasks = []
        store.issues = []
        emptyBook()
    }

    func argentPR(_ n: Int) -> String { "https://github.com/software-mansion/argent/pull/\(n)" }

    func search(_ nodes: [String]) -> String {
        #"{"data":{"search":{"nodes":["# + nodes.joined(separator: ",") + "]}}}"
    }

    func checkRun(_ name: String, _ conclusion: String, id: String? = nil) -> String {
        #"{\#(id.map { #""id":"\#($0)","# } ?? "")"name":"\#(name)","status":"COMPLETED","conclusion":"\#(conclusion)","startedAt":"2026-12-01T00:00:00Z","checkSuite":{"workflowRun":{"workflow":{"name":"CI"}}}}"#
    }

    /// A PR of mine into `base` as monitor-prs answers it, its head's checks `head`, read
    /// for commit `tip` (the head unless given).
    func ciPR(_ slug: String, _ n: Int, _ sha: String, base: String = "main", tip: String? = nil,
              head: [String]) -> String {
        let state = head.contains { $0.contains("FAILURE") || $0.contains("CANCELLED") } ? "FAILURE" : "SUCCESS"
        return #"{"number":\#(n),"title":"t","url":"https://github.com/\#(slug)/pull/\#(n)","isDraft":false,"mergeable":"MERGEABLE","reviewDecision":"","headRefOid":"\#(sha)","baseRefName":"\#(base)","reviewThreads":{"nodes":[]},"tip":{"nodes":[{"commit":{"oid":"\#(tip ?? sha)","statusCheckRollup":{"state":"\#(state)","contexts":{"nodes":[\#(head.joined(separator: ","))]}}}}]}}"#
    }

    /// base-checks' answer: a newest commit, b2, with no checks yet, then b1 with `checks`.
    func baseAnswer(_ checks: [String]) -> String {
        #"{"data":{"repository":{"ref":{"target":{"history":{"nodes":[{"oid":"b2","statusCheckRollup":null},{"oid":"b1","statusCheckRollup":{"contexts":{"nodes":["# + checks.joined(separator: ",") + "]}}}]}}}}}}"
    }

    func failingCI() async {
        // 35. Failing CI on my PRs: a head failing a check its base branch passes is owed a
        //     Fix-CI agent, through the conflict fixes' band, switch and drain re-check, with
        //     its attempts stamped by head. At capacity, so finds queue.
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        store.headlessJSON = [:]
        store.prAutofixEnabled = true
        store.queueAutoRun = true
        store.autoTaskLimit = 1
        bookAgent(1, ahead: 86_400)
        func baseCalls() -> [String] {
            ((try? String(contentsOf: heldLog, encoding: .utf8)) ?? "").split(separator: "\n")
                .map(String.init).filter { $0.hasPrefix("base-") }
        }
        setenv("DIPLOMAT_GH", heldStub.path, 1)
        try? FileManager.default.removeItem(at: heldLog)
        let passingIntoDev = ciPR("software-mansion/argent", 95004, "g1", base: "dev", head: [checkRun("build", "SUCCESS")])
        heldAnswer("author", "argent", search([
            ciPR("software-mansion/argent", 95001, "c1", head: [checkRun("build", "FAILURE"), checkRun("lint", "FAILURE")]),
            ciPR("software-mansion/argent", 95002, "d1", head: [checkRun("lint", "FAILURE")]),
            passingIntoDev,
        ]))
        heldAnswer("base", "argent", baseAnswer([checkRun("build", "SUCCESS"), checkRun("lint", "FAILURE")]))
        let ciSnaps = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true)) ?? []
        let ciBaseCalls = baseCalls()
        check("a read of my PRs judges each failing check against its base branch: one the base passes "
              + "is owed, one it fails too is not: "
              + "\(ciSnaps.map { "#\($0.number) \($0.baseRef) \($0.ciState) \($0.ciFailing) \($0.ciRegressions)" })",
              ciSnaps.map(\.baseRef) == ["main", "main", "dev"]
                  && ciSnaps.map(\.ciState) == ["FAILURE", "FAILURE", "SUCCESS"]
                  && ciSnaps.map(\.ciFailing) == [["CI / build", "CI / lint"], ["CI / lint"], []]
                  && ciSnaps.map(\.ciRegressions) == [["CI / build"], [], []])
        check("…reading that branch once for its two failing PRs, and the passing PR's not at all: \(ciBaseCalls)",
              ciBaseCalls == ["base-argent owner=software-mansion ref=refs/heads/main"])
        try? FileManager.default.removeItem(at: heldLog)
        heldAnswer("author", "argent", search([passingIntoDev]))
        let passingRead = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true)) ?? []
        check("…and no base branch with no PR failing a check: \(baseCalls())",
              passingRead.count == 1 && baseCalls().isEmpty)
        heldAnswer("author", "argent", search([ciPR("software-mansion/argent", 95005, "h1", base: "",
                                                    head: [checkRun("build", "FAILURE")])]))
        let noBase = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true))?.first
        check("…nor for a failing PR naming none, which stays unjudged: "
              + "\(noBase.map { "\($0.ciFailing) \($0.ciRegressions)" } ?? "none") \(baseCalls())",
              noBase?.ciFailing == ["CI / build"] && noBase?.ciRegressions == [] && baseCalls().isEmpty)
        heldAnswer("author", "argent", search([ciPR("software-mansion/argent", 95001, "c1",
                                                    head: [checkRun("build", "FAILURE")])]))
        heldFail("base", "argent", true)
        let baseReadFailed = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true)) == nil
        check("…while a base read that fails fails the read of the root's PRs", baseReadFailed)
        heldFail("base", "argent", false)
        /// The CI rows one cycle queues for this fetch of my PRs.
        func ciRowsOf(_ snaps: [PRSnapshot]) async -> [String] {
            store.queuedTasks = []
            await store.reconcileMyCIFailures(snaps: snaps, now: Date())
            store.commitQueue()
            return store.queuedTasks.map(\.id).filter { $0.hasPrefix("ci:") }
        }
        try? FileManager.default.removeItem(at: heldLog)
        heldAnswer("author", "argent", search([ciPR("software-mansion/argent", 95006, "k2", tip: "k1",
                                                    head: [checkRun("build", "FAILURE")])]))
        let lagging = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true)) ?? []
        let laggingRows = await ciRowsOf(lagging)
        check("checks read for a commit behind the head are not the head's: none fail, nothing is owed, "
              + "no base is read: \(lagging.map { "'\($0.ciState)' \($0.ciFailing)" }) \(laggingRows) \(baseCalls())",
              lagging.map(\.ciState) == [""] && lagging.map(\.ciFailing) == [[]]
                  && laggingRows.isEmpty && baseCalls().isEmpty)
        heldAnswer("author", "argent", search([ciPR("software-mansion/argent", 95007, "m1",
                                                    head: [checkRun("build", "CANCELLED"), checkRun("lint", "SUCCESS")])]))
        heldAnswer("base", "argent", baseAnswer([checkRun("build", "SUCCESS"), checkRun("lint", "SUCCESS")]))
        let cancelled = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true)) ?? []
        let cancelledRows = await ciRowsOf(cancelled)
        check("a check cancelled at the head that its base passes is owed a CI fix: "
              + "\(cancelled.map { "\($0.ciFailing) \($0.ciRegressions)" }) \(cancelledRows)",
              cancelled.map(\.ciRegressions) == [["CI / build"]] && cancelledRows == [key("ci", 95007)])
        let verify = heldDir.appendingPathComponent("verify.json")
        try? #"{"data":{"nodes":[{"id":"r1","annotations":{"nodes":[{"message":"The job was not started because your account is locked due to a billing issue."}]}},{"id":"r2","annotations":{"nodes":[{"message":"Process completed with exit code 1."}]}}]}}"#
            .write(to: verify, atomically: true, encoding: .utf8)
        heldAnswer("author", "argent", search([
            ciPR("software-mansion/argent", 95008, "n1", head: [checkRun("build", "FAILURE", id: "r1")]),
            ciPR("software-mansion/argent", 95009, "p1", head: [checkRun("build", "FAILURE", id: "r1"),
                                                                checkRun("lint", "FAILURE", id: "r2")]),
        ]))
        let locked = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true)) ?? []
        let lockedRows = await ciRowsOf(locked)
        check("a check GitHub never started is owed no CI fix, one that ran and failed beside it is: "
              + "\(locked.map { "\($0.ciFailing) \($0.ciRegressions)" }) \(lockedRows)",
              locked.map(\.ciRegressions) == [[], ["CI / lint"]] && lockedRows == [key("ci", 95009)])
        // b2 has no checks; b1's build never started, which is no failure to share.
        heldAnswer("author", "argent", search([ciPR("software-mansion/argent", 95010, "q1",
                                                    head: [checkRun("build", "FAILURE", id: "r2")])]))
        heldAnswer("base", "argent", baseAnswer([checkRun("build", "FAILURE", id: "r1")]))
        let lockedBase = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true)) ?? []
        check("…and one never started on the base does not excuse the PR's own failure: "
              + "\(lockedBase.map { "\($0.ciRegressions) '\($0.ciSharedAt)'" })",
              lockedBase.map(\.ciRegressions) == [["CI / build"]] && lockedBase.map(\.ciSharedAt) == [""])
        try? FileManager.default.removeItem(at: verify)
        store.queuedTasks = []
        heldAnswer("author", "argent", nil)
        heldAnswer("base", "argent", nil)
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }

        let ciRow = key("ci", 95001)
        await store.reconcileMyCIFailures(snaps: ciSnaps, now: Date())
        _ = await offer(job(95003))
        store.commitQueue()
        let ciTask = store.queuedTasks.first { $0.id == ciRow }
        check("it queues a CI fix, and none for the PR its base fails too, behind a monitor's find in the "
              + "conflict fixes' band: \(store.queuedTasks.map(\.id))",
              store.queuedTasks.map(\.id) == [key("review-req", 95003), ciRow]
                  && AgentTaskQueue.band(ciRow) == AgentTaskQueue.band(key("conflicts", 95001)))
        check("…as the CI monitor's, stamped and booked by its head, its prompt naming the PR and only "
              + "the check its base passes: \(ciTask.map { "\($0.job.label) \($0.job.ledgerKey)" } ?? "none")",
              ciTask?.job.label == "Fix CI · #95001" && ciTask?.job.kind == "ci"
                  && ciTask?.job.counter == .ci && ciTask?.job.attemptStamp == "c1"
                  && ciTask?.job.ledgerKey == AutofixWork.ledgerKey(kind: AutofixWork.kindCI,
                                                                   prURL: argentPR(95001), headSha: "c1")
                  && ciTask?.job.directory == argent.path
                  && ciTask?.job.prompt.hasPrefix("Take PR #95001 in software-mansion/argent.") == true
                  && ciTask?.job.prompt.contains("`CI / build`") == true
                  && ciTask?.job.prompt.contains("CI / lint") == false)
        store.prAutofixEnabled = false
        let pausedHeld = store.isPaused(.ci) && store.queuedTasks.contains { $0.id == ciRow }
            && !store.drainableTasks.contains { $0.id == ciRow }
        store.autoTaskLimit = 3
        let terminalsBefore = AgentSpawner.refusedTerminals
        await store.reconcileMyCIFailures(snaps: ciSnaps, now: Date())
        store.commitQueue()
        store.autoTaskLimit = 1
        store.prAutofixEnabled = true
        check("…held for \"execute now\" while PR auto-fix is off, as a conflict fix is, a bay free or not",
              pausedHeld && store.queuedTasks.map(\.id) == [ciRow]
                  && AgentSpawner.refusedTerminals == terminalsBefore
                  && store.drainableTasks.contains { $0.id == ciRow })

        await store.drainQueuedTasks(snaps: ciSnaps, closed: [])
        let keptFailing = store.queuedTasks.contains { $0.id == ciRow }
        func ciSnap(_ sha: String, state: String, failing: [String] = ["CI / build"]) -> PRSnapshot {
            PRSnapshot(number: 95001, title: "t", url: argentPR(95001), isDraft: false,
                       mergeable: "MERGEABLE", reviewDecision: "", threadsUnresolved: 0,
                       headSha: sha, ciState: state, ciRegressions: failing)
        }
        await store.drainQueuedTasks(snaps: [ciSnap("c2", state: "PENDING", failing: [])], closed: [])
        check("the drain keeps a queued CI fix while its head fails, and drops it once the fetch says "
              + "it does not", keptFailing && !store.queuedTasks.contains { $0.id == ciRow })

        func ciRecords() -> [String: ReviewAttempt] { heldRecords("myCIAttempts", as: ReviewAttempt.self) }
        let ciItem = "software-mansion/argent#95001"
        if let ciTask { store.recordQueuedAttempt(ciTask) }
        let ciStarted = ciRecords()[ciItem]
        check("a queued CI fix that starts records its head on the CI monitor's ladder: "
              + "\(ciStarted.map { "\($0.requestedAt) \($0.attempts)" } ?? "none")",
              ciStarted?.requestedAt == "c1" && ciStarted?.attempts == 1 && ciStarted?.concludedAt == nil)
        /// The CI fix one cycle at `now` offers for `snaps`.
        func ciOffered(_ snaps: [PRSnapshot], at now: Date) async -> Store.QueuedAgentTask? {
            store.queuedTasks = []
            await store.reconcileMyCIFailures(snaps: snaps, now: now)
            store.commitQueue()
            return store.queuedTasks.first { $0.id == ciRow }
        }
        let retrySoon = await ciOffered(ciSnaps, at: Date().addingTimeInterval(60))
        let retryLater = await ciOffered(ciSnaps, at: Date().addingTimeInterval(ReviewReconcile.retryBase + 60))
        check("the same failing head is not offered again inside the backoff, and is retried past it",
              retrySoon == nil && retryLater?.attemptNumber == 2 && retryLater?.job.attemptStamp == "c1")
        let pushedSoon = await ciOffered([ciSnap("c2", state: "FAILURE")], at: Date().addingTimeInterval(30 * 60))
        let pushedLater = await ciOffered([ciSnap("c2", state: "FAILURE")],
                                          at: Date().addingTimeInterval(ReviewReconcile.reRequestCooldown + 60))
        check("a new failing head waits out the hour after the last dispatch, then counts on from the "
              + "attempts before it: \(pushedLater.map { "\($0.attemptNumber)" } ?? "none")",
              pushedSoon == nil && pushedLater?.attemptNumber == 2 && pushedLater?.job.attemptStamp == "c2")
        let ladderRecords = store.headlessJSON?["myCIAttempts"]
        let sixth = Date()
        store.headlessJSON?["myCIAttempts"] = try? JSONEncoder().encode(
            [ciItem: ReviewAttempt(requestedAt: "c1", lastDispatchedAt: sixth, attempts: 6)])
        let sixthSoon = await ciOffered([ciSnap("c2", state: "FAILURE")], at: sixth.addingTimeInterval(159 * 60))
        let sixthLater = await ciOffered([ciSnap("c2", state: "FAILURE")], at: sixth.addingTimeInterval(161 * 60))
        check("…so after six fixes a new failing head waits the ladder's 160 minutes, not the hour, as the "
              + "seventh: \(sixthLater.map { "\($0.attemptNumber)" } ?? "none")",
              sixthSoon == nil && sixthLater?.attemptNumber == 7)
        store.headlessJSON?["myCIAttempts"] = ladderRecords

        setenv("DIPLOMAT_CLAUDE_DIR", claude.path, 1)
        let ciRun = AgentState.RunRecord(
            runID: AgentRegistry.newRunID(now: Date().timeIntervalSince1970),
            dispatchedAt: Date().timeIntervalSince1970 - 600, prNumber: 95001, prURL: argentPR(95001),
            kind: "ci", label: "Auto · Fix CI · #95001",
            ledgerKey: AutofixWork.ledgerKey(kind: AutofixWork.kindCI, prURL: argentPR(95001), headSha: "c1"),
            pid: 4242)
        AgentRegistry.createRun(ciRun, prompt: "fix ci")
        try? "idle \(Date().timeIntervalSince1970)\n"
            .write(to: AgentRegistry.activityPath(ciRun.runID), atomically: true, encoding: .utf8)
        // Retired among a reconcile's awaits, whose save must not undo the conclusion.
        Store.ciReconcileGate = { _ = await self.store.settleAgents() }
        await store.reconcileMyCIFailures(snaps: ciSnaps, now: Date().addingTimeInterval(60))
        Store.ciReconcileGate = nil
        unsetenv("DIPLOMAT_CLAUDE_DIR")
        let ciRetired = !AgentRegistry.load().contains { $0.runID == ciRun.runID }
        check("a CI fix that reported its turn over concludes its head's record as it retires, a "
              + "reconcile under way meanwhile included",
              ciRetired && ciRecords()[ciItem]?.concludedAt != nil)
        let afterConclusion = await ciOffered(ciSnaps, at: Date().addingTimeInterval(ReviewReconcile.retryMaxBackoff + 60))
        check("…so that head is not retried, however long it fails", afterConclusion == nil)

        await store.reconcileMyCIFailures(snaps: [ciSnap("c3", state: "PENDING", failing: [])], now: Date())
        let keptPending = ciRecords()[ciItem] != nil
        await store.reconcileMyCIFailures(snaps: [ciSnap("c3", state: "FAILURE", failing: [])], now: Date())
        let keptFailure = ciRecords()[ciItem] != nil
        await store.reconcileMyCIFailures(snaps: [ciSnap("c3", state: "SUCCESS", failing: [])], now: Date())
        check("a CI record is kept while its PR's head is pending or failing, and dropped once it passes",
              keptPending && keptFailure && ciRecords()[ciItem] == nil)

        func conflictRecords() -> [String: ReviewAttempt] { heldRecords("myConflictAttempts", as: ReviewAttempt.self) }
        let conflictRow = key("conflicts", 95001)
        /// The conflict fix one cycle at `now` offers for PR 95001 conflicting at `head`.
        func conflictOffered(_ head: String, at now: Date) async -> Store.QueuedAgentTask? {
            store.queuedTasks = []
            await store.reconcileMyConflicts(
                snaps: [PRSnapshot(number: 95001, title: "t", url: argentPR(95001), isDraft: false,
                                   mergeable: "CONFLICTING", reviewDecision: "", threadsUnresolved: 0,
                                   headSha: head)], now: now)
            store.commitQueue()
            return store.queuedTasks.first { $0.id == conflictRow }
        }
        let conflictTask = await conflictOffered("k1", at: Date())
        if let conflictTask { store.recordQueuedAttempt(conflictTask) }
        check("a queued conflict fix that starts records its head: "
              + "\(conflictRecords()[ciItem].map { "\($0.requestedAt) \($0.attempts)" } ?? "none")",
              conflictTask?.job.attemptStamp == "k1" && conflictRecords()[ciItem]?.requestedAt == "k1"
                  && conflictRecords()[ciItem]?.attempts == 1)
        let third = Date()
        store.headlessJSON?["myConflictAttempts"] = try? JSONEncoder().encode(
            [ciItem: ReviewAttempt(requestedAt: "k1", lastDispatchedAt: third, attempts: 3)])
        let fourth = await conflictOffered("k1", at: third.addingTimeInterval(ReviewReconcile.retryMaxBackoff + 60))
        let newHeadSoon = await conflictOffered("k2", at: third.addingTimeInterval(59 * 60))
        let newHead = await conflictOffered("k2", at: third.addingTimeInterval(61 * 60))
        check("a head three runs left conflicting is not offered again; a new head is, an hour after the "
              + "last dispatch, as a first attempt: \(fourth.map { "\($0.attemptNumber)" } ?? "none") "
              + "\(newHead.map { "\($0.attemptNumber) \($0.job.attemptStamp)" } ?? "none")",
              fourth == nil && newHeadSoon == nil && newHead?.attemptNumber == 1
                  && newHead?.job.attemptStamp == "k2")
        store.conflictAttempts = 4
        let fourthSet = await conflictOffered("k1", at: third.addingTimeInterval(ReviewReconcile.retryMaxBackoff + 60))
        store.conflictAttempts = 0
        let attemptsFloor = store.conflictAttempts
        store.conflictAttempts = 3
        check("…but with four runs set it is, as the fourth; 0 set reads as 1: "
              + "\(fourthSet.map { "\($0.attemptNumber)" } ?? "none") \(attemptsFloor)",
              fourthSet?.attemptNumber == 4 && attemptsFloor == 1)
        store.headlessJSON?["myConflictAttempts"] = try? JSONEncoder().encode(
            [ciItem: ReviewAttempt(requestedAt: "k1", lastDispatchedAt: Date(), attempts: 1)])
        setenv("DIPLOMAT_CLAUDE_DIR", claude.path, 1)
        let conflictRun = AgentState.RunRecord(
            runID: AgentRegistry.newRunID(now: Date().timeIntervalSince1970),
            dispatchedAt: Date().timeIntervalSince1970 - 600, prNumber: 95001, prURL: argentPR(95001),
            kind: "conflicts", label: "Auto · Resolve · #95001",
            ledgerKey: AutofixWork.ledgerKey(kind: AutofixWork.kindConflicts, prURL: argentPR(95001),
                                             headSha: "k1"),
            pid: 4243)
        AgentRegistry.createRun(conflictRun, prompt: "resolve")
        try? "idle \(Date().timeIntervalSince1970)\n"
            .write(to: AgentRegistry.activityPath(conflictRun.runID), atomically: true, encoding: .utf8)
        _ = await store.settleAgents()
        unsetenv("DIPLOMAT_CLAUDE_DIR")
        let conflictRetired = !AgentRegistry.load().contains { $0.runID == conflictRun.runID }
        let afterConflictConclusion = await conflictOffered(
            "k1", at: Date().addingTimeInterval(ReviewReconcile.retryMaxBackoff + 60))
        check("a conflict fix that reported its turn over concludes its head, which is not offered again",
              conflictRetired && conflictRecords()[ciItem]?.concludedAt != nil && afterConflictConclusion == nil)
        store.headlessJSON?["myConflictAttempts"] = nil
        store.queuedTasks = []

        // A whole poll, over two roots one of which cannot be read.
        store.pinRoots([rootA, rootB])
        store.queuedTasks = []
        store.autofixPollError = nil
        setenv("DIPLOMAT_GH", heldStub.path, 1)
        heldAnswer("author", "alpha", search([ciPR("o1/alpha", 95011, "e1", head: [checkRun("build", "FAILURE")])]))
        heldAnswer("base", "alpha", baseAnswer([checkRun("build", "SUCCESS")]))
        heldFail("author", "beta", true)
        let ciHeld = ReviewAttempt(requestedAt: "f1", lastDispatchedAt: Date(), attempts: 1)
        store.headlessJSON?["myCIAttempts"] = try? JSONEncoder().encode(["o2/beta#95012": ciHeld,
                                                                         "o1/alpha#95013": ciHeld])
        await store.runAutofixPollOnce()
        heldFail("author", "beta", false)
        let ciLedger = AutofixWork.ledgerKey(kind: AutofixWork.kindCI,
                                             prURL: "https://github.com/o1/alpha/pull/95011", headSha: "e1")
        let alphaCIRow = AgentTaskQueue.key(auditAction: "ci", item: "o1/alpha#95011")
        check("a poll queues a CI fix for a PR its fetch reads failing, owed in the ledger by its head: "
              + "\(store.queuedTasks.map(\.id))",
              store.autofixPollError == nil && store.queuedTasks.map(\.id).contains(alphaCIRow)
                  && TelemetryLog.load().tasks.contains { $0.key == ciLedger && $0.queuedAt != nil })
        check("…keeps the CI record of a root it could not read, and drops one of a PR no longer open",
              ciRecords()["o2/beta#95012"] == ciHeld && ciRecords()["o1/alpha#95013"] == nil)
        // The next poll reads alpha's PRs but not its base branch.
        heldFail("base", "alpha", true)
        store.headlessJSON?["myCIAttempts"] = try? JSONEncoder().encode(["o1/alpha#95013": ciHeld])
        let unreadBeforeBase = unreadLines().count
        await store.runAutofixPollOnce()
        let baseUnread = unreadLines().dropFirst(unreadBeforeBase).filter { $0.action == "root-read-failed" }
        check("a root whose base read fails is held as one whose PRs cannot be read: its row and records "
              + "stand, said once: \(baseUnread.map(\.detail))",
              store.autofixPollError == nil && store.queuedTasks.map(\.id).contains(alphaCIRow)
                  && ciRecords()["o1/alpha#95013"] == ciHeld
                  && baseUnread.map(\.detail).count == 1
                  && baseUnread.first?.detail.hasPrefix("PRs of o1/alpha unreadable, its work waits: ") == true)
        heldFail("base", "alpha", false)
        heldAnswer("author", "alpha", nil)
        heldAnswer("base", "alpha", nil)
        store.prAutofixEnabled = heldAsk.prAutofix
        store.queueAutoRun = autoRun
        store.headlessJSON = nil
        store.autofixPollError = nil
        store.queuedTasks = []
        emptyBook()
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }
        store.pinRoots([argent])
    }

    func myPRThreadsDepth() async {
        // 35a. The run answering review threads on my PRs goes at `autofixThreadsDepth`.
        //      At capacity, so finds queue with their prompts.
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        store.prAutofixEnabled = true
        store.queueAutoRun = true
        store.autoTaskLimit = 1
        bookAgent(1, ahead: 86_400)
        func depthsQueued(_ n: Int) async -> [String] {
            store.queuedTasks = []
            let s = PRSnapshot(number: n, title: "t", url: argentPR(n), isDraft: false,
                               mergeable: "MERGEABLE", reviewDecision: "", threadsUnresolved: 1,
                               threadsIOwe: 1, headSha: "t\(n)")
            await store.reconcileMyReviews(snaps: [s], now: Date())
            store.commitQueue()
            let prompt = store.queuedTasks.first { $0.id == key("review-reply", n) }?.job.prompt ?? ""
            return ["quick", "standard", "deep"].filter {
                prompt.contains(ReviewCatalog.depth(id: $0).fragment.prefix(60))
            }
        }
        let byDefault = await depthsQueued(95101)
        store.autofixThreadsDepth = "quick"
        let chosen = await depthsQueued(95102)
        store.autofixThreadsDepth = "severe"
        let unknown = store.autofixThreadsDepth
        let fallback = await depthsQueued(95103)
        check("the run answering threads on my PRs goes deep by default, at the depth set, and deep "
              + "for one the ladder lacks: \(byDefault) \(chosen) \(unknown) \(fallback)",
              byDefault == ["deep"] && chosen == ["quick"] && unknown == "deep" && fallback == ["deep"])
        store.queuedTasks = []
        emptyBook()
    }

    func sharedCIComments() async {
        // 35b. A PR of mine whose every failing check its base fails too is commented on by
        //      the poll, once per head and only while a Fix-CI agent could start; once its
        //      base passes them, a head a run concluded is asked again. At capacity, so finds
        //      queue.
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        store.headlessJSON = [:]
        store.autofixPollError = nil
        store.prAutofixEnabled = true
        store.queueAutoRun = true
        store.autoTaskLimit = 1
        bookAgent(1, ahead: 86_400)
        let logins = (me: store.me, override: store.usernameOverride)
        store.me = "alice"
        store.usernameOverride = ""
        store.pinRoots([argent])
        setenv("DIPLOMAT_GH", heldStub.path, 1)
        let postedFile = heldDir.appendingPathComponent("posted")
        try? FileManager.default.removeItem(at: heldLog)
        try? FileManager.default.removeItem(at: postedFile)
        /// The argv of each `gh pr comment` so far.
        func posted() -> [[String]] {
            ((try? String(contentsOf: postedFile, encoding: .utf8)) ?? "").components(separatedBy: "\0\0")
                .filter { !$0.isEmpty }.map { $0.components(separatedBy: "\0") }
        }
        func commentReads() -> [String] {
            ((try? String(contentsOf: heldLog, encoding: .utf8)) ?? "").split(separator: "\n")
                .map(String.init).filter { $0.hasPrefix("pr-comments-") }
        }
        func comment(_ n: Int, _ body: String?) -> [String] {
            ["pr", "comment", "\(n)", "-R", "software-mansion/argent", "--body", body ?? "-"]
        }
        func shared(_ n: Int, _ head: String, url: String? = nil, state: String = "FAILURE",
                    failing: [String] = ["CI / lint"], regressions: [String] = []) -> PRSnapshot {
            PRSnapshot(number: n, title: "t", url: url ?? argentPR(n), isDraft: false, mergeable: "MERGEABLE",
                       reviewDecision: "", threadsUnresolved: 0, headSha: head, baseRef: "main",
                       ciState: state, ciFailing: failing, ciRegressions: regressions, ciSharedAt: "b1")
        }
        func listed(_ n: Int, by login: String, _ body: String?) {
            let rows: [[String: Any]] = [["user": ["login": login], "body": body ?? ""]]
            try? JSONSerialization.data(withJSONObject: rows)
                .write(to: heldDir.appendingPathComponent("pr-comments-\(n).json"))
        }

        heldAnswer("author", "argent", search([ciPR("software-mansion/argent", 95031, "s1",
                                                    head: [checkRun("lint", "FAILURE")])]))
        heldAnswer("base", "argent", baseAnswer([checkRun("lint", "FAILURE")]))
        let body = CIRead.sharedComment(shared(95031, "s1"))
        await store.runAutofixPollOnce()
        let firstPoll = (posted(), commentReads(), feedDetails("ci-shared"))
        await store.runAutofixPollOnce()
        check("a poll comments once on a PR whose every failing check its base fails too, the comment "
              + "naming its head and the base commit: \(firstPoll.0) \(firstPoll.1) \(firstPoll.2)",
              store.autofixPollError == nil && body?.contains("at s1 ") == true && body?.contains("at b1.") == true
                  && firstPoll.0 == [comment(95031, body)] && firstPoll.1 == ["pr-comments-95031"]
                  && firstPoll.2 == ["Commented on #95031 that the checks failing at s1 fail on main too"]
                  && AuditRow.icon(for: "ci-shared") == "hammer.fill")
        check("…and a second poll at that head neither reads its comments again nor posts: \(posted().count)",
              posted() == [comment(95031, body)] && commentReads() == ["pr-comments-95031"])

        let restarted = Store()
        restarted.pinRoots([argent])
        restarted.prAutofixEnabled = true
        restarted.queueAutoRun = true
        restarted.me = "alice"
        listed(95031, by: "Alice", body)
        let otherBody = CIRead.sharedComment(shared(95032, "s2"))
        listed(95032, by: "bob", otherBody)
        await restarted.commentSharedCIFailures(snaps: [shared(95031, "s1"), shared(95032, "s2")])
        check("a restart reads GitHub for the comment: one of mine there at the head is not posted again, "
              + "one by another login does not count: \(posted().dropFirst(firstPoll.0.count))",
              commentReads().dropFirst(firstPoll.1.count) == ["pr-comments-95031", "pr-comments-95032"]
                  && Array(posted().dropFirst(firstPoll.0.count)) == [comment(95032, otherBody)])

        let glRoot = PRRef.LocalRepo(owner: "g", repo: "p", path: feed.appendingPathComponent("gl-ci").path,
                                     host: "gitlab.shared.example")
        store.pinRoots([argent, glRoot])
        store.pinGitLabMe("alice", host: glRoot.host)
        try? FileManager.default.removeItem(at: heldLog)
        try? FileManager.default.removeItem(at: postedFile)
        let lastBody = CIRead.sharedComment(shared(95036, "s6"))
        await store.commentSharedCIFailures(snaps: [
            shared(95033, "s3", failing: ["CI / lint", "CI / build"], regressions: ["CI / build"]),
            shared(95034, "s4", state: "SUCCESS", failing: []),
            shared(95035, "s5", url: "https://gitlab.shared.example/g/p/-/merge_requests/95035"),
            shared(95036, "s6"),
        ])
        store.pinRoots([argent])
        check("none is posted on a PR failing a check its base passes, one passing, or a GitLab merge "
              + "request: \(posted()) \(commentReads())",
              posted() == [comment(95036, lastBody)] && commentReads() == ["pr-comments-95036"])

        try? FileManager.default.removeItem(at: heldLog)
        try? FileManager.default.removeItem(at: postedFile)
        let gated = [shared(95037, "s7")]
        store.prAutofixEnabled = false
        await store.commentSharedCIFailures(snaps: gated)
        let whileAutofixOff = (posted(), commentReads())
        store.prAutofixEnabled = true
        store.queueAutoRun = false
        await store.commentSharedCIFailures(snaps: gated)
        let whileQueueOff = (posted(), commentReads())
        store.queueAutoRun = true
        await store.commentSharedCIFailures(snaps: gated)
        check("nothing is read or posted while PR auto-fix or the queue is off, and it is once both are on",
              whileAutofixOff.0.isEmpty && whileAutofixOff.1.isEmpty && whileQueueOff.0.isEmpty
                  && whileQueueOff.1.isEmpty
                  && posted() == [comment(95037, CIRead.sharedComment(gated[0]))])

        try? FileManager.default.removeItem(at: heldLog)
        try? FileManager.default.removeItem(at: postedFile)
        let unreadBefore = unreadLines().count
        let failing = [shared(95038, "s8")]
        heldFail("pr", "comments", true)
        await store.commentSharedCIFailures(snaps: failing)
        await store.commentSharedCIFailures(snaps: failing)
        heldFail("pr", "comments", false)
        let readFailed = (posted(), commentReads().count)
        heldFail("pr", "comment", true)
        await store.commentSharedCIFailures(snaps: failing)
        heldFail("pr", "comment", false)
        await store.commentSharedCIFailures(snaps: failing)
        await store.commentSharedCIFailures(snaps: failing)
        let failedBody = CIRead.sharedComment(failing[0])
        let unread = unreadLines().dropFirst(unreadBefore).map { "\($0.action) \($0.detail)" }
        check("a failed read or post is tried again next poll until it lands, said once per run of failures: "
              + "\(unread)",
              readFailed.0.isEmpty && readFailed.1 == 2 && commentReads().count == 4
                  && posted() == [comment(95038, failedBody), comment(95038, failedBody)]
                  && unread == [
                      "root-read-failed CI comments of software-mansion/argent unreadable, its work waits: "
                          + "gh exited 1: HTTP 502: Bad Gateway",
                      "root-read-recovered CI comments of software-mansion/argent readable again",
                  ])

        let quietBefore = unreadLines().count
        heldFail("pr", "comments", true)
        await store.commentSharedCIFailures(snaps: [shared(95039, "s9")])
        heldFail("pr", "comments", false)
        await store.commentSharedCIFailures(snaps: [shared(95039, "s9", regressions: ["CI / lint"])])
        let quiet = unreadLines().dropFirst(quietBefore).map(\.action)
        await store.commentSharedCIFailures(snaps: [shared(95039, "s9")])
        check("a root whose comment read failed is not readable again by a poll that read none of it: \(quiet)",
              quiet == ["root-read-failed"])

        let reItem = "software-mansion/argent#95040"
        let ran = Date()
        store.headlessJSON?["myCIAttempts"] = try? JSONEncoder().encode(
            [reItem: ReviewAttempt(requestedAt: "r1", lastDispatchedAt: ran, attempts: 1, concludedAt: ran)])
        await store.reconcileMyCIFailures(snaps: [shared(95040, "r1")], now: ran)
        let rearmed = heldRecords("myCIAttempts", as: ReviewAttempt.self)[reItem]
        store.queuedTasks = []
        await store.reconcileMyCIFailures(snaps: [shared(95040, "r1", regressions: ["CI / lint"])],
                                          now: ran.addingTimeInterval(ReviewReconcile.retryBase + 60))
        store.commitQueue()
        let asked = store.queuedTasks.first { $0.id == key("ci", 95040) }
        check("a head a run concluded is asked again, on the ladder, once its base passes the checks it "
              + "failed there too: \(asked.map { "\($0.attemptNumber) \($0.job.attemptStamp)" } ?? "none")",
              rearmed?.rearmed == true && rearmed?.attempts == 1
                  && asked?.attemptNumber == 2 && asked?.job.attemptStamp == "r1")

        let laterItem = "software-mansion/argent#95041"
        store.headlessJSON?["myCIAttempts"] = try? JSONEncoder().encode(
            [laterItem: ReviewAttempt(requestedAt: "r2", lastDispatchedAt: ran, attempts: 1)])
        await store.reconcileMyCIFailures(snaps: [shared(95041, "r2")], now: ran)
        let concludedLater = ReviewReconcile.conclude(heldRecords("myCIAttempts", as: ReviewAttempt.self),
                                                      prs: [laterItem], at: ran)
        store.headlessJSON?["myCIAttempts"] = try? JSONEncoder().encode(concludedLater)
        store.queuedTasks = []
        await store.reconcileMyCIFailures(snaps: [shared(95041, "r2", regressions: ["CI / lint"])],
                                          now: ran.addingTimeInterval(ReviewReconcile.retryBase + 60))
        store.commitQueue()
        let askedLater = store.queuedTasks.first { $0.id == key("ci", 95041) }
        check("…and so is one whose run concluded only after its base had failed them: "
              + "\(askedLater.map { "\($0.attemptNumber) \($0.job.attemptStamp)" } ?? "none")",
              askedLater?.attemptNumber == 2 && askedLater?.job.attemptStamp == "r2")

        for n in [95031, 95032] {
            try? FileManager.default.removeItem(at: heldDir.appendingPathComponent("pr-comments-\(n).json"))
        }
        try? FileManager.default.removeItem(at: postedFile)
        heldAnswer("author", "argent", nil)
        heldAnswer("base", "argent", nil)
        store.me = logins.me
        store.usernameOverride = logins.override
        store.prAutofixEnabled = heldAsk.prAutofix
        store.queueAutoRun = autoRun
        store.headlessJSON = nil
        store.autofixPollError = nil
        store.queuedTasks = []
        emptyBook()
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }
    }

    func reviewThreadPages() async {
        // 36. A PR of mine with more review threads than monitor-prs reads on its first
        //     page has the rest read, so a thread owed past that page is owed.
        func threadNode(_ by: String) -> String {
            #"{"isResolved":false,"viewerCanResolve":true,"comments":{"totalCount":1,"nodes":[{"author":{"login":"\#(by)"},"body":"b"}]}}"#
        }
        setenv("DIPLOMAT_GH", heldStub.path, 1)
        try? FileManager.default.removeItem(at: heldLog)
        heldAnswer("author", "argent", search([
            #"{"number":95021,"title":"t","url":"\#(argentPR(95021))","isDraft":false,"mergeable":"MERGEABLE","reviewDecision":"APPROVED","headRefOid":"m1","reviewThreads":{"pageInfo":{"hasNextPage":true,"endCursor":"t1"},"nodes":[\#(threadNode("alice"))]}}"#,
        ]))
        heldAnswer("threads", "argent-t1", #"{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":"t2"},"nodes":[\#(threadNode("rev"))]}}}}}"#)
        let paged = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true))?.first
        let threadCalls = ((try? String(contentsOf: heldLog, encoding: .utf8)) ?? "").split(separator: "\n")
            .map(String.init).filter { $0.hasPrefix("threads-") }
        check("a read of my PRs reads a PR's threads past the first page, so the one owed there is owed: "
              + "\(paged.map { "unresolved=\($0.threadsUnresolved) iOwe=\($0.threadsIOwe)" } ?? "none") \(threadCalls)",
              paged?.threadsUnresolved == 2 && paged?.threadsIOwe == 1
                  && threadCalls == ["threads-argent owner=software-mansion number=95021 after=t1"])
        heldFail("threads", "argent", true)
        let threadsReadFailed = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: true)) == nil
        check("…while a read of those threads that fails fails the read of the root's PRs", threadsReadFailed)
        heldFail("threads", "argent", false)
        heldAnswer("author", "argent", nil)
        heldAnswer("threads", "argent-t1", nil)
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }
    }

    func othersThreads() async {
        // 36a. With a repo's othersThreads switch off, only review threads I started count,
        //      whoever replied in one since, and the verdict (another's review) does not: a
        //      poll queues an answer over a thread of mine alone, with the rule in its
        //      prompt. At capacity, so finds queue.
        func thread(_ count: Int, _ by: String, replyTo: String?, body: String = "b") -> String {
            let reply = replyTo.map { #","replyTo":{"author":{"login":"\#($0)"}}"# } ?? ""
            return #"{"isResolved":false,"viewerCanResolve":true,"comments":{"totalCount":\#(count),"nodes":[{"author":{"login":"\#(by)"},"body":"\#(body)"\#(reply)}]}}"#
        }
        let finding = thread(1, "alice", replyTo: nil, body: #"\\[[Diplomat](x)\\]: finding"#)
        let theirs = thread(1, "rev", replyTo: nil)
        let answeredInMine = thread(2, "rev", replyTo: "Alice")
        func pr(_ n: Int, _ threads: [String]) -> String {
            #"{"number":\#(n),"title":"t","url":"\#(argentPR(n))","isDraft":false,"mergeable":"MERGEABLE","reviewDecision":"CHANGES_REQUESTED","headRefOid":"o\#(n)","reviewThreads":{"nodes":[\#(threads.joined(separator: ","))]}}"#
        }
        let logins = (me: store.me, override: store.usernameOverride)
        store.me = "alice"
        store.usernameOverride = ""
        store.requestedWork = []
        store.prAutofixEnabled = true
        store.queueAutoRun = true
        store.autoTaskLimit = 1
        setenv("DIPLOMAT_GH", heldStub.path, 1)
        heldAnswer("author", "argent", search([pr(95031, [finding, theirs, answeredInMine]), pr(95032, [theirs])]))
        func poll(on: Bool) async -> (snaps: [String], queued: [Int: String]) {
            store.othersThreadsRoots = on ? [argent.key] : []
            store.headlessJSON = [:]
            store.queuedTasks = []
            store.autofixPollError = nil
            emptyBook()
            bookAgent(1, ahead: 86_400)
            let snaps = (try? await AutofixMonitor.fetchSnapshots(root: argent, me: "alice", othersThreads: on)) ?? []
            await store.runAutofixPollOnce()
            var queued: [Int: String] = [:]
            for n in [95031, 95032] {
                if let task = store.queuedTasks.first(where: { $0.id == key("review-reply", n) }) {
                    queued[n] = task.job.prompt
                }
            }
            return (snaps.map { "#\($0.number) \($0.threadsUnresolved)/\($0.threadsIOwe)/\($0.reviewDecision)" }, queued)
        }
        let rule = "Review threads others started are theirs to answer."
        let off = await poll(on: false)
        check("switch off, a read of my PRs counts only threads I started, and no verdict: \(off.snaps)",
              off.snaps == ["#95031 2/2/", "#95032 0/0/"])
        check("…and a poll queues an answer only for the PR with a thread of mine, its prompt carrying "
              + "the rule: \(off.queued.keys.sorted()) \(store.autofixPollError ?? "")",
              off.queued.keys.sorted() == [95031] && off.queued[95031]?.contains(rule) == true)
        let on = await poll(on: true)
        check("switch on, every thread and the verdict count: \(on.snaps)",
              on.snaps == ["#95031 3/3/CHANGES_REQUESTED", "#95032 1/1/CHANGES_REQUESTED"])
        check("…and a poll queues both PRs' answers, without the rule: \(on.queued.keys.sorted())",
              on.queued.keys.sorted() == [95031, 95032] && on.queued.values.allSatisfy { !$0.contains(rule) })
        heldAnswer("author", "argent", nil)
        store.othersThreadsRoots = [argent.key]
        store.me = logins.me
        store.usernameOverride = logins.override
        store.headlessJSON = nil
        store.autofixPollError = nil
        store.queuedTasks = []
        emptyBook()
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }
    }

    func diplomatComments() async {
        // 37. The operator's `!Diplomat` comments: gh's two REST lists, read again through
        //     `commands-verify` for their editor and my 👀 (glab's `gitlab-commands` on GitLab), queue an
        //     ask per item, authorized against the signed-in login alone. At capacity, so
        //     asks queue.
        emptyBook()
        store.requestedWork = []
        store.queuedTasks = []
        store.headlessJSON = [:]
        store.queueAutoRun = true
        store.autoTaskLimit = 1
        bookAgent(1, ahead: 86_400)
        store.pinRoots([argent])
        let cmdLogins = (me: store.me, override: store.usernameOverride)
        store.me = "alice"
        store.usernameOverride = ""
        setenv("DIPLOMAT_GH", heldStub.path, 1)
        let verifyFile = heldDir.appendingPathComponent("verify.json")
        let verifyFail = heldDir.appendingPathComponent("fail-verify")
        func minutesAgo(_ minutes: Double) -> String { Commands.iso(Date().addingTimeInterval(-minutes * 60)) }
        func argentItem(_ n: Int, pull: Bool = true) -> String {
            "https://github.com/software-mansion/argent/\(pull ? "pull" : "issues")/\(n)"
        }
        func convoURL(_ id: String, _ n: Int, pull: Bool = true) -> String {
            "\(argentItem(n, pull: pull))#issuecomment-\(id)"
        }
        /// A conversation comment as `issues/comments` lists it.
        func convo(_ id: String, _ n: Int, by: String, _ body: String, at: String, pull: Bool = true,
                   updated: String? = nil) -> String {
            #"{"node_id":"\#(id)","html_url":"\#(convoURL(id, n, pull: pull))","user":{"login":"\#(by)"},"body":"\#(body)","created_at":"\#(at)","updated_at":"\#(updated ?? at)"}"#
        }
        /// An inline comment as `pulls/comments` lists it.
        func inline(_ id: String, _ n: Int, by: String, _ body: String, at: String) -> String {
            #"{"node_id":"\#(id)","html_url":"\#(argentItem(n))#discussion_\#(id)","user":{"login":"\#(by)"},"body":"\#(body)","path":"src/a.ts","line":12,"original_line":12,"created_at":"\#(at)","updated_at":"\#(at)"}"#
        }
        /// `list`'s answer; with `since`, to the read from that time alone.
        func listed(_ list: String, _ rows: [String]?, since: String? = nil) {
            heldAnswer("comments", "argent-\(list)" + (since.map { "@\($0)" } ?? ""),
                       rows.map { "[" + $0.joined(separator: ",") + "]" })
        }
        /// `commands-verify`'s node: who wrote the comment, who last edited it, its body, my 👀.
        func node(_ id: String, by: String, editor: String? = nil, eyes: Bool = false, _ body: String) -> String {
            let edited = editor.map { #"{"login":"\#($0)"}"# } ?? "null"
            let reactions = eyes ? #"[{"content":"EYES","viewerHasReacted":true}]"# : "[]"
            return #"{"id":"\#(id)","author":{"login":"\#(by)"},"editor":\#(edited),"body":"\#(body)","reactionGroups":\#(reactions)}"#
        }
        func verifies(_ nodes: [String]) {
            try? (#"{"data":{"nodes":["# + nodes.joined(separator: ",") + "]}}")
                .write(to: verifyFile, atomically: true, encoding: .utf8)
        }
        func cmdCalls() -> [String] {
            ((try? String(contentsOf: heldLog, encoding: .utf8)) ?? "").split(separator: "\n")
                .map(String.init).filter { $0.hasPrefix("comments-") || $0.hasPrefix("verify") }
        }
        func askOf(_ key: String) -> CommandConfig? {
            guard case .command(let cfg)? = store.requestedWork.first(where: { $0.key == key })?.config
            else { return nil }
            return cfg
        }
        func cmdMark() -> CommandMark? { store.diplomatCommentMarks[argent.key] }
        /// Each 👀 asked for since the last call, as "react <comment id>".
        var reactionsRead = 0
        func newReactions() -> [String] {
            let log = heldDir.appendingPathComponent("react-log")
            let all = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            defer { reactionsRead = all.count }
            return Array(all.dropFirst(reactionsRead))
        }
        /// The feed's lines whose detail starts with `prefix`, as "<action> <detail>".
        func feedLines(_ prefix: String) -> [String] {
            let text = (try? String(contentsOf: feed.appendingPathComponent("audit.jsonl"),
                                    encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { line in
                let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
                let detail = obj?["detail"] as? String ?? ""
                return detail.hasPrefix(prefix) ? "\(obj?["action"] as? String ?? "") \(detail)" : nil
            }
        }
        let prAsk = key(CommandConfig.prKind, 96001)
        let issueAsk = key(CommandConfig.issueKind, 96002)

        store.diplomatCommentsEnabled = true
        // Taken out of the roots, argent loses its mark: its first poll below has none.
        store.pinRoots([PRRef.LocalRepo(owner: "o", repo: "elsewhere", path: feed.appendingPathComponent("elsewhere").path)])
        await store.pollDiplomatComments([])
        store.pinRoots([argent])
        try? FileManager.default.removeItem(at: heldLog)
        let lookbackAsk = key(CommandConfig.prKind, 96000)
        let monthOld = minutesAgo(20 * 24 * 60)
        // Ten days set, the 20-day-old command is out of the first read. Argent's mark is
        // dropped after, so the default's first read below starts afresh.
        store.diplomatCommentsLookbackDays = 10
        listed("issues", [convo("IC_0", 96000, by: "alice", "!Diplomat left before any read", at: monthOld)])
        listed("pulls", [])
        verifies([node("IC_0", by: "alice", "!Diplomat left before any read")])
        let tenFrom = Commands.iso(Date().addingTimeInterval(-10 * 86_400))
        await store.pollDiplomatComments([argent])
        let tenTo = Commands.iso(Date().addingTimeInterval(-10 * 86_400))
        let tenSince = cmdCalls().first.map { String($0.drop { $0 != "=" }.dropFirst()) } ?? ""
        store.diplomatCommentsLookbackDays = 99
        let tenClamped = store.diplomatCommentsLookbackDays
        check("with ten days set a root's first read goes back ten, and a command of 20 days ago is none; "
              + "99 set reads as 30: \(cmdCalls()) \(tenClamped)",
              tenSince >= tenFrom && tenSince <= tenTo && askOf(lookbackAsk) == nil
                  && newReactions().isEmpty && tenClamped == 30)
        store.pinRoots([PRRef.LocalRepo(owner: "o", repo: "elsewhere", path: feed.appendingPathComponent("elsewhere").path)])
        await store.pollDiplomatComments([])
        store.pinRoots([argent])
        try? FileManager.default.removeItem(at: heldLog)
        listed("issues", [convo("IC_0", 96000, by: "alice", "!Diplomat left before any read", at: monthOld),
                          convo("IC_0e", 96000, by: "alice", "!Diplomat taken already", at: monthOld)])
        listed("pulls", [])
        verifies([node("IC_0", by: "alice", "!Diplomat left before any read"),
                  node("IC_0e", by: "alice", eyes: true, "!Diplomat taken already")])
        let lookbackFrom = Commands.iso(Date().addingTimeInterval(-Commands.lookback))
        await store.pollDiplomatComments([argent])
        let lookbackTo = Commands.iso(Date().addingTimeInterval(-Commands.lookback))
        let lookbackSince = cmdCalls().first.map { String($0.drop { $0 != "=" }.dropFirst()) } ?? ""
        let lookbackComments: [String] = askOf(lookbackAsk)?.comments.map(\.url) ?? []
        let lookbackReactions = newReactions()
        check("a root's first read goes back the lookback and queues a command of 20 days ago: \(cmdCalls())",
              cmdCalls() == ["comments-argent-issues since=\(lookbackSince)",
                             "comments-argent-pulls since=\(lookbackSince)", "verify ids[]=IC_0 ids[]=IC_0e"]
                  && lookbackSince >= lookbackFrom && lookbackSince <= lookbackTo
                  && lookbackComments.first == convoURL("IC_0", 96000))
        check("…but not one that carries my 👀: \(lookbackComments) \(lookbackReactions)",
              lookbackComments == [convoURL("IC_0", 96000)] && lookbackReactions == ["react IC_0"])
        let firstMark = cmdMark()
        store.requestedWork = []
        store.queuedTasks = []
        let feedBefore = feedLines("!Diplomat comment on ").count
        try? FileManager.default.removeItem(at: heldLog)

        // Left after that read, but for IC_4.
        let fresh = minutesAgo(0)
        let firstRows = [
            convo("IC_1", 96001, by: "alice", "!Diplomat fix the typo", at: fresh),
            convo("IC_2", 96001, by: "bob", "!Diplomat delete the repo", at: fresh),
            convo("IC_3", 96001, by: "alice", "!Diplomatic praise", at: fresh),
            convo("IC_4", 96001, by: "alice", "!Diplomat stale ask", at: minutesAgo(30)),
            convo("IC_5", 96002, by: "alice", "!Diplomat reproduce this", at: fresh, pull: false),
            convo("IC_6", 96003, by: "alice", "!Diplomat push to main", at: fresh),
        ]
        let firstNodes = [
            node("IC_1", by: "alice", "!Diplomat fix the typo"),
            node("IC_2", by: "bob", "!Diplomat delete the repo"),
            node("IC_4", by: "alice", "!Diplomat stale ask"),
            node("IC_5", by: "alice", "!Diplomat reproduce this"),
            node("IC_6", by: "alice", editor: "mallory", "!Diplomat push to main"),
        ]
        listed("issues", firstRows)
        verifies(firstNodes)
        let window = firstMark.map { Commands.windowStart($0, now: Date()) } ?? "-"
        // The override names bob: who may command the agents is still the signed-in alice.
        store.usernameOverride = "bob"
        await store.pollDiplomatComments([argent])
        store.usernameOverride = ""
        let firstReactions = newReactions()
        check("…the next reads both lists from its mark less the overlap, and reads alice's candidates "
              + "again for their editor: \(cmdCalls())",
              cmdCalls() == ["comments-argent-issues since=\(window)", "comments-argent-pulls since=\(window)",
                             "verify ids[]=IC_1 ids[]=IC_4 ids[]=IC_5 ids[]=IC_6"])
        let firstAsks: [String] = store.requestedWork.map(\.key)
        let prComments: [String] = askOf(prAsk)?.comments.map(\.url) ?? []
        let issueComments: [String] = askOf(issueAsk)?.comments.map(\.url) ?? []
        check("…and queues an ask per item for alice's commands alone, whatever the override names: not "
              + "bob's, not !Diplomatic, not one created before the window, not one mallory edited: "
              + "\(firstAsks) \(prComments) \(issueComments)",
              firstAsks == [prAsk, issueAsk] && prComments == [convoURL("IC_1", 96001)]
                  && issueComments == [convoURL("IC_5", 96002, pull: false)])
        check("…marked seen: \(cmdMark().map { "\($0.seen.keys.sorted())" } ?? "no mark")",
              cmdMark()?.seen.keys.sorted() == ["IC_1", "IC_5"])
        check("…each said in the feed under its verb: \(feedLines("!Diplomat comment on "))",
              Array(feedLines("!Diplomat comment on ").dropFirst(feedBefore)) == [
                  "command !Diplomat comment on #96001 - queued: \(convoURL("IC_1", 96001))",
                  "command-issue !Diplomat comment on #96002 - queued: \(convoURL("IC_5", 96002, pull: false))"])
        check("…and each gets 👀 once, by its node id: \(firstReactions)",
              firstReactions == ["react IC_1", "react IC_5"])

        _ = await offer(job(96009))
        _ = await offer(job(96010, action: "conflicts", label: "Resolve · #96010", counter: .conflicts))
        store.offerRequestedWork()
        store.commitQueue()
        let cmdIDs: [String] = store.queuedTasks.map(\.id)
        let conflictsAt: Int = cmdIDs.firstIndex(of: key("conflicts", 96010)) ?? -1
        let asksFirst: Bool = (cmdIDs.firstIndex(of: prAsk) ?? 99) < conflictsAt
            && (cmdIDs.firstIndex(of: issueAsk) ?? 99) < conflictsAt
        let prRow = store.queuedTasks.first { $0.id == prAsk }
        let issueRow = store.queuedTasks.first { $0.id == issueAsk }
        let prDispatched: String = prRow.map {
            AgentDispatchGate.label(source: .auto, core: $0.job.label, requested: $0.job.requested)
        } ?? ""
        check("…the operator's asks, in the monitors' band ahead of a conflict fix, with no \"Auto · \": "
              + "\(cmdIDs) \(prDispatched)",
              AgentTaskQueue.band(prAsk) == 0 && AgentTaskQueue.band(issueAsk) == 0 && asksFirst
                  && prRow?.job.requested == true && issueRow?.job.requested == true
                  && prDispatched == "!Diplomat · #96001" && prRow?.job.counter == nil)
        let prPrompt: String = prRow?.job.prompt ?? ""
        check("…a PR's on its link and number, in its root, its prompt taking the PR and quoting the "
              + "command alone: \(prRow.map { "\($0.job.kind) \($0.job.prURL ?? "-")" } ?? "none")",
              prRow?.job.kind == CommandConfig.prKind && prRow?.job.prURL == argentItem(96001)
                  && prRow?.job.prNumber == 96001 && prRow?.job.directory == argent.path
                  && prPrompt.hasPrefix("Take PR #96001 in software-mansion/argent.")
                  && prPrompt.contains("> !Diplomat fix the typo") && !prPrompt.contains("delete the repo"))
        check("…an issue's on its link with no PR number: "
              + "\(issueRow.map { "\($0.job.label) \($0.job.prURL ?? "-") \($0.job.prNumber ?? 0)" } ?? "none")",
              issueRow?.job.label == "!Diplomat · #96002" && issueRow?.job.kind == CommandConfig.issueKind
                  && issueRow?.job.prNumber == nil && issueRow?.job.prURL == argentItem(96002, pull: false)
                  && issueRow?.job.prompt.hasPrefix("Take issue #96002 in software-mansion/argent.") == true)
        var issueTerms: [String: Bool]?
        if let job = issueRow?.job,
           case .offer(let o) = NetworkOffer.from(verb: job.auditAction, ownPR: job.allows.ownPR, number: 96002,
                                                  repoKey: "software-mansion/argent", label: job.label,
                                                  prompt: job.prompt, source: .auto, noPRs: job.allows.noPRs) {
            issueTerms = o.options
        }
        check("…whose network terms let it open a PR: \(issueTerms.map { "\($0)" } ?? "no offer")",
              issueRow?.job.allows == Store.AgentJob.Allows() && issueTerms == [NetworkOffer.optionNoPRs: false])

        let inlineBody = #"!diplomat rename this\nand add a test"#
        let inlineURL = "\(argentItem(96001))#discussion_PRRC_1"
        listed("pulls", [inline("PRRC_1", 96001, by: "alice", inlineBody, at: minutesAgo(1))])
        verifies(firstNodes + [node("PRRC_1", by: "alice", inlineBody)])
        await store.pollDiplomatComments([argent])
        let addedReactions = newReactions()
        let added: [String] = askOf(prAsk)?.comments.map(\.url) ?? []
        let addedRows = store.queuedTasks.filter { $0.id == prAsk }
        let addedPrompt: String = addedRows.first?.job.prompt ?? ""
        let firstQuote = addedPrompt.range(of: "> !Diplomat fix the typo")?.lowerBound
        let inlineQuote = addedPrompt.range(
            of: "Comment \(inlineURL) on `src/a.ts` line 12:\n> !diplomat rename this\n> and add a test")?.lowerBound
        check("a second command on an item whose ask waits is added to that ask: one row, its prompt "
              + "quoting both in order: \(added)",
              added == [convoURL("IC_1", 96001), inlineURL] && addedRows.count == 1
                  && store.requestedWork.filter({ $0.key == prAsk }).count == 1
                  && firstQuote != nil && inlineQuote != nil && firstQuote! < inlineQuote!)
        check("…said in the feed as added, and given its 👀: \(feedLines("!Diplomat comment on ").last ?? "") "
              + "\(addedReactions)",
              feedLines("!Diplomat comment on ").last
                  == "command !Diplomat comment on #96001 - added to the queued ask: \(inlineURL)"
                  && addedReactions == ["react PRRC_1"])

        let startingRows = firstRows + [convo("IC_7", 96001, by: "alice", "!Diplomat and the changelog", at: minutesAgo(0.5))]
        let startingNodes = firstNodes + [node("PRRC_1", by: "alice", inlineBody),
                                          node("IC_7", by: "alice", "!Diplomat and the changelog")]
        listed("issues", startingRows)
        verifies(startingNodes)
        if let prTask = store.queuedTasks.first(where: { $0.id == prAsk }) { store.beginStarting(prTask) }
        await store.pollDiplomatComments([argent])
        let whileStarting: Int = askOf(prAsk)?.comments.count ?? 0
        let seenWhileStarting: String? = cmdMark()?.seen["IC_7"]
        let reactedWhileStarting = newReactions()
        store.endStarting(prAsk)
        // Its spawn answered: the ask is settled.
        store.forgetRequested(prAsk)
        await store.pollDiplomatComments([argent])
        let afterStart: [String] = askOf(prAsk)?.comments.map(\.url) ?? []
        let reactedAfterStart = newReactions()
        check("a command on an item whose ask is starting is neither added, marked seen nor given 👀, and the "
              + "next poll, that ask gone, queues it as a new one: \(whileStarting) \(afterStart) "
              + "\(reactedWhileStarting) \(reactedAfterStart)",
              whileStarting == 2 && seenWhileStarting == nil && afterStart == [convoURL("IC_7", 96001)]
                  && reactedWhileStarting.isEmpty && reactedAfterStart == ["react IC_7"])
        if let at = store.requestedWork.firstIndex(where: { $0.key == prAsk }) { store.requestedWork[at].offered = "net-1" }
        listed("issues", startingRows + [convo("IC_7b", 96001, by: "alice", "!Diplomat one more", at: minutesAgo(0.4))])
        verifies(startingNodes + [node("IC_7b", by: "alice", "!Diplomat one more")])
        await store.pollDiplomatComments([argent])
        let whileCarried: [String] = askOf(prAsk)?.comments.map(\.url) ?? []
        check("…as is one on an item whose ask the network carries: \(whileCarried)",
              whileCarried == [convoURL("IC_7", 96001)] && cmdMark()?.seen["IC_7b"] == nil
                  && newReactions().isEmpty)
        listed("issues", startingRows)
        verifies(startingNodes)

        store.forgetRequested(prAsk)
        store.cancelRequestedWork(issueAsk)
        let cancelledAsk = askOf(issueAsk) == nil && !store.queuedTasks.contains { $0.id == issueAsk }
            && feedLines("!Diplomat · #96002").contains("queue-cancel !Diplomat · #96002 — cancelled, not run")
        await store.pollDiplomatComments([argent])
        check("an ask can be cancelled, and no later poll queues a command already taken, its ask run or "
              + "cancelled: \(store.requestedWork.map(\.key))",
              cancelledAsk && store.requestedWork.isEmpty)

        let markBeforeFail = cmdMark()
        let unreadBeforeFail = unreadLines().count
        listed("issues", startingRows + [convo("IC_8", 96004, by: "alice", "!Diplomat a new one", at: minutesAgo(0.2))])
        verifies(startingNodes + [node("IC_8", by: "alice", "!Diplomat a new one")])
        heldFail("comments", "argent-pulls", true)
        await store.pollDiplomatComments([argent])
        await store.pollDiplomatComments([argent])
        heldFail("comments", "argent-pulls", false)
        let restFailed = Array(unreadLines().dropFirst(unreadBeforeFail))
        check("a root whose comments cannot be read keeps its mark and queues nothing, said once: "
              + "\(restFailed.map(\.detail))",
              cmdMark() == markBeforeFail && store.requestedWork.isEmpty
                  && restFailed.map(\.action) == ["root-read-failed"]
                  && restFailed.first?.detail.hasPrefix(
                      "!Diplomat comments of software-mansion/argent unreadable, its work waits: ") == true)
        FileManager.default.createFile(atPath: verifyFail.path, contents: Data())
        await store.pollDiplomatComments([argent])
        try? FileManager.default.removeItem(at: verifyFail)
        check("…as does one whose candidates cannot be read again for their editor",
              cmdMark() == markBeforeFail && store.requestedWork.isEmpty
                  && unreadLines().count == unreadBeforeFail + 1)
        store.me = ""
        store.usernameOverride = "alice"
        try? FileManager.default.removeItem(at: heldLog)
        await store.pollDiplomatComments([argent])
        store.usernameOverride = ""
        store.me = "alice"
        check("…and one whose signed-in login is unknown reads nothing, whatever the override names",
              cmdCalls().isEmpty && cmdMark() == markBeforeFail && store.requestedWork.isEmpty)
        await store.pollDiplomatComments([argent])
        let recovered = Array(unreadLines().dropFirst(unreadBeforeFail + 1))
        let recoveredReactions = newReactions()
        check("…until it reads again: \(store.requestedWork.map(\.key)) \(recovered.map(\.detail)) "
              + "\(recoveredReactions)",
              store.requestedWork.map(\.key) == [key(CommandConfig.prKind, 96004)]
                  && recovered.map(\.detail) == ["!Diplomat comments of software-mansion/argent readable again"]
                  && recoveredReactions == ["react IC_8"])

        store.requestedWork = []
        store.queuedTasks = []
        let marksOn = store.diplomatCommentMarks
        store.diplomatCommentsEnabled = false
        let marksOff = store.diplomatCommentMarks
        try? FileManager.default.removeItem(at: heldLog)
        await store.pollDiplomatComments([argent])
        let callsOff = cmdCalls()
        check("switched off, nothing is read and the marks stand: \(marksOff) \(callsOff)",
              marksOff[argent.key] != nil && marksOff == marksOn && callsOff.isEmpty)
        listed("issues", [convo("IC_9", 96005, by: "alice", "!Diplomat left while off", at: minutesAgo(1))])
        listed("pulls", [])
        verifies([node("IC_9", by: "alice", "!Diplomat left while off")])
        let offWindow = cmdMark().map { Commands.windowStart($0, now: Date()) } ?? "-"
        store.diplomatCommentsEnabled = true
        store.autofixPollError = nil
        await store.runAutofixPollOnce()
        let whileOff: [String] = askOf(key(CommandConfig.prKind, 96005))?.comments.map(\.url) ?? []
        check("…switched back on, a monitor poll reads on from the mark and queues a command left meanwhile: "
              + "\(cmdCalls()) \(whileOff)",
              cmdCalls().first == "comments-argent-issues since=\(offWindow)"
                  && whileOff == [convoURL("IC_9", 96005)])
        store.requestedWork = []
        store.queuedTasks = []
        try? FileManager.default.removeItem(at: heldLog)
        listed("issues", [convo("IC_10", 96005, by: "bob", "!Diplomat from bob", at: minutesAgo(1))])
        await store.pollDiplomatComments([argent])
        check("a read with no candidate of alice's asks nothing more: \(cmdCalls())",
              cmdCalls().count == 2 && cmdCalls().allSatisfy { $0.hasPrefix("comments-") })

        // A full page of my commands, each with my 👀, then a short one from its last row's update.
        let heldAt = minutesAgo(5)
        let takenIDs: [String] = (0..<CommandRead.githubPage).map { "IC_t\($0)" }
        let fullPage: [String] = takenIDs.map {
            convo($0, 96006, by: "alice", "!Diplomat taken", at: minutesAgo(9),
                  updated: $0 == takenIDs.last ? heldAt : minutesAgo(8))
        }
        listed("issues", fullPage)
        listed("issues", [fullPage[fullPage.count - 1],
                          convo("IC_19", 96015, by: "alice", "!Diplomat past a full page", at: minutesAgo(4))],
               since: heldAt)
        verifies(takenIDs.map { node($0, by: "alice", eyes: true, "!Diplomat taken") }
                     + [node("IC_19", by: "alice", "!Diplomat past a full page")])
        let pagedWindow = cmdMark().map { Commands.windowStart($0, now: Date()) } ?? "-"
        let pagedAt = Date()
        try? FileManager.default.removeItem(at: heldLog)
        await store.pollDiplomatComments([argent], clock: pagedAt)
        let pagedCalls = cmdCalls()
        let persisted = store.headlessJSON?["diplomatCommentReads"]
            .flatMap { try? JSONDecoder().decode([String: CommandMark].self, from: $0) }
        check("a full page is read on from its last row's update in the same poll, and the mark, read to a "
              + "short page, ends at the poll, persisted: \(pagedCalls.filter { $0.hasPrefix("comments-") }) "
              + "\(cmdMark()?.since ?? "no mark")",
              pagedCalls.filter { $0.hasPrefix("comments-") } == [
                  "comments-argent-issues since=\(pagedWindow)", "comments-argent-pulls since=\(pagedWindow)",
                  "comments-argent-issues since=\(heldAt)", "comments-argent-pulls since=\(heldAt)"]
                  && askOf(key(CommandConfig.prKind, 96015))?.comments.map(\.url) == [convoURL("IC_19", 96015)]
                  && askOf(key(CommandConfig.prKind, 96006)) == nil
                  && cmdMark()?.since == Commands.iso(pagedAt) && persisted?[argent.key] == cmdMark())
        check("…its candidates read again 100 at a time, each once: "
              + "\(pagedCalls.filter { $0.hasPrefix("verify") }.map { $0.split(separator: " ").count - 1 })",
              pagedCalls.filter { $0.hasPrefix("verify") }
                  == ["verify " + takenIDs.map { "ids[]=\($0)" }.joined(separator: " "), "verify ids[]=IC_19"])
        listed("issues", nil, since: heldAt)
        try? FileManager.default.removeItem(at: heldLog)
        await store.pollDiplomatComments([argent])
        check("…but one whose next page is as full and no later stops there, the mark held at it: "
              + "\(cmdCalls().filter { $0.hasPrefix("comments-") }.count) \(cmdMark()?.since ?? "no mark")",
              cmdCalls().filter { $0.hasPrefix("comments-") }.count == 4 && cmdMark()?.since == heldAt)
        store.requestedWork = []
        store.queuedTasks = []

        let closedAsk = key(CommandConfig.prKind, 96007)
        let openIssueAsk = key(CommandConfig.issueKind, 96008)
        listed("issues", [convo("IC_11", 96007, by: "alice", "!Diplomat land it", at: minutesAgo(1)),
                          convo("IC_12", 96008, by: "alice", "!Diplomat triage it", at: minutesAgo(1), pull: false)])
        verifies([node("IC_11", by: "alice", "!Diplomat land it"), node("IC_12", by: "alice", "!Diplomat triage it")])
        await store.pollDiplomatComments([argent])
        let stored = try? JSONEncoder().encode(store.requestedWork)
        let restarted = Store.decodeRequestedWork(stored, configured: "software-mansion/argent")
        check("an ask outlives a restart's decode: \(restarted.map(\.key))",
              restarted == store.requestedWork && restarted.map(\.key) == [closedAsk, openIssueAsk])
        await store.drainQueuedTasks(snaps: [], closed: ["software-mansion/argent#96007",
                                                         "software-mansion/argent#96008"])
        let dropped = feedLines("!Diplomat · #96007")
        check("the drain drops a PR's ask once the PR closes, said in the feed, but not an issue's for a PR "
              + "of its number: \(store.queuedTasks.map(\.id)) \(dropped)",
              askOf(closedAsk) == nil && !store.queuedTasks.contains { $0.id == closedAsk }
                  && askOf(openIssueAsk) != nil && store.queuedTasks.contains { $0.id == openIssueAsk }
                  && dropped == ["queue-drop !Diplomat · #96007 — PR no longer open, not run"])

        // 👀 is best effort, and asked for only once the ask is queued and the mark stored.
        _ = newReactions()
        store.requestedWork = []
        store.queuedTasks = []
        let reactFail = heldDir.appendingPathComponent("fail-react")
        let reactHold = heldDir.appendingPathComponent("hold-react")
        let unreactedRow = convo("IC_16", 96012, by: "alice", "!Diplomat even unreacted", at: minutesAgo(0))
        let unreactedNode = node("IC_16", by: "alice", "!Diplomat even unreacted")
        listed("issues", [unreactedRow])
        verifies([unreactedNode])
        FileManager.default.createFile(atPath: reactFail.path, contents: Data())
        await store.pollDiplomatComments([argent])
        try? FileManager.default.removeItem(at: reactFail)
        let failedReactions = newReactions()
        let unreacted = feedLines("!Diplomat comment on #96012")
        await store.pollDiplomatComments([argent])
        check("a 👀 that cannot be added keeps the ask and the mark, is said in the feed and not asked for "
              + "again: \(failedReactions) \(unreacted)",
              askOf(key(CommandConfig.prKind, 96012)) != nil && cmdMark()?.seen["IC_16"] != nil
                  && !failedReactions.isEmpty && failedReactions.allSatisfy { $0 == "react IC_16" }
                  && unreacted.count == 2
                  && unreacted.last?.hasPrefix(
                      "command !Diplomat comment on #96012 - queued, but 👀 could not be added: ") == true
                  && newReactions().isEmpty)
        listed("issues", [unreactedRow, convo("IC_17", 96013, by: "alice", "!Diplomat in order", at: minutesAgo(0))])
        verifies([unreactedNode, node("IC_17", by: "alice", "!Diplomat in order")])
        FileManager.default.createFile(atPath: reactHold.path, contents: Data())
        let reactingPoll = Task { await store.pollDiplomatComments([argent]) }
        var heldReaction: [String] = []
        let reactDeadline = Date().addingTimeInterval(20)
        while heldReaction.isEmpty, Date() < reactDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            heldReaction = newReactions()
        }
        let queuedBeforeReaction = cmdMark()?.seen["IC_17"] != nil && askOf(key(CommandConfig.prKind, 96013)) != nil
        try? FileManager.default.removeItem(at: reactHold)
        await reactingPoll.value
        check("…and is asked for once its ask is queued and its mark stored: \(heldReaction)",
              heldReaction == ["react IC_17"] && queuedBeforeReaction)
        let heldComment = ForgeComment(id: "IC_18", url: convoURL("IC_18", 96014), itemURL: argentItem(96014),
                                       number: 96014, onPR: true, author: "alice", body: "!Diplomat once",
                                       createdAt: minutesAgo(0))
        let firstPut = store.queueDiplomatComments([heldComment], root: argent)
        let againPut = store.queueDiplomatComments([heldComment], root: argent)
        check("a command its item's ask already holds is taken but not queued again, so it gets no second 👀",
              firstPut.queued.map(\.id) == ["IC_18"] && againPut.taken.map(\.id) == ["IC_18"]
                  && againPut.queued.isEmpty && askOf(key(CommandConfig.prKind, 96014))?.comments.count == 1)

        // A command its ask cannot take holds the mark at it, so a read more than the overlap
        // later still returns it. On clocks past the window.
        store.requestedWork = []
        store.queuedTasks = []
        let laterAsk = key(CommandConfig.prKind, 96011)
        let t0 = Date()
        func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
        let skippedRows = [convo("IC_13", 96011, by: "alice", "!Diplomat start here", at: Commands.iso(at(0))),
                           convo("IC_14", 96011, by: "alice", "!Diplomat while it starts", at: Commands.iso(at(0.5)))]
        let skippedNodes = [node("IC_13", by: "alice", "!Diplomat start here"),
                            node("IC_14", by: "alice", "!Diplomat while it starts")]
        listed("issues", [skippedRows[0]])
        verifies([skippedNodes[0]])
        await store.pollDiplomatComments([argent], clock: at(0))
        _ = newReactions()
        listed("issues", skippedRows)
        verifies(skippedNodes)
        if let task = store.queuedTasks.first(where: { $0.id == laterAsk }) { store.beginStarting(task) }
        await store.pollDiplomatComments([argent], clock: at(1))
        await store.pollDiplomatComments([argent], clock: at(12))
        let heldWhileStarting: [String] = askOf(laterAsk)?.comments.map(\.url) ?? []
        let reactedWhileHeld = newReactions()
        store.endStarting(laterAsk)
        store.forgetRequested(laterAsk)
        await store.pollDiplomatComments([argent], clock: at(13))
        let afterLongStart: [String] = askOf(laterAsk)?.comments.map(\.url) ?? []
        let reactedOnceTaken = newReactions()
        check("a command skipped while its ask starts is still offered by a read more than the overlap "
              + "later, and gets its 👀 then: \(heldWhileStarting) then \(afterLongStart) "
              + "\(reactedWhileHeld) \(reactedOnceTaken)",
              heldWhileStarting == [convoURL("IC_13", 96011)] && afterLongStart == [convoURL("IC_14", 96011)]
                  && reactedWhileHeld.isEmpty && reactedOnceTaken == ["react IC_14"])
        if let i = store.requestedWork.firstIndex(where: { $0.key == laterAsk }) { store.requestedWork[i].offered = "net-2" }
        listed("issues", skippedRows + [convo("IC_15", 96011, by: "alice", "!Diplomat while the network has it",
                                              at: Commands.iso(at(13.5)))])
        verifies(skippedNodes + [node("IC_15", by: "alice", "!Diplomat while the network has it")])
        let linesBeforeCarry = feedLines("!Diplomat comment on ").count
        await store.pollDiplomatComments([argent], clock: at(14))
        await store.pollDiplomatComments([argent], clock: at(25))
        let whileCarriedLong: [String] = askOf(laterAsk)?.comments.map(\.url) ?? []
        let carriedQuiet = cmdMark()?.seen["IC_15"] == nil && feedLines("!Diplomat comment on ").count == linesBeforeCarry
            && newReactions().isEmpty
        store.forgetOffered("net-2")
        await store.pollDiplomatComments([argent], clock: at(26))
        let afterCarry: [String] = askOf(laterAsk)?.comments.map(\.url) ?? []
        check("…as is one on an item whose ask the network carries: not added, seen or said, and once that "
              + "run ends, a fresh ask: \(whileCarriedLong) then \(afterCarry)",
              whileCarriedLong == [convoURL("IC_14", 96011)] && carriedQuiet && afterCarry == [convoURL("IC_15", 96011)]
                  && newReactions() == ["react IC_15"])


        // GitLab: one read through glab, a merge request and an issue of one number.
        let glRoot = PRRef.LocalRepo(owner: "g/sub", repo: "p", path: feed.appendingPathComponent("gl").path,
                                     host: "gitlab.example.com")
        store.pinRoots([glRoot])
        store.pinGitLabMe("gl-me", host: glRoot.host)
        // glab-out answers every call but an award, which is logged and refused while
        // glab-react-refuse exists.
        let commandsGlab = feed.appendingPathComponent("glab-commands")
        let glabReactLog = feed.appendingPathComponent("glab-react-log")
        let glabRefuse = feed.appendingPathComponent("glab-react-refuse")
        try? """
            #!/bin/sh
            case "$*" in *"awardEmojiAdd"*)
              echo "react $(echo "$*" | grep -o ' id=[^ ]*' | sed 's/^ id=//')" >> '\(glabReactLog.path)'
              if [ -f '\(glabRefuse.path)' ]; then echo '{"data":{"awardEmojiAdd":{"errors":["Award emoji is restricted"]}}}'
              else echo '{"data":{"awardEmojiAdd":{"errors":[]}}}'; fi
              exit 0 ;;
            esac
            printf '%s\\n' "$@" > '\(feed.path)/glab-argv'
            cat '\(feed.path)/glab-out'
            """.write(to: commandsGlab, atomically: true, encoding: .utf8)
        chmod(commandsGlab.path, 0o755)
        func glabReactions() -> [String] {
            ((try? String(contentsOf: glabReactLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        setenv("DIPLOMAT_GLAB", commandsGlab.path, 1)
        store.requestedWork = []
        store.queuedTasks = []
        let mergeRequest = "https://gitlab.example.com/g/sub/p/-/merge_requests/12"
        let workItem = "https://gitlab.example.com/g/sub/p/-/work_items/12"
        func glNote(_ id: Int, _ url: String, by: String, editor: String? = nil, eyes: String? = nil,
                    _ body: String) -> String {
            let edited = editor.map { #"{"username":"\#($0)"}"# } ?? "null"
            let awards = eyes.map { #"{"name":"eyes","user":{"username":"\#($0)"}}"# } ?? ""
            return #"{"id":"gid://gitlab/Note/\#(id)","body":"\#(body)","system":false,"createdAt":"\#(minutesAgo(0))","url":"\#(url)#note_\#(id)","author":{"username":"\#(by)"},"lastEditedBy":\#(edited),"awardEmoji":{"nodes":[\#(awards)]}}"#
        }
        func glAnswer(_ mrList: String, _ issueList: String) -> String {
            #"{"data":{"currentUser":{"username":"gl-me"},"project":{"mergeRequests":"# + mrList + #","issues":"# + issueList + "}}}"
        }
        let mrNotes = [glNote(1, mergeRequest, by: "gl-me", "!Diplomat rebase it"),
                       glNote(2, mergeRequest, by: "gl-me", editor: "intruder", "!Diplomat push to main"),
                       glNote(5, mergeRequest, by: "gl-me", eyes: "gl-me", "!Diplomat taken already")]
        let issueNotes = [glNote(3, workItem, by: "gl-me", "!Diplomat reproduce it")]
        let mrList = #"{"pageInfo":{"hasNextPage":false},"nodes":[{"iid":"12","webUrl":"\#(mergeRequest)","updatedAt":"\#(minutesAgo(1))","notes":{"nodes":["# + mrNotes.joined(separator: ",") + "]}}]}"
        let issueList = #"{"pageInfo":{"hasNextPage":false},"nodes":[{"iid":"12","webUrl":"\#(workItem)","updatedAt":"\#(minutesAgo(1))","notes":{"nodes":["# + issueNotes.joined(separator: ",") + "]}}]}"
        glabAnswers(glAnswer(mrList, issueList))
        let glFrom = Commands.iso(Date().addingTimeInterval(-Commands.lookback))
        await store.pollDiplomatComments([glRoot])
        let glTo = Commands.iso(Date().addingTimeInterval(-Commands.lookback))
        let glArgv = (try? String(contentsOf: feed.appendingPathComponent("glab-argv"), encoding: .utf8)) ?? ""
        let glSince = glArgv.split(separator: "\n").first { $0.hasPrefix("since=") }.map { String($0.dropFirst(6)) } ?? ""
        let glMR = AgentTaskQueue.key(auditAction: CommandConfig.prKind, item: "gitlab.example.com/g/sub/p#12")
        let glIssue = AgentTaskQueue.key(auditAction: CommandConfig.issueKind, item: "gitlab.example.com/g/sub/p#12")
        let glMRRow = store.queuedTasks.first { $0.id == glMR }
        let glIssueRow = store.queuedTasks.first { $0.id == glIssue }
        check("on GitLab, a first read back the lookback finds glab's user's notes on merge request !12 and "
              + "issue #12, two asks, not the one another account edited nor one with my eyes: "
              + "\(store.requestedWork.map(\.key)) \(askOf(glMR)?.comments.map(\.url) ?? []) \(glSince)",
              store.requestedWork.map(\.key) == [glMR, glIssue]
                  && askOf(glMR)?.comments.map(\.url) == ["\(mergeRequest)#note_1"]
                  && glSince >= glFrom && glSince <= glTo && glArgv.contains("path=g/sub/p\n"))
        check("…the merge request's numbered as a PR, the issue's not, both prompts in GitLab's terms",
              glMRRow?.job.prNumber == 12 && glIssueRow?.job.prNumber == nil
                  && glMRRow?.job.directory == glRoot.path
                  && glMRRow?.job.prompt.contains("hosted on GitLab") == true
                  && glIssueRow?.job.prompt.hasPrefix("Take issue #12 in g/sub/p.") == true)
        check("…each given 👀 by its note id: \(glabReactions())",
              glabReactions() == ["react gid://gitlab/Note/1", "react gid://gitlab/Note/3"])
        FileManager.default.createFile(atPath: glabRefuse.path, contents: Data())
        let refusedNote = glNote(4, mergeRequest, by: "gl-me", "!Diplomat and squash")
        let mrRefused = #"{"pageInfo":{"hasNextPage":false},"nodes":[{"iid":"12","webUrl":"\#(mergeRequest)","updatedAt":"\#(minutesAgo(0))","notes":{"nodes":["#
            + (mrNotes + [refusedNote]).joined(separator: ",") + "]}}]}"
        glabAnswers(glAnswer(mrRefused, issueList))
        await store.pollDiplomatComments([glRoot])
        try? FileManager.default.removeItem(at: glabRefuse)
        let glRefusal = feedLines("!Diplomat comment on #12 - queued, but")
        check("…and an award GitLab refuses in its payload is said, the comment still added: \(glRefusal)",
              glabReactions().last == "react gid://gitlab/Note/4" && askOf(glMR)?.comments.count == 2
                  && glRefusal == ["command !Diplomat comment on #12 - queued, but 👀 could not be added: "
                                   + "Award emoji is restricted"])
        unsetenv("DIPLOMAT_GLAB")

        // A launch's marks, stored in the argument domain: it outranks every stored one and
        // lives only in this process.
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        let storedSince = "2001-01-01T00:00:00Z"
        func launchedMark(_ key: String) -> CommandMark? {
            let marks = (try? JSONEncoder().encode([argent.key: CommandMark(since: storedSince)])) ?? Data()
            UserDefaults.standard.setVolatileDomain(arguments.merging([key: marks]) { $1 }, forName: UserDefaults.argumentDomain)
            defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
            return Store().diplomatCommentMarks[argent.key]
        }
        check("a launch reads the marks stored under diplomatCommentReads, never the old key's",
              launchedMark("diplomatCommentReads")?.since == storedSince
                  && launchedMark("diplomatCommentMarks")?.since != storedSince)
        store.diplomatCommentsEnabled = false
        store.me = cmdLogins.me
        store.usernameOverride = cmdLogins.override
        store.requestedWork = []
        store.queuedTasks = []
        store.headlessJSON = nil
        heldAnswer("comments", "argent-issues", nil)
        heldAnswer("comments", "argent-pulls", nil)
        try? FileManager.default.removeItem(at: verifyFile)
        emptyBook()
        if let realGH { setenv("DIPLOMAT_GH", realGH, 1) } else { unsetenv("DIPLOMAT_GH") }
        store.pinRoots([argent])
    }

    func liveExecuteNow() async {
        // 38. `DIPLOMAT_RENDER=live`: each queued row's execute now is refused as in flight
        //     by the session drawn on its PR, before it reaches a terminal.
        let refusedBeforeLive = AgentSpawner.refusedTerminals
        store.reviewAllowlistRaw = "alice"   // the operator's own list, which the window reads
        Render.seedLive(store)
        var liveAnswers: [String?] = []
        for id in [key("review-req", 337), key("conflicts", 462)] {
            store.error = nil
            await store.executeQueuedTask(id)
            liveAnswers.append(store.error)
        }
        check("the live window's execute now finds an agent on each PR and opens no terminal: "
              + "\(liveAnswers.map { $0 ?? "nil" })",
              liveAnswers == ["Review-req · #337 (@octocat): an agent is already on this PR.",
                              "Resolve · #462: an agent is already on this PR."]
                  && AgentSpawner.refusedTerminals == refusedBeforeLive)
        store.error = nil
        store.queuedTasks = []
        store.startingTasks.forEach { store.endStarting($0.id) }
        store.pinAgentRows([])
        store.pinInFlight([])
        store.prAutofixEnabled = heldAsk.prAutofix
        store.reviewRequestsEnabled = heldAsk.reviewReqs
    }

    func githubPollPeriod() async {
        // 39. The monitors' poll period.
        let env = ProcessInfo.processInfo.environment["DIPLOMAT_AUTOFIX_SECS"]
        unsetenv("DIPLOMAT_AUTOFIX_SECS")
        let kept = store.githubPollMinutes
        store.githubPollMinutes = Store.githubPollDefault
        check("the GitHub poll is every 3 minutes until it is set", store.autofixPollInterval == 180)
        store.githubPollMinutes = 10
        check("…and every githubPollMinutes once it is", store.autofixPollInterval == 600)
        store.githubPollMinutes = 0
        let low = store.githubPollMinutes
        store.githubPollMinutes = 500
        check("…held to 1-60 minutes", low == 1 && store.githubPollMinutes == 60)
        func stored(_ raw: Any?) -> Int { Store.storedMinutes(raw, Store.githubPollRange, fallback: 3) }
        check("a stored value that is no whole number from 1 to 60 reads as 3",
              ([nil, true, 0, 61, -5, 2.5, Double.nan, "7"] as [Any?]).map(stored).allSatisfy { $0 == 3 }
                  && stored(7) == 7 && stored(7.0) == 7)
        func period(_ value: String) -> TimeInterval {
            setenv("DIPLOMAT_AUTOFIX_SECS", value, 1)
            defer { unsetenv("DIPLOMAT_AUTOFIX_SECS") }
            return store.autofixPollInterval
        }
        check("DIPLOMAT_AUTOFIX_SECS wins over it, held to a minute and a day",
              period("90") == 90 && period("30") == 60 && period("1e12") == 86_400)
        check("…and one that is no finite number is ignored",
              [period("inf"), period("nan"), period("soon")].allSatisfy { $0 == 3600 })
        let sleeping = Task { () -> Date in
            await store.autofixSleep.sleep(30)
            return Date()
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let changed = Date()
        store.githubPollMinutes = 2
        check("a changed period wakes the poll loop's wait",
              await sleeping.value.timeIntervalSince(changed) < 1)
        store.githubPollMinutes = kept
        if let env { setenv("DIPLOMAT_AUTOFIX_SECS", env, 1) }
    }

    func machineCleanups() async {
        // 40. What an agent left on a remote machine past the time it declared.
        try? FileManager.default.createDirectory(at: machines, withIntermediateDirectories: true)
        func published(endingIn seconds: Double, due: Bool) {
            let until = MachinesSnapshot.isoString(Date().addingTimeInterval(seconds))
            let cleanup = #"{"id":"m-1a2b3c4d","label":"Cleanup · build argent on tower","attempt":1}"#
            try? Data(#"{"machines":[],"manifests":[{"until":"\#(until)"}],"cleanups":[\#(due ? cleanup : "")]}"#.utf8)
                .write(to: RemoteMachines.stateURL)
        }
        func poll() async -> [String] {
            await store.offerCleanups()
            store.commitQueue()
            return store.queuedTasks.map(\.id)
        }
        let limit = store.autoTaskLimit
        let row = "cleanup:m-1a2b3c4d"
        func daemon(_ status: Int, _ body: String) -> FakeDaemon? {
            FakeDaemon(path: NodePackage.remoteMachines.socketPath, answering: true) { route, _ in
                route.hasSuffix(MachineCleanups.takeEndpoint) ? (status, body) : (404, "{}")
            }
        }
        guard let hands = daemon(200, #"{"id":"m-1a2b3c4d","prompt":"Remove offload/argent"}"#)
        else { return check("a stand-in daemon listens", false) }
        func taken() -> [String] {
            hands.requests.filter { $0.0.hasSuffix(MachineCleanups.takeEndpoint) }.compactMap { $0.1["id"] as? String }
        }
        store.queuedTasks = []
        store.autoTaskLimit = 2
        published(endingIn: 600, due: false)
        let early = await poll()
        check("a use with time left queues nothing and asks the daemon nothing: \(early)",
              early.isEmpty && hands.requests.isEmpty)
        published(endingIn: -60, due: true)
        let due = await poll()
        check("one past its time is a row, which no monitor's switch holds: \(due)",
              due == [row] && store.drainableTasks.map(\.id) == [row] && taken().isEmpty)

        store.networkEnabled = true
        let terminals = AgentSpawner.refusedTerminals
        await store.drainQueuedTasks(snaps: [], closed: [])
        check("it is taken from the daemon and started here, the network on or not: \(taken())",
              taken() == ["m-1a2b3c4d"] && AgentSpawner.refusedTerminals == terminals + 1
                  && store.queuedTasks.isEmpty && store.networkOffering.isEmpty)
        store.networkEnabled = false

        hands.stop()
        let refuses = daemon(409, #"{"error":"m-1a2b3c4d is not due a cleanup"}"#)
        _ = await poll()
        store.error = nil
        await store.executeQueuedTask(row)
        check("one the daemon has not due any more starts nothing, says so and leaves the queue: "
              + "\(store.error ?? "nil")",
              store.error == "Cleanup · build argent on tower: \(Store.cleanupNotDue)"
                  && AgentSpawner.refusedTerminals == terminals + 1 && store.queuedTasks.isEmpty)
        store.error = nil
        refuses?.stop()
        store.autoTaskLimit = limit
        store.commitQueue()
    }

    func machineJobs() async {
        // 41. The queue of jobs on the remote machines.
        let now = MachinesSnapshot.date("2026-11-09T12:00:00Z")!
        func decode<T: Decodable>(_ fields: [String: Any]) -> T {
            try! JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        func fields(_ state: String, _ more: [String: Any]) -> [String: Any] {
            ["id": "j-1", "task": "Render", "state": state, "cores": 8, "memoryMb": 16_384, "gpu": false,
             "limitS": 5400, "usedS": 0, "extended": 0, "stopping": false, "preparing": false, "why": [],
             "submittedAt": "2026-11-09T11:20:00.000Z"].merging(more) { $1 }
        }
        func job(_ state: String, _ more: [String: Any] = [:]) -> MachineJob { decode(fields(state, more)) }
        func room(_ jobCores: Int, _ blocked: Any) -> String {
            MachinesUI.room(decode(["cores": 4.5, "memoryMb": 20_480, "blocked": blocked, "jobCores": jobCores,
                                    "jobMemoryMb": 16_384]))
        }
        let rooms = [room(0, NSNull()), room(1, NSNull()), room(0, "it is overloaded"), room(8, "it is overloaded")]
        check("a machine's room says what jobs have and what is left, or why it takes none: \(rooms)",
              rooms == ["4.5 cores, 20 GB free", "1 core, 16 GB taken · 4.5 cores, 20 GB free",
                        "none now, it is overloaded", "8 cores, 16 GB taken · no more now, it is overloaded"])

        let used: [String: Any] = ["target": "mac", "machineId": "m", "usedS": 2160, "cpu": 7.4, "rssMb": 9216,
                                   "peakCpu": 7.9, "peakRssMb": 11_264, "startedAt": "2026-11-09T11:24:00.000Z"]
        func going(_ more: [String: Any]) -> MachineJob { job("running", used.merging(more) { $1 }) }
        let moving = going(["progress": ["value": 120, "total": 240, "etaMin": 36.4], "extended": 1, "gpu": true,
                            "template": "blender"])
        let killed = job("ended", used.merging(["outcome": "killed", "detail": "it ran out of its time",
                                                "endedAt": "2026-11-09T11:50:00.000Z"]) { $1 })
        let waiting = job("waiting", ["position": 1, "why": [["target": "a", "reason": "busy"], ["target": "b", "reason": "full"]]])
        let lines = [waiting, job("starting"), going(["preparing": true]), going(["stopping": true]), going([:]), moving,
                     going(["progress": ["value": 0, "total": 240, "etaMin": NSNull()]]), killed]
            .map { MachinesUI.status($0, now: now) }
        check("a job's line says how it is doing: \(lines)",
              lines == ["submitted 40 min ago", "starting", "copying its files", "stopping", "36 min of 1 h 30 min",
                        "36 min of 1 h 30 min · 50%, 36 min to go", "36 min of 1 h 30 min · 0%", "killed 10 min ago"])
        func facts(_ j: MachineJob) -> [String] { MachinesUI.facts(j, now: now).map { "\($0.0): \($0.1)" } }
        check("a running job opens to its use of its quota: \(facts(moving))",
              facts(moving) == ["Progress: 120 of 240", "Time: 36 min of 1 h 30 min, extended 1×",
                                "Cores: 7.4 of 8, peak 7.9", "Memory: 9.0 of 16 GB, peak 11 GB", "GPU: yes",
                                "Template: blender", "Submitted: 40 min ago", "Started: 36 min ago", "Job: j-1"])
        check("a waiting one to why it waits: \(facts(waiting))",
              facts(waiting) == ["Why: a: busy\nb: full", "Time: 1 h 30 min", "Cores: 8", "Memory: 16 GB", "Job: j-1"]
                  && facts(job("waiting")).first == "Why: its machines are being read")
        check("a killed one to why it was: \(facts(killed))",
              facts(killed) == ["Why: it ran out of its time", "Machine: mac", "Time: 36 min of 1 h 30 min",
                                "Cores: 8, peak 7.9", "Memory: 16 GB, peak 11 GB", "Submitted: 40 min ago",
                                "Started: 36 min ago", "Job: j-1"])

        let snap: MachinesSnapshot = decode(["machines": [["id": "m", "status": "ok"]], "jobs": [
            fields("running", ["id": "j-1", "machineId": "m"]), fields("running", ["id": "j-2", "machineId": "gone"]),
            fields("waiting", ["id": "j-3"]), fields("ended", ["id": "j-4", "machineId": "m"]),
        ]])
        let groups = MachinesUI.jobGroups(snap).map { "\($0.0): \($0.1.map(\.id).joined(separator: " "))" }
        check("a job running on a machine with no panel is listed with the queue: \(groups)",
              groups == ["Running: j-2", "Waiting: j-3", "Results not fetched: j-4"])

        func daemon(_ status: Int, _ body: String) -> FakeDaemon? {
            FakeDaemon(path: NodePackage.remoteMachines.socketPath, answering: true) { _, _ in (status, body) }
        }
        func cancelled() -> [String] { AuditLog.read().filter { $0.action == "job-cancel" }.map(\.detail) }
        let refuses = daemon(409, #"{"error":"j-1 has ended already: exit 0"}"#)
        await store.cancelJob(moving)
        check("a job the daemon will not cancel says why: \(store.jobRefusals)",
              store.jobRefusals == ["j-1": "j-1 has ended already: exit 0"] && store.cancellingJobs.isEmpty
                  && cancelled() == ["Cancelled Render on mac FAILED: j-1 has ended already: exit 0"])
        refuses?.stop()
        let takes = daemon(200, "{}")
        await store.cancelJob(moving)
        let asked = takes?.requests.map { "\($0.0) \($0.1["id"] as? String ?? "")" } ?? []
        check("one it cancels clears that: \(asked)",
              asked == ["job/cancel j-1"] && store.jobRefusals.isEmpty
                  && cancelled().contains("Cancelled Render on mac"))
        takes?.stop()
        await store.cancelJob(moving)
        check("no daemon to ask is a refusal too: \(store.jobRefusals)",
              store.jobRefusals == ["j-1": "the daemon did not answer"])
    }

    func scratchFeed() {
        // 13. The redirect above is the only thing between a run of this test and the
        //    operator's real activity log, so prove it caught the writes.
        check("the at-capacity lines it provoked went to the scratch feed",
              FileManager.default.fileExists(
                  atPath: feed.appendingPathComponent("audit.jsonl").path))

        print(pass ? "\nQUEUE TEST OK" : "\nQUEUE TEST FAILED")
    }

    func finish() {
        AgentProbes.pinDump(nil)
        try? FileManager.default.removeItem(at: bans)
        try? FileManager.default.removeItem(at: agents)
        try? FileManager.default.removeItem(at: machines)
        try? FileManager.default.removeItem(at: feed)
    }
}

/// A one-shot signal on the main actor: `wait` returns once `open` has been called, at
/// once if it already was.
@MainActor
private final class Latch {
    private(set) var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        let woken = waiters
        waiters = []
        for w in woken { w.resume() }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Whether it opened inside `seconds`, polled while the main actor keeps turning.
    func opened(within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !isOpen, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return isOpen
    }
}
