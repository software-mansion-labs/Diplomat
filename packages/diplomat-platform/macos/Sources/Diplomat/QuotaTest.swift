import Foundation
import DiplomatCore

/// Headless self-test for WHICH credential the quota probe spends, driven by
/// `DIPLOMAT_QUOTA_TEST=1`.
///
/// The arithmetic the probe feeds is pinned on both sides already (`Telemetry`, the
/// parity suite); what had no cover at all was the step before it — reading a token off
/// this machine. That step failed silently for four days: `.credentials.json` held a
/// token that expired on 2026-08-27 while Claude Code kept refreshing the live one in
/// the login Keychain, the probe stopped at the file, and every reading came back
/// missing. Nothing said so, because a ceiling with no reading is SKIPPED by
/// `AgentDispatchGate.budgetDecide` and a call where none has one is affordable — so the
/// dispatch budget did not fail closed or loudly, it quietly stopped gating, and the
/// machine spent a night dispatching agents into an exhausted weekly window.
///
/// It dials nothing: the file half of the candidate list is a fixture directory this
/// file writes, and the Keychain half is pinned, so the answer is the fixture's on a
/// developer's Mac (which has a real credentials item) and on a CI runner (which has
/// none) alike.
///
/// Then several Claude Code accounts: each probed with its own credentials (the endpoint
/// stood in for), the account the next task goes to under either strategy, the
/// transcripts of every account counted to it, and what the ledger and a spawn record.
/// HOME, the config, the feed and the run book are all scratch.
///
/// Last, ↻: the Telemetry screen's headline is the ledger's last sample, so a refresh
/// that took none would show a reading up to an interval old.
///
///     DIPLOMAT_QUOTA_TEST=1 swift run Diplomat
enum QuotaTest {
    /// Returns overall pass/fail so the launcher can exit non-zero — a FAIL that still
    /// exits 0 can't gate anything.
    @MainActor
    @discardableResult
    static func run() async -> Bool {
        var pass = true
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL") — \(name)")
            if !ok { pass = false }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-quota-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        setenv("DIPLOMAT_CLAUDE_DIR", dir.path, 1)
        // Everything an account pick or a spawn reads or writes. HOME is where the core
        // finds the default account's directory and publishes the one in use.
        let config = dir.appendingPathComponent("config.json")
        setenv("DIPLOMAT_CONFIG", config.path, 1)
        setenv("HOME", dir.appendingPathComponent("home").path, 1)
        setenv("DIPLOMAT_AUDIT_DIR", dir.appendingPathComponent("feed").path, 1)
        setenv("DIPLOMAT_AGENTS_DIR", dir.appendingPathComponent("agents").path, 1)
        setenv(DiskFloor.envOverride, "0", 1)

        func writeFileToken(_ token: String?) {
            let url = dir.appendingPathComponent(".credentials.json")
            guard let token else { try? FileManager.default.removeItem(at: url); return }
            let blob = ["claudeAiOauth": ["accessToken": token]]
            try? JSONSerialization.data(withJSONObject: blob).write(to: url)
        }

        // The outage this exists for: a file that still parses, holding a token the
        // endpoint no longer accepts. Stopping there is a probe pinned to a dead
        // credential for as long as the file exists.
        writeFileToken("oat-stale")
        Quota.pinKeychain("oat-live")
        check("a stale credentials file does not hide the live Keychain token",
              Quota.oauthTokens() == ["oat-stale", "oat-live"])

        // The file stays FIRST, which is what lets DIPLOMAT_CLAUDE_DIR decide a
        // fixture's answer instead of being shadowed by the real login Keychain.
        writeFileToken("oat-file")
        Quota.pinKeychain("oat-keychain")
        check("the credentials file is still asked first",
              Quota.oauthTokens().first == "oat-file")

        // The ordinary Mac, where both sources hold the same live token. A second
        // identical request would spend the shared per-account bucket for an answer
        // that cannot differ.
        writeFileToken("oat-same")
        Quota.pinKeychain("oat-same")
        check("one credential in two places is presented once",
              Quota.oauthTokens() == ["oat-same"])

        // Linux, and a Mac that never wrote the file: each source answers alone.
        writeFileToken(nil)
        Quota.pinKeychain("oat-keychain-only")
        check("a machine with no credentials file falls back to the Keychain",
              Quota.oauthTokens() == ["oat-keychain-only"])

        writeFileToken("oat-file-only")
        Quota.pinKeychain(nil)
        check("a machine with no Keychain item still offers its file",
              Quota.oauthTokens() == ["oat-file-only"])

        // No candidate at all is the one failure retrying cannot fix, and the gate that
        // keeps a logged-out machine's sample from sleeping out its whole schedule.
        writeFileToken(nil)
        Quota.pinKeychain(nil)
        check("a logged-out machine offers nothing", Quota.oauthTokens().isEmpty)

        // Two items can share the service name; only Claude Code's own account names
        // the live one.
        check("the Keychain is asked under the account first, then by service alone",
              Quota.keychainQueries(account: "me") == [
                  ["find-generic-password", "-a", "me", "-s", "Claude Code-credentials", "-w"],
                  ["find-generic-password", "-s", "Claude Code-credentials", "-w"],
              ])

        // The endpoint answers `five_hour: null`; the reading must not depend on it.
        check("a usage payload with no 5-hour window is still a reading",
              Quota.weekFraction(["five_hour": NSNull(),
                                  "seven_day": ["utilization": 32.0]]) == 0.68)
        check("a payload with no 7-day window is no reading",
              Quota.weekFraction(["five_hour": ["utilization": 10.0],
                                  "seven_day": NSNull()]) == nil)

        await severalAccounts(dir, config: config, check: check)

        // The ledger, the book and the roots are scratch, and gh fails at once, so the
        // refresh reaches nothing of the operator's. The probe is off: what is counted is
        // whether a sample is taken, not what it reads.
        setenv("DIPLOMAT_GH", "/usr/bin/false", 1)
        setenv("DIPLOMAT_QUOTA_PROBE", "0", 1)
        TelemetryLog.sample(weekLeft: 0, repoTokens: 0, otherTokens: 0)
        let taken = TelemetryLog.load().samples.count
        let store = Store()
        /// The samples on disk once `count` have landed, or after `secs` without.
        func samples(awaiting count: Int, secs: Double) async -> Int {
            let deadline = Date().addingTimeInterval(secs)
            while TelemetryLog.load().samples.count < count, Date() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return TelemetryLog.load().samples.count
        }
        store.runTelemetrySampleOnce()
        check("the poll's turn takes no sample inside the interval",
              await samples(awaiting: taken + 1, secs: 1) == taken)
        // A monitor poll ↻ starts stops at its viewer read, which `gh` fails.
        store.pinRoots([PRRef.LocalRepo(owner: "software-mansion", repo: "argent",
                                        path: dir.appendingPathComponent("argent").path)])
        store.usernameOverride = ""
        store.pollsEarly = true
        await store.refreshByHand()
        check("↻ takes one anyway", await samples(awaiting: taken + 1, secs: 10) == taken + 1)
        let pollDeadline = Date().addingTimeInterval(10)
        while store.secondsUntilPoll(gap: 3600) <= 0, Date() < pollDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("↻ starts a monitor poll", store.secondsUntilPoll(gap: 3600) > 0)

        print("\nQUOTA TEST \(pass ? "OK" : "FAILED")")
        return pass
    }

    @MainActor
    private static func severalAccounts(_ dir: URL, config: URL,
                                        check: (String, Bool) -> Void) async {
        print("\nseveral accounts")
        let fm = FileManager.default
        let work = dir.appendingPathComponent("work"), gmail = dir.appendingPathComponent("gmail")
        for d in [work, gmail] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        func writeConfig(_ obj: [String: Any]) {
            try? JSONSerialization.data(withJSONObject: obj).write(to: config)
        }
        func token(_ home: URL, _ token: String?) {
            let url = home.appendingPathComponent(".credentials.json")
            guard let token else { try? fm.removeItem(at: url); return }
            try? JSONSerialization.data(withJSONObject: ["claudeAiOauth": ["accessToken": token]])
                .write(to: url)
        }
        let listed: [String: Any] = [
            ClaudeAccounts.accountsKey: [["name": "Personal", "dir": "~/.claude"],
                                         ["name": "Work", "dir": work.path],
                                         ["name": "Gmail", "dir": gmail.path]],
            AppConfig.autoBudgetGateKey: true,
        ]
        writeConfig(listed)
        let accounts = ClaudeAccounts.all()
        guard accounts.map(\.id) == ["", work.path, gmail.path] else {
            check("fixture: three accounts, the first the default directory", false)
            return
        }
        let (personal, workAcct, gmailAcct) = (accounts[0], accounts[1], accounts[2])

        // Personal and Work sign in through their files, Gmail through its own Keychain
        // item alone.
        token(dir, "oat-personal")
        token(work, "oat-work")
        Quota.pinKeychain(nil)
        Quota.pinKeychain("oat-gmail", service: gmailAcct.keychainService)
        check("each account offers its own credentials, file or Keychain item",
              Quota.oauthTokens(personal) == ["oat-personal"]
                && Quota.oauthTokens(workAcct) == ["oat-work"]
                && Quota.oauthTokens(gmailAcct) == ["oat-gmail"])
        let nowhere = ClaudeAccount(id: dir.appendingPathComponent("none").path, name: "None",
                                    dir: dir.appendingPathComponent("none").path)
        check("an account with a credential in either place is signed in, one with none is not",
              Quota.signedIn(personal) && Quota.signedIn(gmailAcct) && !Quota.signedIn(nowhere))

        let resetsAt = 1_796_713_200.0   // 2026-12-08T07:00:00Z
        var fetched: [String] = []
        let fetchLock = NSLock()
        Quota.stubFetch { token in
            fetchLock.lock()
            fetched.append(token)
            let calls = fetched.filter { $0 == token }.count
            fetchLock.unlock()
            switch token {
            case "oat-personal":
                return .payload(["five_hour": NSNull(),
                                 "seven_day": ["utilization": 100.0,
                                               "resets_at": "2026-12-08T07:00:00.323287+00:00"]])
            case "oat-gmail":
                return .payload(["seven_day": ["utilization": 61.5, "resets_at": NSNull()]])
            case "oat-flaky":
                // Throttled twice, then an answer.
                return calls <= 2 ? .failed : .payload(["seven_day": ["utilization": 50.0]])
            case "oat-renewed":
                return .payload(["seven_day": ["utilization": 20.0]])
            default:
                return .refused   // a 401: the token expired while nobody used it
            }
        }
        setenv("DIPLOMAT_QUOTA_PROBE", "1", 1)
        Quota.resetCache()
        let read = Quota.readings()
        check("every account is probed, each with its own token",
              Set(fetched) == ["oat-personal", "oat-work", "oat-gmail"] && fetched.count == 3)
        check("each reading is its own account's, with when its window resets",
              read[""]?.weekLeft == 0 && read[""]?.resetsAt == resetsAt
                && read[gmail.path] == ClaudeAccounts.Reading(weekLeft: 0.385, resetsAt: nil))
        check("…and an account whose token is refused has none",
              read[work.path] == nil && read.count == 2)
        let stats = Quota.probeStats()
        check("rounds and readings are counted over every account",
              stats.rounds == 3 && stats.readings == 2)
        fetched = []
        check("a second ask inside the TTL is answered from each account's cache",
              Quota.readings() == read && fetched.isEmpty)
        check("the single-valued reading is the first account's", Quota.weekLeft() == 0)

        // Insisting: a token refused outright is final, a failure that can clear is
        // tried again.
        Quota.pinInsistWait(0.01)
        let refusedBefore = fetched.filter { $0 == "oat-work" }.count
        check("an insisting probe does not retry a refused token",
              Quota.reading(workAcct, insist: true) == nil
                && fetched.filter { $0 == "oat-work" }.count == refusedBefore + 1)
        let flaky = ClaudeAccount(id: dir.appendingPathComponent("flaky").path, name: "Flaky",
                                  dir: dir.appendingPathComponent("flaky").path)
        try? fm.createDirectory(at: flaky.home, withIntermediateDirectories: true)
        token(flaky.home, "oat-flaky")
        check("…and retries a throttled one until it answers",
              Quota.reading(flaky, insist: true)?.weekLeft == 0.5
                && fetched.filter { $0 == "oat-flaky" }.count == 3)

        // An account no agent ran on for hours: its token is past the expiry Claude Code
        // wrote on it, and only Claude Code renews it. The stub stands in for
        // `claude mcp list` doing so.
        let idle = ClaudeAccount(id: dir.appendingPathComponent("idle").path, name: "Idle",
                                 dir: dir.appendingPathComponent("idle").path)
        try? fm.createDirectory(at: idle.home, withIntermediateDirectories: true)
        let idleCreds = idle.home.appendingPathComponent(".credentials.json")
        func expired() {
            let blob = ["claudeAiOauth": ["accessToken": "oat-expired",
                                          "expiresAt": (Date().timeIntervalSince1970 - 60) * 1000]]
            try? JSONSerialization.data(withJSONObject: blob).write(to: idleCreds)
        }
        expired()
        let claudeLog = dir.appendingPathComponent("claude.log")
        let renews = dir.appendingPathComponent("renews")
        let stub = dir.appendingPathComponent("claude-stub")
        try? """
        #!/bin/sh
        echo "$* ${CLAUDE_CONFIG_DIR-unset}" >> '\(claudeLog.path)'
        [ -f '\(renews.path)' ] || exit 0
        printf '{"claudeAiOauth": {"accessToken": "oat-renewed", "expiresAt": %s000}}' \
          "$(($(date +%s) + 28800))" > "${CLAUDE_CONFIG_DIR:-/nowhere}/.credentials.json"
        """.write(to: stub, atomically: true, encoding: .utf8)
        chmod(stub.path, 0o755)
        setenv("DIPLOMAT_CLAUDE", stub.path, 1)
        func refreshes() -> [String] {
            ((try? String(contentsOf: claudeLog, encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
        check("a login past its expiry is expired; one with no expiry written is not",
              Quota.loginExpired(idle) && !Quota.loginExpired(workAcct))
        Quota.pinKeychain("oat-live", expiresAt: Date().timeIntervalSince1970 + 3600,
                          service: idle.keychainService)
        check("…nor is one whose Keychain item is live beside an expired file",
              !Quota.loginExpired(idle))
        Quota.pinKeychain(nil, service: idle.keychainService)
        check("a caller that does not insist has no login refreshed",
              Quota.reading(idle) == nil && refreshes().isEmpty)
        check("the insisting sample has Claude Code refresh an expired login, as that account",
              Quota.reading(idle, insist: true) == nil && refreshes() == ["mcp list \(idle.dir)"])
        check("…at most once per hour per account",
              Quota.reading(idle, insist: true) == nil && refreshes().count == 1)
        Quota.resetCache()
        try? Data().write(to: renews)
        let expiredAsked = fetched.filter { $0 == "oat-expired" }.count
        check("…and reads with the renewed token, not the expired one",
              Quota.reading(idle, insist: true)?.weekLeft == 0.8 && refreshes().count == 2
                && fetched.filter { $0 == "oat-expired" }.count == expiredAsked)
        _ = Quota.reading(workAcct, insist: true)
        check("…and refreshes no login that is not expired", refreshes().count == 2)
        unsetenv("DIPLOMAT_CLAUDE")
        func kind(_ answer: Quota.Answer) -> String {
            switch answer {
            case .payload: return "payload"
            case .refused: return "refused"
            case .failed: return "failed"
            }
        }
        check("401, 403 and other 4xx are refusals; 429, 5xx, no response and a garbled body can clear",
              [401, 403, 404].allSatisfy { kind(Quota.answer(status: $0, data: Data("{}".utf8))) == "refused" }
                && [429, 500, 503].allSatisfy { kind(Quota.answer(status: $0, data: Data("{}".utf8))) == "failed" }
                && kind(Quota.answer(status: nil, data: nil)) == "failed"
                && kind(Quota.answer(status: 200, data: Data("<html>".utf8))) == "failed"
                && kind(Quota.answer(status: 200, data: Data("{}".utf8))) == "payload")

        check("resets_at with microseconds and an offset parses, in whole seconds",
              Quota.epoch("2026-12-08T07:00:00.323287+00:00") == resetsAt)
        check("…as does another offset, a fraction and Z",
              Quota.epoch("2026-12-08T08:00:00+01:00") == 1_796_713_200
                && Quota.epoch("2026-12-08T07:00:00Z") == 1_796_713_200
                && Quota.epoch("2026-12-08T07:00:00.5Z") == 1_796_713_200)
        check("…and a missing, null or garbled one is no time",
              Quota.epoch(nil) == nil && Quota.epoch(NSNull()) == nil
                && Quota.epoch("soon") == nil && Quota.epoch("2026-12-08T07:00:00.+00:00") == nil)

        // What the screens call an account and its reading.
        check("the chart names an account as Settings does, else by its directory",
              TelemetryView.accountName(gmail.path, among: accounts) == "Gmail"
                && TelemetryView.accountName("/x/.claude-old", among: accounts) == ".claude-old"
                && TelemetryView.accountName("", among: accounts) == "Personal"
                && TelemetryView.accountName("", among: []) == "Claude Code")
        check("Settings says what is left and when it resets, or that there is no reading",
              SettingsView.claudeAccountStatus(ClaudeAccounts.Reading(weekLeft: 0.615, resetsAt: 1000 + 13.2 * 3600),
                                               signedIn: true, setUp: true, now: 1000) == "62% left · resets in 14h"
                && SettingsView.claudeAccountStatus(ClaudeAccounts.Reading(weekLeft: 0.385, resetsAt: nil),
                                                    signedIn: true, setUp: true, now: 1000) == "38% left"
                && SettingsView.claudeAccountStatus(ClaudeAccounts.Reading(weekLeft: 0.625, resetsAt: 900),
                                                    signedIn: true, setUp: true, now: 1000) == "62% left · resets in 1h"
                && SettingsView.claudeAccountStatus(ClaudeAccounts.Reading(weekLeft: 0.385, resetsAt: 1000 + 48 * 3600),
                                                    signedIn: true, setUp: true, now: 1000) == "38% left · resets in 48h"
                && SettingsView.claudeAccountStatus(ClaudeAccounts.Reading(weekLeft: 0.385, resetsAt: 1000 + 100.5 * 3600),
                                                    signedIn: true, setUp: true, now: 1000) == "38% left · resets in 4d"
                && SettingsView.claudeAccountStatus(nil, signedIn: true, setUp: true, now: 1000) == "no reading"
                && SettingsView.claudeAccountStatus(nil, signedIn: false, setUp: true, now: 1000) == "not signed in")
        check("…and that an account signed in but never set up needs claude run with it once",
              SettingsView.claudeAccountStatus(ClaudeAccounts.Reading(weekLeft: 0.385, resetsAt: nil),
                                               signedIn: true, setUp: false, now: 1000)
                == "not set up - run claude with it once"
                && SettingsView.claudeAccountStatus(nil, signedIn: false, setUp: false, now: 1000)
                == "not signed in")
        let home = ProcessInfo.processInfo.environment["HOME"] ?? ""
        let defaultRow = AppConfig.ClaudeAccountEntry(name: "", dir: "~/.claude")
        let workRow = AppConfig.ClaudeAccountEntry(name: "", dir: work.path)
        check("Add… with none listed and the default picked saves nothing",
              SettingsView.addingClaudeAccounts([home + "/.claude"], to: []) == nil)
        check("…another picked joins the default",
              SettingsView.addingClaudeAccounts([work.path], to: []) == [defaultRow, workRow])
        check("…and one already listed adds nothing",
              SettingsView.addingClaudeAccounts([work.path + "/"], to: [defaultRow, workRow]) == nil)

        // The pick, over given readings: cost 5% a task, floor 10%.
        let now = 1_796_000_000.0
        func r(_ left: Double, _ days: Double?) -> ClaudeAccounts.Reading {
            ClaudeAccounts.Reading(weekLeft: left, resetsAt: days.map { now + $0 * 86_400 })
        }
        func pick(_ readings: [String: ClaudeAccounts.Reading], _ strategy: ClaudeAccountStrategy,
                  gated: Bool, signedOut: Set<String> = [], fresh: Set<String> = []) -> AutoBudget.ClaudePick {
            AutoBudget.choose(accounts, readings: readings, strategy: strategy, cost: 5,
                              floor: 10, gated: gated, named: true,
                              signedIn: { !signedOut.contains($0.id) },
                              setUp: { !fresh.contains($0.id) })
        }
        let roomy = [personal.id: r(0.40, 5), workAcct.id: r(0.30, 1)]
        check("soonest reset: the account whose window resets first",
              pick(roomy, .reset, gated: true).account == workAcct
                && pick(roomy, .reset, gated: false).account == workAcct)
        check("in order: the first",
              pick(roomy, .ordered, gated: true).account == personal
                && pick(roomy, .ordered, gated: false).account == personal)
        check("a verdict is the chosen account's own", pick(roomy, .reset, gated: true).budget.left == 30)
        let thin = [personal.id: r(0.40, 5), workAcct.id: r(0.02, 1)]
        check("gated, an account a task does not fit is passed over",
              pick(thin, .reset, gated: true).account == personal)
        check("ungated, anything left will do", pick(thin, .reset, gated: false).account == workAcct)
        let drained = [personal.id: r(0, 5), workAcct.id: r(0, 1)]
        check("an account with no reading is affordable, gated or not",
              pick(drained, .reset, gated: true).account == gmailAcct
                && pick(drained, .ordered, gated: false).account == gmailAcct)
        let short = [personal.id: r(0.03, 5), workAcct.id: r(0.02, 1), gmailAcct.id: r(0.01, 3)]
        let refused = pick(short, .reset, gated: true)
        check("when every account refuses, the gate refuses on the one with the most left, by name",
              !refused.budget.affordable && refused.budget.account == "Personal"
                && refused.budget.left == 3)
        let shortFirstEmpty = [personal.id: r(0.03, 5), workAcct.id: r(0, 1), gmailAcct.id: r(0.01, 3)]
        check("…and the task goes to the first with anything left",
              pick(shortFirstEmpty, .reset, gated: true).account == gmailAcct)
        check("with one account listed, a verdict names none",
              AutoBudget.choose([personal], readings: roomy, strategy: .reset, cost: 5, floor: 10,
                                gated: true, named: false, signedIn: { _ in true },
                                setUp: { _ in true }).budget.account == "")
        let empty = [personal.id: r(0, 5), workAcct.id: r(0, 1), gmailAcct.id: r(0, 3)]
        check("ungated with nothing left anywhere: the first in order",
              pick(empty, .ordered, gated: false).account == personal
                && pick(empty, .reset, gated: false).account == workAcct)
        check("an account signed in nowhere is skipped, first in order or not",
              pick(roomy, .reset, gated: true, signedOut: [workAcct.id]).account == personal
                && pick(roomy, .ordered, gated: false, signedOut: [personal.id]).account == workAcct)
        let unreadOut = pick(drained, .reset, gated: true, signedOut: [gmailAcct.id])
        check("…even unread, which would otherwise be affordable: the gate refuses instead",
              !unreadOut.budget.affordable && unreadOut.account != gmailAcct
                && pick(drained, .ordered, gated: false, signedOut: [gmailAcct.id]).account == personal)
        check("…unless none is signed in, when the pick is as it was",
              pick(roomy, .reset, gated: true,
                   signedOut: [personal.id, workAcct.id, gmailAcct.id]).account == workAcct)
        check("an account that never finished Claude Code's setup is skipped, as a signed-out one is",
              pick(roomy, .reset, gated: true, fresh: [workAcct.id]).account == personal
                && pick(roomy, .ordered, gated: false, fresh: [personal.id]).account == workAcct)
        check("…unless none of the signed-in ones is set up, when the signed-in filter alone holds",
              pick(roomy, .reset, gated: true, signedOut: [workAcct.id],
                   fresh: [personal.id, gmailAcct.id]).account == personal
                && pick(roomy, .reset, gated: true,
                        fresh: [personal.id, workAcct.id, gmailAcct.id]).account == workAcct)
        check("a lone account is used set up or not",
              AutoBudget.choose([gmailAcct], readings: [:], strategy: .reset, cost: 5, floor: 10,
                                gated: true, named: false, signedIn: { _ in false },
                                setUp: { _ in false }).account == gmailAcct)

        check("the feed names the account a refusal is about",
              AutoBudget.shortfall(refused.budget)
                == "3.0% of the 7-day rate limit left on Personal, under the 5.0% a task must fit inside")
        let floorOnly = AgentDispatchGate.Budget(affordable: false, window: AgentDispatchGate.windowWeek,
                                                 left: 3, needed: 10)
        var floorOnGmail = floorOnly
        floorOnGmail.account = "Gmail"
        check("…in the kept-in-hand wording too",
              AutoBudget.shortfall(floorOnGmail)
                == "3.0% of the 7-day rate limit left on Gmail, under the 10.0% kept in hand until the ledger can price a task")
        check("…and with no account named, says what it always said",
              AutoBudget.shortfall(floorOnly)
                == "3.0% of the 7-day rate limit left, under the 10.0% kept in hand until the ledger can price a task")

        // The live pick: Personal is drained and resets first, Work cannot be read,
        // Gmail has room.
        AutoBudget.resetCache()
        let live = AutoBudget.pick()
        check("the live pick goes where there is room", live.account == gmailAcct)
        check("…and is published for the core's own claude -p calls",
              ClaudeAccounts.current() == gmailAcct)
        check("the gate's verdict is the pick's, naming its account",
              AutoBudget.decide(claude: true) == live.budget && live.budget.account == "Gmail")
        // A Settings edit moves the next pick at once, not when the cached one expires.
        writeConfig(listed.merging([ClaudeAccounts.strategyKey: "ordered"]) { $1 })
        check("a strategy changed in Settings takes effect at once", AutoBudget.pick().account == workAcct)
        var reordered = listed
        reordered[ClaudeAccounts.accountsKey] = [["name": "Gmail", "dir": gmail.path],
                                                 ["name": "Personal", "dir": "~/.claude"],
                                                 ["name": "Work", "dir": work.path]]
        writeConfig(reordered.merging([ClaudeAccounts.strategyKey: "ordered"]) { $1 })
        check("…and so does the list reordered", AutoBudget.pick().account == gmailAcct)
        writeConfig(listed)
        // Gmail signs out with its reading still cached: Work, unread but signed in, is
        // where the next task goes.
        Quota.pinKeychain(nil, service: gmailAcct.keychainService)
        AutoBudget.resetCache()
        check("the live pick passes over an account signed out", AutoBudget.pick().account == workAcct)
        Quota.pinKeychain("oat-gmail", service: gmailAcct.keychainService)
        AutoBudget.resetCache()

        let claude = AgentRunner.claude.rawValue
        check("the deadline reads the accounts its runs are on: a drained one is no room",
              AutoBudget.tokensLeft([claude], accounts: ["", gmailAcct.id]) == false)
        check("…one with room is", AutoBudget.tokensLeft([claude], accounts: [gmailAcct.id]) == true)
        check("…and one the probe cannot read is no answer",
              AutoBudget.tokensLeft([claude], accounts: [workAcct.id]) == nil)
        check("…with none named, the first account is asked", AutoBudget.tokensLeft([claude]) == false)
        func book(_ runner: AgentRunner, account: String?) -> AgentState.RunRecord {
            let record = AgentRegistry.createRun(
                AgentState.RunRecord(runID: AgentRegistry.newRunID(now: Date().timeIntervalSince1970),
                                     dispatchedAt: Date().timeIntervalSince1970, kind: "review",
                                     label: "x"), prompt: "p")!
            AgentRegistry.stageRunner(record.runID, runner.rawValue)
            if let account { AgentRegistry.stageAccount(record.runID, account) }
            return record
        }
        let runs = [book(.claude, account: gmailAcct.id), book(.claude, account: nil),
                    book(.opencode, account: workAcct.id)]
        check("a Claude run with no account on record is on the first account",
              AutoBudget.claudeAccounts(of: runs) == [gmailAcct.id, ""])
        _ = AgentRegistry.forget(Set(runs.map(\.runID)))

        // Token scan, from a cursor file written before there were accounts.
        let cursor = AuditLog.dir.appendingPathComponent(
            (try? CoreAssets.telemetry())?.cursorFile ?? "usage-cursor.json")
        try? fm.createDirectory(at: AuditLog.dir, withIntermediateDirectories: true)
        let then = Date().timeIntervalSince1970
        try? JSONSerialization.data(withJSONObject: [
            "startedAt": then, "scannedAt": then, "files": [String: Any](),
            "totals": ["repo": 100.0, "other": 20.0]]).write(to: cursor)
        let before = UsageScan.totals()
        check("each account's counter starts at zero", before.accounts.isEmpty)
        func transcript(_ home: URL, _ name: String, _ lines: [String]) {
            let url = home.appendingPathComponent("projects/q/\(name)")
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
        func usage(_ id: String, _ n: Int) -> String {
            #"{"type":"assistant","cwd":"/x","message":{"id":"\#(id)","usage":{"input_tokens":\#(n),"output_tokens":0,"cache_creation_input_tokens":0}}}"#
        }
        transcript(dir, "a.jsonl", [usage("m1", 40)])
        transcript(work, "b.jsonl", [usage("m2", 300)])
        transcript(gmail, "c.jsonl", [#"{"type":"user","message":{"content":"price the gmail run"}}"#,
                                      usage("m3", 7)])
        let after = UsageScan.totals()
        check("every account's transcripts are scanned",
              after.repo + after.other - before.repo - before.other == 347)
        check("…each counted to its own account",
              after.accounts == ["": 40, work.path: 300, gmail.path: 7])
        check("…and the split survives a restart", UsageScan.totals().accounts == after.accounts)
        let t0 = Date().timeIntervalSince1970 - 60
        check("a run is priced from its own account's transcripts",
              UsageScan.taskTokens(prompt: "price the gmail run", startedAt: t0, endedAt: t0 + 120,
                                   account: gmailAcct.id) == 7)
        check("…and found in any account's when its record names none",
              UsageScan.taskTokens(prompt: "price the gmail run", startedAt: t0, endedAt: t0 + 120) == 7)
        // Gmail taken off the list, written to meanwhile, and put back.
        var withoutGmail = listed
        withoutGmail[ClaudeAccounts.accountsKey] = [["name": "Personal", "dir": "~/.claude"],
                                                    ["name": "Work", "dir": work.path]]
        writeConfig(withoutGmail)
        _ = UsageScan.totals()
        transcript(gmail, "c.jsonl", [#"{"type":"user","message":{"content":"price the gmail run"}}"#,
                                      usage("m3", 7), usage("m5", 11)])
        writeConfig(listed)
        check("an account taken off the list and put back counts only what it wrote meanwhile",
              UsageScan.totals().accounts[gmail.path] == 18)
        try? fm.removeItem(at: work.appendingPathComponent("projects/q/b.jsonl"))
        _ = UsageScan.totals()
        let cursors = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: cursor)))
            as? [String: Any])?["files"] as? [String: Any] ?? [:]
        check("…while a transcript gone from a scanned directory loses its cursor",
              !cursors.keys.contains { $0.hasSuffix("/q/b.jsonl") }
                && cursors.keys.contains { $0.hasSuffix("/q/c.jsonl") })
        // Foundation on macOS reads -1e400 as -infinity, which JSON cannot write back.
        let kept = try? Data(contentsOf: cursor)
        try? Data(#"{"startedAt":-1e400,"scannedAt":0,"totals":{"repo":-1e400,"other":0}}"#.utf8).write(to: cursor)
        let lost = UsageScan.totals()
        let startedAt = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: cursor)))
            as? [String: Any])?["startedAt"] as? Double
        check("a cursor file JSON cannot write back counts as lost: the counters restart at zero",
              lost.repo == 0 && lost.other == 0 && lost.accounts.isEmpty && startedAt?.isFinite == true)
        try? kept?.write(to: cursor)

        // The ledger. Work's token is refused, which the insisting probe does not retry.
        func lastLine() -> [String: Any] {
            let line = TelemetryLog.readLines().last { !$0.isEmpty } ?? ""
            return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
        }
        TelemetryLog.takeSample()
        let sample = lastLine()
        let entries = sample["accounts"] as? [[String: Any]] ?? []
        check("a sample carries one entry per account, in config order",
              entries.compactMap { $0["id"] as? String } == ["", work.path, gmail.path])
        check("…each with its own reading, reset and tokens",
              entries.count == 3
                && entries[0]["weekLeft"] as? Double == 0
                && entries[0]["resetsAt"] as? Double == resetsAt
                && entries[0]["tokens"] as? Double == 40
                && entries[1]["weekLeft"] is NSNull && entries[1]["resetsAt"] is NSNull
                && entries[1]["tokens"] as? Double == 300
                && entries[2]["weekLeft"] as? Double == 0.385 && entries[2]["resetsAt"] is NSNull
                && entries[2]["tokens"] as? Double == 18)
        check("…and its top-level reading is the first account's",
              sample["weekLeft"] as? Double == 0 && sample["repoTokens"] != nil)
        TelemetryLog.started(key: "k1", attempt: 1, account: gmailAcct.id)
        check("a start records the account it went to", lastLine()["account"] as? String == gmail.path)

        // A spawn's pick asks the endpoint nothing. With nothing read yet every account
        // is unread and the first takes the task.
        Quota.resetCache()
        AutoBudget.resetCache()
        fetched = []
        let cold = await Store.spawnAccount()
        check("a spawn's pick asks the endpoint nothing", fetched.isEmpty && cold == personal)
        _ = Quota.readings()
        AutoBudget.resetCache()
        fetched = []
        let warm = await Store.spawnAccount()
        check("…and goes by what the probe has read", fetched.isEmpty && warm == gmailAcct)

        // A spawn, refused its terminal (headless) while its run is still booked.
        let store = Store()
        var staged: [String?] = []
        AgentSpawner.onHeadlessRefusal = {
            staged = AgentRegistry.load().map { AgentRegistry.runAccount($0.runID) }
        }
        func spawn() async {
            staged = []
            _ = try? await store.spawnTracked(kind: "review", label: "x", prURL: nil, prNumber: nil,
                                              prompt: "p", source: "panel", terminal: store.terminal)
        }
        await spawn()
        check("a Claude Code spawn is booked on the account the pick chose", staged == [gmail.path])

        // Nothing configured: one implicit account, and the ledger as it always was.
        writeConfig([AppConfig.autoBudgetGateKey: true])
        AutoBudget.resetCache()
        await spawn()
        check("with no accounts configured, a spawn records no account", staged == [nil])
        AgentSpawner.onHeadlessRefusal = nil
        TelemetryLog.takeSample()
        check("…and a sample is the line it always was",
              Set(lastLine().keys) == Set(["at", "ev", "weekLeft", "repoTokens", "otherTokens"])
                && lastLine()["weekLeft"] as? Double == 0)
        TelemetryLog.started(key: "k2", attempt: 1)
        check("…as is a start", lastLine()["account"] == nil && lastLine()["key"] as? String == "k2")
        Quota.stubFetch(nil)
    }
}
