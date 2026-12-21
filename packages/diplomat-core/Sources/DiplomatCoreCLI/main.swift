import DiplomatCore
import Foundation

// diplomat-core: a thin CLI over DiplomatCore so the Linux (Qt6/PySide6) front-end
// can shell out for prompt assembly instead of re-implementing it in Python. This
// keeps the Review/Issues/Conflicts/Audit prompts single-sourced in Swift (the canonical
// implementation), eliminating the drift where the Linux side emitted stale prompts.
//
// Usage:
//   diplomat-core build-prompt      < config.json    # prints the assembled prompt
//   diplomat-core tool-data         < fixture.json   # prints the tool lists as JSON
//   diplomat-core telemetry         < ledger.json    # prints the Telemetry screen's figures
//   diplomat-core agent-state       < fixture.json   # prints what every agent run resolves to
//   diplomat-core agent-registry    < runs.json      # round-trips the run book on disk
//   diplomat-core network           < fixture.json   # prints the Diplomacy Network's pure answers
//   diplomat-core comms-tick        < settings.json  # one Slack watcher tick (see CommsCommand)
//   diplomat-core comms-auth                         # who Claude Code's Slack login is
//   diplomat-core comms-feed        [--limit N]      # the Comms screen's rows
//   diplomat-core comms-effect      < request.json   # what a triaged ping makes a front-end do
//   diplomat-core comms-react       < ask.json       # mark a started Slack ask taken (see CommsCommand)
//   diplomat-core pipeline-tick     < settings.json  # one pipeline sync (see PipelineCommand)
//   diplomat-core pipeline-last                      # the last pipeline sync's result
//   diplomat-core pipeline-rate     < {"item","stamp"} # run (or cancel) one queued rating
//   diplomat-core pipeline-teams    < {"raw": line}  # the Linear teams setting parsed
//   diplomat-core linear-login                       # sign in to Linear's MCP server in the browser
//   diplomat-core linear-login-key  < {"key": key}   # sign in to Linear with a personal API key
//   diplomat-core linear-logout                      # forget the login, revoking a sign-in
//   diplomat-core linear-whoami                      # who the saved Linear login is
//   diplomat-core opencode-session-model             # what an unpinned 2.x spawn names
//   diplomat-core claude-login-refresh < {"dir", "timeoutSecs"} # have Claude Code refresh an account's login
//
// build-prompt: the JSON config's "kind" field ("review" | "conflicts" | "ci" | "audit" |
// "issues" | "investigate" | "command" | "command-issue" | "slack") selects the builder;
// remaining fields mirror the Swift *Config structs (defaults applied when a field is
// absent), "investigate" as `comms-effect` writes it, "command" / "command-issue" as
// `CommandConfig` encodes itself and "slack" as `SlackAsk` does; "issues" takes `linear` ({"identifier", "url", "text"})
// and `pipeline`, "review" `fastTrack`, "review" and "command" `othersThreads` (the
// root's switch, else the run's choice), "ci" `checks`. "comms-classifier" (CommsSettings
// fields) prints the Comms triage instructions.
//
// tool-data: runs `ToolData.items` over a fixture of PRs/issues and prints one row
// list per tool. The Linux front-end does NOT use this at runtime — it has its own
// implementation of the same six lists, because they are rebuilt on every render and
// a shell-out per render would be absurd. That leaves the two implementations free to
// drift, which is what this subcommand exists to prevent: `test_tooldata_parity.py`
// drives both over one fixture and diffs the rows, the same way the golden prompts
// pin the one prompt builder.
//
// telemetry: folds a ledger fixture through `Telemetry` and prints every figure the
// Telemetry screen shows. Same standing as tool-data — the screen recomputes on every
// repaint, so the Linux applet has its own implementation, and `test_telemetry_parity.py`
// is what keeps the two from disagreeing about what a task cost.
//
// Core assets are resolved via $DIPLOMAT_CORE (or the usual relative fallbacks) — the
// caller should point it at packages/diplomat-core/assets.

func die(_ msg: String, _ code: Int32) -> Never {
    try? FileHandle.standardError.write(contentsOf: Data(("diplomat-core: " + msg + "\n").utf8))
    exit(code)
}

/// Write the answer to stdout, or exit 1 when it cannot land (a full disk under a
/// redirect), so the caller never takes a short answer for the whole one.
func emit(_ data: Data) {
    do { try FileHandle.standardOutput.write(contentsOf: data) } catch {
        die("could not write the output: \(error.localizedDescription)", 1)
    }
}

func prTarget(_ s: String?) -> PRTarget {
    switch (s ?? "mine").lowercased() {
    case "someone": return .someone
    case "specific": return .specific
    default: return .mine
    }
}

func issueTarget(_ s: String?) -> IssueTarget {
    let want = (s ?? "all").lowercased()
    return IssueTarget.allCases.first { $0.wireName == want } ?? .all
}

func specificAuthor(_ s: String?) -> SpecificAuthor {
    switch (s ?? "unknown").lowercased() {
    case "mine": return .mine
    case "theirs": return .theirs
    default: return .unknown
    }
}

let args = CommandLine.arguments
guard args.count >= 2,
      ["build-prompt", "tool-data", "telemetry", "agent-state", "agent-registry", "network",
       "comms-tick", "comms-auth", "comms-feed", "comms-effect", "comms-react", "pipeline-tick",
       "pipeline-last",
       "pipeline-rate", "pipeline-teams", "linear-login", "linear-login-key", "linear-logout",
       "linear-whoami", "opencode-session-model", "claude-login-refresh"].contains(args[1]) else {
    die("usage: diplomat-core (build-prompt | tool-data | telemetry | agent-state"
        + " | agent-registry | network | comms-tick | comms-effect | comms-react | pipeline-tick"
        + " | pipeline-rate"
        + " | pipeline-teams | linear-login-key | claude-login-refresh)"
        + "  (JSON on stdin)"
        + "\n       diplomat-core comms-feed [--limit N]"
        + "\n       diplomat-core comms-auth"
        + "\n       diplomat-core pipeline-last"
        + "\n       diplomat-core linear-login | linear-logout | linear-whoami"
        + "\n       diplomat-core opencode-session-model", 1)
}

// These read no stdin, so a caller leaving it attached to a terminal must not hang them.
if args[1] == "pipeline-last" {
    PipelineCommand.last()
    exit(0)
}
if args[1] == "comms-feed" {
    CommsCommand.feed(Array(args.dropFirst(2)))
    exit(0)
}
if args[1] == "linear-login" {
    PipelineCommand.login()
    exit(0)
}
if args[1] == "linear-logout" {
    PipelineCommand.logout()
    exit(0)
}
if args[1] == "linear-whoami" {
    PipelineCommand.whoami()
    exit(0)
}
if args[1] == "comms-auth" {
    CommsCommand.auth()
    exit(0)
}
if args[1] == "opencode-session-model" {
    emit(Data(AgentModel.openCodeSessionModel().utf8))
    exit(0)
}

let input = FileHandle.standardInput.readDataToEndOfFile()
guard let obj = JSONInput.parse(input) else {
    die("invalid JSON on stdin", 1)
}

if args[1] == "comms-tick" {
    CommsCommand.tick(input)
    exit(0)
}

if args[1] == "comms-effect" {
    CommsCommand.effect(input)
    exit(0)
}

if args[1] == "comms-react" {
    CommsCommand.react(input)
    exit(0)
}

if args[1] == "pipeline-tick" {
    PipelineCommand.tick(input)
    exit(0)
}

if args[1] == "pipeline-rate" {
    PipelineCommand.rate(obj)
    exit(0)
}

if args[1] == "pipeline-teams" {
    PipelineCommand.teams(obj)
    exit(0)
}

if args[1] == "linear-login-key" {
    PipelineCommand.loginKey(obj)
    exit(0)
}

// "dir": the account's CLAUDE_CONFIG_DIR, blank for the default directory.
if args[1] == "claude-login-refresh" {
    let dir = str("dir").trimmingCharacters(in: .whitespacesAndNewlines)
    let account = ClaudeAccounts.parse([["dir": dir]]).first
        ?? ClaudeAccount(id: "", name: "", dir: "")
    let secs = (obj["timeoutSecs"] as? NSNumber)?.doubleValue ?? 60
    ClaudeAccounts.refreshLogin(account, timeout: secs.isFinite && secs > 0 ? min(secs, 600) : 60)
    exit(0)
}

if args[1] == "tool-data" {
    ToolDataCommand.run(obj)
    exit(0)
}

if args[1] == "telemetry" {
    TelemetryCommand.run(obj)
    exit(0)
}

if args[1] == "agent-state" {
    AgentStateCommand.run(obj)
    exit(0)
}

if args[1] == "agent-registry" {
    AgentRegistryCommand.run(obj)
    exit(0)
}

if args[1] == "network" {
    NetworkCommand.run(obj)
    exit(0)
}

func str(_ key: String, _ def: String = "") -> String { obj[key] as? String ?? def }
func flag(_ key: String, _ def: Bool) -> Bool { JSONInput.flag(obj[key], def) }

/// One `{"owner", "repo", "path"}` object, with `"host"` for a GitLab repo, or nil when it
/// is not one.
func localRepo(_ raw: Any?) -> PRRef.LocalRepo? {
    guard let d = raw as? [String: Any], let o = d["owner"] as? String,
          let r = d["repo"] as? String, let p = d["path"] as? String else { return nil }
    return PRRef.LocalRepo(owner: o, repo: r, path: p, host: d["host"] as? String ?? PRRef.LocalRepo.github)
}

let localRepos: [PRRef.LocalRepo] = (obj["localRepos"] as? [Any] ?? []).compactMap(localRepo)
/// The repo a bare number, a sweep or an audit targets; absent (or malformed) for
/// `assets/config.json`'s.
let homeRepo = localRepo(obj["home"])

let kind = str("kind")
let prompt: String
switch kind {
case "review":
    var cfg = ReviewConfig(
        depth: str("depth"),
        target: prTarget(obj["target"] as? String),
        username: str("username"),
        me: str("me"),
        markReady: flag("markReady", true),
        leaveReviews: flag("leaveReviews", true),
        replyToReviews: flag("othersThreads", false),
        includeDrafts: flag("includeDrafts", true),
        includeReady: flag("includeReady", true),
        specificPR: str("specificPR"),
        finalPass: flag("finalPass", false),
        softApprove: flag("softApprove", true),
        specificAuthor: specificAuthor(obj["specificAuthor"] as? String),
        fastTrack: flag("fastTrack", false)
    )
    cfg.automaticVerdict = flag("automaticVerdict", false)
    cfg.localRepos = localRepos
    cfg.home = homeRepo
    prompt = cfg.buildPrompt()
case "conflicts":
    var cfg = ConflictConfig(
        target: prTarget(obj["target"] as? String),
        username: str("username"),
        me: str("me"),
        specificPR: str("specificPR")
    )
    cfg.localRepos = localRepos
    cfg.home = homeRepo
    prompt = cfg.buildPrompt()
case "ci":
    prompt = CIFixConfig(specificPR: str("specificPR"),
                         checks: (obj["checks"] as? [Any] ?? []).compactMap { $0 as? String },
                         home: homeRepo).buildPrompt()
case "audit":
    var cfg = AuditConfig(fixIssues: flag("fixIssues", false), openPRs: flag("openPRs", false))
    cfg.home = homeRepo
    prompt = cfg.buildPrompt()
case "issues":
    var cfg = IssueConfig(
        depth: str("depth"),
        target: issueTarget(obj["target"] as? String),
        username: str("username"),
        me: str("me"),
        specificIssue: str("specificIssue"),
        unassignedOnly: flag("unassignedOnly", true),
        assignToMe: flag("assignToMe", true),
        openPRs: flag("openPRs", true),
        commentOnIssue: flag("commentOnIssue", true),
        includeFeatures: flag("includeFeatures", false),
        linear: (obj["linear"] as? [String: Any]).flatMap { l in
            (l["identifier"] as? String).map {
                LinearIssue(identifier: $0, url: l["url"] as? String ?? "", text: l["text"] as? String ?? "")
            }
        },
        pipeline: flag("pipeline", false)
    )
    cfg.localRepos = localRepos
    cfg.home = homeRepo
    prompt = cfg.buildPrompt()
case InvestigateConfig.kind:
    prompt = CommsCommand.investigatePrompt(input)
case CommandConfig.prKind, CommandConfig.issueKind:
    var cfg: CommandConfig
    do { cfg = try JSONDecoder().decode(CommandConfig.self, from: input) } catch {
        die("stdin is not a CommandConfig: \(error)", 1)
    }
    cfg.home = homeRepo
    cfg.othersThreads = flag("othersThreads", false)
    prompt = cfg.buildPrompt()
case SlackAsk.kind:
    prompt = CommsCommand.slackAskPrompt(input)
case "comms-classifier":
    prompt = CommsCommand.classifierPrompt(input)
default:
    die("unknown kind \"\(kind)\" (expected review | conflicts | ci | audit | issues | investigate"
        + " | command | command-issue | slack | comms-classifier)", 1)
}

if let failure = CoreAssets.firstFailure { die(failure, 1) }
emit(Data(prompt.utf8))
