import Foundation

// MARK: - Which failing checks a PR owes a fix

/// One check's result on one commit, as `monitor-prs` reads it.
public struct CICheck: Equatable {
    public enum Outcome: Equatable {
        case passed, failed
        /// Stopped before it finished (a runner never picked it up, a timeout, a manual
        /// cancel): a head's still shows red, but a base's says nothing of its code, as a
        /// newer push cancels the run before it.
        case cancelled
        /// Still running, or ended without a verdict on the code: skipped, stale, or
        /// waiting on a person.
        case undecided
        /// GitHub never started it (`CIRead.unstarted`).
        case unstarted
    }

    /// `<workflow> / <job>` for a GitHub Actions job, as two workflows may each name one
    /// `build`; else the check run's or the status's own name.
    public let key: String
    public let outcome: Outcome
    /// When it started (a check run) or was posted (a status), ISO8601: what tells a
    /// re-run from the run before it. "" for a check run with no start time.
    public let at: String

    public init(key: String, outcome: Outcome, at: String) {
        self.key = key
        self.outcome = outcome
        self.at = at
    }

    /// A check run.
    public init(name: String, workflow: String?, status: String?, conclusion: String?,
                startedAt: String?) {
        let wf = workflow ?? ""
        let outcome: Outcome
        if status != "COMPLETED" {
            outcome = .undecided
        } else {
            switch conclusion {
            case "SUCCESS", "NEUTRAL": outcome = .passed
            case "FAILURE", "TIMED_OUT", "STARTUP_FAILURE": outcome = .failed
            case "CANCELLED": outcome = .cancelled
            default: outcome = .undecided
            }
        }
        self.init(key: wf.isEmpty ? name : "\(wf) / \(name)", outcome: outcome, at: startedAt ?? "")
    }

    /// A commit status.
    public init(context: String, state: String?, createdAt: String?) {
        let outcome: Outcome
        switch state {
        case "SUCCESS": outcome = .passed
        case "FAILURE", "ERROR": outcome = .failed
        default: outcome = .undecided
        }
        self.init(key: context, outcome: outcome, at: createdAt ?? "")
    }
}

/// The CI reads behind a Fix-CI job: a PR's head's `statusCheckRollup` (`monitor-prs`'
/// `tip`) and its base branch's newest commits' (`base-checks`). Python twin:
/// `autofix.ci_*`.
public enum CIRead {
    public struct Rollup: Decodable {
        public let state: String?
        let contexts: Contexts?

        struct Contexts: Decodable { let nodes: [Context?] }
        /// A `CheckRun` (`name`) or a `StatusContext` (`context`).
        struct Context: Decodable {
            let id: String?
            let name: String?
            let status: String?
            let conclusion: String?
            let startedAt: String?
            let checkSuite: Suite?
            let context: String?
            let state: String?
            let createdAt: String?
            struct Suite: Decodable { let workflowRun: Run? }
            struct Run: Decodable { let workflow: Workflow? }
            struct Workflow: Decodable { let name: String? }
        }

        /// `unstarted`: the ids of the check runs GitHub never started.
        public func checks(unstarted: Set<String> = []) -> [CICheck] {
            (contexts?.nodes ?? []).compactMap { c -> CICheck? in
                guard let c else { return nil }
                if let name = c.name {
                    let run = CICheck(name: name, workflow: c.checkSuite?.workflowRun?.workflow?.name,
                                      status: c.status, conclusion: c.conclusion, startedAt: c.startedAt)
                    return unstarted.contains(c.id ?? "")
                        ? CICheck(key: run.key, outcome: .unstarted, at: run.at) : run
                }
                return c.context.map { CICheck(context: $0, state: c.state, createdAt: c.createdAt) }
            }
        }
    }

    /// `tip: commits(last: 1)`.
    public struct Tip: Decodable {
        let nodes: [Node?]
        struct Node: Decodable { let commit: Commit? }
        struct Commit: Decodable { let oid: String?; let statusCheckRollup: Rollup? }

        /// The checks of `head`, nil when the commit read is another: a lagging index can
        /// leave it behind a push.
        public func rollup(at head: String) -> Rollup? {
            guard let commit = nodes.last??.commit, !head.isEmpty, commit.oid == head else { return nil }
            return commit.statusCheckRollup
        }
    }

    /// One of a base branch's newest commits.
    public struct BaseCommit: Equatable {
        public let oid: String
        public let checks: [CICheck]

        public init(oid: String, checks: [CICheck]) {
            self.oid = oid
            self.checks = checks
        }
    }

    /// `base-checks`' answer: the branch's newest commits, newest first; none for a branch
    /// that is gone.
    public static func baseCommits(_ data: Data, unstarted: Set<String> = []) throws -> [BaseCommit] {
        struct Resp: Decodable {
            let data: D
            struct D: Decodable { let repository: Repo? }
            struct Repo: Decodable { let ref: Ref? }
            struct Ref: Decodable { let target: Target? }
            struct Target: Decodable { let history: History? }
            struct History: Decodable { let nodes: [Commit?] }
            struct Commit: Decodable { let oid: String?; let statusCheckRollup: Rollup? }
        }
        let r = try JSONDecoder().decode(Resp.self, from: data)
        return (r.data.repository?.ref?.target?.history?.nodes ?? []).map {
            BaseCommit(oid: $0?.oid ?? "", checks: $0?.statusCheckRollup?.checks(unstarted: unstarted) ?? [])
        }
    }

    /// The ids of the failed check runs in a `monitor-prs` or `base-checks` answer: what
    /// `check-annotations` is asked of.
    public static func failedRuns(_ data: Data) throws -> [String] {
        func ids(_ value: Any) -> [String] {
            if let list = value as? [Any] { return list.flatMap(ids) }
            guard let node = value as? [String: Any] else { return [] }
            if node["conclusion"] as? String == "FAILURE", let id = node["id"] as? String { return [id] }
            return node.values.flatMap(ids)
        }
        return ids(try JSONSerialization.jsonObject(with: data))
    }

    /// Of the check runs in a `check-annotations` answer, the ids of those GitHub never
    /// started: the account locked over billing, a payment failed, a budget spent.
    public static func unstarted(_ data: Data) throws -> Set<String> {
        struct Resp: Decodable {
            let data: D
            struct D: Decodable { let nodes: [Run?] }
            struct Run: Decodable { let id: String?; let annotations: Annotations? }
            struct Annotations: Decodable { let nodes: [Annotation?] }
            struct Annotation: Decodable { let message: String? }
        }
        return Set(try JSONDecoder().decode(Resp.self, from: data).data.nodes.compactMap { run in
            (run?.annotations?.nodes ?? []).contains {
                $0?.message?.hasPrefix("The job was not started because") == true
            } ? run?.id : nil
        })
    }

    /// `base-checks`' `$ref` for a base branch.
    public static func baseRef(_ branch: String) -> String { "refs/heads/\(branch)" }

    /// Each key's newest result among `checks`: a re-run's, not the run it replaced, and one
    /// with no start time's over any that has one. A run GitHub never started replaces only
    /// cancelled ones: what an older run found still stands.
    public static func latest(_ checks: [CICheck]) -> [String: CICheck.Outcome] {
        func newest(_ checks: [CICheck]) -> [String: CICheck.Outcome] {
            var kept: [String: CICheck] = [:]
            for c in checks where kept[c.key].map({ c.at.isEmpty || (!$0.at.isEmpty && c.at >= $0.at) }) ?? true {
                kept[c.key] = c
            }
            return kept.mapValues(\.outcome)
        }
        let found = newest(checks.filter { $0.outcome != .unstarted && $0.outcome != .cancelled })
        return newest(checks).merging(found) { last, found in last == .unstarted ? found : last }
    }

    /// The checks whose newest result among `checks` failed or was cancelled, sorted.
    public static func failing(_ checks: [CICheck]) -> [String] {
        latest(checks).filter { $0.value == .failed || $0.value == .cancelled }.keys.sorted()
    }

    /// Of `failing`, the checks a base branch does not fail too. Each is judged by the
    /// newest of the base's `commits` (newest first) that passed or failed it, as the newest
    /// often has no result yet. One no base commit decided counts: a check that runs only
    /// on PRs has no result there.
    public static func regressions(failing: [String], base commits: [[CICheck]]) -> [String] {
        let base = commits.map(latest)
        return failing.filter { key in
            base.lazy.compactMap { $0[key] }.first { $0 == .passed || $0 == .failed } != .failed
        }
    }

    /// The newest of the base's `commits` (newest first) that decided one of `checks` as
    /// failed, by `regressions`' rule; "" when none did.
    public static func failedAt(_ checks: [String], base commits: [BaseCommit]) -> String {
        let judged = commits.map { latest($0.checks) }
        return checks.compactMap { key in
            judged.firstIndex { $0[key] == .passed || $0[key] == .failed }
                .flatMap { judged[$0][key] == .failed ? $0 : nil }
        }.min().map { commits[$0].oid } ?? ""
    }

    /// The comment left on `s` when every check failing at its head fails on its base too
    /// (`assets/ci.json`'s `sharedComment`); nil when one does not, or the base commit is
    /// unknown.
    public static func sharedComment(_ s: PRSnapshot) -> String? {
        guard !s.ciFailing.isEmpty, s.ciRegressions.isEmpty, !s.ciSharedAt.isEmpty,
              !s.headSha.isEmpty, !s.baseRef.isEmpty, let texts = try? CoreAssets.ci().sharedComment
        else { return nil }
        let named = s.ciFailing.prefix(CIFixConfig.maxNamed).map { c -> String in
            "**\(c.filter { $0 != "*" && $0 != "`" && !$0.isNewline }.prefix(120))**"
        }
        let more = s.ciFailing.count - named.count
        let items = more > 0 ? named + ["\(more) more"] : Array(named)
        let checks = items.count == 1 ? items[0]
            : items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        return [("{head}", s.headSha), ("{checks}", checks), ("{base}", s.baseRef), ("{baseHead}", s.ciSharedAt)]
            .reduce(s.ciFailing.count == 1 ? texts.one : texts.many) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    /// Whether one of `bodies` is `sharedComment` at `head`: its text up to the head.
    public static func sharedPosted(head: String, bodies: [String]) -> Bool {
        guard !head.isEmpty, let one = try? CoreAssets.ci().sharedComment.one,
              let at = one.range(of: "{head}") else { return false }
        let mark = one[..<at.lowerBound] + head
        return bodies.contains { $0.contains(mark) }
    }

    /// The base branches whose checks `snaps` need judging against: those of PRs failing
    /// a check, sorted.
    public static func basesNeeded(_ snaps: [PRSnapshot]) -> [String] {
        Set(snaps.filter { !$0.ciFailing.isEmpty && !$0.baseRef.isEmpty }.map(\.baseRef)).sorted()
    }
}

/// When the CI reconciler asks again, its stamp being the PR's head
/// (`ReviewReconcile.decide`'s rules, but for a new head). A new failing head waits out
/// `ReviewReconcile.reRequestCooldown` after the last dispatch, or the ladder's delay
/// for the attempts so far if longer, and counts on from them: fixes that each fail again
/// slow to the ladder's ceiling. Python twin: `autofix.ci_decide`.
public enum CIReconcile {
    public static func decide(prior: ReviewAttempt?, head: String, inFlight: Bool,
                              now: Date) -> ReviewReconcile.Decision {
        guard let rec = prior, rec.requestedAt != head, !inFlight else {
            var held = prior
            if held?.rearmed == true { held?.concludedAt = nil }
            return ReviewReconcile.decide(prior: held, stamp: head, inFlight: inFlight,
                                          banned: false, now: now)
        }
        let delay = max(ReviewReconcile.reRequestCooldown,
                        ReviewReconcile.retryDelay(afterAttempts: rec.attempts))
        let elapsed = now.timeIntervalSince(rec.lastDispatchedAt)
        return elapsed < delay ? .skipCoolingDown(delay - elapsed) : .dispatch(attemptNumber: rec.attempts + 1)
    }

    /// `prior` for a head whose every failing check its base fails too: a run that ended on
    /// it, before or after, does not conclude it, so once the base passes them the head is
    /// asked again, on the ladder.
    public static func rearmed(_ prior: ReviewAttempt, head: String) -> ReviewAttempt {
        guard prior.requestedAt == head else { return prior }
        var rec = prior
        rec.rearmed = true
        return rec
    }
}

// MARK: - The Fix-CI prompt

/// The PR auto-fix monitor's job for one of my PRs whose CI fails checks its base branch
/// does not. Pure value type - the prompt text comes from `assets/ci.json`; the Linux
/// front-end reaches it through the `diplomat-core` CLI.
public struct CIFixConfig {
    public var specificPR: String
    /// The failing checks' keys (`CICheck.key`) the monitor read.
    public var checks: [String]
    /// The repo the PR is in, nil for `assets/config.json`'s.
    public var home: PRRef.LocalRepo?

    /// The most checks the prompt names; it reads the rest from GitHub.
    public static let maxNamed = 10

    public init(specificPR: String, checks: [String], home: PRRef.LocalRepo? = nil) {
        self.specificPR = specificPR
        self.checks = checks
        self.home = home
    }

    /// `checks` as the prompt names them: each in backticks, its own backticks and line
    /// breaks dropped and cut to 120 characters, as a status's name is anyone's text.
    public var checkList: String {
        let named = checks.prefix(Self.maxNamed).map { c -> String in
            let clean = c.filter { $0 != "`" && !$0.isNewline }
            return "`\(clean.prefix(120))`"
        }
        let more = checks.count - named.count
        return named.joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
    }

    public func buildPrompt() -> String {
        let model = try? CoreAssets.ci()
        let blocks = model?.blocks ?? [:]
        let (owner, repo) = PRRef.LocalRepo.coordinates(home: home)
        var out = [(model?.scope["single"] ?? "")
            .replacingOccurrences(of: "{pr}", with: specificPR)
            .replacingOccurrences(of: "{owner}", with: owner)
            .replacingOccurrences(of: "{repo}", with: repo)]
        if let f = blocks["failing"] { out.append(f.replacingOccurrences(of: "{checks}", with: checkList)) }
        for name in ["fix", "bar", "summary", "trailer"] {
            if let b = blocks[name] { out.append(b) }
        }
        return out.joined(separator: "\n\n")
    }
}
