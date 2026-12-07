import Foundation
import DiplomatCore

/// Can this machine afford to start another automatic task right now?
///
/// The pure arithmetic is `AgentDispatchGate.budgetDecide` and the pieces it is fed;
/// this is the assembly — the telemetry ledger folded and priced, the live probe, and
/// the operator's knobs. Python twin: `diplomat_runtime/autobudget.py`, over the same
/// ledger and the same config file.
///
/// **Which currency.** What an agent spends depends on what runs it, so the runner
/// picks the ceilings and the unit both sides of the comparison are in: Claude Code, and
/// so a Pipeline rating, draws on the Anthropic 7-day rate-limit window, published only
/// as a percentage;
/// every other runner is billed in money by whichever provider it is logged into. Neither reading
/// substitutes for the other — a Hermes task held against a Claude window is gated on a
/// limit it never touches, and a machine not logged into Claude Code at all would have
/// no gate whatsoever.
enum AutoBudget {
    /// How long one answer is reused. The probe behind it is already cached for ~a
    /// minute (`Quota.ttlSecs`, `Spend.ttlSecs`), but the ledger fold and the summarize
    /// pass are not, and a poll that finds eight units of owed work asks this eight
    /// times in a row about a machine whose spend cannot have moved meanwhile.
    static let ttlSecs: TimeInterval = 20

    /// The Claude Code account the next task goes to, and the gate's verdict.
    struct ClaudePick {
        let account: ClaudeAccount
        /// The first affordable account's verdict; when every one refuses, the refusal
        /// of the one with the most left. Names its account where several are listed.
        let budget: AgentDispatchGate.Budget
    }

    /// What a cached pick was made under: the gate switch and the accounts as Settings
    /// last had them, so an edit to either takes effect at once.
    private struct PickKey: Equatable {
        let gated: Bool
        let accounts: [String]
        let strategy: ClaudeAccountStrategy
    }
    /// `key` nil (a pin) answers under any.
    private static var claudeCache: (until: TimeInterval, key: PickKey?, pick: ClaudePick)?
    private static var moneyCache: (until: TimeInterval, budget: AgentDispatchGate.Budget)?
    private static let lock = NSLock()

    /// Test hook: forget the cached answer.
    static func resetCache() {
        lock.lock(); defer { lock.unlock() }
        claudeCache = nil
        moneyCache = nil
    }

    /// Pin the answer in one currency until `resetCache`, for headless self-tests only:
    /// the real one dials the usage endpoint.
    static func pinForSelfTest(_ budget: AgentDispatchGate.Budget, claude: Bool) {
        guard Headless.active else { return }
        lock.lock(); defer { lock.unlock() }
        if claude {
            claudeCache = (.infinity, nil, ClaudePick(account: ClaudeAccounts.all()[0], budget: budget))
        } else {
            moneyCache = (.infinity, budget)
        }
    }

    /// Whether the gate is switched on at all (Settings → PR AUTO-FIX).
    static var enabled: Bool { AppConfig.autoBudgetGate }

    /// Whether `job` is priced in the Claude Code window: a Pipeline rating always is.
    static func inClaude(_ job: Store.AgentJob) -> Bool {
        job.rating != nil || AppConfig.agentRunner == .claude
    }

    /// The budget verdict for one more automatic task, from live evidence, in the
    /// Claude Code window when `claude` (a Pipeline rating's, whatever the runner).
    ///
    /// Never throws. A probe that cannot answer and a ledger that will not parse
    /// degrade to the same place: no measurement, and `budgetDecide`'s fail-open.
    static func decide(claude: Bool = AppConfig.agentRunner == .claude,
                       now: TimeInterval = Date().timeIntervalSince1970) -> AgentDispatchGate.Budget {
        if claude { return pick(now: now).budget }
        lock.lock()
        if let cached = moneyCache, now < cached.until {
            lock.unlock()
            return cached.budget
        }
        lock.unlock()
        let budget = decideMoney()
        lock.lock()
        moneyCache = (now + ttlSecs, budget)
        lock.unlock()
        return budget
    }

    /// Which Claude Code account the next task goes to. The budget gate and the spawn
    /// both ask this, through one cache, so the work the gate let through starts on the
    /// account it was let through for; the core's own `claude -p` calls follow it
    /// (`ClaudeAccounts.publish`).
    ///
    /// Without `probe` it asks no endpoint: the cached pick, else one over the readings
    /// the probe already holds, which is not cached in turn.
    ///
    /// Priced the same way the Telemetry screen prices it: the ledger's
    /// finished-and-locally-run tasks, each as a share of the window, give a mean and a
    /// spread, and the upper prediction bound on those is what one more task is required
    /// to fit inside.
    static func pick(now: TimeInterval = Date().timeIntervalSince1970,
                     probe: Bool = true) -> ClaudePick {
        let gated = enabled
        let accounts = ClaudeAccounts.all()
        let strategy = ClaudeAccounts.strategy()
        let key = PickKey(gated: gated, accounts: accounts.map(\.id), strategy: strategy)
        lock.lock()
        if let cached = claudeCache, now < cached.until, cached.key == nil || cached.key == key {
            lock.unlock()
            return cached.pick
        }
        lock.unlock()
        var weekCost: Double?
        if let (s, minSample) = summary() {
            weekCost = cost(s, z: AgentDispatchGate.budgetZ(AppConfig.autoBudgetConfidence),
                            minSample: minSample)
        }
        // What is LEFT comes from the probe rather than from the ledger's last sample:
        // samples are written every 15 minutes, and a gate reading one of those would let
        // a quarter-hour of spending — several agents' worth — go unnoticed.
        let listed = ClaudeAccounts.configured()
        let chosen = choose(accounts,
                            readings: probe ? Quota.readings() : Quota.cachedReadings(),
                            strategy: strategy, cost: weekCost,
                            floor: AppConfig.autoBudgetFloorPct, gated: gated,
                            named: listed.count > 1, signedIn: Quota.signedIn,
                            setUp: ClaudeAccounts.isSetUp)
        if !listed.isEmpty { ClaudeAccounts.publish(chosen.account) }
        guard probe else { return chosen }
        lock.lock()
        claudeCache = (now + ttlSecs, key, chosen)
        lock.unlock()
        return chosen
    }

    /// The pick over given readings. Each account is held to the same per-task bound
    /// and floor (`budgetDecide`), in `strategy`'s order; an account with no reading is
    /// affordable, as a single unread window always was.
    ///
    /// Gated, the first affordable account. Ungated, or gated with none affordable, the
    /// first with anything left or no reading, else the first in order. Only signed-in
    /// accounts are considered, unless none is, and of those only the ones `setUp`
    /// (Claude Code's first-run setup done), unless none is. `named` puts the account's
    /// name on a verdict that read it.
    static func choose(_ accounts: [ClaudeAccount], readings: [String: ClaudeAccounts.Reading],
                       strategy: ClaudeAccountStrategy, cost: Double?, floor: Double,
                       gated: Bool, named: Bool, signedIn: (ClaudeAccount) -> Bool,
                       setUp: (ClaudeAccount) -> Bool) -> ClaudePick {
        let all = ClaudeAccounts.order(accounts, readings: readings, strategy: strategy)
        func keep(_ list: [ClaudeAccount], _ test: (ClaudeAccount) -> Bool) -> [ClaudeAccount] {
            let kept = list.filter(test)
            return kept.isEmpty ? list : kept
        }
        // A lone account is used whatever its state, so it is not asked.
        let ordered = all.count > 1 ? keep(keep(all, signedIn), setUp) : all
        let verdicts = ordered.map { account -> AgentDispatchGate.Budget in
            var verdict = AgentDispatchGate.budgetDecide(
                [(AgentDispatchGate.windowWeek, readings[account.id].map { 100 * $0.weekLeft }, cost)],
                floor: floor, unit: AgentDispatchGate.unitPct)
            if named, !verdict.window.isEmpty { verdict.account = account.name }
            return verdict
        }
        let affordable = verdicts.firstIndex(where: \.affordable)
        let budget = affordable.map { verdicts[$0] }
            ?? verdicts[verdicts.indices.max { verdicts[$0].left < verdicts[$1].left } ?? 0]
        if gated, let affordable { return ClaudePick(account: ordered[affordable], budget: budget) }
        let open = ordered.firstIndex { readings[$0.id].map { $0.weekLeft > 0 } ?? true } ?? 0
        return ClaudePick(account: ordered[open], budget: budget)
    }

    /// Do the accounts this machine's in-flight agents draw on still have room to
    /// spend, or nil when no ceiling on any of them could be read?
    ///
    /// A cruder question than `decide`, and deliberately not a call into it. That one
    /// asks whether one MORE task fits, and it fails OPEN — no measurement means
    /// affordable, because holding all automatic work back on a probe that went quiet is
    /// worse than starting one task too many. Its caller here wants the opposite
    /// degradation: this is the precondition on `AgentState.runDeadline`, which RETIRES
    /// runs, so a reading nobody could take must answer "I don't know" and not "plenty".
    ///
    /// `runners` is which agent CLI each run this reading is about was STARTED under
    /// (`AgentRegistry.runRunner`), not the one the next spawn would use. The difference
    /// is the whole reason it is a parameter. An operator whose Anthropic window runs dry
    /// watches their agents park, and switching runner is exactly what a person does next
    /// — at which point the selected runner's funded balance reads "plenty" and arms the
    /// deadline against the very runs the exhausted window parked. Empty falls back to
    /// the selection, for a caller with no book to hand over and for a machine with
    /// nothing in flight; so does a run whose own record is missing, which is where the
    /// answer came from before there was one.
    ///
    /// Which ceilings there are is the currency split `decide` makes — the Anthropic
    /// window for Claude Code, money for everything else — so two runs under different
    /// money runners ask about one balance, the one this machine is configured to spend. A
    /// ceiling this account does not have (an uncapped OpenRouter key) or that would not
    /// read is skipped rather than guessed; every one that did read has to be above zero,
    /// because whichever runs out first is the one that parks the agents.
    ///
    /// `accounts` is which Claude Code account each Claude run was spawned on
    /// (`claudeAccounts(of:)`); empty asks about the first of `ClaudeAccounts.all`.
    static func tokensLeft(_ runners: Set<String> = [], accounts: Set<String> = []) -> Bool? {
        let chosen = AppConfig.agentRunner.rawValue
        let asked = Set(runners.map { $0.isEmpty ? chosen : $0 })
        let about = asked.isEmpty ? [chosen] : asked
        var readings: [Double?] = []
        if about.contains(AgentRunner.claude.rawValue) {
            let all = ClaudeAccounts.all()
            for id in (accounts.isEmpty ? [all[0].id] : accounts.sorted()) {
                // A run outlives its account's removal from Settings; its id is its dir.
                let account = all.first { $0.id == id } ?? ClaudeAccount(id: id, name: id, dir: id)
                readings.append(Quota.reading(account)?.weekLeft)
            }
        }
        if !about.subtracting([AgentRunner.claude.rawValue]).isEmpty {
            let balance = Spend.balance()
            readings += [balance.keyLeft, balance.creditLeft]
        }
        let known = readings.compactMap { $0 }
        guard !known.isEmpty else { return nil }
        return known.allSatisfy { $0 > 0 }
    }

    /// The Claude Code accounts `records`' Claude runs were spawned on, among those the
    /// run deadline applies to; a run with no record is on the first of
    /// `ClaudeAccounts.all`.
    static func claudeAccounts(of records: [AgentState.RunRecord]) -> Set<String> {
        let chosen = AppConfig.agentRunner.rawValue
        let first = ClaudeAccounts.all()[0].id
        return Set(records.filter(AgentState.deadlineApplies).compactMap { record -> String? in
            let runner = AgentRegistry.runRunner(record.runID)
            guard (runner.isEmpty ? chosen : runner) == AgentRunner.claude.rawValue else { return nil }
            return AgentRegistry.runAccount(record.runID) ?? first
        })
    }

    /// The ledger, summarized the way the Telemetry screen summarizes it, with its
    /// money priced from `usdRunner`'s bills alone.
    ///
    /// The screen's DEFAULT lookback, not its longest and not whatever range the
    /// operator last flipped it to: the gate is a background decision, and the one
    /// thing that makes it auditable is that "Limit per task" as the screen opens is
    /// the figure it was priced from. `steps`/`binCount`/`bucketHours` are floors —
    /// the series, the histogram and the finished-work buckets are the screen's, and
    /// only the weekly distribution's moments are read here.
    private static func summary(usdRunner: String = "") -> (Telemetry.Summary, Int)? {
        guard let model = try? CoreAssets.telemetry() else { return nil }
        let days = Double(model.defaultRangeDays)
        return (Telemetry.summarize(TelemetryLog.load(),
                                    now: Date().timeIntervalSince1970,
                                    days: days, steps: 2, binCount: 1,
                                    z: model.confidence.z, bucketHours: 24 * days,
                                    usdRunner: usdRunner),
                model.minSample)
    }

    /// The verdict for a machine whose agents are billed in money.
    ///
    /// The same statistic in the other currency: the ledger's finished tasks, each at
    /// what the provider charged for it, set the bound for one more, and what is left
    /// is what the account has on each of its two ceilings (`Spend`). Both are dollars
    /// already, so unlike the window above neither needs converting into the other's
    /// terms — and the same task cost gates both, since a dollar spent is a dollar off
    /// each of them.
    ///
    /// The key's own cap is listed first, so it is the one named when both bind
    /// equally: it is the ceiling that refills on its own, and naming it tells the
    /// operator to wait rather than to go and top the account up.
    ///
    /// **A ledger with no task billed under the selected runner decides nothing.** The
    /// reserve exists to hold work back while a machine that spends money has not yet
    /// been measured, and applying it to a machine that spends none — a runner pointed
    /// at a local model, or one Diplomat cannot price — would hold that machine's work
    /// against an account it never draws on, purely because a key for that account is
    /// on disk, or because another runner was billed here before. So the standing
    /// reserve engages only once this runner has actually been charged here; before
    /// that this is the same fail-open a silent probe gets, and the task cap is still
    /// in front of it.
    private static func decideMoney() -> AgentDispatchGate.Budget {
        let unbilled = AgentDispatchGate.Budget(affordable: true,
                                                unit: AgentDispatchGate.unitUsd)
        // A ledger that will not parse cannot show the evidence the reserve needs
        // either, so it lands where an unbilled machine does rather than on a floor it
        // was never shown to owe.
        guard let (s, minSample) = summary(usdRunner: AppConfig.agentRunner.rawValue),
              s.perTaskUsd.count > 0 else { return unbilled }
        let d = s.perTaskUsd
        let cost = AgentDispatchGate.taskCostBound(
            mean: d.mean, sd: d.sd, count: d.count,
            z: AgentDispatchGate.budgetZ(AppConfig.autoBudgetConfidence),
            minSample: minSample)
        let balance = Spend.balance()
        return AgentDispatchGate.budgetDecide(
            [(AgentDispatchGate.windowKey, balance.keyLeft, cost),
             (AgentDispatchGate.windowCredits, balance.creditLeft, cost)],
            floor: AppConfig.autoBudgetReserveUsd, unit: AgentDispatchGate.unitUsd)
    }

    /// The prediction bound for one more task, as a percentage of the 7-day window,
    /// from the distribution the Telemetry screen draws, or nil where the ledger
    /// cannot price it.
    static func cost(_ summary: Telemetry.Summary, z: Double, minSample: Int) -> Double? {
        let w = summary.perTaskWeek
        return AgentDispatchGate.taskCostBound(mean: w.mean, sd: w.sd, count: w.count,
                                               z: z, minSample: minSample)
    }

    /// What each ceiling is called in the one line the feed prints about it.
    private static let ceilings = [
        AgentDispatchGate.windowWeek: "7-day rate limit",
        AgentDispatchGate.windowKey: "OpenRouter key limit",
        AgentDispatchGate.windowCredits: "OpenRouter credit balance",
    ]

    /// Why a refusal refused, for the activity feed: which ceiling is short, by how
    /// much, and whether the figure it was held to was measured or is the standing
    /// floor.
    ///
    /// A clause rather than a sentence, because what is being deferred differs by caller
    /// while the arithmetic behind it is the one thing every caller must quote
    /// identically.
    static func shortfall(_ budget: AgentDispatchGate.Budget) -> String {
        let ceiling = ceilings[budget.window] ?? "limit"
        let on = budget.account.isEmpty ? "" : " on \(budget.account)"
        let fmt: (Double) -> String =
            budget.unit == AgentDispatchGate.unitUsd ? Telemetry.money : Telemetry.percent
        let left = fmt(budget.left)
        let needed = fmt(budget.needed)
        if budget.measured {
            return "\(left) of the \(ceiling) left\(on), under the \(needed) a task "
                + "must fit inside"
        }
        return "\(left) of the \(ceiling) left\(on), under the \(needed) kept "
            + "in hand until the ledger can price a task"
    }
}
