import Foundation
import DiplomatCore

/// How much of the Claude 7-day rate-limit window is left — the other half of the
/// telemetry sample, and the macOS twin of the shared runtime's `quota.py`.
///
/// A GET against the OAuth usage endpoint (the same data Claude Code's `/usage`
/// screen shows) using the OAuth access token Claude Code already holds, converted
/// to the fraction of the window still unspent. The endpoint's budget is per account
/// and every Claude Code session on the machine spends it, so a caller that can afford
/// to wait retries the throttled requests (`insist`). That, paired with the token
/// counters from `UsageScan`, is what lets the Telemetry screen say a task cost a
/// *share of the limit* rather than an unanchored token count: Anthropic publishes a
/// utilization percentage and never a token budget, and the budget is dynamic, so
/// the window has to be priced from what actually happened
/// (`Telemetry.calibrate`).
///
/// Each Claude Code account (`ClaudeAccounts.all`) is probed with its own credentials
/// and cached on its own.
///
/// `DIPLOMAT_QUOTA_PROBE=0` disables it (the self-tests run offline and
/// deterministic); `DIPLOMAT_CLAUDE_DIR` moves where the default account's credentials
/// are read from.
enum Quota {

    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let beta = "oauth-2025-04-20"
    private static let timeoutSecs: TimeInterval = 4

    /// How old a reading may be before a caller probes again rather than taking it.
    /// An insisting caller's retries are inside the probe this gates, and pace
    /// themselves.
    private static let ttlSecs: TimeInterval = 55
    /// Faster retry while there is no good reading yet, so a transient failure at
    /// startup doesn't leave the gate blind for a full TTL.
    private static let retrySecs: TimeInterval = 10
    /// The extra attempts an *insisting* caller makes once the first fails in a way that
    /// can clear, and the wait between them: six attempts over two and a half minutes.
    ///
    /// On a machine running several Claude Code sessions a single attempt is refused
    /// (HTTP 429) more often than it succeeds, which is what leaves most of the
    /// telemetry ledger's readings missing and the quota chart in fragments. The bucket
    /// was seen refilling on a roughly two-minute cycle, so the waits are even rather
    /// than doubling: what decides whether an attempt lands is how soon after a refill
    /// it arrives.
    private static let insistAttempts = 5
    private static var insistWaitSecs: TimeInterval = 30
    /// Shorten the wait between an insisting caller's attempts, for a headless self-test.
    static func pinInsistWait(_ secs: TimeInterval) {
        guard Headless.active else { return }
        insistWaitSecs = secs
    }
    /// How long a last-good reading keeps answering through failures, for a caller
    /// that does not insist, before the probe admits it doesn't know.
    private static let keepSecs: TimeInterval = 1800
    /// How often an insisting caller may have Claude Code refresh one account's expired
    /// login (`refreshIfExpired`), and how long one refresh may take.
    private static let loginRefreshSecs: TimeInterval = 3600
    private static let loginRefreshTimeoutSecs: TimeInterval = 60

    /// One account's cache, behind its own lock so a slow account does not hold up the
    /// others.
    private final class Probe {
        let lock = NSLock()
        var attempt: TimeInterval = 0
        var good: TimeInterval = 0
        var reading: ClaudeAccounts.Reading?
        var loginRefresh: TimeInterval = 0
    }
    /// By `ClaudeAccount.id`.
    private static var probes: [String: Probe] = [:]
    /// Each account's last reading and when it was taken, under `lock` alone, which a
    /// probe never holds across a request (`cachedReadings`).
    private static var lastGood: [String: (reading: ClaudeAccounts.Reading, at: TimeInterval)] = [:]
    private static let lock = NSLock()

    private static func probe(_ id: String) -> Probe {
        lock.lock(); defer { lock.unlock() }
        if let p = probes[id] { return p }
        let p = Probe()
        probes[id] = p
        return p
    }

    /// How many probe rounds have been made, and how many came back with a reading,
    /// over every account.
    /// `AgentDispatchGate.budgetDecide` SKIPS a ceiling with no reading and calls one
    /// with none affordable, so a probe that stops answering does not gate less — it
    /// stops gating, and nothing else on the machine looks wrong. Hence the ratio.
    private static var probeRounds = 0
    private static var probeReadings = 0

    /// `(probe rounds made, rounds that came back with a reading)`.
    static func probeStats() -> (rounds: Int, readings: Int) {
        lock.lock(); defer { lock.unlock() }
        return (probeRounds, probeReadings)
    }

    static var probeEnabled: Bool {
        ProcessInfo.processInfo.environment["DIPLOMAT_QUOTA_PROBE"] != "0"
    }

    // MARK: - Credentials

    /// One stored OAuth credential, and when Claude Code wrote that it expires (epoch
    /// seconds).
    struct Credential: Equatable {
        let token: String
        let expiresAt: Double?
    }

    /// Claude Code's OAuth credentials to try, in order: the credentials file
    /// first, then the login Keychain (where Claude Code puts it on macOS). Re-read
    /// per probe because Claude Code refreshes them as it runs.
    ///
    /// A LIST rather than the first one found, because the two sources drift apart
    /// and the file is the one that goes stale: Claude Code refreshes the Keychain
    /// item and never rewrites a `.credentials.json` an older login left behind.
    /// Asking only the file pins the probe to a dead credential for as long as that
    /// file exists, which is not a loud failure — `AgentDispatchGate.budgetDecide`
    /// skips a ceiling it cannot read, so the dispatch budget just stops gating. Four
    /// days of it here, ending in a night of agents dispatched into an exhausted
    /// weekly window.
    ///
    /// The file stays FIRST — same order as the Linux twin — so that pointing
    /// `DIPLOMAT_CLAUDE_DIR` at a fixture directory decides the probe's answer rather
    /// than being shadowed by whatever the real login Keychain happens to hold.
    static func credentials(_ account: ClaudeAccount = ClaudeAccounts.all()[0]) -> [Credential] {
        var out: [Credential] = []
        let url = account.home.appendingPathComponent(".credentials.json")
        if let data = try? Data(contentsOf: url), let found = credential(data) {
            out.append(found)
        }
        for found in keychainBlobs(service: account.keychainService).compactMap(credential)
        where !out.contains(where: { $0.token == found.token }) {
            out.append(found)
        }
        return out
    }

    static func oauthTokens(_ account: ClaudeAccount = ClaudeAccounts.all()[0]) -> [String] {
        credentials(account).map(\.token)
    }

    /// Whether every credential `account` holds is past its expiry.
    static func loginExpired(_ account: ClaudeAccount, now: Date = Date()) -> Bool {
        let held = credentials(account)
        return !held.isEmpty
            && held.allSatisfy { ($0.expiresAt ?? .infinity) <= now.timeIntervalSince1970 }
    }

    /// Whether `account` has a credential stored at all. One without is signed out, and
    /// an agent spawned there meets Claude Code's login screen; one whose token is only
    /// refused is still signed in, and Claude Code refreshes it when an agent runs.
    static func signedIn(_ account: ClaudeAccount) -> Bool { !oauthTokens(account).isEmpty }

    /// The `claudeAiOauth` access token and expiry (epoch milliseconds) inside a
    /// credentials blob, whether it came from the file or the Keychain — both hold the
    /// same JSON.
    private static func credential(_ data: Data) -> Credential? {
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = raw["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        let expiresAt = (oauth["expiresAt"] as? NSNumber).map { $0.doubleValue / 1000 }
        return Credential(token: token, expiresAt: expiresAt)
    }

    /// Stand in for what this machine's login Keychain holds — for a self-test whose
    /// fixture controls the credentials directory but not the box it is running on.
    ///
    /// `DIPLOMAT_CLAUDE_DIR` decides the FILE half of the candidate list and nothing
    /// else, so an assertion about the order and the dedup would be decided by the box:
    /// a developer's Mac has a real `Claude Code-credentials` item and a CI runner has
    /// none, and neither agrees with the fixture.
    ///
    /// Headless-gated like every other pin: left set in a live applet the probe would
    /// spend its requests on a fixture token forever.
    ///
    /// By Keychain service; once anything is pinned, a service not in it holds nothing.
    /// Unlocked: a self-test pins before it probes at all, which is the only ordering
    /// either side needs.
    private static var pinnedKeychain: [String: Data]?
    static func pinKeychain(_ token: String?, expiresAt: Double? = nil,
                            service: String = "Claude Code-credentials") {
        guard Headless.active else { return }
        var pins = pinnedKeychain ?? [:]
        pins[service] = token.flatMap { token in
            var oauth: [String: Any] = ["accessToken": token]
            oauth["expiresAt"] = expiresAt.map { $0 * 1000 }
            return try? JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
        }
        pinnedKeychain = pins
    }

    /// Under Claude Code's own account first: without `-a`, `security` answers with
    /// whichever same-named item it meets first, and an empty one under account
    /// "unknown" blinded every probe here for a week.
    static func keychainQueries(account: String,
                                service: String = "Claude Code-credentials") -> [[String]] {
        [["-a", account], []].map {
            ["find-generic-password"] + $0 + ["-s", service, "-w"]
        }
    }

    /// Read the item through `security` rather than the Keychain API: the API call
    /// from an unsigned or re-signed binary trips an authorization prompt for an item
    /// another app owns, and a modal appearing behind a background poll is worse than
    /// no reading at all.
    private static func keychainBlobs(service: String) -> [Data] {
        if let pinned = pinnedKeychain { return pinned[service].map { [$0] } ?? [] }
        let user = ProcessInfo.processInfo.environment["USER"] ?? ""
        let account = user.isEmpty ? NSUserName() : user
        return keychainQueries(account: account, service: service).compactMap { args -> Data? in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            p.arguments = args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            do { try p.run() } catch { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return data
        }
    }

    // MARK: - The probe

    /// What one GET came back with.
    enum Answer {
        case payload([String: Any])
        /// Turned away for good: a 401 after the token expired while nobody used the
        /// account, which only a refresh renews (`refreshIfExpired`).
        case refused
        /// Throttled (429), a server error, no answer, or a body that isn't an object:
        /// another try may land.
        case failed
    }

    /// The `Answer` an HTTP status and body make; a nil status is no response at all.
    static func answer(status: Int?, data: Data?) -> Answer {
        guard let status, status != 429, status < 500 else { return .failed }
        guard (200..<300).contains(status) else { return .refused }
        guard let data, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return .failed }
        return .payload(object)
    }

    /// Stands in for the endpoint in a headless self-test, by token.
    private static var fetchStub: ((String) -> Answer)?
    static func stubFetch(_ stub: ((String) -> Answer)?) {
        guard Headless.active else { return }
        fetchStub = stub
    }

    /// One GET with one token. Blocking: it runs on the same background task as the
    /// sample it feeds.
    private static func fetch(_ token: String) -> Answer {
        if let fetchStub { return fetchStub(token) }
        var req = URLRequest(url: usageURL, timeoutInterval: timeoutSecs)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(beta, forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var result = Answer.failed
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, response, _ in
            defer { done.signal() }
            result = answer(status: (response as? HTTPURLResponse)?.statusCode, data: data)
        }.resume()
        // The request already carries its own timeout; the wait is bounded a little
        // wider so a poll can never park here forever if the task never calls back.
        _ = done.wait(timeout: .now() + timeoutSecs + 2)
        return result
    }

    /// The unspent fraction of one window from its `utilization` percent. Clamped to
    /// [0, 1]: utilization can exceed 100 during a burst, and a negative fraction
    /// would show up as a negative task cost.
    private static func fractionLeft(_ window: Any?) -> Double? {
        guard let window = window as? [String: Any],
              let util = window["utilization"] as? NSNumber,
              // A JSON `true` decodes to an NSNumber worth 1, which would read as a
              // 99%-unspent window; reject it as the malformed body it is.
              CFGetTypeID(util as CFTypeRef) != CFBooleanGetTypeID() else { return nil }
        let left = max(0, min(1, 1 - util.doubleValue / 100))
        return (left * 10_000).rounded() / 10_000
    }

    /// The reading in one usage payload. Only `seven_day`: the endpoint answers
    /// `five_hour: null`, so a reading keyed on it is never taken.
    static func weekFraction(_ payload: [String: Any]?) -> Double? {
        fractionLeft(payload?["seven_day"])
    }

    /// The 7-day reading in one usage payload, with when that window resets.
    static func reading(_ payload: [String: Any]?) -> ClaudeAccounts.Reading? {
        guard let week = weekFraction(payload) else { return nil }
        let window = payload?["seven_day"] as? [String: Any]
        return ClaudeAccounts.Reading(weekLeft: week, resetsAt: epoch(window?["resets_at"]))
    }

    /// An ISO-8601 instant as whole epoch seconds, any fraction dropped, as the Linux
    /// twin reads it. The endpoint writes microseconds
    /// (`2026-12-08T07:00:00.323287+00:00`), which `ISO8601DateFormatter` refuses.
    static func epoch(_ raw: Any?) -> Double? {
        guard let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        var whole = text
        if let dot = text.firstIndex(of: ".") {
            let digits = text[text.index(after: dot)...].prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty else { return nil }
            whole = String(text[..<dot]) + String(text[text.index(after: dot)...].dropFirst(digits.count))
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: whole)?.timeIntervalSince1970
    }

    /// One round of the probe for one account, folded into its cache: whether it came
    /// back with a reading, and if not, whether another round could (`Answer.failed`
    /// on some token). Called with `p.lock` held.
    ///
    /// Every credential is tried until one answers: "the token was refused" and "the
    /// account has no reading" are the same silence to every caller above, and only
    /// this loop can tell them apart. It stops at the first that yields a window, so
    /// the extra request is spent only where the probe was already failing.
    private static func attempt(_ p: Probe, _ account: ClaudeAccount,
                                _ now: TimeInterval) -> (read: Bool, retry: Bool) {
        p.attempt = now
        let tokens = oauthTokens(account)
        // Nothing to ask with: not a round, and not a refusal. The warning this feeds
        // names what it measured — asked and not answered — and a logged-out machine
        // did not ask.
        if tokens.isEmpty { return (false, false) }
        lock.lock(); probeRounds += 1; lock.unlock()
        var retry = false
        for token in tokens {
            let got = fetch(token)
            guard case .payload(let payload) = got, let read = reading(payload) else {
                if case .failed = got { retry = true }
                continue
            }
            p.good = now
            p.reading = read
            lock.lock(); probeReadings += 1; lastGood[account.id] = (read, now); lock.unlock()
            return (true, false)
        }
        return (false, retry)
    }

    /// An account no agent has run on for hours holds an expired token, which Claude Code
    /// renews only when it next runs there: have it refresh the login, at most once per
    /// `loginRefreshSecs`. Called with `p.lock` held, which is dropped across the
    /// refresh as across an insisting wait.
    private static func refreshIfExpired(_ p: Probe, _ account: ClaudeAccount, _ now: TimeInterval) {
        guard now - p.loginRefresh >= loginRefreshSecs, loginExpired(account) else { return }
        p.loginRefresh = now
        p.lock.unlock()
        ClaudeAccounts.refreshLogin(account, timeout: loginRefreshTimeoutSecs)
        p.lock.lock()
    }

    /// Called with `p.lock` held.
    private static func fresh(_ p: Probe, _ now: TimeInterval) -> Bool {
        p.reading != nil && now - p.good < ttlSecs
    }

    /// What is left of `account`'s 7-day window, or nil when unavailable (probe
    /// disabled, no credentials, or offline past the keep window, or past the TTL for a
    /// caller that insists). Never throws.
    ///
    /// `insist` keeps trying (`insistAttempts`) while an attempt fails in a way that can
    /// clear, so the call blocks for up to two and a half minutes of waits plus the
    /// attempts themselves, each request up to `timeoutSecs` + 2 s, and before them a
    /// refresh of an expired login (`refreshIfExpired`); a token refused outright, or
    /// none to ask with, ends it at once. It is for a caller
    /// with its own long cadence and nobody waiting on it — the telemetry sample, which
    /// gets one turn every 15 minutes and leaves a hole in the ledger if it comes back
    /// empty. A caller gating a dispatch takes the single attempt: a stale reading now
    /// beats a fresh one after the agent should have started.
    ///
    /// An insisting caller gets only a reading under `ttlSecs` old: the sample is
    /// stamped when it is written, and the screen dates its reading by that stamp.
    static func reading(_ account: ClaudeAccount, insist: Bool = false) -> ClaudeAccounts.Reading? {
        guard probeEnabled else { return nil }
        let p = probe(account.id)
        p.lock.lock()
        defer { p.lock.unlock() }
        var now = Date().timeIntervalSinceReferenceDate
        let interval = p.reading != nil ? ttlSecs : retrySecs
        if (insist && !fresh(p, now)) || p.attempt == 0 || now - p.attempt >= interval {
            if insist {
                refreshIfExpired(p, account, now)
                now = Date().timeIntervalSinceReferenceDate
            }
            var round = attempt(p, account, now)
            var tries = 0
            while insist, !round.read, round.retry, tries < insistAttempts {
                tries += 1
                // The lock is dropped across the wait, so a dispatch asking meanwhile
                // is not queued behind the retries.
                p.lock.unlock()
                Thread.sleep(forTimeInterval: insistWaitSecs)
                p.lock.lock()
                let t = Date().timeIntervalSinceReferenceDate
                // Another caller's probe may have answered meanwhile.
                if fresh(p, t) { break }
                round = attempt(p, account, t)
            }
            now = Date().timeIntervalSinceReferenceDate
        }
        if p.reading != nil, now - p.good > keepSecs {
            p.reading = nil   // stale beyond trust
        }
        if insist, !fresh(p, now) { return nil }
        return p.reading
    }

    /// Every account of `ClaudeAccounts.all` that has a reading, by id. Probed side by
    /// side, so an insisting caller's retries on one account do not age another's.
    static func readings(insist: Bool = false) -> [String: ClaudeAccounts.Reading] {
        let accounts = ClaudeAccounts.all()
        var out: [String: ClaudeAccounts.Reading] = [:]
        let outLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: accounts.count) { i in
            guard let r = reading(accounts[i], insist: insist) else { return }
            outLock.lock(); out[accounts[i].id] = r; outLock.unlock()
        }
        return out
    }

    /// What the probe last read of each account of `ClaudeAccounts.all`, by id, without
    /// asking again or waiting on a probe that is: for a caller that must not wait on
    /// the network.
    static func cachedReadings() -> [String: ClaudeAccounts.Reading] {
        guard probeEnabled else { return [:] }
        let ids = Set(ClaudeAccounts.all().map(\.id))
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock(); defer { lock.unlock() }
        return lastGood.filter { ids.contains($0.key) && now - $0.value.at <= keepSecs }
            .mapValues(\.reading)
    }

    /// The first account's unspent fraction of its 7-day window.
    static func weekLeft(insist: Bool = false) -> Double? {
        reading(ClaudeAccounts.all()[0], insist: insist)?.weekLeft
    }

    /// Self-test hook: forget any cached reading, and any memory of having probed.
    static func resetCache() {
        lock.lock()
        defer { lock.unlock() }
        probes = [:]
        lastGood = [:]
        probeRounds = 0
        probeReadings = 0
    }
}
