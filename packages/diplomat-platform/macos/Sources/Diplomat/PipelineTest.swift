import AppKit
import Foundation
import SwiftUI
import DiplomatCore

/// At file scope: `rate`'s default argument cannot read the run's own state.
private let issue = "https://github.com/o/r/issues/90010"

/// One `PipelineTest.run()`: its sections, in the order they run, and the state they share.
/// Sections, not one function: compiling an async function takes memory that grows with
/// its length times its awaits.
private final class PipelineTestRun {
    var pass = true
    @Late var scratch: URL
    @Late var glabLog: URL
    @Late var store: Store
    let pr = "https://github.com/o/r/pull/90011"
    let linear = "https://linear.app/swm/issue/ENG-90010/the-same-digits"
    @Late var fix: PipelineEffect
    @Late var fixLinear: PipelineEffect
    @Late var review: PipelineEffect
    @Late var items: [PipelineItem]
    @Late var all: PipelineTickResult
    @Late var t0: Date
    let fixKey = "issues:o/r#90010", linearKey = "issues:linear:ENG-90010", reviewKey = "review:o/r#90011"
    @Late var fixLine: String
    @Late var records: [String: ReviewAttempt]
    @Late var pushed: PipelineEffect
    @Late var saved: [String: ReviewAttempt]
    @Late var rateLab: PipelineEffect
    let rateLabKey = "rate:gitlab.com/g/third#7"
    @Late var asked: Date
    let gone = "pipeline-fix:https://github.com/o/r/issues/90077"
    @Late var teams: [PipelineSettings.LinearTeam]
    @Late var first: PipelineTickResult
    @Late var now: Date
    @Late var sweep: Store.RequestedWork
    var ticks: [PipelineSettings] = []
    @Late var human: PipelineItem
    @Late var taken: PipelineItem
    @Late var off: PipelineActions
    @Late var assigned: [PipelineItem]
    @Late var heldItems: [PipelineItem]
    @Late var banDir: URL
    let rateKey = "rate:o/r#90010", prRateKey = "rate:o/r#90011", linearRateKey = "rate:linear:ENG-90010"
    @Late var rateLines: Int
    @Late var limitBefore: Int
}

@MainActor
private extension PipelineTestRun {
    func check(_ name: String, _ ok: Bool) {
        print("\(ok ? "PASS" : "FAIL") — \(name)")
        if !ok { pass = false }
    }

    func setUp() {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("diplomat-pipelinetest-\(UUID().uuidString)")
        setenv("DIPLOMAT_AUDIT_DIR", scratch.appendingPathComponent("audit").path, 1)
        setenv("DIPLOMAT_AGENTS_DIR", scratch.appendingPathComponent("agents").path, 1)
        setenv("DIPLOMAT_CONFIG", scratch.appendingPathComponent("config.json").path, 1)
        setenv("DIPLOMAT_PIPELINE_DIR", scratch.appendingPathComponent("pipeline").path, 1)
        setenv("DA_BAN_DIR", scratch.appendingPathComponent("bans").path, 1)
        setenv("DA_BASE_DIR", scratch.appendingPathComponent("allocator").path, 1)
        setenv("DIPLOMAT_QUOTA_PROBE", "0", 1)
        setenv(DiskFloor.envOverride, "0", 1)
        setenv(MemoryFloor.envOverride, "0", 1)
        // A sync looks up each GitLab root's login: never with the real glab.
        let glab = scratch.appendingPathComponent("glab")
        glabLog = scratch.appendingPathComponent("glab.log")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try? "#!/bin/sh\necho \"$*\" >> '\(glabLog.path)'\nexit 1\n".write(to: glab, atomically: true, encoding: .utf8)
        chmod(glab.path, 0o755)
        setenv("DIPLOMAT_GLAB", glab.path, 1)
        AgentProbes.pinDump(.present(""))

        store = Store()
        check("a launch: each pipeline ask stored is stale until a sync judges it",
              !store.pipelineJudged
                  && store.pipelineStale == Set(store.requestedWork.filter(\.config.isPipeline).map(\.key)))
        // A headless Store still READS the operator's settings and their stored asks: pin
        // every one an assertion below depends on. Records live in `headlessJSON`.
        store.headlessJSON = [:]
        store.requestedWork = []
        store.queuedTasks = []
        store.usernameOverride = "latekvo"
        store.me = "latekvo"
        store.queueAutoRun = true
        store.pinRoots([PRRef.LocalRepo(owner: "o", repo: "r", path: scratch.path),
                        PRRef.LocalRepo(owner: "g", repo: "third", path: scratch.path, host: "gitlab.com")])
        store.pipelineEnabled = true
        store.pipelineRate = true
        store.pipelineMirrorGitHub = true
        store.pipelineMirrorLinear = false
        store.pipelineMirrorGitLab = true
        store.pipelineMirrorScope = .mine
        store.pipelineFix = true
        store.pipelineFixScope = .contributors
        store.pipelineFastTrack = true
        store.pipelineMerge = true
        store.pipelineFracture = false
        store.pipelineLimits = [:]
        store.pipelineDepths = [:]
        store.pipelineRoots = nil
        store.pipelineLinearTeamsRaw = "ENG=o/r"
        filePolicy()
        store.pipelineForce = PipelineSettings.Force()
    }

    /// The policy unset: `pipeline.json`'s.
    func filePolicy() {
        store.pipelineIssueModel = ""
        store.pipelinePRModel = ""
        store.pipelineFloorFiles = Store.pipelinePolicyLimit(nil, "maxFiles")
        store.pipelineFloorSourceFiles = Store.pipelinePolicyLimit(nil, "maxSourceFiles")
        store.pipelineFloorSourceLines = Store.pipelinePolicyLimit(nil, "maxSourceLines")
        store.pipelineFloorTestLines = Store.pipelinePolicyLimit(nil, "maxTestLines")
        store.pipelineSkipLabels = ""
        store.pipelineStopLabels = ""
    }

    /// A Store launched with `stored` in the argument domain, which outranks stored defaults
    /// and never persists.
    func launched(_ stored: [String: Any]) -> Store {
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(arguments.merging(stored) { $1 }, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        return Store()
    }

    func policy() {
        print("\npipeline: the policy a sync is run with")
        check("unset, pipeline.json's limits and nothing else",
              store.pipelineSettings.policy == PipelineSettings.Policy(
                  limits: ["maxFiles": 6, "maxSourceFiles": 2, "maxSourceLines": 30, "maxTestLines": 300]))
        store.pipelineIssueModel = " haiku "
        store.pipelinePRModel = "sonnet"
        store.pipelineFloorFiles = 0
        store.pipelineFloorSourceFiles = 51
        store.pipelineFloorSourceLines = 12
        store.pipelineFloorTestLines = 100
        store.pipelineSkipLabels = "chore, docs"
        store.pipelineStopLabels = "Hold"
        check("each as it stands, a limit set past its range held to it",
              store.pipelineFloorFiles == 1 && store.pipelineFloorSourceFiles == 50
                  && store.pipelineSettings.policy == PipelineSettings.Policy(
                      issueModel: " haiku ", prModel: "sonnet",
                      limits: ["maxFiles": 1, "maxSourceFiles": 50, "maxSourceLines": 12, "maxTestLines": 100],
                      skipLabels: "chore, docs", stopLabels: "Hold"))
        let stored = launched(["pipelineIssueModel": "haiku", "pipelinePRModel": "sonnet", "pipelineFloorFiles": 9,
                               "pipelineFloorSourceFiles": 0, "pipelineFloorSourceLines": "12",
                               "pipelineFloorTestLines": 6.5,
                               "pipelineSkipLabels": "chore", "pipelineStopLabels": "hold"])
        check("a launch reads them stored, a limit that is no integer within its range as pipeline.json's",
              stored.pipelineIssueModel == "haiku" && stored.pipelinePRModel == "sonnet"
                  && stored.pipelineFloorFiles == 9 && stored.pipelineFloorSourceFiles == 2
                  && stored.pipelineFloorSourceLines == 30 && stored.pipelineFloorTestLines == 300
                  && stored.pipelineSkipLabels == "chore" && stored.pipelineStopLabels == "hold")

        // A real sync, against a `gh` answering one read: #1 rated by the model set, #2 held by
        // the stop label set, #3's `wip` no stop label once the list set replaces the file's.
        func issue(_ n: Int, _ labels: [String]) -> String {
            #"{"number":\#(n),"id":"I_\#(n)","title":"Issue \#(n)","body":"","url":"https://github.com/o/r/issues/\#(n)","#
                + #""updatedAt":"2026-12-01T10:0\#(n):00Z","state":"OPEN","author":{"login":"reporter"},"#
                + #""assignees":{"nodes":[]},"labels":{"totalCount":\#(labels.count),"nodes":["#
                + labels.map { #"{"name":"\#($0)"}"# }.joined(separator: ",")
                + #"]},"parent":null,"subIssues":{"nodes":[]},"issueType":null}"#
        }
        let repo = scratch.appendingPathComponent("policy-repo.json"), gh = scratch.appendingPathComponent("gh-policy")
        try? (#"{"data":{"viewer":{"login":"latekvo"},"repository":{"nameWithOwner":"o/r","defaultBranchRef":{"name":"main"},"#
              + #""squashMergeAllowed":true,"mergeCommitAllowed":true,"rebaseMergeAllowed":true,"#
              + #""issues":{"pageInfo":{"hasNextPage":false,"endCursor":"3"},"nodes":["#
              + [issue(1, []), issue(2, ["hold"]), issue(3, ["wip"])].joined(separator: ",")
              + #"]},"pullRequests":{"pageInfo":{"hasNextPage":false,"endCursor":"0"},"nodes":[]},"done":{"nodes":[]}}}}"#)
            .write(to: repo, atomically: true, encoding: .utf8)
        try? "#!/bin/sh\ncase \"$*\" in *operationName=Repo*) cat '\(repo.path)';; *) exit 1;; esac\n"
            .write(to: gh, atomically: true, encoding: .utf8)
        chmod(gh.path, 0o755)
        let tripwire = ProcessInfo.processInfo.environment["DIPLOMAT_GH"]
        setenv("DIPLOMAT_GH", gh.path, 1)
        var settings = store.pipelineSettings
        (settings.roots, settings.linearTeams) = (settings.roots.filter { $0.host == nil }, [])
        let dir = scratch.appendingPathComponent("policy-sync")
        let synced = PipelineTick.run(settings: settings, dir: dir)
        if let tripwire { setenv("DIPLOMAT_GH", tripwire, 1) } else { unsetenv("DIPLOMAT_GH") }
        let jobs = dir.appendingPathComponent("rate")
        let models = ((try? FileManager.default.contentsOfDirectory(atPath: jobs.path)) ?? []).sorted()
            .compactMap { try? Data(contentsOf: jobs.appendingPathComponent($0)) }
            .compactMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["model"] as? String }
        check("a real sync: #1 and #3 asked of the model set, #2 held by the stop label set",
              synced.effects.map(\.url) == ["https://github.com/o/r/issues/3", "https://github.com/o/r/issues/1"]
                  && models == ["haiku", "haiku"]
                  && synced.items.first { $0.label == "#2" }?.rateRefused == "it carries the label hold")
        filePolicy()
    }

    func feed(_ action: String) -> [String] {
        AuditLog.read().filter { $0.action == action }.map { "\($0.source) \($0.detail)" }.reversed()
    }

    func item(_ id: String, _ kind: PipelineKind, source: PipelineSource = .github,
              author: String) -> PipelineItem {
        PipelineItem(id: id, source: source, kind: kind, label: "", title: "", repo: "o/r",
                     state: "open", author: author, writable: true, stage: .candidate, lane: .fast)
    }

    func result(_ effects: [PipelineEffect], notices: [String] = []) -> PipelineTickResult {
        PipelineTickResult(at: Date(), items: items, effects: effects, notices: notices)
    }

    func ids() -> [String] { store.queuedTasks.map(\.id) }

    func ask(_ key: String) -> Store.RequestedWork? { store.requestedWork.first { $0.key == key } }

    func job(_ key: String) -> Store.AgentJob? { store.queuedTasks.first { $0.id == key }?.job }

    func clearQueue() {
        store.requestedWork = []
        store.queuedTasks = []
    }

    func syncSettings() {
        print("pipeline: the settings a sync is run with")
        let settings = store.pipelineSettings
        check("every root, a GitLab one with its host, the operator's login on GitHub, none known yet on GitLab",
              settings.roots == [PipelineSettings.Root(owner: "o", repo: "r", path: scratch.path, me: "latekvo"),
                                 PipelineSettings.Root(owner: "g", repo: "third", path: scratch.path, me: "",
                                                       host: "gitlab.com")])
        store.pinGitLabMe("gl-me", host: "gitlab.com")
        check("…glab's login on its host once known, not the Settings username",
              store.pipelineSettings.roots.map(\.me) == ["latekvo", "gl-me"])
        check("each switch as it stands",
              settings.rate && settings.fix && settings.fastTrack && settings.merge && !settings.fracture)
        check("…the mirrors and their scope too",
              settings.mirrorGitHub && !settings.mirrorLinear && settings.mirrorGitLab && settings.mirrorScope == .mine)
        check("…and whose issues Open fix PRs takes in", settings.fixScope == .contributors)
        check("the Linear teams", settings.linearTeams == [PipelineSettings.LinearTeam(key: "ENG", repo: "o/r")])
        check("no forces while none is asked for", settings.force == nil)
        check("no item while no ask or attempt record is held", settings.queued.isEmpty)
        let raised = PipelineRating(risk: .medium, complexity: .high)
        let rootsBefore = store.roots
        store.pinRoots([PRRef.LocalRepo(owner: "O", repo: "R", path: scratch.path),
                        PRRef.LocalRepo(owner: "o", repo: "other", path: scratch.path),
                        PRRef.LocalRepo(owner: "o", repo: "r", path: scratch.path, host: "gitlab.com"),
                        PRRef.LocalRepo(owner: "Grp/Sub", repo: "Proj", path: scratch.path, host: "GL.example.com")])
        store.pipelineLimits = ["o/r": raised, "gl.example.com/grp/sub/proj": PipelineRating(risk: .low, complexity: .medium)]
        check("each root's limit by its key, a GitLab one's apart from a GitHub one's of its slug, one missing low/low",
              store.pipelineSettings.roots.map { "\($0.slug) \($0.limit.risk) \($0.limit.complexity)" }
                  == ["O/R medium high", "o/other low low", "gitlab.com/o/r low low",
                      "gl.example.com/Grp/Sub/Proj low medium"])
        store.pinRoots(rootsBefore)
        store.pipelineLimits = [:]
        let limitsJSON = #"{"o/r":{"complexity":"medium","risk":"low"}}"#
        check("the limits are stored in the Linux store's shape",
              Store.pipelineByRootJSON(["o/r": PipelineRating(risk: .low, complexity: .medium)]) == limitsJSON)
        check("…and read back from it, an absent or unreadable one as none",
              Store.pipelineLimits(limitsJSON) == ["o/r": PipelineRating(risk: .low, complexity: .medium)]
                  && Store.pipelineLimits(#"{"o/r": {"risk": "medium", "complexity": "high"}}"#) == ["o/r": raised]
                  && Store.pipelineLimits(nil).isEmpty && Store.pipelineLimits("not json").isEmpty
                  && Store.pipelineLimits("[]").isEmpty)
        check("…a hand-edited one by its slug lowercased, low where it is no level, high risk kept",
              Store.pipelineLimits(#"{"O/R": {"risk": "high", "complexity": "high"}}"#)
                  == ["o/r": PipelineRating(risk: .high, complexity: .high)]
                  && Store.pipelineLimits(#"{"o/r": {"risk": "severe", "complexity": 2}, "a/b": "medium", "c/d": {}}"#)
                      == ["o/r": .low, "a/b": .low, "c/d": .low]
                  && Store.pipelineLimits(#"{"o/r": {"complexity": "medium", "extra": "high"}}"#)
                      == ["o/r": PipelineRating(risk: .low, complexity: .medium)])
        let epoch = store.pipelineEpoch
        store.pipelineLimits = ["o/r": raised]
        check("a limit raised cuts no sync short", store.pipelineEpoch == epoch)
        store.pipelineLimits = ["o/r": PipelineRating(risk: .medium, complexity: .medium)]
        check("…one lowered in either dimension does, as a switch turned off does", store.pipelineEpoch == epoch + 1)
        store.pipelineLimits = ["o/r": PipelineRating(risk: .low, complexity: .high)]
        check("…one down and one up too", store.pipelineEpoch == epoch + 2)
        store.pipelineLimits = [:]
        check("…and one taken out of them, back to low/low", store.pipelineEpoch == epoch + 3)
        store.pipelineLimits = ["o/x": .low]
        check("…but not one put in at low/low", store.pipelineEpoch == epoch + 3)
        store.pipelineLimits = [:]
        let mirroredAll = launched(["pipelineMirrorGitHub": false, "pipelineMirrorLinear": true,
                                    "pipelineMirrorGitLab": true, "pipelineMirrorScope": "all"])
        let mirroredBad = launched(["pipelineMirrorGitHub": true, "pipelineMirrorLinear": false,
                                    "pipelineMirrorGitLab": false, "pipelineMirrorScope": "everything"])
        check("a launch reads the mirrors and their scope stored, an unknown scope as prs",
              !mirroredAll.pipelineMirrorGitHub && mirroredAll.pipelineMirrorLinear && mirroredAll.pipelineMirrorGitLab
                  && mirroredAll.pipelineMirrorScope == .all
                  && mirroredBad.pipelineMirrorGitHub && !mirroredBad.pipelineMirrorLinear
                  && !mirroredBad.pipelineMirrorGitLab && mirroredBad.pipelineMirrorScope == .prs)
        check("…and whose issues Open fix PRs takes in, an unknown one or none as everyone's",
              launched(["pipelineFixScope": "mine"]).pipelineFixScope == .mine
                  && launched(["pipelineFixScope": "contributors"]).pipelineFixScope == .contributors
                  && launched(["pipelineFixScope": "everyone"]).pipelineFixScope == .all
                  && (UserDefaults.standard.object(forKey: "pipelineFixScope") != nil
                      || launched([:]).pipelineFixScope == .all))
        check("Only mine: on at a launch with nothing stored, else as stored",
              (UserDefaults.standard.object(forKey: "pipelineMineOnly") != nil || launched([:]).pipelineMineOnly)
                  && !launched(["pipelineMineOnly": false]).pipelineMineOnly)
        check("the depths are stored in the Linux store's shape, and read back by slug lowercased",
              Store.pipelineByRootJSON(["o/r": "standard"]) == #"{"o/r":"standard"}"#
                  && Store.pipelineDepths(#"{"o/r":"standard"}"#) == ["o/r": "standard"]
                  && Store.pipelineDepths(#"{"O/R": "max"}"#) == ["o/r": "max"])
        check("…an absent or unreadable one as none, an entry that is no depth dropped",
              Store.pipelineDepths(nil).isEmpty && Store.pipelineDepths("not json").isEmpty
                  && Store.pipelineDepths("[]").isEmpty
                  && Store.pipelineDepths(#"{"o/r": "severe", "a/b": 2, "c/d": {}}"#).isEmpty)
        check("a launch reads the depths stored",
              launched(["pipelineDepths": #"{"O/R": "quick"}"#]).pipelineDepths == ["o/r": "quick"])
        check("one depth sets both runs: the Fix-issues and Review-PRs ladders are the same, the default on both",
              IssueCatalog.depths().map(\.id) == ReviewCatalog.depths().map(\.id)
                  && ReviewCatalog.depths().map(\.id).contains(Store.pipelineDefaultDepth))
        let depthEpoch = store.pipelineEpoch
        store.pipelineDepths = ["o/r": "quick"]
        check("a depth moved cuts no sync short", store.pipelineEpoch == depthEpoch)
        store.pipelineDepths = [:]
        check("Repos: missing or empty, every root on; else a JSON array of keys lowercased, non-strings dropped",
              Store.pipelineRoots(nil) == nil && Store.pipelineRoots("") == nil && Store.pipelineRoots("[]") == []
                  && Store.pipelineRoots(#"["O/R", "GitLab.com/G/Third", 3, null, {}]"#) == ["o/r", "gitlab.com/g/third"])
        check("…text that is no JSON array, no root on",
              Store.pipelineRoots("not json") == [] && Store.pipelineRoots(#"{"o/r": true}"#) == []
                  && Store.pipelineRoots(#""o/r""#) == [] && Store.pipelineRoots(" ") == [])
        check("…in the Linux store's shape, which a launch reads",
              Store.pipelineByRootJSON(["gitlab.com/g/third", "o/r"]) == #"["gitlab.com/g/third","o/r"]"#
                  && launched(["pipelineRoots": #"["O/R"]"#]).pipelineRoots == ["o/r"]
                  && launched(["pipelineRoots": ""]).pipelineRoots == nil)
        let othersOn = launched(["othersThreadsRoots": Store.pipelineByRootJSON(["gitlab.com/g/third", "o/r"])])
        check("Reply on others' review threads: unset, no root on; set, the array a launch reads back",
              launched(["othersThreadsRoots": ""]).othersThreadsRoots == []
                  && othersOn.othersThreadsRoots == ["o/r", "gitlab.com/g/third"]
                  && othersOn.othersThreadsOn(PRRef.LocalRepo(owner: "O", repo: "R", path: "")))
        let rootsKept = store.roots
        let (lab, web) = (rootsKept[1], PRRef.LocalRepo(owner: "o", repo: "web", path: scratch.path))
        let rootsEpoch = store.pipelineEpoch
        store.setPipelineRoot(lab, on: false)
        check("the first root switched off leaves every other current root on by its key",
              store.pipelineRoots == ["o/r"] && store.pipelineOn(rootsKept[0]) && !store.pipelineOn(lab))
        check("…and cuts a running sync short", store.pipelineEpoch == rootsEpoch + 1)
        store.pinRoots(rootsKept + [web])
        check("…so a root added after that is off until switched on", !store.pipelineOn(web))
        store.setPipelineRoot(web, on: true)
        check("…a root switched on cuts nothing short",
              store.pipelineRoots == ["o/r", "o/web"] && store.pipelineEpoch == rootsEpoch + 1)
        store.pipelineRoots = ["o/r", "o/web", "gitlab.com/g/third", "x/gone"]
        store.pipelineRoots = ["o/r", "o/web", "gitlab.com/g/third"]
        store.pipelineRoots = nil
        check("…nor a key of no current root put in or taken out, nor every root left on by default",
              store.pipelineEpoch == rootsEpoch + 1)
        store.pipelineRoots = ["o/r"]
        check("…but two switched off at once do, once", store.pipelineEpoch == rootsEpoch + 2)
        store.pipelineRoots = ["o/r", "gitlab.com/g/third"]
        store.pipelineLinearTeamsRaw = "ENG=o/r, OPS=O/Web, LAB=x/none"
        let handedRoots = store.pipelineSettings
        check("a sync is handed the roots on alone, every Linear team, and the roots off",
              handedRoots.roots.map(\.slug) == ["o/r", "gitlab.com/g/third"]
                  && handedRoots.linearTeams.map(\.key) == ["ENG", "OPS", "LAB"] && handedRoots.offRoots == ["o/web"])
        check("…which the status line counts and lists",
              PipelineView.statusText(nil, store: store).hasPrefix("Open issues and PRs of 2 repo roots and Linear ENG, LAB · "))
        store.pinRoots(rootsKept)
        store.pipelineLinearTeamsRaw = "ENG=o/r"
        store.pipelineRoots = nil
        check("Linear teams: the core's parse, keys in capitals, entries missing a part skipped",
              Store.pipelineTeams("eng=o/r; OPS = o/other\nBAD, =o/x, X=nope, Y=o/, Z=/r, ENG=o/second")
                  == [PipelineSettings.LinearTeam(key: "ENG", repo: "o/r"),
                      PipelineSettings.LinearTeam(key: "OPS", repo: "o/other")])
        check("…and the Settings line names the entries it skipped",
              SettingsView.linearTeamsSummary(PipelineSettings.LinearTeam.parse("ENG=o/r, BAD"))
                  == "Not KEY=owner/repo, so not tracked: BAD"
                  && SettingsView.linearTeamsSummary(PipelineSettings.LinearTeam.parse(" ")) == "None: repo roots only"
                  && SettingsView.linearTeamsSummary(PipelineSettings.LinearTeam.parse("eng=o/r,ops=o/x"))
                      == "ENG → o/r · OPS → o/x")
        func more(_ id: String) -> String { SettingsRegistry.row(id)?.more ?? "" }
        check("Fast-track my PRs names only a PR closing only issues the pipeline asked to fix",
              more("pipelineFastTrack").hasPrefix(
                  "Only your own PRs from the repo itself into its default branch that close only "
                      + "issues the Pipeline asked to fix."))
        check("Rate issues and PRs says a label or a diff can only raise a rating",
              more("pipelineRate").contains("Labels already on an item rate it, or raise its rating, never "
                  + "lower it; a PR's diff can only raise one."))
        check("Run the pipeline and Fast-track limits say what it does on a GitLab repo",
              more("pipelineEnabled").contains(" On a GitLab repo it only rates and labels.")
                  && more("pipelineLimits").hasSuffix(" A GitLab repo only sorts its issues into Fast and Human."))
        check("Merge cleared PRs points at every hold rather than listing some",
              more("pipelineMerge").hasPrefix(
                  "Only while Fast-track is on and none of the holds in docs/pipeline.md applies, checked "
                      + "again right before the merge. A PR behind its base has the base merged into it "
                      + "first, one PR per repo at a time."))
        let settingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: MainRoot.width, height: 4000),
                                      styleMask: [.titled], backing: .buffered, defer: true)
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.contentView = NSHostingView(rootView: SettingsView(isPresented: .constant(true), page: "pipeline")
            .environmentObject(store))
        func settle(_ window: NSWindow) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func scopeShown(github: Bool, linear: Bool, gitLab: Bool) -> Bool {
            store.pipelineMirrorGitHub = github
            store.pipelineMirrorLinear = linear
            store.pipelineMirrorGitLab = gitLab
            settle(settingsWindow)
            return PipelineTest.segments(in: settingsWindow.contentView).contains(["My PRs", "My PRs and issues", "Everything rated"])
        }
        let scopeRows = [(false, false, false), (true, false, false), (false, true, false), (false, false, true),
                         (true, true, true)].map { scopeShown(github: $0.0, linear: $0.1, gitLab: $0.2) }
        print("  Label scopes shown with none, GitHub, Linear, GitLab, all mirrored: \(scopeRows)")
        check("Settings draws the label scopes whichever mirrors are on", scopeRows == [true, true, true, true, true])
        // SwiftUI draws a checkbox's label itself: the GitLab one is the checkbox that
        // follows the setting.
        func checkboxes() -> [NSButton] {
            (PipelineTest.views(in: settingsWindow.contentView) as [NSButton]).filter { !($0 is NSPopUpButton) }
        }
        store.pipelineMirrorGitLab = false
        settle(settingsWindow)
        let unmirrored = checkboxes().map(\.state)
        store.pipelineMirrorGitLab = true
        settle(settingsWindow)
        let drawnOn = zip(unmirrored, checkboxes()).filter { $0.0 != $0.1.state }.map(\.1.state)
        print("  checkboxes following Mirror ratings to GitLab, drawn: \(drawnOn.map(\.rawValue))")
        check("…and Mirror ratings to GitLab as the one checkbox it turns", drawnOn == [.on])
        store.pipelineMirrorGitLab = true
        func switches() -> [NSSwitch] { PipelineTest.views(in: settingsWindow.contentView) }
        let everyRootOn = switches().map(\.state)
        store.pipelineRoots = ["o/r"]
        settle(settingsWindow)
        let rootOff = zip(everyRootOn, switches()).filter { $0.0 != $0.1.state }.map(\.1)
        check("Repos: the switch of the root switched off, drawn off and alone",
              rootOff.count == 1 && rootOff.first?.state == .off)
        rootOff.first?.state = .on
        rootOff.first.map { _ = $0.sendAction($0.action, to: $0.target) }
        settle(settingsWindow)
        check("…switched on, writes that root on", store.pipelineRoots == ["o/r", "gitlab.com/g/third"])
        store.pipelineRoots = nil
        settle(settingsWindow)
        let switchesShown = switches().count
        // A GitHub repo of the GitLab root's slug beside it: each is a row of its own.
        let rootsShown = store.roots
        store.pinRoots(rootsShown + [PRRef.LocalRepo(owner: "g", repo: "third", path: scratch.path)])
        settle(settingsWindow)
        check("…one switch a root", switches().count == switchesShown + 1)
        // Per root, a Complexity pop-up and a Risk one, then for a GitHub root a Depth one,
        // after the sync's. SwiftUI fills a pop-up's menu only as it opens, so what is
        // drawn is read off their titles, and a pick goes through the editor's bindings.
        func popups() -> [String] {
            settle(settingsWindow)
            return (PipelineTest.views(in: settingsWindow.contentView) as [NSPopUpButton]).map(\.title)
        }
        let roots = store.roots
        store.pipelineLimits = [roots[1].key: PipelineRating(risk: .high, complexity: .medium)]
        store.pipelineDepths = [roots[0].key: "max", roots[2].key: "quick"]
        let drawn = popups()
        print("  pop-ups drawn over o/r, gitlab.com/g/third and g/third: \(drawn)")
        check("Fast-track limits: per root in their order its complexity and risk, and its depth on a GitHub root alone",
              drawn.dropFirst() == ["Low", "Low", "Max", "Medium", "High", "Low", "Low", "Quick"])
        store.pipelineLimits = [:]
        store.pipelineDepths = [:]
        var written: [String] = []
        for row in SettingsView.pipelineLimitRows(roots) {
            store.pipelineLimits = [:]
            PipelineLimitsEditor.level(store, row, \.complexity).wrappedValue = .medium
            written += store.pipelineLimits.keys
        }
        print("  a Complexity pop-up set to medium writes: \(written)")
        check("…each Complexity one writing its root's by its key",
              written == ["o/r", "gitlab.com/g/third", "g/third"]
                  && store.pipelineLimits == ["g/third": PipelineRating(risk: .low, complexity: .medium)])
        var asked: [String] = []
        var answer = false
        HighRiskLimit.confirm = { asked.append($0); return answer }
        let orRow = SettingsView.pipelineLimitRows(roots)[0]
        func setRisk(_ to: [PipelineLevel]) -> [String] {
            for level in to { PipelineLimitsEditor.level(store, orRow, \.risk).wrappedValue = level }
            let during = asked
            settle(settingsWindow)
            return during
        }
        let mediumRisk = PipelineRating(risk: .medium, complexity: .low)
        store.pipelineLimits = ["o/r": mediumRisk]
        let askedDuring = setRisk([.high])
        check("Fast-track limits: risk set to high asks once the pick is over, a no keeping it",
              askedDuring.isEmpty && asked == ["o/r"] && store.pipelineLimits == ["o/r": mediumRisk])
        answer = true
        _ = setRisk([.high, .high, .high])
        check("…a yes raising it, its complexity kept, asked once a change",
              asked == ["o/r", "o/r"] && store.pipelineLimits == ["o/r": PipelineRating(risk: .high, complexity: .low)])
        _ = setRisk([.low])
        store.pipelineLimits = ["o/r": mediumRisk]
        _ = setRisk([.high, .low])
        check("…lowered with no question, nor one for high left before it was asked",
              asked == ["o/r", "o/r"] && store.pipelineLimits == ["o/r": .low])
        HighRiskLimit.confirm = HighRiskLimit.ask
        store.pipelineLimits = [:]
        check("…each titled by its slug, a GitLab one sharing a GitHub one's by its host too",
              SettingsView.pipelineLimitRows([PRRef.LocalRepo(owner: "o", repo: "r", path: ""),
                                              PRRef.LocalRepo(owner: "o", repo: "r", path: "",
                                                              host: "gitlab.example.com")]).map(\.title)
                  == ["o/r", "gitlab.example.com/o/r"])
        store.pinRoots(rootsShown)
        PipelineLimitsEditor.depth(store, roots[0]).wrappedValue = "standard"
        check("…a Depth one writing that root's depth through, its limit untouched",
              store.pipelineDepths == ["o/r": "standard"] && store.pipelineLimits.isEmpty)
        store.pipelineDepths = [:]
        settingsWindow.close()
        store.pipelineMirrorGitHub = true
        store.pipelineMirrorLinear = false
        store.pipelineMirrorGitLab = true

        fix = PipelineEffect.fixIssue(repo: "o/r", number: 90010, url: issue, author: "bob")
        fixLinear = PipelineEffect.fixLinear(repo: "o/r", identifier: "ENG-90010", url: linear,
                                             text: "Title\n\nBody", author: "Bob")
        review = PipelineEffect.review(repo: "o/r", number: 90011, url: pr, headSha: "aaa111",
                                       author: "latekvo")
        items = [item(issue, .issue, author: "bob"), item(pr, .pr, author: "latekvo"),
                 item(linear, .issue, source: .linear, author: "Bob")]
        all = result([fix, fixLinear, review,
                      // A root that is not loaded here: nowhere to run.
                      .fixIssue(repo: "x/gone", number: 90012, url: "https://github.com/x/gone/issues/90012", author: "")])
    }

    func line(_ key: String) -> String { ask(key)?.label(roots: store.roots.count) ?? key }

    func effectAsks() async {
        print("\npipeline: each effect queues one ask")
        t0 = Date()
        await store.applyPipeline(all, now: t0)
        check("exactly one queued task per effect with a root, nothing else",
              ids().sorted() == [fixKey, linearKey, reviewKey].sorted() && store.requestedWork.count == 3)
        if case .issues(let cfg)? = ask(fixKey)?.config {
            check("a GitHub fix: that issue, the pipeline's block, no Linear scope",
                  cfg.target == .specific && cfg.specificIssue == "90010" && cfg.pipeline == true
                      && cfg.linear == nil && cfg.home?.key == "o/r")
        } else {
            check("a GitHub fix is a Fix-issues ask", false)
        }
        check("…for its author's ban, linked to the issue, no PR number, held by the pipeline's switch",
              job(fixKey).map { $0.authorLogin == "bob" && $0.prURL == issue && $0.prNumber == nil
                  && $0.counter == .pipeline } == true)
        if case .issues(let cfg)? = ask(linearKey)?.config {
            check("a Linear fix: its text as Diplomat read it, the pipeline's block",
                  cfg.linear == LinearIssue(identifier: "ENG-90010", url: linear, text: "Title\n\nBody")
                      && cfg.pipeline == true && cfg.target == .specific && cfg.home?.key == "o/r")
        } else {
            check("a Linear fix is a Fix-issues ask", false)
        }
        check("…keyed in a space of its own, never an item key of o/r",
              linearKey != fixKey && AgentTaskQueue.item(ofKey: linearKey) == nil)
        check("…labelled by its identifier, linked to Linear, held by the pipeline's switch",
              job(linearKey).map { $0.label == "Issues · ENG-90010 · deep" && $0.prURL == linear
                  && $0.prNumber == nil && $0.counter == .pipeline } == true)
        if case .review(let cfg)? = ask(reviewKey)?.config {
            check("a fast-track review: my PR, that PR, the fast-track block",
                  cfg.target == .specific && cfg.specificPR == "90011" && cfg.specificAuthor == .mine
                      && cfg.fastTrack == true)
        } else {
            check("a fast-track review is a Review ask", false)
        }
        check("…on its PR, held by the pipeline's switch",
              job(reviewKey).map { $0.prNumber == 90011 && $0.prURL == pr && $0.counter == .pipeline } == true)
        check("each run at deep while its root's depth is unset",
              [fixKey, linearKey, reviewKey].map { ask($0)?.config.depth } == ["deep", "deep", "deep"])
        store.pipelineDepths = ["o/r": "standard"]
        let atDepth = [fix, fixLinear, review].compactMap { store.pipelineAsk($0)?.config }
        check("…at its root's depth once set, the fix's and the review's prompt at that depth's",
              atDepth.map(\.depth) == ["standard", "standard", "standard"]
                  && atDepth[0].buildPrompt().contains(IssueCatalog.depth(id: "standard").fragment)
                  && !atDepth[0].buildPrompt().contains(IssueCatalog.depth(id: "deep").fragment)
                  && atDepth[2].buildPrompt().contains(ReviewCatalog.depth(id: "standard").fragment)
                  && !atDepth[2].buildPrompt().contains(ReviewCatalog.depth(id: "max").fragment))
        check("…while a run already queued keeps the depth it was asked at",
              [fixKey, linearKey, reviewKey].map { ask($0)?.config.depth } == ["deep", "deep", "deep"])
        store.pipelineDepths = [:]
        fixLine = line(fixKey)
        check("the feed: a pipeline-fix line per fix, a pipeline-review line per review",
              feed("pipeline-fix") == ["auto \(fixLine) queued", "auto \(line(linearKey)) queued"]
                  && feed("pipeline-review") == ["auto \(line(reviewKey)) queued"]
                  && feed("pipeline-queue").isEmpty)
        print("  (\(fixLine), \(line(linearKey)), \(line(reviewKey)))")
        records = store.loadPipelineAttempts()
        check("an attempt recorded per queued effect, at its stamp",
              records.keys.sorted() == [fix.key, fixLinear.key, review.key].sorted()
                  && records[review.key]?.requestedAt == "aaa111" && records[fix.key]?.requestedAt == "fix"
                  && records.values.allSatisfy { $0.attempts == 1 && $0.lastDispatchedAt == t0 })
    }

    func sameStamp() async {
        print("\npipeline: the next sync at the same stamp")
        await store.applyPipeline(all, now: t0.addingTimeInterval(30))
        check("still queued: nothing queued twice", ids().sorted() == [fixKey, linearKey, reviewKey].sorted()
              && store.requestedWork.count == 3)
        await store.applyPipeline(all, now: t0.addingTimeInterval(ReviewReconcile.retryMaxBackoff))
        check("…nor asked again past its backoff while it waits in the queue",
              ids().sorted() == [fixKey, linearKey, reviewKey].sorted() && store.loadPipelineAttempts() == records)
        // As the drain leaves it: the asks dispatched, their agents gone without a word.
        clearQueue()
        await store.applyPipeline(all, now: t0.addingTimeInterval(60))
        check("dispatched a minute ago: none queued again", ids().isEmpty)
        check("…and the records stand", store.loadPipelineAttempts() == records)
        await store.applyPipeline(result([review]), now: t0.addingTimeInterval(120))
        check("…nor a review of the same head", ids().isEmpty)
        pushed = PipelineEffect.review(repo: "o/r", number: 90011, url: pr, headSha: "bbb222", author: "latekvo")
        await store.applyPipeline(result([pushed]), now: t0.addingTimeInterval(600))
        check("a new head inside the re-request cooldown waits", ids().isEmpty)
        await store.applyPipeline(result([pushed]), now: t0.addingTimeInterval(2 * 3600))
        check("…and is reviewed past it, a first attempt at that head",
              ids() == [reviewKey] && store.loadPipelineAttempts()[review.key]
                  .map { $0.requestedAt == "bbb222" && $0.attempts == 1 } == true)
        clearQueue()
        await store.applyPipeline(result([fix]), now: t0.addingTimeInterval(2 * 3600))
        check("a fix whose run died is retried once its backoff is over, as attempt 2",
              ids() == [fixKey] && store.loadPipelineAttempts()[fix.key]?.attempts == 2)
        check("…said so in the feed", feed("pipeline-fix").last == "auto \(fixLine) queued (attempt 2)")
        clearQueue()
    }

    func kindSwitches() async {
        print("\npipeline: each kind waits on its own switch")
        saved = store.loadPipelineAttempts()
        store.savePipelineAttempts([:])
        store.pipelineFastTrack = false
        await store.applyPipeline(result([fix, review]), now: t0)
        check("fast track off: its review is not queued, nor recorded",
              ids() == [fixKey] && store.loadPipelineAttempts().keys.sorted() == [fix.key])
        clearQueue()
        store.savePipelineAttempts([:])
        store.pipelineFastTrack = true
        store.pipelineFix = false
        await store.applyPipeline(result([fix, fixLinear, review]), now: t0)
        check("fixes off: neither fix is queued", ids() == [reviewKey])
        store.pipelineFix = true
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([.fixIssue(repo: "o/r", number: 90010, url: issue,
                                                    author: "LateKvo")]), now: t0)
        check("the operator's own issue: no author to ban", ask(fixKey).map { $0.author.isEmpty } == true)
        clearQueue()
        store.savePipelineAttempts(saved)
        store.usernameOverride = "alice"
        let reviewMe: String?
        if case .review(let cfg)? = store.pipelineAsk(review)?.config { reviewMe = cfg.me } else { reviewMe = nil }
        check("Settings naming another than gh's account: an ask goes by gh's, as the sync does",
              store.pipelineAsk(.fixIssue(repo: "o/r", number: 90010, url: issue, author: "latekvo"))?.author == ""
                  && store.pipelineAsk(.fixIssue(repo: "o/r", number: 90010, url: issue, author: "alice"))?.author
                      == "alice"
                  && reviewMe == "latekvo")
        store.usernameOverride = "latekvo"
    }

    func rootSwitchedOff() async {
        print("\npipeline: a root switched off")
        clearQueue()
        store.savePipelineAttempts([:])
        let labIssue7 = "https://gitlab.com/g/third/-/issues/7"
        rateLab = PipelineEffect.rate(repo: "gitlab.com/g/third", number: 7, url: labIssue7, stamp: "s7",
                                      forced: false, author: "bob")
        await store.applyPipeline(result([fix, fixLinear, review, rateLab]), now: t0)
        if let at = store.requestedWork.firstIndex(where: { $0.key == fixKey }) { store.requestedWork[at].byHand = true }
        let switchedOff = store.pipelineEpoch
        store.pipelineRoots = ["gitlab.com/g/third"]
        check("switched off, a root's queued asks are withdrawn at once, a Start fix too; another root's stay",
              ids() == [rateLabKey] && store.requestedWork.map(\.key) == [rateLabKey]
                  && store.pipelineEpoch == switchedOff + 1)
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix, fixLinear, review, rateLab]), now: t0)
        check("…and a sync's effects there are neither queued nor recorded",
              ids() == [rateLabKey] && store.loadPipelineAttempts().isEmpty)
        store.pipelineRoots = nil
        clearQueue()
        store.savePipelineAttempts(saved)
    }

    func answeredRun() async {
        print("\npipeline: a run that answered")
        let t1 = t0.addingTimeInterval(2 * 3600)
        let fixRun = AgentState.RunRecord(runID: "r-fix", dispatchedAt: t1.timeIntervalSince1970 + 60,
                                          prURL: issue, kind: AgentTaskQueue.issuesAction, pipeline: true)
        let otherRun = AgentState.RunRecord(runID: "r-other", dispatchedAt: t1.timeIntervalSince1970 + 60,
                                            prURL: "https://github.com/o/r/issues/90099",
                                            kind: AgentTaskQueue.issuesAction, pipeline: true)
        let linearRun = AgentState.RunRecord(runID: "r-linear", dispatchedAt: t1.timeIntervalSince1970 + 60,
                                             prURL: linear, kind: AgentTaskQueue.issuesAction, pipeline: true)
        let concluded = Store.pipelineConcluded(store.loadPipelineAttempts(),
                                                runs: [fixRun, otherRun], at: t1)
        check("a fix run concludes its issue's record, and no other",
              concluded[fix.key]?.concludedAt == t1 && concluded[review.key]?.concludedAt == nil
                  && concluded[fixLinear.key]?.concludedAt == nil)
        check("…a Linear fix run its Linear issue's",
              Store.pipelineConcluded(records, runs: [linearRun], at: t1)
                  .filter { $0.value.concludedAt != nil }.keys.sorted() == [fixLinear.key])
        var renamedRun = linearRun
        renamedRun.prURL = "https://linear.app/swm/issue/ENG-90010/a-new-title"
        check("…under whatever title its link follows",
              Store.pipelineConcluded(records, runs: [renamedRun], at: t1)
                  .filter { $0.value.concludedAt != nil }.keys.sorted() == [fixLinear.key])
        let reviewRun = AgentState.RunRecord(runID: "r-rev", dispatchedAt: t1.timeIntervalSince1970 + 60,
                                             prNumber: 90011, prURL: pr, kind: AgentTaskQueue.reviewAction,
                                             pipeline: true)
        check("a review run concludes its PR's review record, not a fix's",
              Store.pipelineConcluded(records.filter { [review.key, fix.key].contains($0.key) },
                                      runs: [reviewRun], at: t1)
                  .mapValues { $0.concludedAt != nil } == [review.key: true, fix.key: false])
        var unasked = reviewRun
        unasked.pipeline = false
        check("…nor does a run on that PR the pipeline did not dispatch: a monitor's, another asker's or a wizard's",
              Store.pipelineConcluded(records, runs: [unasked], at: t1) == records)
        func spawned(_ kind: String, _ url: String) -> Store.AgentJob {
            Store.AgentJob(kind: kind, auditAction: kind, label: "", prompt: "", prURL: url,
                           prNumber: nil, authorLogin: nil, counter: .pipeline)
        }
        let started = t1.addingTimeInterval(1800)
        let restamped = Store.pipelineSpawned(records, job: spawned(AgentTaskQueue.issuesAction, issue),
                                              at: started)
        check("a spawn dates its own record, so the backoff runs from the run",
              restamped[fix.key]?.lastDispatchedAt == started && restamped[fix.key]?.attempts == 1
                  && restamped[fixLinear.key] == records[fixLinear.key]
                  && restamped[review.key] == records[review.key])
        check("…a review's spawn its review's, none once concluded",
              Store.pipelineSpawned(records, job: spawned(AgentTaskQueue.reviewAction, pr), at: started)
                  .filter { $0.value.lastDispatchedAt == started }.keys.sorted() == [review.key]
                  && Store.pipelineSpawned(concluded, job: spawned(AgentTaskQueue.issuesAction, issue),
                                           at: started)[fix.key] == concluded[fix.key])
        asked = Date().addingTimeInterval(-600)
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix]), now: asked)
        if let task = store.queuedTasks.first(where: { $0.id == fixKey }) { store.recordQueuedAttempt(task) }
        check("…which the queue's spawn writes",
              store.loadPipelineAttempts()[fix.key].map { $0.lastDispatchedAt.timeIntervalSince(asked) > 500 } == true)
        clearQueue()
        store.savePipelineAttempts(concluded)
        await store.applyPipeline(result([fix]), now: t1.addingTimeInterval(5 * 3600))
        check("a concluded fix is not asked for again, hours later", ids().isEmpty)
        check("…and its record outlives the backoff ceiling while it is owed",
              store.loadPipelineAttempts()[fix.key]?.concludedAt == t1)
        let card = store.pipelineShown?.items.first { $0.id == issue }
        check("…and the screen shows its card held so, Start fix still on",
              card?.hold == Store.pipelineFixAnswered(nil)
                  && card.map { PipelineActions($0, in: store.pipelineShown!, store: store).fixEnabled } == true)
        var fastTrack = items[1]
        fastTrack.stage = .fastTrack
        let reviewed = PipelineTickResult(at: Date(), items: [items[0], fastTrack], effects: [fix, review])
        let reviewedAt = { (stamp: String, at: Date?) in
            ReviewAttempt(requestedAt: stamp, lastDispatchedAt: t1, attempts: 1, concludedAt: at)
        }
        check("held: a fix or a review concluded at the stamp the sync owes, not one open or at another head",
              Store.pipelineAnswered(reviewed, attempts: [fix.key: reviewedAt("fix", t1),
                                                          review.key: reviewedAt("aaa111", t1)]).items.map(\.hold)
                  == [Store.pipelineFixAnswered(nil),
                      "its review at aaa111 reported back or was cancelled, so no sync asks for another at that head"]
                  && Store.pipelineAnswered(reviewed, attempts: [fix.key: reviewedAt("fix", nil),
                                                                 review.key: reviewedAt("old000", t1)]).items.map(\.hold)
                      == [nil, nil])
        // Its comment on the issue, unless it is from before the run: an earlier run's.
        let said = [0.0, -60].map { since -> PipelineItem in
            var spoken = items[0]
            spoken.outcome = PipelineOutcome(text: "#398 already fixes it.", at: t1.addingTimeInterval(since))
            return Store.pipelineAnswered(PipelineTickResult(at: Date(), items: [spoken], effects: [fix]),
                                          attempts: [fix.key: reviewedAt("fix", t1)]).items[0]
        }
        check("held: a fix quotes what its run said on the issue, and Start fix looks past that too",
              said.map(\.hold) == ["its fix run ended with \"#398 already fixes it.\", so no sync asks for another: Start fix does",
                                   Store.pipelineFixAnswered(nil)]
                  && said.allSatisfy { store.pipelineFixEffect(for: $0) != nil })
    }

    func keptRecords() async {
        print("\npipeline: records a sync keeps")
        let old = ReviewAttempt(requestedAt: "fix", lastDispatchedAt: t0, attempts: 1)
        let later = t0.addingTimeInterval(3 * 3600)
        teams = [PipelineSettings.LinearTeam(key: "ENG", repo: "o/r")]
        check("at the backoff ceiling, a record no sync owes is dropped, a notice or not",
              Store.retainedPipelineAttempts([gone: old], after: result([], notices: ["Linear: no key"]),
                                             teams: teams, now: later).isEmpty)
        check("…kept inside it, so a read that failed does not make it new",
              Store.retainedPipelineAttempts([gone: old], after: result([]),
                                             teams: teams, now: later.addingTimeInterval(-1))[gone] == old)
        check("…and kept while owed, however old",
              Store.retainedPipelineAttempts([fix.key: old], after: result([fix]),
                                             teams: teams, now: t0.addingTimeInterval(30 * 86400))[fix.key] == old)
        let unreadRoot = PipelineTickResult(at: Date(), unread: ["O/R"])
        check("…and in a root the sync did not judge in full, a Linear issue's by its team's",
              Store.retainedPipelineAttempts([gone: old, fixLinear.key: old], after: unreadRoot,
                                             teams: teams, now: later) == [gone: old, fixLinear.key: old]
                  && Store.retainedPipelineAttempts([gone: old, fixLinear.key: old], after: unreadRoot,
                                                    teams: [], now: later) == [gone: old]
                  && Store.retainedPipelineAttempts([gone: old], after: PipelineTickResult(at: Date(), unread: ["o/x"]),
                                                    teams: teams, now: later).isEmpty)
        check("…but there, one of an item it read is dropped",
              Store.retainedPipelineAttempts([gone: old, fixLinear.key: old],
                                             after: PipelineTickResult(at: Date(), unread: ["O/R"],
                                                                       read: [String(gone.dropFirst(13)), linear]),
                                             teams: teams, now: later).isEmpty)
        check("…and kept in a root a sync was not handed while one did not resolve",
              Store.retainedPipelineAttempts([gone: old], after: result([]), handed: ["o/web"],
                                             teams: teams, now: later) == [gone: old]
                  && Store.retainedPipelineAttempts([gone: old], after: result([]), handed: ["o/r"],
                                                    teams: teams, now: later).isEmpty)
        store.savePipelineAttempts([gone: old])
        await store.applyPipeline(result([]), judged: false, now: later)
        check("…all of them after a sync not judged", store.loadPipelineAttempts() == [gone: old])
        await store.applyPipeline(result([]), now: later)
        check("…as a sync saves them", store.loadPipelineAttempts().isEmpty)
        let closedNow = ReviewAttempt(requestedAt: "fix", lastDispatchedAt: t0, attempts: 1, concludedAt: later)
        // Runs while the pass awaits the review's in-flight probe.
        Store.pipelineProbeGate = { self.store.savePipelineAttempts([self.gone: closedNow]) }
        await store.applyPipeline(result([review]), now: later)
        Store.pipelineProbeGate = nil
        check("…onto the records a run concluded while its pass awaited",
              store.loadPipelineAttempts()[gone] == closedNow && store.loadPipelineAttempts()[review.key] != nil)
        clearQueue()
    }

    func cancelledAsk() async {
        print("\npipeline: a cancelled ask")
        store.savePipelineAttempts([:])
        let t2 = Date()
        await store.applyPipeline(result([fix, review]), now: t2)
        let cancelLines = [fixKey, reviewKey].map { "panel \(job($0)?.label ?? $0) — cancelled, not run" }
        let swept = Store.AgentJob(kind: AgentTaskQueue.reviewAction, auditAction: AgentTaskQueue.reviewAction,
                                   label: "", prompt: "", prURL: pr, prNumber: nil, authorLogin: nil, counter: nil)
        check("its Cancel says what asks again: a new head for a review, Start fix for a fix; a sweep's keeps its own",
              job(reviewKey).flatMap(Store.pipelineCancelHelp)?
                  .hasSuffix("The pipeline asks for it again once the PR's head moves.") == true
                  && job(fixKey).flatMap(Store.pipelineCancelHelp)?
                  .hasSuffix("The pipeline does not ask for it again; Start fix on the Pipeline screen does.") == true
                  && Store.pipelineCancelHelp(swept) == nil)
        store.cancelRequestedWork(fixKey)
        store.cancelRequestedWork(reviewKey)
        let cancelled = store.loadPipelineAttempts()
        check("Cancel drops a sync's fix and review, each record concluded at its stamp",
              ids().isEmpty && store.requestedWork.isEmpty
                  && Array(feed("queue-cancel").suffix(2)) == cancelLines
                  && cancelled[fix.key].map { $0.requestedAt == "fix" && $0.concludedAt != nil } == true
                  && cancelled[review.key].map { $0.requestedAt == "aaa111" && $0.concludedAt != nil } == true)
        let t3 = t2.addingTimeInterval(ReviewReconcile.retryMaxBackoff)
        await store.applyPipeline(result([fix, review]), now: t3)
        await store.applyPipeline(result([fix, review]), now: t3.addingTimeInterval(60))
        check("…so no sync asks for either again, past every backoff", ids().isEmpty)
        store.pipelineResult = result([fix, review])
        let holds = store.pipelineShown?.items.reduce(into: [String: String]()) { $0[$1.id] = $1.hold }
        check("…each card held, a cancel named beside a reported run",
              holds?[issue] == "its fix run reported back or was cancelled, so no sync asks for another: Start fix does"
                  && holds?[pr] == "its review at aaa111 reported back or was cancelled, so no sync asks for another at that head")
        let headMoved = PipelineEffect.review(repo: "o/r", number: 90011, url: pr, headSha: "ccc333",
                                              author: "latekvo")
        await store.applyPipeline(result([fix, headMoved]), now: t3)
        check("…but a new head's review is, a first attempt at it",
              ids() == [reviewKey] && store.loadPipelineAttempts()[review.key]
                  .map { $0.requestedAt == "ccc333" && $0.attempts == 1 && $0.concludedAt == nil } == true)
        store.pipelineResult = result([fix, headMoved])
        check("…and the fix by Start fix", store.startPipelineFix(items[0]) == nil
              && ids().sorted() == [fixKey, reviewKey].sorted())
        store.cancelRequestedWork(fixKey)
        await store.applyPipeline(result([fix, headMoved]), now: t3.addingTimeInterval(ReviewReconcile.retryMaxBackoff))
        check("…which a Cancel concludes too", ids() == [reviewKey])
        clearQueue()
        store.savePipelineAttempts([:])
        // Each runs while the pass awaits the review's in-flight probe.
        Store.pipelineProbeGate = { self.store.cancelRequestedWork(self.fixKey) }
        await store.applyPipeline(result([fix, review]), now: t2)
        Store.pipelineProbeGate = nil
        await store.applyPipeline(result([fix, review]), now: t3)
        check("…a Cancel of an ask its sync's pass queued, while that pass awaits", ids() == [reviewKey])
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix]), now: t2)
        Store.pipelineProbeGate = { self.store.cancelRequestedWork(self.fixKey) }
        await store.applyPipeline(result([review, fix]), now: t3)
        Store.pipelineProbeGate = nil
        check("…or of one queued before, while a later pass awaits", ids() == [reviewKey])
        clearQueue()
        store.savePipelineAttempts([:])
        // GitHub answers a renamed root by its new name: the effect's url carries it.
        let renamed = "https://github.com/o/renamed/issues/90020"
        let movedFix = PipelineEffect.fixIssue(repo: "o/r", number: 90020, url: renamed, author: "bob")
        let movedKey = "issues:o/renamed#90020"
        await store.applyPipeline(result([movedFix]), now: t2)
        check("a renamed root's fix runs on its effect's link", job(movedKey)?.prURL == renamed)
        check("…which its spawn dates",
              job(movedKey).map { Store.pipelineSpawned(store.loadPipelineAttempts(), job: $0, at: t3) }?[movedFix.key]?
                  .lastDispatchedAt == t3)
        store.cancelRequestedWork(movedKey)
        await store.applyPipeline(result([movedFix]), now: t3)
        check("…and its Cancel concludes, past every backoff",
              ids().isEmpty && store.loadPipelineAttempts()[movedFix.key]?.concludedAt != nil)
        clearQueue()
        store.savePipelineAttempts([:])
        Store.pipelineProbeGate = { self.store.pipelineFastTrack = false }
        await store.applyPipeline(result([review]), now: t2)
        Store.pipelineProbeGate = nil
        check("Fast track turned off while a pass awaits queues no review", ids().isEmpty)
        store.pipelineFastTrack = true
        clearQueue()
        store.savePipelineAttempts([:])
    }

    func feedToldOnce() async {
        print("\npipeline: what the feed is told once")
        func event(_ secs: Double, _ id: String, _ kind: PipelineEvent.Kind, _ detail: String) -> PipelineEvent {
            PipelineEvent(at: t0.addingTimeInterval(secs), item: id, kind: kind, detail: detail)
        }
        var labelled = items
        labelled[1].label = "#90011"
        let merged = event(10, pr, .merged, "merged aaa111a with --admin --squash")
        let unlisted = "https://github.com/o/r/issues/90050"
        let split = event(10, unlisted, .fractured, "split into 2 parts")
        first = PipelineTickResult(at: t0, items: labelled,
                                   events: [event(5, pr, .rated, "low/low"), merged, split],
                                   notices: ["Linear was not read"])
        let repeated = PipelineTickResult(at: t0, items: labelled,
                                          events: first.events + [event(10, pr, .held, "x")],
                                          notices: ["Linear was not read"])
        check("no previous result: every merge and split of its own sync is fresh",
              Store.pipelineFreshEvents(first, after: nil) == [merged, split])
        check("…and none the log holds from before it",
              Store.pipelineFreshEvents(PipelineTickResult(at: t0, events: [event(-60, pr, .merged, "old"), merged]),
                                        after: nil) == [merged])
        check("…else none the previous result showed, nor one older than its newest",
              Store.pipelineFreshEvents(repeated, after: first).isEmpty
                  && Store.pipelineFreshEvents(PipelineTickResult(at: t0, events: [event(4, pr, .merged, "old")]),
                                               after: first).isEmpty)
        let again = event(10, pr, .merged, "merged bbb222b with --admin --squash")
        check("…but one in the same second as its newest, not among its events",
              Store.pipelineFreshEvents(PipelineTickResult(at: t0, events: first.events + [again]), after: first)
                  == [again])
        store.pipelineResult = nil
        let before = (feed("pipeline-merge").count, feed("pipeline-fracture").count, feed("pipeline-notice").count)
        await store.applyPipeline(first, now: t0)
        await store.applyPipeline(repeated, now: t0)
        check("a merge, a split and a notice are each logged once over two syncs",
              feed("pipeline-merge").count == before.0 + 1 && feed("pipeline-fracture").count == before.1 + 1
                  && feed("pipeline-notice").count == before.2 + 1)
        check("…under the item's label, else its link",
              feed("pipeline-merge").last == "auto #90011: merged aaa111a with --admin --squash"
                  && feed("pipeline-fracture").last == "auto \(unlisted): split into 2 parts"
                  && feed("pipeline-notice").last == "auto Linear was not read")
        clearQueue()
    }

    func agent(_ url: String) -> Store.AgentRow {
        Store.AgentRow(record: AgentState.RunRecord(runID: "r-\(url.hashValue)",
                                                    dispatchedAt: now.timeIntervalSince1970 - 60,
                                                    prURL: url, kind: AgentTaskQueue.issuesAction),
                       state: .running, reason: "", window: nil)
    }

    func alreadyRunning() async {
        print("\npipeline: what is already running")
        store.savePipelineAttempts([:])
        now = t0.addingTimeInterval(10 * 3600)
        store.pinAgentRows([agent(issue)])
        await store.applyPipeline(result([fix, fixLinear]), now: now)
        check("an agent fixing the GitHub issue holds its fix, not the Linear issue of the same digits",
              ids() == [linearKey])
        check("…which records no attempt for the held one",
              store.loadPipelineAttempts().keys.sorted() == [fixLinear.key])
        check("the screen's badges: an agent on the issue, the Linear fix queued",
              store.pipelineBadges == ["o/r#90010": .agent, "linear:ENG-90010": .queued])
        clearQueue()
        store.savePipelineAttempts([:])
        store.pinAgentRows([agent(linear)])
        await store.applyPipeline(result([fix, fixLinear]), now: now)
        check("an agent on the Linear issue holds its fix, not the GitHub one's", ids() == [fixKey])
        store.pinAgentRows([])
        clearQueue()
        store.savePipelineAttempts([:])
        _ = AgentRegistry.save([AgentState.RunRecord(runID: "r-review", dispatchedAt: Date().timeIntervalSince1970,
                                                     prNumber: 90011, prURL: pr, kind: AgentTaskQueue.reviewAction)])
        await store.applyPipeline(result([review]), now: now)
        check("an agent on the PR holds its fast-track review", ids().isEmpty && store.loadPipelineAttempts().isEmpty)
        _ = AgentRegistry.save([])
    }

    func gitLabRatings() async {
        print("\npipeline: a GitLab root's ratings")
        store.savePipelineAttempts([:])
        let glIssue = "https://gitlab.com/g/third/-/issues/5", glMR = "https://gitlab.com/g/third/-/merge_requests/5"
        check("a GitLab issue by its item key, the merge request of its number by GitLab's own !n",
              Store.pipelineIdentity(glIssue) == "gitlab.com/g/third#5"
                  && Store.pipelineIdentity(glMR) == "gitlab.com/g/third!5"
                  && Store.pipelineIdentity("https://gitlab.com/g/third/-/work_items/5") == "gitlab.com/g/third#5"
                  && Store.pipelineIdentity(glIssue + "?from=/-/merge_requests/9") == "gitlab.com/g/third#5"
                  && Store.pipelineIdentity("https://gitlab.com/g/p/-/issues/3?next=gitlab.com/g/p/-/merge_requests/3")
                      == "gitlab.com/g/p#3")
        let rateIssue = PipelineEffect.rate(repo: "gitlab.com/g/third", number: 5, url: glIssue, stamp: "s1",
                                            forced: false, author: "bob")
        let rateMR = PipelineEffect.rate(repo: "gitlab.com/g/third", number: 5, url: glMR, stamp: "s1",
                                         forced: false, author: "gl-me")
        await store.applyPipeline(result([rateIssue, rateMR]), now: now)
        let glIssueKey = "rate:gitlab.com/g/third#5", glMRKey = "rate:gitlab.com/g/third!5"
        check("issue #5 and merge request !5 rated in one sync: both queued, neither in the other's place, in their root",
              ids().sorted() == [glIssueKey, glMRKey].sorted()
                  && store.requestedWork.map(\.repo) == ["gitlab.com/g/third", "gitlab.com/g/third"])
        check("…the merge request mine by glab's login there, the issue its author's",
              ask(glMRKey)?.author == "" && ask(glIssueKey)?.author == "bob")
        check("…each labelled as GitLab names it",
              job(glIssueKey)?.label == "Rating · third#5" && job(glMRKey)?.label == "Rating · third!5")
        check("…and each badges its own card",
              store.pipelineBadges == ["gitlab.com/g/third#5": .queued, "gitlab.com/g/third!5": .queued])
        check("…a sync that owes the merge request's alone withdraws the issue's",
              Store.pipelineWithdrawn(store.requestedWork, by: result([rateMR]), fix: true, fastTrack: true, rate: true)
                  == [glIssueKey])
        check("an agent on merge request !5, as a review or conflict run records it, badges it, not issue #5; a fix, the issue",
              Store.pipelineBadges(rows: [agent(glMR)], waiting: [], asks: []) == ["gitlab.com/g/third!5": .agent]
                  && Store.pipelineBadges(rows: [agent(glIssue)], waiting: [], asks: []) == ["gitlab.com/g/third#5": .agent])
        check("the root of a merge request's identity and of its rating's queue key, one gone among them",
              Store.pipelineRoot(glMR, teams: []) == "gitlab.com/g/third"
                  && !store.queuedRootGone(glMRKey) && store.queuedRootGone("rate:gl.example.com/gone/x!3"))
        var glMine = item(glMR, .pr, source: .gitlab, author: "gl-me")
        glMine.repo = "gitlab.com/g/third"
        var glTheirs = glMine
        glTheirs.author = "latekvo"
        var glIssueItem = item(glIssue, .issue, source: .gitlab, author: "bob")
        glIssueItem.repo = "gitlab.com/g/third"
        check("Rate now on a GitLab merge request: mine by glab's login on its host, not gh's",
              store.pipelineCanRate(glMine) && !store.pipelineCanRate(glTheirs))
        check("…its card a GitLab MR, the issue's a GitLab issue",
              PipelineTint.hover(glMine).components(separatedBy: "\n")[1].hasPrefix("GitLab MR · ")
                  && PipelineTint.hover(glIssueItem).components(separatedBy: "\n")[1].hasPrefix("GitLab issue · "))
        clearQueue()
    }

    func heldForItems() async {
        print("\npipeline: the items a sync is told asks and attempt records are held for")
        store.savePipelineAttempts([:])
        let sweptAsk = Store.RequestedWork(number: 90021, url: "https://github.com/o/r/pull/90021", author: "",
                                           config: .review(ReviewConfig(target: .specific, me: "latekvo",
                                                                        specificPR: "90021")), repo: "o/r")
        store.requestOne(sweptAsk)
        await store.applyPipeline(result([fix, fixLinear, review]), now: now)
        if let task = store.queuedTasks.first(where: { $0.id == reviewKey }) { store.beginStarting(task) }
        check("each pipeline ask's item, queued or starting, and no other ask's",
              store.pipelineSettings.queued == [issue, linear, pr].sorted())
        store.endStarting(reviewKey)
        clearQueue()
        let running = "https://github.com/o/r/issues/90030", ran = "https://github.com/o/r/issues/90031"
        let openRecord = ReviewAttempt(requestedAt: "fix", lastDispatchedAt: now, attempts: 1)
        var concludedRecord = openRecord
        concludedRecord.concludedAt = now
        store.savePipelineAttempts(["pipeline-fix:\(running)": openRecord, "pipeline-fix:\(ran)": concludedRecord,
                                    review.key: openRecord])
        check("…and of each attempt record kept, open or concluded",
              store.pipelineSettings.queued == [pr, ran, running].sorted())
        store.savePipelineAttempts([:])
    }

    func masterSwitch() async {
        print("\npipeline: the master switch")
        sweep = Store.RequestedWork(number: 90020, url: "https://github.com/o/r/pull/90020", author: "",
                                    config: .review(ReviewConfig(target: .specific, me: "latekvo",
                                                                     specificPR: "90020")), repo: "o/r")
        store.requestOne(sweep)
        await store.applyPipeline(result([fix, fixLinear, review]), now: now)
        let drainable = { Set(self.store.drainableTasks.map(\.id)) }
        check("on: the drain may start the pipeline's work",
              drainable() == [fixKey, linearKey, reviewKey, sweep.key])
        store.pipelineEnabled = false
        check("off: the pipeline's counter is paused", store.isPaused(.pipeline))
        check("…its queued work stays queued, and the drain starts none of it",
              ids().count == 4 && drainable() == [sweep.key])
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix, fixLinear, review]), now: now)
        check("…a sync result landing then queues nothing and records nothing",
              ids().isEmpty && store.loadPipelineAttempts().isEmpty)
        check("…but is still drawn", store.pipelineResult?.effects.count == 3)
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            return self.result([])
        }
        await store.runPipelineSyncOnce()
        check("…and no sync runs", ticks.isEmpty)
    }

    func forces() async {
        print("\npipeline: forces")
        store.forcePipeline(rate: [pr])
        store.forcePipeline(rate: [pr], fracture: [issue])
        // The sync each starts, turned away while the switch is off rather than run with
        // whatever stub a later check sets.
        await Task.yield()
        check("Rate now and Fracture are kept once each",
              store.pipelineForce == PipelineSettings.Force(rate: [pr], fracture: [issue]))
        store.forcePipeline(takeover: [linear])
        store.forcePipeline(revoke: [pr])
        store.forcePipeline(takeover: [issue])
        store.forcePipeline(takeover: [issue])
        store.forcePipeline(revoke: [linear])
        store.forcePipeline(takeover: [pr])
        await Task.yield()
        let forced = PipelineSettings.Force(rate: [pr], fracture: [issue], takeover: [issue, pr], revoke: [linear])
        check("Authorize and Revoke takeover too, each dropping the other asked of the same item",
              store.pipelineForce == forced)
        check("…the revokes written where a running sync's merge reads them",
              PipelineControl.read()?.revoke == [linear])
        let pressed = store.pipelineForce
        store.pipelineForce = PipelineSettings.Force(revoke: [issue])
        store.restorePipelineRevokes()
        check("…and asked again at launch, as a quit left them", store.pipelineForce.revoke == [issue, linear])
        let control = PipelineLog.dir.appendingPathComponent("control.json")
        var older = (try? Data(contentsOf: control))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        older["fixScope"] = nil
        older["revoke"] = [pr, 7] as [Any]
        try? JSONSerialization.data(withJSONObject: older).write(to: control)
        store.pipelineForce = PipelineSettings.Force()
        store.restorePipelineRevokes()
        check("…from a control.json with no fixScope too, each string it lists", store.pipelineForce.revoke == [pr])
        store.pipelineForce = pressed
        store.pipelineForce.rate.insert(linear, at: 0)
        store.pipelineForce.takeover.insert(linear, at: 0)
        store.pipelineForce.revoke.append(issue)
        check("…and handed on sorted, as the Linux store does",
              store.pipelineSettings.force == PipelineSettings.Force(rate: [pr, linear], fracture: [issue],
                                                                     takeover: [issue, pr, linear],
                                                                     revoke: [issue, linear]))
        store.pipelineForce = PipelineSettings.Force(revoke: [pr])
        check("…a revoke alone too", store.pipelineSettings.force == PipelineSettings.Force(revoke: [pr]))
        store.pipelineForce = forced
        store.pipelineEnabled = true
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            self.store.pipelineForce.rate.append(self.linear)
            self.store.pipelineForce.revoke.append(issue)
            return self.result([])
        }
        await store.runPipelineSyncOnce()
        check("the sync is run with them", ticks.map(\.force) == [forced])
        check("…which it takes, leaving what was forced during it",
              store.pipelineForce == PipelineSettings.Force(rate: [linear], revoke: [issue]))
        check("…and the master switch's settings", ticks.first.map { $0.rate && $0.fix && $0.roots.count == 2 } == true)
        let left = store.pipelineForce
        ticks = []
        store.pipelineForce = PipelineSettings.Force()
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            return self.result([])
        }
        store.forcePipeline(rate: [pr, issue], takeover: [linear, issue])
        for _ in 0..<250 where ticks.isEmpty || store.pipelineSyncing {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("several cards' asks: one sync, with each of them",
              ticks.map(\.force) == [PipelineSettings.Force(rate: [issue, pr], takeover: [issue, linear])])
        ticks = []
        store.pipelineForce = PipelineSettings.Force()
        _ = PipelineView.act(.rate, on: [item(pr, .pr, author: "bob"), item(issue, .issue, author: "bob")], store: store)
        for _ in 0..<250 where ticks.isEmpty || store.pipelineSyncing {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("…as a group's button asks them", ticks.map(\.force) == [PipelineSettings.Force(rate: [issue, pr])])
        store.pipelineForce = left
    }

    func syncsHeld() async {
        print("\npipeline: syncs held")
        ticks = []
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            return self.result([])
        }
        let errors = feed("pipeline-error").count, recoveries = feed("pipeline-recovered").count
        let pinned = store.roots
        let guessedWhy = "no repo root in Settings resolves to a GitHub or GitLab checkout"
        store.pinRoots(pinned, guessed: true)
        await store.runPipelineSyncOnce()
        await store.runPipelineSyncOnce()
        check("no root resolved: no sync runs, and the forces wait",
              ticks.isEmpty && store.pipelineForce.rate == [linear])
        check("…held with its reason, logged once",
              store.pipelineError == guessedWhy && feed("pipeline-error").count == errors + 1
                  && feed("pipeline-error").last == "auto \(guessedWhy)")
        store.pinRoots(pinned)
        await store.runPipelineSyncOnce()
        check("…resolved again: it syncs, and says so once",
              ticks.count == 1 && store.pipelineError == nil
                  && feed("pipeline-recovered").count == recoveries + 1
                  && feed("pipeline-recovered").last == "auto Pipeline syncing again")
        ticks = []
        store.pipelineRoots = []
        await store.runPipelineSyncOnce()
        check("no root on: no sync runs, held with where to switch one on",
              ticks.isEmpty && store.pipelineError
                  == "no repo root has the pipeline switched on (Settings → Pipeline → Repos)")
        store.pipelineRoots = nil
        await store.runPipelineSyncOnce()
        check("…one switched on: it syncs", ticks.count == 1 && store.pipelineError == nil)
        ticks = []
        var waitDuring: TimeInterval?
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            waitDuring = self.store.pipelineSyncWait
            return self.result([])
        }
        store.startPipelineMonitor()
        store.pipelineTimedSyncEnded = Date().addingTimeInterval(-store.pipelineSyncInterval)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        for _ in 0..<250 where ticks.isEmpty || store.pipelineSyncing {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("a wake an interval after the last timed sync syncs at once, the loop's next an interval on",
              ticks.count == 1 && store.pipelineSyncWait > store.pipelineSyncInterval - 5)
        check("…and while it runs the loop waits rather than syncing again",
              waitDuring.map { $0 > store.pipelineSyncInterval - 5 } == true)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try? await Task.sleep(nanoseconds: 500_000_000)
        check("…one sooner syncs nothing", ticks.count == 1)
    }

    func startFix() {
        print("\npipeline: Start fix")
        store.pipelineForce = PipelineSettings.Force()
        Store.pipelineTickOverride = nil
        clearQueue()
        store.savePipelineAttempts([fix.key: ReviewAttempt(requestedAt: "fix", lastDispatchedAt: now,
                                                           attempts: 1, concludedAt: now)])
        store.pipelineResult = result([fixLinear])
        store.pipelineEnabled = false
        check("off: nothing is queued", store.startPipelineFix(items[0]) == "The pipeline is off" && ids().isEmpty)
        store.pipelineEnabled = true
        let screenLines = feed("pipeline-fix").count
        check("a GitHub candidate is queued past its concluded record",
              store.startPipelineFix(items[0]) == nil && ids() == [fixKey]
                  && store.loadPipelineAttempts()[fix.key]?.attempts == 2)
        check("…logged as the screen's",
              feed("pipeline-fix").count == screenLines + 1
                  && feed("pipeline-fix").last == "panel \(fixLine) queued from the Pipeline screen")
        check("…once", store.startPipelineFix(items[0]) == "Its fix is already queued" && ids() == [fixKey])
        check("…as the operator's, through a restart",
              ask(fixKey)?.byHand == true
                  && Store.decodeRequestedWork(try? JSONEncoder().encode(store.requestedWork), configured: "o/r")
                      .first { $0.key == fixKey }?.byHand == true)
        check("a Linear candidate, from the effect its text came with",
              store.startPipelineFix(items[2]) == nil && ids().sorted() == [fixKey, linearKey].sorted())
        store.pipelineResult = result([])
        clearQueue()
        check("…and not without it",
              store.startPipelineFix(items[2])
                  == "Diplomat has this Linear issue's text only while Open fix PRs is on and Whose issues takes it in"
                  && ids().isEmpty)
        // The card is drawn from an earlier result than the one each press is checked against.
        var theirs = items[0]
        theirs.writable = false
        store.pipelineResult = PipelineTickResult(at: Date(), items: [theirs] + items.dropFirst())
        check("nor an issue the last sync found assigned to someone else, which the fix would claim",
              store.startPipelineFix(items[0]) == "It is assigned to someone else" && ids().isEmpty)
        var fixed = items[0]
        fixed.stage = .fixing
        store.pipelineResult = PipelineTickResult(at: Date(), items: [fixed] + items.dropFirst())
        check("nor one it found a PR fixing",
              store.startPipelineFix(items[0]) == "The last sync found it no fix candidate" && ids().isEmpty)
        store.pipelineResult = result([])
        check("nor one it did not read",
              store.startPipelineFix(item("https://github.com/o/r/issues/90031", .issue, author: "bob"))
                  == "The last sync found it no fix candidate" && ids().isEmpty)
        var heldLinear = items[2]
        heldLinear.hold = "Linear team ENG has no root to fix it in"
        store.pipelineResult = PipelineTickResult(at: Date(), items: [items[0], items[1], heldLinear])
        check("a held Linear candidate: the hold says why", store.startPipelineFix(items[2]) == heldLinear.hold)
        var elsewhere = items[0]
        elsewhere.id = "https://github.com/x/gone/issues/90012"
        elsewhere.repo = "x/gone"
        store.pipelineResult = PipelineTickResult(at: Date(), items: items + [elsewhere])
        check("nor one in a repo that is no root here",
              store.startPipelineFix(elsewhere) == "x/gone is no GitHub repo root here, so there is nowhere to fix it")
        store.pinAgentRows([agent(issue)])
        check("nor one an agent is fixing", store.startPipelineFix(items[0]) == "An agent is already fixing it")
        store.pinAgentRows([])
        store.pipelineResult = result([])
    }

    func screenActions() {
        print("\npipeline: the screen's actions")
        func at(_ stage: PipelineStage, _ kind: PipelineKind = .issue, writable: Bool = true,
                state: String = "open", takenOver: Bool? = nil) -> PipelineItem {
            var i = item(issue, kind, author: "bob")
            i.stage = stage
            i.writable = writable
            i.state = state
            i.takenOver = takenOver
            return i
        }
        check("Fracture: a writable open issue not split yet, whose code can be read",
              [PipelineStage.unrated, .human, .candidate].allSatisfy {
                  PipelineView.canFracture(at($0), edges: [], rooted: true)
              }
                  && !PipelineView.canFracture(at(.fixing), edges: [], rooted: true)
                  && !PipelineView.canFracture(at(.human, writable: false), edges: [], rooted: true)
                  && !PipelineView.canFracture(at(.human, .pr), edges: [], rooted: true)
                  && !PipelineView.canFracture(at(.human),
                                               edges: [PipelineGraph.Edge(from: issue, to: "c", kind: .child)],
                                               rooted: true)
                  && !PipelineView.canFracture(at(.human), edges: [], rooted: false))
        check("Start fix: a writable candidate issue only",
              PipelineView.canStartFix(at(.candidate)) && !PipelineView.canStartFix(at(.human))
                  && !PipelineView.canStartFix(at(.candidate, writable: false))
                  && !PipelineView.canStartFix(at(.candidate, .pr)))
        func acts(_ it: PipelineItem? = nil, badge: Store.PipelineBadge? = nil, enabled: Bool = true,
                  forcedRate: Bool = false, forcedFracture: Bool = false, forcedTakeover: Bool = false,
                  forcedRevoke: Bool = false, ban: String? = nil, banUnread: String? = nil,
                  applies: Bool = true, canStartFix: Bool = true) -> PipelineActions {
            PipelineActions(item: it ?? at(.candidate), badge: badge, enabled: enabled,
                            forcedRate: forcedRate, forcedFracture: forcedFracture, forcedTakeover: forcedTakeover,
                            forcedRevoke: forcedRevoke, ban: ban, banUnread: banUnread,
                            canRate: applies, canFracture: applies, canStartFix: canStartFix,
                            fixUnknown: "its fix is unknown")
        }
        // A hold's text turns nothing off; the core's refusals do.
        var held = at(.candidate)
        held.hold = "carries the label wip"
        var rateRefused = held
        rateRefused.rateRefused = "it carries the label wip"
        var splitRefused = at(.candidate)
        splitRefused.hold = "it is tracked on GitHub as o/r#7"
        splitRefused.fractureRefused = "it is tracked on GitHub as o/r#7"
        var bothRefused = rateRefused
        bothRefused.fractureRefused = "it carries the label wip"
        let unreadBans = "The prompt-injection ban list could not be read"
        let stops: [(String, PipelineActions, [Bool])] = [
            ("nothing", acts(), [true, true, true]),
            ("the pipeline off", acts(enabled: false), [false, false, false]),
            ("a rate asked", acts(forcedRate: true), [false, true, true]),
            ("a split asked", acts(forcedFracture: true), [true, false, false]),
            ("work on it", acts(badge: .queued), [true, false, false]),
            ("a ban", acts(ban: "@mallory is on the prompt-injection ban list"), [true, true, false]),
            ("the ban list unread", acts(ban: unreadBans, banUnread: unreadBans), [false, false, false]),
            ("a hold alone", acts(held), [true, true, true]),
            ("a rate refused", acts(rateRefused), [false, true, true]),
            ("a split refused", acts(splitRefused), [true, false, true]),
            ("its fix unknown", acts(canStartFix: false), [true, true, false]),
            ("a revoke asked", acts(forcedRevoke: true), [true, true, false]),
        ]
        let wrong = stops.filter { [$0.1.rateEnabled, $0.1.fractureEnabled, $0.1.fixEnabled] != $0.2 }.map(\.0)
        check("Rate now, Fracture and Start fix: each off only for what stops it"
                  + (wrong.isEmpty ? "" : " - wrong for \(wrong)"), wrong.isEmpty)
        let onBan = acts(bothRefused, ban: unreadBans, banUnread: unreadBans, canStartFix: false)
        let refused = acts(bothRefused, ban: "@mallory is on the prompt-injection ban list", canStartFix: false)
        check("…each tooltip saying why: an unread ban list first, then the core's refusal",
              [onBan.rateTip, onBan.fractureTip, onBan.fixTip] == Array(repeating: unreadBans, count: 3)
                  && [refused.rateTip, refused.fractureTip, refused.fixTip]
                      == ["it carries the label wip", "it carries the label wip",
                          "@mallory is on the prompt-injection ban list"]
                  && acts(splitRefused).fractureTip == "it is tracked on GitHub as o/r#7"
                  && [acts().rateTip, acts().fractureTip, acts().fixTip]
                      == ["Queue its rating from a sync started now, past the ones a sync asks for itself",
                          "Split it into low-complexity child issues in a sync started now",
                          "Queue its fix now, past its retry backoff"])
        check("Authorize takeover: a writable open item, not taken over, unrated or a person's",
              PipelineStage.allCases.filter { PipelineView.canTakeOver(at($0)) } == [.unrated, .human]
                  && PipelineStage.allCases.filter { PipelineView.canTakeOver(at($0, .pr, state: "draft")) }
                      == [.unrated, .human]
                  && !PipelineView.canTakeOver(at(.human, writable: false))
                  && !PipelineView.canTakeOver(at(.human, state: "closed"))
                  && !PipelineView.canTakeOver(at(.unrated, .pr, state: "merged"))
                  && !PipelineView.canTakeOver(at(.human, takenOver: true)))
        var takeoverRefused = at(.human)
        takeoverRefused.takeoverRefused = "an open PR fixes it"
        human = at(.human)
        taken = at(.candidate, takenOver: true)
        var heldHuman = human
        heldHuman.hold = "carries the label wip"
        let takeoverStops: [(String, PipelineActions, [Bool])] = [
            ("nothing", acts(human), [true, false]),
            ("the pipeline off", acts(human, enabled: false), [false, false]),
            ("a takeover asked", acts(human, forcedTakeover: true), [false, true]),
            ("a revoke asked", acts(human, forcedRevoke: true), [true, false]),
            ("a ban", acts(human, ban: "@mallory is on the prompt-injection ban list"), [true, false]),
            ("the ban list unread", acts(human, ban: unreadBans, banUnread: unreadBans), [false, false]),
            ("a hold alone", acts(heldHuman), [true, false]),
            ("a takeover refused", acts(takeoverRefused), [false, false]),
            ("taken over", acts(taken), [false, true]),
            ("taken over, the pipeline off", acts(taken, enabled: false), [false, false]),
            ("taken over, a revoke asked", acts(taken, forcedRevoke: true), [false, false]),
            ("taken over, the ban list unread", acts(taken, ban: unreadBans, banUnread: unreadBans), [false, true]),
        ]
        let wrongTakeover = takeoverStops.filter { [$0.1.takeoverEnabled, $0.1.revokeEnabled] != $0.2 }.map(\.0)
        check("Authorize and Revoke takeover: each on only where it applies and nothing stops it"
                  + (wrongTakeover.isEmpty ? "" : " - wrong for \(wrongTakeover)"), wrongTakeover.isEmpty)
        check("…each tooltip saying why: an unread ban list first, then the core's refusal, else what it does",
              acts(takeoverRefused, ban: unreadBans, banUnread: unreadBans).takeoverTip == unreadBans
                  && acts(takeoverRefused).takeoverTip == "an open PR fixes it"
                  && acts(human).takeoverTip
                      == "Hand it to Diplomat in a sync started now: a fix candidate whatever its rating or triage"
                  && acts(at(.human, .pr)).takeoverTip
                      == "Hand it to Diplomat in a sync started now: reviewed until clean and merged, whatever its rating or diff floor"
                  && acts(taken).revokeTip == "Take it back from Diplomat in a sync started now"
                  && acts(at(.fastTrack, .pr, takenOver: true)).revokeTip
                      == "Take it back from Diplomat in a sync started now: off the fast track")
        check("Revoke takeover withdraws a takeover asked that no sync has taken over yet",
              [acts(human, forcedTakeover: true).revokeTip, acts(human, forcedRevoke: true).revokeTip]
                  == Array(repeating: "Withdraw the takeover asked, before or during its sync", count: 2))
        let none = PipelineActions(item: nil)
        check("no card selected: every action off, saying to pick one",
              ![none.rateEnabled, none.fractureEnabled, none.fixEnabled, none.takeoverEnabled, none.revokeEnabled]
                  .contains(true)
                  && Set([none.rateTip, none.fractureTip, none.fixTip, none.takeoverTip, none.revokeTip])
                      == [PipelineActions.selectFirst])
        let shut = acts(at(.merged, .pr, writable: false, state: "merged"), applies: false, canStartFix: false)
        check("an action that does not apply to the card: off, saying what it is for",
              ![shut.rateEnabled, shut.fractureEnabled, shut.fixEnabled, shut.takeoverEnabled, shut.revokeEnabled]
                  .contains(true)
                  && [shut.rateTip, shut.fractureTip, shut.fixTip, shut.takeoverTip, shut.revokeTip]
                      == ["Only for your open PR, or an open issue whose code a sync can read",
                          "Only for an open issue Diplomat may write to, not split or being fixed, whose code a sync can read",
                          "Only for a candidate issue Diplomat may write to",
                          "Only for an open item Diplomat may write to, unrated or left to a person",
                          "Only for an item taken over, or whose takeover is asked"]
                  && acts(taken).takeoverTip == "It is taken over")
        off = acts(enabled: false)
        check("…and one that does, with the pipeline off: off, saying so",
              [off.rateTip, off.fractureTip, off.fixTip, acts(human, enabled: false).takeoverTip,
               acts(taken, enabled: false).revokeTip] == Array(repeating: "The pipeline is off", count: 5))
        check("Fracture and Start fix off for work on the card, or a split or revoke asked: each saying so",
              [acts(badge: .agent).fractureTip, acts(badge: .queued).fixTip, acts(forcedFracture: true).fixTip,
               acts(forcedRevoke: true).fixTip]
                  == ["An agent is on it", "Its work is queued", "A split is asked for it", "A revoke is asked for it"])

        print("\npipeline: several cards' actions")
        let asked = acts(human, forcedTakeover: true)
        let group = PipelineGroupActions(each: [acts(human), asked, shut])
        let takeover = group.pick(.takeover)
        check("each acts on every card it is on for, and says on how many",
              takeover.items == [human] && takeover.text == "Authorize takeover · 1")
        check("…its tooltip what it does, then why it skips the rest, alike ones counted together",
              takeover.tip == "1 of 3: Hand it to Diplomat in a sync started now: a fix candidate whatever its rating or triage\n"
                  + "1 skipped: already asked\n"
                  + "1 skipped: Only for an open item Diplomat may write to, unrated or left to a person")
        let nowhere = PipelineGroupActions(each: [shut, shut]).pick(.rate)
        check("one on for none: off, its tooltip why, counted",
              nowhere.items.isEmpty && nowhere.text == "Rate now"
                  && nowhere.tip == "2 skipped: Only for your open PR, or an open issue whose code a sync can read")
        let allAsked = PipelineGroupActions(each: [acts(human, forcedTakeover: true), asked, shut]).pick(.takeover)
        check("…asked already for every card it applies to: saying so",
              allAsked.items.isEmpty && allAsked.text == "Takeover asked")
        check("…not where it is asked for only some",
              PipelineGroupActions(each: [acts(human, enabled: false), asked]).pick(.takeover).text == "Authorize takeover")
        let open = PipelineGroupActions(each: [acts(human), shut]).pick(.open)
        check("Open: every card", open.items.count == 2 && open.text == "Open · 2"
                  && open.tip == "Opens all 2 in the browser")
        var pressed: [(PipelineAction, [PipelineItem])] = []
        var both = PipelineGroupActions(each: [acts(human), acts(at(.candidate)), shut])
        both.act = { pressed.append(($0, $1)) }
        let rate = both.pick(.rate)
        both.act(.rate, rate.items)
        check("Rate now: once, with every card it is on for",
              rate.text == "Rate now · 2" && pressed.count == 1 && pressed[0].1.map(\.id) == [issue, issue])
        let fixed = at(.candidate)
        var unfixed = fixed
        unfixed.label = "#7"
        check("Start fix: one card's answer as it is, several a line each by label",
              PipelineView.fixErrors([(fixed, "An agent is already fixing it")]) == "An agent is already fixing it"
                  && PipelineView.fixErrors([(fixed, nil), (unfixed, "Its fix is already queued")])
                      == "#7: Its fix is already queued"
                  && PipelineView.fixErrors([(fixed, nil), (unfixed, nil)]) == nil)
    }

    func severalCards() {
        print("\npipeline: picking several cards")
        let order = (1...5).map(gh)
        var s = PipelineSelection()
        s.click(gh(2), .plain, order: order)
        check("a click picks its card alone, ranges running from it", s == PipelineSelection(ids: [gh(2)], anchor: gh(2)))
        s.click(gh(4), .toggle, order: order)
        check("a ⌘-click adds a card, ranges running from it", s.ids == [gh(2), gh(4)] && s.anchor == gh(4))
        s.click(gh(2), .toggle, order: order)
        check("…and drops one picked", s.ids == [gh(4)] && s.anchor == gh(2))
        s.click(gh(5), .range, order: order)
        check("a ⇧-click adds the run from the last one clicked to it, keeping where runs start",
              s.ids == Set([2, 3, 4, 5].map(gh)) && s.anchor == gh(2))
        var up = PipelineSelection(ids: [gh(5)], anchor: gh(4))
        up.click(gh(1), .range, order: order)
        check("…upward too, keeping what was picked", up.ids == Set(order) && up.anchor == gh(4))
        var fresh = PipelineSelection()
        fresh.click(gh(3), .range, order: order)
        var gone = PipelineSelection(ids: [gh(1)], anchor: gh(9))
        gone.click(gh(3), .range, order: order)
        check("…with no run start shown, it adds its own card and runs from it",
              fresh == PipelineSelection(ids: [gh(3)], anchor: gh(3)) && gone == PipelineSelection(ids: [gh(1), gh(3)], anchor: gh(3)))
        up.click(gh(3), .plain, order: order)
        check("a plain click among several picks its card alone", up == PipelineSelection(ids: [gh(3)], anchor: gh(3)))
        var kept = PipelineSelection(ids: [gh(1), gh(2)], anchor: gh(2))
        kept.keep([gh(1)])
        check("a card gone from the sync leaves the pick, and as the run start", kept == PipelineSelection(ids: [gh(1)]))

        let grid = graph([(gh(1), 0, 0), (gh(2), 1, 0), (gh(3), 0, 1), (gh(4), 1, 1), (gh(5), 2, 3)], [])
        let f = Dictionary(uniqueKeysWithValues: grid.cards.map { ($0.item.id, $0.frame) })
        func between(_ a: CGRect, _ b: CGRect) -> CGRect {
            CGRect(x: a.midX, y: a.midY, width: b.midX - a.midX, height: b.midY - a.midY)
        }
        check("a band takes each card it touches, in reading order",
              grid.hits(between(f[gh(4)]!, f[gh(1)]!).standardized) == [gh(1), gh(2), gh(3), gh(4)]
                  && grid.hits(CGRect(x: f[gh(1)]!.maxX + 1, y: f[gh(1)]!.minY, width: 5, height: 300)).isEmpty)
        let listed = PipelineTickResult(at: Date(), items: [5, 9, 2, 3, 1].map { item(gh($0), .issue, author: "bob") })
        check("the cards picked are listed in reading order, any the graph does not show last",
              PipelineView.chosen(listed, grid, PipelineSelection(ids: Set([1, 3, 5, 9].map(gh)))).map(\.id)
                  == [1, 3, 5, 9].map(gh))

        check("a wheel notch zooms by 10%, from 30% to 200%",
              abs(PipelineZoom.zoomed(1, notches: 1) - 1.1) < 1e-9 && abs(PipelineZoom.zoomed(1.1, notches: -1) - 1) < 1e-9
                  && PipelineZoom.zoomed(1, notches: 100) == 2 && PipelineZoom.zoomed(1, notches: -100) == 0.3)
        check("a card whole from 80%, without its title from 50%, its stage alone below",
              [2, 0.8, 0.79, 0.5, 0.49, 0.3].map(PipelineZoom.detail) == [.full, .full, .compact, .compact, .glance, .glance])
        check("its chips keep their size on screen zoomed out, as far as its room lets them, and grow with it zoomed in",
              [2, 0.8, 0.6, 0.5, 0.45, 0.3].map(PipelineZoom.pillScale) == [1, 1, 1 / 0.6, 1.8, 1 / 0.45, 2.4])
        let steps = PipelineZoom.steps(1.8, down: 1)
        check("a line too wide for its card shrinks ×0.85 a step, no further than its least",
              steps.count == 5 && zip(steps, [1.8, 1.53, 1.3005, 1.105425, 1]).allSatisfy { abs($0 - $1) < 1e-9 }
                  && PipelineZoom.steps(1, down: 1) == [1])
        let step = pow(1.05, -18.0)
        check("a card's chips and lines grow by 1 / zoom in 5% steps, set again only past one",
              PipelineZoom.grow(2) == 1 && PipelineZoom.grow(1) == 1
                  && abs(PipelineZoom.grow(step) - 1 / step) < 1e-9
                  && PipelineZoom.grow(step * 0.99) == PipelineZoom.grow(step * 1.01)
                  && PipelineZoom.grow(step * 1.03) < PipelineZoom.grow(step))
        check("a card's queue badge is looked up by its item's id",
              PipelineView.badges(grid, [Store.pipelineIdentity(gh(2)): .agent]) == [gh(2): .agent]
                  && PipelineView.badges(grid, [:]).isEmpty)

        let model = PipelineGraphModel()
        model.room = CGSize(width: 300, height: 200)
        let point = CGPoint(x: 120, y: 70)
        let under = model.graphPoint(point)
        model.zoom(to: 1.5, at: point, grid)
        let still = model.graphPoint(point)
        check("a zoom keeps the graph's point under the pointer where it is",
              model.zoom == 1.5 && hypot(still.x - under.x, still.y - under.y) < 1e-9)
        model.zoom(to: 0.3, at: point, grid)
        check("…and a graph smaller than its room sits at its top-left", model.pan == .zero)
        model.reset()
        model.drag(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 90, y: 80), band: false, ended: false, grid)
        model.drag(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 80, y: 60), band: false, ended: true, grid)
        check("a drag pans with the pointer", model.pan == CGPoint(x: -20, y: -40))
        model.drag(from: .zero, to: CGPoint(x: 9_999, y: 9_999), band: false, ended: true, grid)
        check("…never past the graph's top-left", model.pan == .zero)
        model.drag(from: .zero, to: CGPoint(x: -9_999, y: -9_999), band: false, ended: true, grid)
        check("…nor its bottom-right",
              model.pan == CGPoint(x: model.room.width - grid.size.width, y: model.room.height - grid.size.height))
        model.reset()
        model.reveal(gh(1), in: grid)
        check("an arrow's card in view stays put", model.pan == .zero)
        model.reveal(gh(3), in: grid)
        let three = f[gh(3)]!.offsetBy(dx: model.pan.x, dy: model.pan.y)
        check("…one out of view is panned to, with room around it",
              model.pan.x == 0 && abs(three.maxY + PipelineView.scrollMargin - model.room.height) < 1e-9)
        model.reveal(gh(5), in: grid)
        check("…at the graph's far corner, as far as it goes",
              CGRect(origin: .zero, size: model.room).contains(f[gh(5)]!.offsetBy(dx: model.pan.x, dy: model.pan.y))
                  && model.pan == CGPoint(x: model.room.width - grid.size.width, y: model.room.height - grid.size.height))
        model.reset()
        check("the graph is drawn as far as its room shows it", model.shown(grid) == CGRect(x: 0, y: 0, width: 300, height: 200))
        model.zoom(to: 2, at: .zero, grid)
        model.drag(from: .zero, to: CGPoint(x: -100, y: -50), band: false, ended: true, grid)
        check("…zoomed and panned, as the graph's unzoomed points", model.shown(grid) == CGRect(x: 50, y: 25, width: 150, height: 100))
        model.room = .zero
        check("…whole until the room is known", model.shown(grid) == CGRect(origin: .zero, size: grid.size))
        model.room = CGSize(width: 300, height: 200)
        model.reset()
        model.selection = PipelineSelection(ids: [gh(5)], anchor: gh(5))
        let a = CGPoint(x: f[gh(1)]!.midX, y: f[gh(1)]!.midY), b = CGPoint(x: f[gh(4)]!.midX, y: f[gh(4)]!.midY)
        model.drag(from: a, to: b, band: true, ended: false, grid)
        check("a ⇧-drag draws its band, the pick waiting for its end",
              model.band == between(f[gh(1)]!, f[gh(4)]!) && model.selection.ids == [gh(5)] && model.pan == .zero)
        model.drag(from: a, to: b, band: true, ended: true, grid)
        check("…then adds each card it touched", model.band == nil
                  && model.selection == PipelineSelection(ids: Set([1, 2, 3, 4, 5].map(gh)), anchor: gh(5)))
        let gap = CGPoint(x: f[gh(1)]!.maxX + 2, y: f[gh(1)]!.midY)
        model.click(at: gap, .toggle, grid)
        model.click(at: gap, .range, grid)
        check("a ⌘- or ⇧-click between cards keeps the pick", model.selection.ids.count == 5)
        model.click(at: gap, .plain, grid)
        check("…a plain one picks none", model.selection == PipelineSelection())
        model.zoom(to: 0.5, at: .zero, grid)
        model.click(at: CGPoint(x: f[gh(4)]!.midX * 0.5, y: f[gh(4)]!.midY * 0.5), .plain, grid)
        check("a click picks the card drawn under it, whatever the zoom", model.selection.ids == [gh(4)])
        model.zoom(to: 1.7, at: CGPoint(x: 200, y: 150), grid)
        model.reset()
        check("the zoom chip's reset: 100%, the graph's top-left in view", model.zoom == 1 && model.pan == .zero)
        var gesture = false
        func owns(_ over: Bool, _ phase: NSEvent.Phase = [], _ momentum: NSEvent.Phase = []) -> Bool {
            PipelineMouseView.owns(over: over, phase: phase, momentum: momentum, gestureOver: &gesture)
        }
        check("a wheel's scroll is the graph's over it alone", owns(true) && !owns(false))
        check("a trackpad scroll begun over the graph is its own to the end, off it, coasting too",
              owns(true, .began) && owns(false, .changed) && owns(false, .ended) && owns(false, [], .changed))
        check("…one begun beside it is not, over it", !owns(false, .mayBegin) && !owns(true, .changed) && !owns(true, [], .changed))
    }

    func graph(_ cells: [(String, Int, Int)], _ edges: [(String, String, PipelineGraph.EdgeKind)])
        -> PipelineLayout {
        PipelineLayout.make(PipelineTickResult(
            at: Date(), items: cells.map { item($0.0, .issue, author: "bob") },
            graph: PipelineGraph(nodes: cells.map { PipelineGraph.Node(id: $0.0, column: $0.1, row: $0.2) },
                                 edges: edges.map { PipelineGraph.Edge(from: $0.0, to: $0.1, kind: $0.2) })),
            lane: nil)
    }

    func gh(_ n: Int) -> String { "https://github.com/o/r/issues/\(n)" }

    func name(_ id: String) -> String { String(id.split(separator: "/").last ?? "") }

    func connectors() {
        print("\npipeline: connectors")
        let eng10 = "https://linear.app/o/issue/ENG-10"
        // One row, as the core lays them out when #11 is newer than #12.
        let stack = graph([(eng10, 0, 0), (gh(11), 1, 0), (gh(12), 2, 0)],
                          [(eng10, gh(11), .fixes), (eng10, gh(12), .fixes), (gh(11), gh(12), .stacked)])
        let closes = graph([(gh(30), 0, 0), (gh(31), 1, 0), (gh(34), 2, 0)],
                           [(gh(30), gh(31), .child), (gh(31), gh(34), .fixes), (gh(30), gh(34), .fixes)])
        let children = (101...106).map(gh)
        let fan = graph([(gh(100), 0, 0)] + children.enumerated().map { ($1, 1, $0) },
                        children.map { (gh(100), $0, .child) })
        let cycle = graph([(gh(60), 0, 0), (gh(61), 1, 0)],
                          [(gh(60), gh(61), .stacked), (gh(61), gh(60), .stacked)])
        func samples(_ link: PipelineLayout.Link) -> [CGPoint] {
            func at(_ polygon: [CGPoint], _ t: CGFloat) -> CGPoint {
                polygon.count == 1 ? polygon[0] : at(zip(polygon, polygon.dropFirst()).map {
                    CGPoint(x: $0.x + ($1.x - $0.x) * t, y: $0.y + ($1.y - $0.y) * t)
                }, t)
            }
            var points: [CGPoint] = []
            link.path.forEach { element in
                let from = points.last ?? .zero
                let polygon: [CGPoint]
                switch element {
                case .move(let p): points.append(p); return
                case .line(let p): polygon = [from, p]
                case .quadCurve(let p, let c): polygon = [from, c, p]
                case .curve(let p, let c1, let c2): polygon = [from, c1, c2, p]
                case .closeSubpath: return
                }
                points += (1...200).map { at(polygon, CGFloat($0) / 200) }
            }
            return points
        }
        /// Each connector inside a card other than its two (1pt clear of it), inside one of its
        /// own past the side it meets, or off the canvas; each into the next column out of the
        /// gutter between.
        func astray(_ layout: PipelineLayout) -> [String] {
            let frames = Dictionary(uniqueKeysWithValues: layout.cards.map { ($0.item.id, $0.frame) })
            return layout.links.flatMap { link -> [String] in
                let points = samples(link), a = frames[link.edge.from]!, b = frames[link.edge.to]!
                let what = "\(name(link.edge.from)) → \(name(link.edge.to))"
                var bad = layout.cards.compactMap { card -> String? in
                    let own = card.item.id == link.edge.from || card.item.id == link.edge.to
                    let box = card.frame.insetBy(dx: own ? 0.5 : -1, dy: own ? 0.5 : -1)
                    return points.contains { box.contains($0) } ? "\(what) under \(name(card.item.id))" : nil
                }
                if !points.allSatisfy({ CGRect(origin: .zero, size: layout.size).contains($0) }) {
                    bad.append("\(what) off the canvas")
                }
                if abs(b.minX - a.maxX - PipelineLayout.columnGap) < 0.5,
                   !points.allSatisfy({ $0.x >= a.maxX - 0.01 && $0.x <= b.minX + 0.01 }) {
                    bad.append("\(what) out of its gutter")
                }
                return bad
            }
        }
        func clear(_ name: String, _ layout: PipelineLayout, edges: Int) {
            let bad = astray(layout)
            check(name, layout.links.count == edges && bad.isEmpty)
            if !bad.isEmpty { print("  " + bad.joined(separator: "; ")) }
        }
        clear("ENG-10 fixed by #11 and by #12 stacked on it, one row: through gutters and gaps only", stack, edges: 3)
        clear("#34 closing #30 and its child #31, one row: through gutters and gaps only", closes, edges: 3)
        clear("#100's six children: through their gutter only", fan, edges: 6)
        clear("#60 and #61 stacked on each other: the edge back round through the outer gutters", cycle, edges: 2)
        let cards = fan.cards.map(\.frame).reduce(CGRect.null) { $0.union($1) }, pad = PipelineLayout.inset
        check("no connector round the outer cards: the canvas is the cards and an inset round them",
              CGRect(origin: .zero, size: fan.size) == cards.insetBy(dx: -pad, dy: -pad))
        func port(_ layout: PipelineLayout, _ from: String, _ to: String, end: Bool) -> CGFloat {
            layout.links.first { $0.edge.from == from && $0.edge.to == to }
                .flatMap { end ? samples($0).last?.y : samples($0).first?.y } ?? .nan
        }
        let out100 = children.map { port(fan, gh(100), $0, end: false) }
        check("connectors sharing a side meet it apart, in the order they head off to or come in from",
              zip(out100, out100.dropFirst()).allSatisfy { $1 - $0 >= 10 }
                  && port(stack, gh(11), gh(12), end: true) + 10 <= port(stack, eng10, gh(12), end: true))
    }

    func arrowKeys() {
        print("\npipeline: arrow keys")
        let grid = graph([(gh(1), 0, 0), (gh(2), 1, 0), (gh(3), 2, 0), (gh(4), 0, 1), (gh(5), 1, 1),
                          (gh(6), 1, 2), (gh(7), 0, 3), (gh(8), 0, 4), (gh(9), 1, 4)],
                         [(gh(1), gh(2), .fixes), (gh(2), gh(3), .stacked), (gh(1), gh(3), .fixes),
                          (gh(4), gh(5), .child), (gh(4), gh(6), .child), (gh(8), gh(9), .fixes)])
        var at: String?
        let walked = [(1, 0), (1, 0), (1, 0), (1, 0), (0, 1), (0, 1), (-1, 0), (0, -1), (0, 1), (0, 1),
                      (0, 1), (0, 1), (1, 0), (0, 1), (0, -1), (-1, 0)].map { dx, dy in
            at = grid.step(from: at, dx: dx, dy: dy)
            return name(at ?? "")
        }
        let walk = ["1", "2", "3", "3", "5", "6", "4", "1", "4", "6", "7", "8", "9", "9", "7", "7"]
        check("each arrow to the nearest row that way, then the nearest column; past an edge, nowhere",
              walked == walk)
        if walked != walk { print("  walked \(walked)") }
        check("a selection off the graph starts at its first card; an empty graph has none",
              grid.step(from: gh(99), dx: 0, dy: -1) == gh(1) && PipelineLayout().step(from: gh(1), dx: 1, dy: 0) == nil)
    }

    func identity() {
        print("\npipeline: identity")
        check("a Linear link by its identifier, a GitHub one by its item key, anything else as it is",
              Store.pipelineIdentity(linear) == "linear:ENG-90010"
                  && Store.pipelineIdentity(issue) == "o/r#90010"
                  && Store.pipelineIdentity("https://example.com/x") == "https://example.com/x")
    }

    func controlJson() async {
        print("\npipeline: control.json")
        let control = PipelineLog.dir.appendingPathComponent("control.json")
        func switches() -> NSDictionary? {
            (try? Data(contentsOf: control)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? NSDictionary }
        }
        try? FileManager.default.createDirectory(at: PipelineLog.dir, withIntermediateDirectories: true)
        chmod(PipelineLog.dir.path, 0o755)
        store.pipelineMerge = false
        check("a switch writes every switch as it stands, the mirror and fix scopes by name, and the limits, "
                  + "none set; no roots while every root is on",
              switches() == ["enabled": true, "rate": true, "mirrorGitHub": true, "mirrorLinear": false,
                             "mirrorGitLab": true, "mirrorScope": "mine", "fix": true, "fixScope": "contributors",
                             "fastTrack": true, "merge": false, "fracture": false,
                             "limits": NSDictionary()] as NSDictionary)
        store.pipelineMirrorGitLab = false
        check("…Mirror ratings to GitLab among them", switches()?["mirrorGitLab"] as? Bool == false)
        store.pipelineFixScope = .mine
        check("…and whose issues Open fix PRs takes in", switches()?["fixScope"] as? String == "mine")
        store.pipelineFixScope = .contributors
        store.pipelineRoots = ["x/gone", "o/r"]
        check("a root switched off writes the roots stored, sorted, which leave it out",
              switches()?["roots"] as? [String] == ["o/r", "x/gone"]
                  && PipelineControl.read().map { $0.on("O/R") && !$0.on("gitlab.com/g/third") } == true)
        store.pipelineRoots = nil
        check("…and none while pipelineRoots is unset", switches().map { $0["roots"] == nil } == true)
        store.pipelineMirrorGitLab = true
        store.pipelineLimits = ["o/r": PipelineRating(risk: .low, complexity: .medium),
                                "gitlab.com/g/third": PipelineRating(risk: .medium, complexity: .low)]
        check("a limit set writes each by its root's key",
              switches()?["limits"] as? [String: [String: String]] == ["o/r": ["risk": "low", "complexity": "medium"],
                                                                      "gitlab.com/g/third": ["risk": "medium", "complexity": "low"]]
                  && switches()?["merge"] as? Bool == false)
        store.pipelineLimits = [:]
        func mode(_ url: URL) -> Int? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
        }
        let beside = (try? FileManager.default.contentsOfDirectory(atPath: PipelineLog.dir.path)) ?? []
        check("…owner-only in a folder made owner-only, replaced whole",
              mode(control) == 0o600 && mode(PipelineLog.dir) == 0o700 && !beside.contains { $0.hasPrefix("control.json.") })
        try? FileManager.default.removeItem(at: control)
        var handed: NSDictionary?
        Store.pipelineTickOverride = { _ in
            handed = switches()
            return self.result([])
        }
        await store.runPipelineSyncOnce()
        check("…and a sync writes it before it runs",
              handed?["merge"] as? Bool == false && handed?["enabled"] as? Bool == true)
        store.pipelineMerge = true
    }

    func fixScope() async {
        print("\npipeline: whose issues Open fix PRs takes in")
        var asked = 0
        Store.pipelineSwitchedProbe = { asked += 1 }
        store.pipelineFixScope = .mine
        store.pipelineFixScope = .all
        store.pipelineFixScope = .contributors
        store.pipelineFixScope = .contributors
        Store.pipelineSwitchedProbe = nil
        check("each change syncs at once, narrowing or widening, and setting the one it holds does not", asked == 3)
        clearQueue()
        store.savePipelineAttempts([:])
        let mine = PipelineEffect.fixIssue(repo: "o/r", number: 90015, url: "https://github.com/o/r/issues/90015",
                                           author: "latekvo")
        await store.applyPipeline(result([fix, mine]), now: now)
        ticks = []
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            return self.result(settings.fixScope == .mine ? [mine] : [self.fix, mine])
        }
        store.pipelineFixScope = .mine
        await store.runPipelineSyncOnce()
        check("…which is handed the new one, and whose result withdraws the fixes it leaves out",
              ticks.map(\.fixScope) == [.mine] && ids() == ["issues:o/r#90015"])
        store.pipelineFixScope = .contributors
        Store.pipelineTickOverride = nil
        clearQueue()
        store.savePipelineAttempts([:])
    }

    func fixScopeHolds() async {
        print("\npipeline: a change of whose issues holds the fixes queued till a sync begun since")
        store.pipelineFastTrack = true
        store.pipelineFixScope = .all
        let mine = PipelineEffect.fixIssue(repo: "o/r", number: 90015, url: "https://github.com/o/r/issues/90015",
                                           author: "latekvo")
        let mineKey = "issues:o/r#90015"
        func byHand(_ number: Int) -> Store.RequestedWork {
            var ask = store.pipelineAsk(.fixIssue(repo: "o/r", number: number,
                                                  url: "https://github.com/o/r/issues/\(number)", author: "carol"))!
            ask.byHand = true
            return ask
        }
        let hand = byHand(90016), later = byHand(90017)
        let drained = { Set(self.store.drainableTasks.map(\.id)) }
        await store.applyPipeline(result([fix, mine, review]), now: now)
        store.requestOne(hand)
        let before = drained()
        store.pipelineFixScope = .mine
        check("narrowed: each fix a sync queued waits, Start fix's and a review do not",
              before == [fixKey, mineKey, reviewKey, hand.key] && drained() == [reviewKey, hand.key])
        store.requestOne(later)
        check("…and so does each pipeline ask queued after it, Start fix's too", !drained().contains(later.key))
        Store.pipelineTickOverride = { settings in
            PipelineTickResult(at: Date(), items: self.items,
                               effects: (settings.fixScope == .mine ? [] : [self.fix]) + [mine, self.review],
                               fixable: [hand.url, later.url])
        }
        await store.runPipelineSyncOnce()
        check("…till a sync begun since withdraws the fixes it leaves out and lets the rest start",
              Set(ids()) == [mineKey, reviewKey, hand.key, later.key] && drained() == Set(ids()))
        store.pipelineFixScope = .mine
        check("…and setting the one it holds holds none", drained() == Set(ids()))
        store.pipelineCut(master: true)
        store.pipelineFixScope = .all
        check("…and a change keeps each ask waiting that waited already", !drained().contains(reviewKey))

        // What the live app's `runPipelineSyncOnce` does when a change asks for a sync during one.
        Store.pipelineSwitchedProbe = { if self.store.pipelineSyncing { self.store.pipelineSyncAgain = true } }
        clearQueue()
        store.savePipelineAttempts([:])
        store.pipelineFixScope = .all
        await store.applyPipeline(result([]), now: now)
        ticks = []
        var heldThen: Bool?
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            if self.ticks.count == 1 {
                self.store.pipelineFixScope = .mine
                return self.result([self.fix, mine])
            }
            heldThen = self.ids().contains(self.fixKey) && !drained().contains(self.fixKey)
            return self.result(settings.fixScope == .mine ? [mine] : [self.fix, mine])
        }
        await store.runPipelineSyncOnce()
        check("narrowed during a sync: a fix its result owes by the old scope waits for the next, which withdraws it",
              ticks.map(\.fixScope) == [.all, .mine] && heldThen == true && ids() == [mineKey]
                  && drained() == [mineKey])

        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix, mine]), now: now)
        store.pipelineFixScope = .mine
        ticks = []
        var keptThen: Set<String> = []
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            if self.ticks.count == 1 {
                self.store.pipelineFixScope = .all
                return self.result([mine])
            }
            keptThen = Set(self.ids())
            return self.result(settings.fixScope == .mine ? [mine] : [self.fix, mine])
        }
        await store.runPipelineSyncOnce()
        check("widened back during a sync: its result withdraws none the new scope owes, the next lets them start",
              ticks.map(\.fixScope) == [.mine, .all] && keptThen == [fixKey, mineKey]
                  && drained() == [fixKey, mineKey])
        Store.pipelineSwitchedProbe = nil
        Store.pipelineTickOverride = nil
        store.pipelineFixScope = .contributors
        clearQueue()
        store.savePipelineAttempts([:])
    }

    func ownAndOtherResults() async {
        print("\npipeline: a sync's own result, and another's")
        clearQueue()
        store.savePipelineAttempts([:])
        let waiting = PipelineSettings.Force(rate: [pr], takeover: [issue], revoke: [linear])
        store.pipelineForce = waiting
        if let asked = store.pipelineAsk(review) { store.requestOne(asked) }
        let reviewLine = line(reviewKey)
        // Another sync held the lock: the core answers the last result, dated before this one began.
        Store.pipelineTickOverride = { _ in PipelineTickResult(at: Date().addingTimeInterval(-60), items: self.items) }
        await store.runPipelineSyncOnce()
        check("a stale result retires no force and withdraws no ask",
              store.pipelineForce == waiting && ids() == [reviewKey])
        // Held before any sync had a result: the core answers one dated at the epoch.
        store.pipelineResult = nil
        Store.pipelineTickOverride = { _ in
            PipelineTickResult(at: Date(timeIntervalSince1970: 0), notices: ["another sync held it"], unread: ["o/r"])
        }
        await store.runPipelineSyncOnce()
        check("…nor one dated at the epoch, which is not shown either",
              store.pipelineForce == waiting && ids() == [reviewKey] && store.pipelineResult == nil)
        Store.pipelineTickOverride = { _ in self.result([]) }
        await store.runPipelineSyncOnce()
        check("…its own retires the forces it was handed and the asks it no longer owes",
              store.pipelineForce.isEmpty && ids().isEmpty && store.requestedWork.isEmpty)
        check("…which the feed says",
              feed("queue-drop").last == "panel \(reviewLine) - the pipeline no longer owes it, not run")
        if let asked = store.pipelineAsk(review) { store.requestOne(asked) }
        Store.pipelineTickOverride = { _ in
            self.store.pipelineEnabled = false
            return self.result([])
        }
        await store.runPipelineSyncOnce()
        store.pipelineEnabled = true
        check("a sync switched off midway, which emits nothing, withdraws nothing", ids() == [reviewKey])
        clearQueue()
        store.savePipelineAttempts([:])
        let resolved = store.roots
        let unhanded = PipelineEffect.fixIssue(repo: "o/else", number: 90021,
                                                url: "https://github.com/o/else/issues/90021", author: "bob")
        let glRated = PipelineEffect.rate(repo: "gitlab.com/g/third", number: 7,
                                          url: "https://gitlab.com/g/third/-/merge_requests/7", stamp: "s1",
                                          forced: false, author: "bob")
        let glRatedKey = "rate:gitlab.com/g/third!7"
        store.pinRoots(resolved + [PRRef.LocalRepo(owner: "o", repo: "else", path: scratch.path)])
        await store.applyPipeline(result([unhanded, review, glRated]))
        let glRatedQueued = ids().contains(glRatedKey)
        store.pinRoots(resolved, complete: false)
        Store.pipelineTickOverride = { _ in self.result([]) }
        var aged = store.loadPipelineAttempts()
        aged[unhanded.key]?.lastDispatchedAt = Date().addingTimeInterval(-2 * ReviewReconcile.retryMaxBackoff)
        store.savePipelineAttempts(aged)
        await store.runPipelineSyncOnce()
        check("a root whose path did not resolve keeps its asks, unread", ids() == ["issues:o/else#90021"])
        check("…a GitLab root's, handed by its key, judged in full: its rating no longer owed is withdrawn",
              glRatedQueued && !ids().contains(glRatedKey))
        check("…and its records past their backoff", store.loadPipelineAttempts()[unhanded.key] != nil)
        store.pinRoots(resolved)
        await store.runPipelineSyncOnce()
        check("…until a sync is handed every root",
              ids().isEmpty && store.loadPipelineAttempts()[unhanded.key] == nil)
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix, fixLinear, review]), now: now)
        let other = item("https://github.com/o/r/issues/90014", .issue, author: "bob")
        store.pipelineResult = PipelineTickResult(at: Date(), items: items + [other])
        let otherKey = "issues:o/r#90014"
        check("Start fix queues beside the sync's asks",
              store.startPipelineFix(other) == nil && ids().sorted() == [fixKey, linearKey, reviewKey, otherKey].sorted())
        ticks = []
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            return PipelineTickResult(at: Date(), items: self.items + [other], effects: [self.review], fixable: [other.id])
        }
        let dropsBefore = feed("queue-drop").count
        store.pipelineFix = false
        check("Open fix PRs off: the fixes the sync queued are withdrawn at once, no sync run, Start fix's kept",
              ids().sorted() == [otherKey, reviewKey].sorted() && ticks.isEmpty
                  && feed("queue-drop").count == dropsBefore + 2)
        await store.runPipelineSyncOnce()
        check("…and a sync keeps the Start fix while its issue is fixable", ids().sorted() == [otherKey, reviewKey].sorted())
        store.pipelineFastTrack = false
        check("Fast-track my PRs off: the review the sync queued is withdrawn at once", ids() == [otherKey])
        if let asked = store.pipelineAsk(fix) { store.requestOne(asked) }
        Store.pipelineTickOverride = { _ in
            PipelineTickResult(at: Date().addingTimeInterval(-60), items: self.items, unread: ["o/r"])
        }
        await store.runPipelineSyncOnce()
        check("a sync withdraws an ask whose switch is off, even with a stale result in an unread root",
              ids() == [otherKey])
        store.pipelineFix = true
        store.pipelineFastTrack = true
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix, review]), now: now)
        let order = ids()
        var contributors = IssueConfig(target: .contributors, me: "latekvo")
        contributors.home = store.roots[0]
        let sweptFix = Store.RequestedWork(number: 90010, url: issue, author: "bob",
                                           config: .issues(contributors.forIssue(90010)), repo: "o/r")
        let sweptReview = Store.RequestedWork(number: 90011, url: pr, author: "",
                                              config: .review(ReviewConfig(target: .specific, me: "latekvo",
                                                                           specificPR: "90011")), repo: "o/r")
        check("a sweep's fix and a sweep's review take the place of the pipeline's asks",
              store.requestOne(sweptFix) && store.requestOne(sweptReview) && ids() == order
                  && store.requestedWork == [sweptFix, sweptReview]
                  && store.queuedTasks.map(\.job.counter) == [nil, nil])
        await store.applyPipeline(result([fix, review]), now: now)
        check("…the pipeline, finding them queued, asks for no other", store.requestedWork == [sweptFix, sweptReview])
        store.pipelineEnabled = false
        check("…its master switch off pauses neither", Set(store.drainableTasks.map(\.id)) == Set(order))
        store.pipelineEnabled = true
        await store.applyPipeline(result([]), now: now)
        store.pipelineFix = false
        store.pipelineFastTrack = false
        check("…nor do a sync owing neither or its switches withdraw them", store.requestedWork == [sweptFix, sweptReview])
        store.pipelineFix = true
        store.pipelineFastTrack = true
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix]), now: now)
        if let task = store.queuedTasks.first { store.beginStarting(task) }
        check("one starting stays the pipeline's", !store.requestOne(sweptFix) && store.queuedTasks.isEmpty)
        store.endStarting(fixKey)
        clearQueue()
        store.savePipelineAttempts([:])
        /// `task` dispatched, with its run booked as `dispatchAgent` books it, and its agent's turn
        /// reported over.
        func report(_ task: Store.QueuedAgentTask?) {
            guard let task else { return check("a task to run", false) }
            store.recordQueuedAttempt(task)
            store.forgetRequested(task.id)
            store.dropQueuedTask(task.id)
            let run = AgentState.RunRecord(runID: "r-\(task.id)", dispatchedAt: now.timeIntervalSince1970,
                                           prNumber: task.job.prNumber, prURL: task.job.prURL ?? "",
                                           kind: task.job.kind, pipeline: task.job.counter == .pipeline)
            store.savePipelineAttempts(Store.pipelineConcluded(store.loadPipelineAttempts(), runs: [run], at: now))
        }
        for (effect, other) in [(review, sweptReview), (fix, sweptFix)] {
            await store.applyPipeline(result([effect]), now: now)
            store.requestOne(other)
            report(store.queuedTasks.first)
            let read = Store.pipelineQueued(store.requestedWork, attempts: store.loadPipelineAttempts()) == [effect.url]
            await store.applyPipeline(result([effect]), now: now)
            check("the run of an ask that took the pipeline's place answers none of its effects: "
                  + "it asks for its own, as a first attempt (\(other.key))",
                  store.queuedTasks.map(\.job.counter) == [.pipeline]
                      && store.loadPipelineAttempts()[effect.key]?.attempts == 1)
            check("…its item still the core's to read past its cap meanwhile (\(other.key))", read)
            clearQueue()
            store.savePipelineAttempts([:])
        }
        await store.applyPipeline(result([review]), now: now)
        store.requestOne(sweptReview)
        report(store.queuedTasks.first)
        await store.applyPipeline(result([pushed]), now: now.addingTimeInterval(60))
        let waited = store.queuedTasks.isEmpty
        await store.applyPipeline(result([pushed]), now: now.addingTimeInterval(ReviewReconcile.reRequestCooldown))
        check("…and a new head's waits the hour from when the pipeline's was queued",
              waited && store.queuedTasks.map(\.job.counter) == [.pipeline])
        clearQueue()
        store.savePipelineAttempts([:])
        for (effect, other) in [(review, sweptReview), (fix, sweptFix)] {
            await store.applyPipeline(result([effect]), now: now)
            store.requestOne(other)
            store.cancelRequestedWork(other.key)
            let open = store.loadPipelineAttempts()[effect.key].map { $0.concludedAt == nil } == true
            await store.applyPipeline(result([effect]), now: now)
            check("cancelling an ask that took the pipeline's place concludes none of its records: "
                  + "it asks for its own (\(other.key))", open && store.queuedTasks.map(\.job.counter) == [.pipeline])
            clearQueue()
            store.savePipelineAttempts([:])
        }
        let spread = [review.key: ReviewAttempt(requestedAt: "aaa111", lastDispatchedAt: now, attempts: 2),
                      "pipeline-review:https://github.com/O/R/pull/90011":
                          ReviewAttempt(requestedAt: "old", lastDispatchedAt: t0, attempts: 1, concludedAt: t0),
                      "pipeline-review:https://github.com/o/r/pull/90012":
                          ReviewAttempt(requestedAt: "x", lastDispatchedAt: now, attempts: 1),
                      "pipeline-fix:https://github.com/o/r/issues/90011":
                          ReviewAttempt(requestedAt: "fix", lastDispatchedAt: now, attempts: 1)]
        var zeroed = spread
        zeroed[review.key]?.attempts = 0
        let marked = Store.pipelinePreempted(spread, by: store.pipelineAsk(review).map { [$0] } ?? [])
        check("a takeover sets only its item's open record to no attempts", marked == zeroed)
        for (effect, other, off) in [(review, sweptReview, \Store.pipelineFastTrack), (fix, sweptFix, \Store.pipelineFix)] {
            await store.applyPipeline(result([effect]), now: now)
            if !store.requestedWork.isEmpty { store.requestedWork[0].offered = "task-1" }
            let taken = store.requestOne(other)
            store[keyPath: off] = false
            check("another ask takes the place of one the network carries, as of one whose run started here, "
                  + "and outlives a withdrawal; the network's run stays the pipeline's (\(other.key))",
                  taken && store.requestedWork == [other] && store.queuedTasks.map(\.job.counter) == [nil]
                      && store.loadPipelineAttempts()[effect.key]?.attempts == 1)
            store[keyPath: off] = true
            clearQueue()
            store.savePipelineAttempts([:])
        }
        for (effect, other, off) in [(review, sweptReview, \Store.pipelineFastTrack), (fix, sweptFix, \Store.pipelineFix)] {
            for gone in ["died", "switched off", "died, then a wizard's"] {
                await store.applyPipeline(result([effect]), now: now)
                if gone == "switched off" {
                    store[keyPath: off] = false
                    store[keyPath: off] = true
                } else if let own = store.queuedTasks.first {
                    store.recordQueuedAttempt(own)
                    store.forgetRequested(own.id)
                    store.dropQueuedTask(own.id)
                }
                if gone == "died, then a wizard's" {
                    let hand = AgentState.RunRecord(runID: "r-hand", dispatchedAt: now.timeIntervalSince1970,
                                                    prURL: effect.url, kind: other.config.action, source: "panel")
                    store.savePipelineAttempts(Store.pipelineConcluded(store.loadPipelineAttempts(),
                                                                       runs: [hand], at: now))
                } else {
                    store.requestOne(other)
                    report(store.queuedTasks.first)
                }
                await store.applyPipeline(result([effect]), now: now.addingTimeInterval(ReviewReconcile.retryMaxBackoff))
                check("with no ask of the pipeline's for it (\(gone), \(other.key)), another's run answers none of "
                      + "its records: it asks for its own", store.queuedTasks.map(\.job.counter) == [.pipeline])
                clearQueue()
                store.savePipelineAttempts([:])
            }
        }
        await store.applyPipeline(result([fix]), now: now)
        if let own = store.queuedTasks.first {
            store.recordQueuedAttempt(own)
            store.forgetRequested(own.id)
            store.dropQueuedTask(own.id)
            store.requestOne(sweptFix)
            report(store.queuedTasks.first)
            report(own)
        }
        await store.applyPipeline(result([fix]), now: now.addingTimeInterval(ReviewReconcile.retryMaxBackoff))
        check("another asker's fix started beside the pipeline's running one takes no ask's place: "
              + "a run concludes its record, and no third is asked for", store.queuedTasks.isEmpty)
        clearQueue()
        store.savePipelineAttempts([:])
        check("a result dated in the second its sync began is that sync's",
              Store.pipelineRan(PipelineTickResult(at: Date(timeIntervalSince1970: 100)),
                                started: Date(timeIntervalSince1970: 100.7))
                  && !Store.pipelineRan(PipelineTickResult(at: Date(timeIntervalSince1970: 99)),
                                        started: Date(timeIntervalSince1970: 100.2)))
    }

    func switchedBackOn() async {
        print("\npipeline: switched back on")
        await store.applyPipeline(result([fix, review]), now: now)
        store.pipelineEnabled = false
        store.pipelineEnabled = true
        check("on again: none of the asks queued before starts until a sync begun since is applied",
              store.drainableTasks.isEmpty && ids().count == 2)
        Store.pipelineTickOverride = { _ in PipelineTickResult(at: Date().addingTimeInterval(-60), items: self.items) }
        await store.runPipelineSyncOnce()
        check("…nor once the last result is answered again", store.drainableTasks.isEmpty && ids().count == 2)
        Store.pipelineTickOverride = { _ in
            self.store.pipelineEnabled = false
            self.store.pipelineEnabled = true
            return self.result([self.fix])
        }
        await store.runPipelineSyncOnce()
        check("…nor once one begun before it is, which withdraws nothing",
              store.drainableTasks.isEmpty && ids().sorted() == [fixKey, reviewKey].sorted())
        Store.pipelineTickOverride = { _ in self.result([self.fix]) }
        await store.runPipelineSyncOnce()
        check("…which withdraws what it no longer owes, then lets the rest start",
              ids() == [fixKey] && store.drainableTasks.map(\.id) == [fixKey])
        store.pipelineEnabled = false
        store.pipelineEnabled = true
        // `gh` names no login, so a poll stops at its viewer read: each one it logs is a poll.
        let pollLog = scratch.appendingPathComponent("polls.log"), pollGH = scratch.appendingPathComponent("gh-polls")
        try? "#!/bin/sh\ncase \"$*\" in *viewer*) echo poll >> '\(pollLog.path)';; esac\necho '{\"data\":{\"viewer\":{\"login\":\"\"}}}'\n"
            .write(to: pollGH, atomically: true, encoding: .utf8)
        chmod(pollGH.path, 0o755)
        let tripwire = ProcessInfo.processInfo.environment["DIPLOMAT_GH"]
        setenv("DIPLOMAT_GH", pollGH.path, 1)
        let login = store.usernameOverride, ghLogin = store.me
        store.usernameOverride = ""
        store.me = ""
        store.earlyPollFloor = 0
        store.pollsEarly = true
        /// The polls run so far, once one brought forward has started (well inside a second)
        /// and ended.
        func polls() async -> Int {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            while store.secondsUntilPoll(gap: 0) > 0 { try? await Task.sleep(nanoseconds: 50_000_000) }
            return ((try? String(contentsOf: pollLog, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        await store.applyPipeline(result([fix]), judged: false)
        let gated = await polls()
        await store.applyPipeline(result([fix]))
        let opened = await polls()
        await store.applyPipeline(result([fix]))
        let open = await polls()
        check("…and brings the poll that drains them forward, once", gated == 0 && opened == 1 && open == 1)
        store.pollsEarly = false
        store.usernameOverride = login
        store.me = ghLogin
        if let tripwire { setenv("DIPLOMAT_GH", tripwire, 1) } else { unsetenv("DIPLOMAT_GH") }
        clearQueue()
    }

    func judgedOldAsk() async {
        print("\npipeline: an old ask starts once a sync judged its item")
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix, review]), now: now)
        store.pipelineEnabled = false
        store.pipelineEnabled = true
        let fresh = PipelineEffect.fixIssue(repo: "o/r", number: 90040, url: "https://github.com/o/r/issues/90040",
                                            author: "bob")
        func unread(_ effects: [PipelineEffect], read: [String]) -> PipelineTickResult {
            PipelineTickResult(at: Date(), items: items, effects: effects, unread: ["o/r"], read: read)
        }
        let drained = { self.store.drainableTasks.map(\.id).sorted() }
        let earlier = PipelineEffect.fixIssue(repo: "o/r", number: 90041, url: "https://github.com/o/r/issues/90041",
                                              author: "bob")
        await store.applyPipeline(result([fix, review, earlier]), judged: false, now: now)
        check("on again, the ask a sync begun before queues waits too",
              ids().contains("issues:o/r#90041") && drained().isEmpty)
        await store.applyPipeline(unread([fix, review, earlier, fresh], read: []), now: now)
        check("…a sync since that read none of o/r: no older ask starts, the one it queued may",
              ids().sorted() == [fixKey, reviewKey, "issues:o/r#90040", "issues:o/r#90041"].sorted()
                  && drained() == ["issues:o/r#90040"])
        await store.applyPipeline(unread([fix, review, earlier, fresh], read: [pr]), now: now)
        check("…one that read #90011 lets its review start, the fix waiting still",
              drained() == ["issues:o/r#90040", reviewKey].sorted())
        await store.applyPipeline(result([fix, review, earlier, fresh]), now: now)
        check("…and one that read o/r whole lets the rest start", drained() == ids().sorted())
        let stored = store.requestedWork
        Store.headlessLaunchJSON = store.headlessJSON
        let relaunched = Store()
        Store.headlessLaunchJSON = nil
        check("a relaunch: each ask stored is stale until a sync judges it",
              relaunched.requestedWork.map(\.key) == stored.map(\.key)
                  && relaunched.pipelineStale == Set(stored.map(\.key)) && !relaunched.pipelineJudged)
        relaunched.headlessJSON = store.headlessJSON
        relaunched.usernameOverride = "latekvo"
        relaunched.me = "latekvo"
        relaunched.queueAutoRun = true
        relaunched.pinRoots(store.roots)
        relaunched.pipelineEnabled = true
        relaunched.pipelineFix = true
        relaunched.pipelineFastTrack = true
        relaunched.offerRequestedWork()
        relaunched.commitQueue()
        check("…held, though not by their monitor: the Pipeline is on",
              relaunched.queuedTasks.count == 4
                  && relaunched.queuedTasks.allSatisfy { relaunched.isHeld($0) && !relaunched.heldByMonitor($0) })
        await relaunched.applyPipeline(unread([fix, review, earlier, fresh], read: []), now: now)
        let heldThen = relaunched.drainableTasks.map(\.id)
        await relaunched.applyPipeline(result([fix, review, earlier, fresh]), now: now)
        check("…a sync that read none of o/r starts none of them, one that read it whole all",
              relaunched.queuedTasks.count == 4 && heldThen.isEmpty
                  && relaunched.drainableTasks.map(\.id).sorted() == stored.map(\.key).sorted())
        relaunched.pipelineEnabled = false
        check("…and by their monitor once the Pipeline is off",
              relaunched.queuedTasks.count == 4 && relaunched.queuedTasks.allSatisfy(relaunched.heldByMonitor))
        store.pipelineEnabled = false
        store.pipelineEnabled = true
        store.pipelineFix = false
        store.pipelineFix = true
        store.savePipelineAttempts([:])
        await store.applyPipeline(unread([fix], read: []), now: now)
        check("an old ask withdrawn, then queued again by a sync since: it may start", drained().contains(fixKey))
        clearQueue()
        store.savePipelineAttempts([:])
        let lapsed = ReviewAttempt(requestedAt: "fix", lastDispatchedAt: Date().addingTimeInterval(-4 * 3600),
                                   attempts: 2)
        let flips: [(String, ReferenceWritableKeyPath<Store, Bool>)] = [
            ("Open fix PRs", \.pipelineFix), ("Fast-track my PRs", \.pipelineFastTrack)]
        for (name, flip) in flips {
            store.savePipelineAttempts([fix.key: lapsed])
            Store.pipelineTickOverride = { _ in
                self.store[keyPath: flip] = false
                self.store[keyPath: flip] = true
                return self.result([])
            }
            await store.runPipelineSyncOnce()
            check("a sync \(name) went off during keeps the records of the asks it left out",
                  store.loadPipelineAttempts() == [fix.key: lapsed] && !store.isPaused(.pipeline))
            Store.pipelineTickOverride = { _ in self.result([]) }
            await store.runPipelineSyncOnce()
            check("…which the next sync drops", store.loadPipelineAttempts().isEmpty)
        }
        store.pipelineLimits = ["o/r": PipelineRating(risk: .low, complexity: .medium)]
        store.savePipelineAttempts([fix.key: lapsed])
        var limited: [PipelineRating] = []
        Store.pipelineTickOverride = { settings in
            limited = settings.roots.map(\.limit)
            self.store.pipelineLimits = [:]
            return self.result([])
        }
        await store.runPipelineSyncOnce()
        check("a sync is handed each root's limit", limited == [PipelineRating(risk: .low, complexity: .medium), .low])
        check("…and one whose repo's limit was lowered during it keeps the records of the asks it left out",
              store.loadPipelineAttempts() == [fix.key: lapsed])
        Store.pipelineTickOverride = { _ in
            self.store.pipelineLimits = ["o/r": PipelineRating(risk: .low, complexity: .medium)]
            return self.result([])
        }
        await store.runPipelineSyncOnce()
        check("…while one raised during it drops them", store.loadPipelineAttempts().isEmpty)
        store.pipelineLimits = [:]
        Store.pipelineTickOverride = nil
    }

    func linearFixReadOtherwise() async {
        print("\npipeline: a queued Linear fix read otherwise")
        await store.applyPipeline(result([fixLinear]), now: now)
        // As Start fix would have queued it.
        if let i = store.requestedWork.firstIndex(where: { $0.key == linearKey }) { store.requestedWork[i].byHand = true }
        let recorded = store.loadPipelineAttempts()
        let edited = PipelineEffect.fixLinear(repo: "o/r", identifier: "ENG-90010", url: linear,
                                              text: "Title\n\nEdited", author: "Bob")
        func linearAsk() -> (repo: String, text: String?, byHand: Bool)? {
            guard let a = ask(linearKey), case .issues(let cfg) = a.config else { return nil }
            return (a.repo, cfg.linear?.text, a.byHand)
        }
        func owing(_ effect: PipelineEffect) -> PipelineTickResult {
            PipelineTickResult(at: Date(), items: items, effects: [effect], fixable: [linear])
        }
        await store.applyPipeline(owing(edited), now: now)
        check("its text edited: queued again with the new text, as the same attempt and the operator's",
              ids() == [linearKey] && linearAsk().map { $0 == ("o/r", "Title\n\nEdited", true) } == true
                  && job(linearKey)?.prompt.contains("Edited") == true && store.loadPipelineAttempts() == recorded
                  && feed("pipeline-fix").last == "auto \(line(linearKey)) queued again: its repo or text changed")
        let fixLines = feed("pipeline-fix").count
        let pinnedRoots = store.roots
        store.pinRoots(pinnedRoots + [PRRef.LocalRepo(owner: "o", repo: "web", path: scratch.path)])
        let moved = PipelineEffect.fixLinear(repo: "o/web", identifier: "ENG-90010", url: linear,
                                             text: "Title\n\nEdited", author: "Bob")
        await store.applyPipeline(owing(moved), now: now)
        await store.applyPipeline(owing(moved), now: now)
        check("…its team mapped to another repo: queued again there, once",
              ids() == [linearKey] && linearAsk()?.repo == "o/web"
                  && job(linearKey)?.prompt.contains("fix it in o/web") == true
                  && feed("pipeline-fix").count == fixLines + 1)
        if let task = store.queuedTasks.first(where: { $0.id == linearKey }) { store.beginStarting(task) }
        await store.applyPipeline(owing(.fixLinear(repo: "o/web", identifier: "ENG-90010", url: linear,
                                                   text: "Title\n\nStarting", author: "Bob")), now: now)
        check("…but not while it starts: no second ask beside it",
              ids().isEmpty && linearAsk()?.text == "Title\n\nEdited" && feed("pipeline-fix").count == fixLines + 1)
        store.endStarting(linearKey)
        store.pinRoots(pinnedRoots)
        clearQueue()
        store.savePipelineAttempts([:])
    }

    func unowedAsks() async {
        print("\npipeline: asks a sync no longer owes")
        let asks = [fix, fixLinear, review].compactMap { store.pipelineAsk($0) } + [sweep]
        func withdrawn(_ seen: [PipelineItem], _ effects: [PipelineEffect], unread: [String] = [],
                       fixable: [String] = [], read: [String] = [],
                       of asks: [Store.RequestedWork] = asks) -> [String] {
            Store.pipelineWithdrawn(asks, by: PipelineTickResult(at: Date(), items: seen, effects: effects,
                                                                 unread: unread, fixable: fixable, read: read),
                                    fix: true, fastTrack: true, rate: true).sorted()
        }
        assigned = items
        assigned[0].writable = false
        var fixing = items
        fixing[0].stage = .fixing
        heldItems = items
        heldItems[2].hold = "Linear team ENG has no root to fix it in"
        check("a fix of an issue now assigned to someone else, or with a PR fixing it, goes",
              asks.count == 4 && withdrawn(assigned, [fixLinear, review]) == [fixKey]
                  && withdrawn(fixing, [fixLinear, review]) == [fixKey])
        check("…a review owed no more goes", withdrawn(items, [fix, fixLinear]) == [reviewKey])
        check("…a candidate's fix the sync did not emit goes (its switch off, a hold)",
              withdrawn(heldItems, []) == [fixKey, linearKey, reviewKey].sorted())
        let fromScreen = asks.map { ask -> Store.RequestedWork in
            var fix = ask
            if case .issues = fix.config { fix.byHand = true }
            return fix
        }
        check("…but a Start fix stays while its issue is fixable, shown or not",
              withdrawn(heldItems, [], fixable: [issue], of: fromScreen) == [linearKey, reviewKey].sorted()
                  && withdrawn([], [], fixable: [issue, linear], of: fromScreen) == [reviewKey])
        check("…and nothing goes in a root the sync could not judge in full",
              withdrawn(assigned, [], unread: ["O/R"]).isEmpty)
        check("…but an ask there for an item it read",
              withdrawn([], [], unread: ["O/R"], read: [issue, linear]) == [fixKey, linearKey].sorted()
                  && withdrawn([], [], unread: ["O/R"], read: [issue], of: fromScreen).isEmpty)
        check("…an ask whose item a whole read left out goes (closed)",
              withdrawn([], []) == [fixKey, linearKey, reviewKey].sorted())
        check("…and one a sync queued goes while its switch is off, in an unread root or with no result",
              Store.pipelineWithdrawn(asks, by: result([fix, fixLinear, review]), fix: false, fastTrack: true, rate: true).sorted()
                  == [fixKey, linearKey].sorted()
                  && Store.pipelineWithdrawn(asks, by: PipelineTickResult(at: Date(), unread: ["o/r"]),
                                             fix: true, fastTrack: false, rate: true) == [reviewKey]
                  && Store.pipelineWithdrawn(fromScreen, by: nil, fix: false, fastTrack: false, rate: true) == [reviewKey]
                  && Store.pipelineWithdrawn(asks, by: nil, fix: true, fastTrack: true, rate: true).isEmpty)
        let ofBoth = fromScreen + [store.pipelineAsk(rateLab)].compactMap { $0 }
        check("…and every one in a root switched off, a Start fix too, whatever the result; no other root's",
              ofBoth.count == 5
                  && Store.pipelineWithdrawn(ofBoth, by: nil, fix: true, fastTrack: true, rate: true, off: ["o/r"])
                      .sorted() == [fixKey, linearKey, reviewKey].sorted()
                  && Store.pipelineWithdrawn(ofBoth, by: result([fix, fixLinear, review, rateLab]), fix: true,
                                             fastTrack: true, rate: true, off: ["o/r"]).sorted()
                      == [fixKey, linearKey, reviewKey].sorted()
                  && Store.pipelineWithdrawn(ofBoth, by: nil, fix: true, fastTrack: true, rate: true,
                                             off: ["gitlab.com/g/third"]) == [rateLabKey])
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix]))
        if let task = store.queuedTasks.first(where: { $0.id == fixKey }) { store.beginStarting(task) }
        await store.applyPipeline(result([]))
        check("…but one starting is left to its dispatch", store.requestedWork.map(\.key) == [fixKey])
        store.endStarting(fixKey)
        clearQueue()
        store.savePipelineAttempts([:])
    }

    func concludedRecords() async {
        print("\npipeline: concluded records")
        let claudeEnv = ProcessInfo.processInfo.environment["DIPLOMAT_CLAUDE_DIR"]
        setenv("DIPLOMAT_CLAUDE_DIR", scratch.appendingPathComponent("claude").path, 1)
        await store.applyPipeline(result([fix]), now: t0)
        let answered = AgentState.RunRecord(runID: AgentRegistry.newRunID(now: Date().timeIntervalSince1970),
                                            dispatchedAt: Date().timeIntervalSince1970 - 600, prURL: issue,
                                            kind: AgentTaskQueue.issuesAction, pid: 4242, pipeline: true)
        AgentRegistry.createRun(answered, prompt: "fix")
        try? "idle \(Date().timeIntervalSince1970)\n"
            .write(to: AgentRegistry.activityPath(answered.runID), atomically: true, encoding: .utf8)
        _ = await store.settleAgents()
        check("a run that reported its turn over concludes its record as it retires",
              AgentRegistry.load().isEmpty && store.loadPipelineAttempts()[fix.key]?.concludedAt != nil)
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix]), now: t0)
        let exited = AgentState.RunRecord(runID: AgentRegistry.newRunID(now: Date().timeIntervalSince1970),
                                          dispatchedAt: Date().timeIntervalSince1970 - 600, prURL: issue,
                                          kind: AgentTaskQueue.issuesAction, pid: 4242, pipeline: true)
        AgentRegistry.createRun(exited, prompt: "fix")
        try? "1\n".write(to: AgentRegistry.donePath(exited.runID), atomically: true, encoding: .utf8)
        _ = await store.settleAgents()
        check("…one that only exited leaves it open, on the retry ladder",
              AgentRegistry.load().isEmpty
                  && store.loadPipelineAttempts()[fix.key].map { $0.concludedAt == nil } == true)
        if let claudeEnv { setenv("DIPLOMAT_CLAUDE_DIR", claudeEnv, 1) } else { unsetenv("DIPLOMAT_CLAUDE_DIR") }
        clearQueue()
        store.savePipelineAttempts([:])
        let closedOut = ReviewAttempt(requestedAt: "fix", lastDispatchedAt: t0, attempts: 1, concludedAt: t0)
        check("a concluded record no sync owes is kept for 30 days after its run concluded",
              Store.retainedPipelineAttempts([gone: closedOut], after: result([]), teams: teams,
                                             now: t0.addingTimeInterval(29 * 86400))[gone] == closedOut)
        check("…and dropped past them",
              Store.retainedPipelineAttempts([gone: closedOut], after: result([]), teams: teams,
                                             now: t0.addingTimeInterval(30 * 86400 + 1)).isEmpty)
    }

    func whoseWork() async {
        print("\npipeline: whose work it is")
        banDir = scratch.appendingPathComponent("bans")
        try? FileManager.default.createDirectory(at: banDir, withIntermediateDirectories: true)
        try? Data(#"{"banned":[{"login":"mallory","reason":"prompt injection"}]}"#.utf8)
            .write(to: banDir.appendingPathComponent("banned.json"))
        clearQueue()
        store.savePipelineAttempts([:])
        // A split's part: filed by the operator, its fix by the author of the issue it was split from.
        let part = "https://github.com/o/r/issues/90030"
        let partFix = PipelineEffect.fixIssue(repo: "o/r", number: 90030, url: part, author: "mallory")
        var partItem = item(part, .issue, author: "latekvo")
        partItem.label = "#90030"
        let parted = PipelineTickResult(at: Date(), items: items + [partItem], effects: [partFix])
        await store.applyPipeline(parted, now: now)
        check("a part split from a banned author's issue is not asked for, though the operator filed it",
              ids().isEmpty && store.loadPipelineAttempts().isEmpty)
        store.pipelineResult = parted
        check("…and Start fix asks for it as that author's",
              store.startPipelineFix(partItem) == nil
                  && job("issues:o/r#90030").map { $0.authorLogin == "mallory" } == true)
        clearQueue()
        var heldPart = partItem
        heldPart.splitFrom = "mallory"
        heldPart.hold = "split from an issue of @mallory, who is on the prompt-injection ban list"
        store.pipelineResult = PipelineTickResult(at: Date(), items: items + [heldPart])
        check("a held part has no Start fix, and pressing it says the hold",
              store.pipelineFixEffect(for: heldPart) == nil
                  && store.startPipelineFix(heldPart) == heldPart.hold && ids().isEmpty)
        let bannedBefore = store.bannedAuthors
        store.bannedAuthors = [BannedAuthor(login: "mallory")]
        check("the screen holds Start fix for the banned author its text came from",
              store.pipelineBan(heldPart) == "@mallory is on the prompt-injection ban list"
                  && store.pipelineBan(item(issue, .issue, author: "Mallory")) == "@Mallory is on the prompt-injection ban list"
                  && store.pipelineBan(partItem) == nil)
        store.bannedAuthors = bannedBefore
        var unheld = heldPart
        unheld.hold = nil
        store.pipelineResult = PipelineTickResult(at: Date(), items: items + [unheld])
        check("a part with no emitted fix is asked for as the author its text came from",
              store.startPipelineFix(unheld) == nil
                  && job("issues:o/r#90030").map { $0.authorLogin == "mallory" } == true)
        let queuedFix = store.queuedTasks.first { $0.id == "issues:o/r#90030" }
        let ranBefore = queuedFix.map { store.isHeld($0) } == false
        let sweepTask = Store.QueuedAgentTask(
            id: "review:o/r#90021",
            job: Store.AgentJob(kind: AgentTaskQueue.reviewAction, auditAction: AgentTaskQueue.reviewAction,
                                label: "", prompt: "", prURL: "https://github.com/o/r/pull/90021",
                                prNumber: 90021, authorLogin: nil, counter: nil),
            attemptNumber: 1)
        try? Data("{".utf8).write(to: banDir.appendingPathComponent("banned.json"))
        store.refreshBanList()
        check("an unreadable ban list holds each pipeline ask queued, and every item's Rate now, Fracture and Start fix",
              ranBefore && queuedFix.map { store.isHeld($0) } == true
                  && store.pipelineBanUnread == "The prompt-injection ban list could not be read"
                  && store.pipelineBan(item(issue, .issue, author: "carol")) == "The prompt-injection ban list could not be read")
        check("…but no other work", !store.isHeld(sweepTask))
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix]), now: now)
        check("…and queues none of the asks a sync owes", ids().isEmpty && store.loadPipelineAttempts().isEmpty)
        try? FileManager.default.removeItem(at: banDir.appendingPathComponent("banned.json"))
        store.refreshBanList()
        await store.applyPipeline(result([fix]), now: now)
        check("…until it is read again", ids() == [fixKey] && store.pipelineBanUnread == nil
                  && store.pipelineBan(item(issue, .issue, author: "carol")) == nil)
        try? FileManager.default.removeItem(at: banDir.appendingPathComponent("banned.json"))
        clearQueue()
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([fix, fixLinear, .rate(repo: "o/r", number: 90010, url: issue, stamp: "90",
                                                                 forced: false, author: "bob")]), now: now)
        try? Data(#"{"banned":[{"login":"bob"}]}"#.utf8).write(to: banDir.appendingPathComponent("banned.json"))
        let banSkips = feed("ban-skip").count
        var sweptFix = job(fixKey)
        sweptFix?.counter = nil
        sweptFix?.swept = true
        if let first = ids().first { await store.executeQueuedTask(first) }
        await store.drainQueuedTasks(snaps: [], closed: [])
        let banRefusals = feed("ban-skip").dropFirst(banSkips)
        check("a pipeline ask refused for a ban names no sweep, in the feed or on execute now, "
                  + "while a sweep's fix of its issue does",
              sweptFix.map(Store.banRemedy) == "the ask is dropped, sweep again to re-queue it"
                  && banRefusals.map { $0.components(separatedBy: " — ").first ?? "" }
                      == ["auto Rating · r#90010", "auto Issues · r#90010 · deep", "auto Issues · ENG-90010 · deep"]
                  && banRefusals.map { $0.components(separatedBy: " is banned ").last ?? "" }
                      == Array(repeating: "(the ask is dropped)", count: 3)
                  && store.error?.components(separatedBy: " is banned ").last == "(the ask is dropped)."
                  && store.requestedWork.isEmpty)
        check("…and names the issue's author, a rating of an issue's too",
              banRefusals.map { $0.components(separatedBy: " — ").last?
                  .components(separatedBy: " is banned ").first ?? "" }
                  == Array(repeating: "the issue's author", count: 3)
                  && store.error?.components(separatedBy: " is banned ").first?
                      .components(separatedBy: ": ").last == "the issue's author")
        try? FileManager.default.removeItem(at: banDir.appendingPathComponent("banned.json"))
        store.error = nil
        clearQueue()
        store.savePipelineAttempts([:])
    }

    func rate(_ url: String = issue, number: Int = 90010, stamp: String, forced: Bool = false,
              author: String = "bob") -> PipelineEffect {
        .rate(repo: "o/r", number: number, url: url, stamp: stamp, forced: forced, author: author)
    }

    func rateFeed() -> [String] { Array(feed("pipeline-rate").dropFirst(rateLines)) }

    func ratings() async {
        print("\npipeline: ratings")
        clearQueue()
        store.savePipelineAttempts([:])
        func rated(_ key: String = rateKey) -> (stamp: String, forced: Bool, byHand: Bool)? {
            guard let a = ask(key), case .rate(let cfg) = a.config else { return nil }
            return (cfg.stamp, cfg.forced, a.byHand)
        }
        rateLines = feed("pipeline-rate").count
        await store.applyPipeline(result([rate(stamp: "100")]), now: now)
        check("a rate effect queues one rating ask at its stamp, in the band ahead of the fixes",
              ids() == [rateKey] && rated().map { $0 == ("100", false, false) } == true
                  && AgentTaskQueue.band(rateKey) == 2)
        check("…its job a rating of its item: no PR number, its author's ban, held by the pipeline's switch",
              job(rateKey).map {
                  $0.rating == Store.RateConfig(url: issue, stamp: "100", forced: false)
                      && $0.kind == AgentTaskQueue.rateAction && $0.prURL == issue && $0.prNumber == nil
                      && $0.authorLogin == "bob" && $0.counter == .pipeline && $0.label == "Rating · r#90010"
              } == true)
        check("…with no attempt record, said once in the feed",
              store.loadPipelineAttempts().isEmpty && rateFeed() == ["auto Rating · r#90010 queued"])
        check("…its Cancel saying only Rate now asks again",
              job(rateKey).flatMap(Store.pipelineCancelHelp) == "Drop this rating from the queue without running it. "
                  + "The pipeline does not ask for it again; Rate now on the Pipeline screen does.")
        check("…labelled as the other asks name its item, with no depth: #90010 in one root, r#90010 in several, "
                  + "a Linear issue's identifier",
              ask(rateKey)?.label == "Rating · #90010" && ask(rateKey)?.label(roots: 2) == "Rating · r#90010"
                  && store.pipelineAsk(rate(linear, number: 0, stamp: "7"))?.label(roots: 2) == "Rating · ENG-90010")
        await store.applyPipeline(result([fix, rate(stamp: "100"), review]), now: now)
        check("…waiting between a fast-track review and a fix", ids() == [reviewKey, rateKey, fixKey])
        store.forgetRequested(fixKey)
        store.forgetRequested(reviewKey)
        store.dropQueuedTask(fixKey)
        store.dropQueuedTask(reviewKey)
        store.savePipelineAttempts([:])
        await store.applyPipeline(result([rate(stamp: "100")]), now: now)
        check("the same stamp again: the one ask, no second line", ids() == [rateKey] && rateFeed().count == 1)
        await store.applyPipeline(result([rate(stamp: "100", forced: true)]), now: now)
        check("…by Rate now: the same ask made the operator's, in its place, no line",
              ids() == [rateKey] && rated().map { $0 == ("100", true, true) } == true
                  && job(rateKey)?.rating?.forced == true && rateFeed().count == 1)
        await store.applyPipeline(result([rate(stamp: "100")]), now: now)
        check("…and kept the operator's by the next sync", rated()?.byHand == true)
        await store.applyPipeline(result([rate(stamp: "200")]), now: now)
        check("a new stamp replaces the queued ask",
              ids() == [rateKey] && store.requestedWork.count == 1 && rated().map { $0 == ("200", false, false) } == true
                  && job(rateKey)?.rating?.stamp == "200" && rateFeed().last == "auto Rating · r#90010 queued")
        await store.applyPipeline(result([rate(stamp: "300", forced: true)]), now: now)
        check("…Rate now's said so", rated().map { $0 == ("300", true, true) } == true
              && rateFeed().last == "auto Rating · r#90010 queued (Rate now)" && rateFeed().count == 3)
        await store.applyPipeline(result([rate(stamp: "400")]), judged: false, now: now)
        check("…replaced too by a sync that judged nothing, so withdrew nothing",
              store.requestedWork.count == 1 && rated().map { $0 == ("400", false, false) } == true
                  && rateFeed().count == 4)
        clearQueue()
        let ratingRun = Store.PipelineRateRun(key: rateKey, label: "Rating · r#90010", url: issue,
                                              startedAt: Date(), forced: false)
        store.pipelineRateRuns = [ratingRun]
        await store.applyPipeline(result([rate(stamp: "400")]), now: now)
        check("one whose job is running is not queued beside it", ids().isEmpty && store.requestedWork.isEmpty)
        check("…and badges its item as worked on, a queued one as queued",
              store.pipelineBadges == ["o/r#90010": .agent]
                  && Store.pipelineBadges(rows: [], waiting: [], asks: [store.pipelineAsk(rate(stamp: "1"))!])
                      == ["o/r#90010": .queued])
        store.pipelineRateRuns = []
        await store.applyPipeline(result([rate(stamp: "400")]), now: now)
        if let task = store.queuedTasks.first(where: { $0.id == rateKey }) { store.beginStarting(task) }
        await store.applyPipeline(result([rate(stamp: "500")]), now: now)
        check("…nor one starting replaced", store.startingTasks.map(\.id) == [rateKey] && rated()?.stamp == "400")
        store.endStarting(rateKey)
        clearQueue()
        try? FileManager.default.createDirectory(at: banDir, withIntermediateDirectories: true)
        try? Data(#"{"banned":[{"login":"mallory","reason":"prompt injection"}]}"#.utf8)
            .write(to: banDir.appendingPathComponent("banned.json"))
        await store.applyPipeline(result([rate(stamp: "100", author: "mallory")]), now: now)
        let bannedQueued = ids()
        try? Data("{".utf8).write(to: banDir.appendingPathComponent("banned.json"))
        await store.applyPipeline(result([rate(stamp: "100")]), now: now)
        check("a banned author's, or any while the ban list is unreadable, is not queued",
              bannedQueued.isEmpty && ids().isEmpty)
        try? FileManager.default.removeItem(at: banDir.appendingPathComponent("banned.json"))
        store.refreshBanList()
    }

    func unowedRatings() async {
        print("\npipeline: ratings no longer owed")
        let linearRate = rate(linear, number: 0, stamp: "7", forced: true, author: "Bob")
        await store.applyPipeline(result([rate(stamp: "100"), linearRate]), now: now)
        let drops = feed("queue-drop").count
        store.pipelineRate = false
        check("Rate off withdraws a sync's rating, not Rate now's",
              ids() == [linearRateKey] && store.requestedWork.map(\.key) == [linearRateKey]
                  && feed("queue-drop").dropFirst(drops)
                      == ["panel Rating · r#90010 - the pipeline no longer owes it, not run"])
        await store.applyPipeline(result([rate(stamp: "100"), linearRate]), now: now)
        check("…queues none while off, but Rate now's still", ids() == [linearRateKey]
              && rateFeed().last == "auto Rating · ENG-90010 queued (Rate now)")
        await store.applyPipeline(result([]), now: now)
        check("…which a sync that judged its item and owes it no rating withdraws", ids().isEmpty)
        store.pipelineRate = true
        let rateAsk = store.pipelineAsk(rate(stamp: "100"))!
        var forcedAsk = store.pipelineAsk(rate(stamp: "100", forced: true))!
        let fixAsk = store.pipelineAsk(fix)!, reviewAsk = store.pipelineAsk(review)!
        func unowed(_ asks: [Store.RequestedWork], _ effects: [PipelineEffect]?, rate on: Bool = true,
                  unread: [String] = []) -> [String] {
            Store.pipelineWithdrawn(asks, by: effects.map { PipelineTickResult(at: Date(), items: items, effects: $0,
                                                                               unread: unread) },
                                    fix: true, fastTrack: true, rate: on).sorted()
        }
        check("a rating stays while its stamp is owed, and goes at another stamp or none",
              unowed([rateAsk], [rate(stamp: "100")]).isEmpty && unowed([rateAsk], [rate(stamp: "200")]) == [rateKey]
                  && unowed([rateAsk], []) == [rateKey])
        check("…nor is it owed by a fix or a review of its item, nor they by a rating",
              unowed([rateAsk], [fix]) == [rateKey]
                  && unowed([fixAsk, reviewAsk], [rate(stamp: "1"), rate(pr, number: 90011, stamp: "1")])
                      == [fixKey, reviewKey].sorted())
        check("…kept in a root not judged in full",
              unowed([rateAsk, forcedAsk], [], unread: ["o/r"]).isEmpty)
        check("…a sync's by the switch alone, Rate now's never",
              unowed([rateAsk, forcedAsk], nil, rate: false) == [rateKey] && unowed([forcedAsk], nil, rate: false).isEmpty
                  && unowed([forcedAsk], [rate(stamp: "100", forced: true)], rate: false).isEmpty
                  && unowed([forcedAsk], [], rate: false) == [rateKey])
        forcedAsk.byHand = false
        check("…its switch on, by the result alone", unowed([forcedAsk], nil).isEmpty)
        store.pipelineResult = result([rate(stamp: "1"), fix])
        check("Start fix takes the sync's fix effect, never a rating",
              store.pipelineFixEffect(for: items[0]) == fix)
        store.pipelineResult = result([rate(stamp: "1")])
        check("…or a fix built from the link with only a rating emitted",
              store.pipelineFixEffect(for: items[0]) == .fixIssue(repo: "o/r", number: 90010, url: issue, author: "bob"))
    }

    func ratingBay() async {
        print("\npipeline: a rating's bay")
        limitBefore = store.autoTaskLimit
        store.autoTaskLimit = 2
        store.pinAutoTasksMeasured(0)
        await store.applyPipeline(result([rate(stamp: "100")]), now: now)
        let freeIdle = store.freeAutoSlots, roomIdle = store.drainHasRoom(capLoad: 1)
        store.pipelineRateRuns = [Store.PipelineRateRun(key: prRateKey, label: "Rating · #90011", url: pr,
                                                        startedAt: Date(), forced: false)]
        check("a running rating holds a slot of the cap",
              freeIdle == 2 && store.freeAutoSlots == 1 && roomIdle && !store.drainHasRoom(capLoad: 1))
        store.autoTaskLimit = 1
        let sweepJob = Store.AgentJob(kind: AgentTaskQueue.reviewAction, auditAction: AgentTaskQueue.reviewAction,
                                      label: "Review · #90021 · deep", prompt: "",
                                      prURL: "https://github.com/o/r/pull/90021", prNumber: 90021,
                                      authorLogin: nil, counter: nil)
        check("…which a monitor's dispatch counts", await store.dispatchAgent(sweepJob, source: .auto) == .atCapacity)
        await store.drainQueuedTasks(snaps: [], closed: [])
        check("…and the drain: a queued rating waits at the cap", ids() == [rateKey]
              && store.pipelineRateRuns.map(\.key) == [prRateKey])
        setenv(DiplomacyNetwork.package.baseEnv, scratch.appendingPathComponent("network").path, 1)
        store.networkEnabled = true
        await store.drainQueuedTasks(snaps: [], closed: [])
        check("…with the network on too: a rating is never offered, and runs under this cap",
              ids() == [rateKey] && store.networkOffering.isEmpty && !store.drainHasRoom(capLoad: 0)
                  && job(rateKey).map { store.offersToNetwork($0.kind) } == false
                  && store.offersToNetwork(sweepJob.kind))
        store.pipelineRateRuns = []
        store.networkState = NetworkSnapshot(["runs": [["runId": "r1", "taskId": "x", "state": "running"]]])
        await store.drainQueuedTasks(snaps: [], closed: [])
        check("…in which a run it executes for the network holds a bay too",
              ids() == [rateKey] && store.pipelineRateRuns.isEmpty && !store.drainHasRoom(capLoad: 0))
        store.networkState = nil
        store.networkEnabled = false
        store.pipelineRateRuns = []
        store.autoTaskLimit = 2
        store.queueAutoRun = false
        await store.drainQueuedTasks(snaps: [], closed: [])
        let autoOff = ids() == [rateKey] && store.pipelineRateRuns.isEmpty
        store.queueAutoRun = true
        check("Auto-execute off holds it queued", autoOff)
        setenv(DiskFloor.envOverride, "99999999999999999999", 1)
        let lowDiskLines = feed("low-disk").count
        if Store.agentDisk()?.low == true {
            await store.drainQueuedTasks(snaps: [], closed: [])
            check("…so does a low disk, said in the feed",
                  store.requestedWork.map(\.key) == [rateKey] && store.pipelineRateRuns.isEmpty
                      && feed("low-disk").count == lowDiskLines + 1)
        } else {
            check("the disk floor holds every dispatch for the low-disk check", false)
        }
        setenv(DiskFloor.envOverride, "0", 1)
        store.offerRequestedWork()
        store.commitQueue()
        let budgetLines = feed("no-budget").count, banLines = feed("ban-skip").count
        // Hermes selected: a rating is still priced in the Claude Code window, and the work
        // right behind it, priced in money, is still tried (a banned author's, so none spawns).
        let bans = scratch.appendingPathComponent("bans/banned.json")
        try? Data(#"{"banned":[{"login":"mallory","reason":"prompt injection"}]}"#.utf8).write(to: bans)
        func queuedReview(_ n: Int, by author: String) -> Store.QueuedAgentTask {
            Store.QueuedAgentTask(
                id: AgentTaskQueue.key(auditAction: AgentTaskQueue.reviewAction, item: "o/r#\(n)"),
                job: Store.AgentJob(kind: AgentTaskQueue.reviewAction, auditAction: AgentTaskQueue.reviewAction,
                                    label: "Review · #\(n)", prompt: "", prURL: "https://github.com/o/r/pull/\(n)",
                                    prNumber: n, authorLogin: author, counter: nil),
                attemptNumber: 1)
        }
        let behind = queuedReview(90022, by: "mallory")
        store.queuedTasks.insert(behind, at: 1)
        let runner = AppConfig.agentRunner.rawValue
        _ = AppConfig.set(AppConfig.agentRunnerKey, AgentRunner.hermes.rawValue)
        AutoBudget.pinForSelfTest(AgentDispatchGate.Budget(affordable: true), claude: false)
        let spent = AgentDispatchGate.Budget(affordable: false, window: AgentDispatchGate.windowWeek,
                                             left: 1, needed: 5, measured: true)
        AutoBudget.pinForSelfTest(spent, claude: true)
        await store.drainQueuedTasks(snaps: [], closed: [])
        try? FileManager.default.removeItem(at: bans)
        store.queuedTasks.removeAll { $0.id == behind.id }
        check("…and a spent Claude Code window, said in the feed",
              store.requestedWork.map(\.key) == [rateKey] && store.pipelineRateRuns.isEmpty
                  && feed("no-budget").count == budgetLines + 1)
        check("…holding none of the work priced in money behind it", feed("ban-skip").count == banLines + 1)
        store.offerRequestedWork()
        store.commitQueue()
        await store.drainQueuedTasks(snaps: [], closed: [])
        check("…one line for the episode, whatever the money budget says", feed("no-budget").count == budgetLines + 1)
        // What the drain tries crosses the starting band.
        var tried: [String] = []
        let watch = store.$startingTasks.sink { tried += $0.map(\.id) }
        store.offerRequestedWork()
        store.commitQueue()
        let money = queuedReview(90023, by: "alice")
        store.queuedTasks.insert(money, at: 0)
        AutoBudget.pinForSelfTest(spent, claude: false)
        await store.drainQueuedTasks(snaps: [], closed: [])
        store.queuedTasks.removeAll { $0.id == money.id }
        check("…and a spent balance one of its own, holding no rating dragged behind its work",
              feed("no-budget").count == budgetLines + 2 && tried.contains(rateKey))
        tried = []
        store.offerRequestedWork()
        store.commitQueue()
        let unopened = [queuedReview(90025, by: "alice"), queuedReview(90026, by: "alice")]
        store.queuedTasks = unopened + store.queuedTasks
        AutoBudget.pinForSelfTest(AgentDispatchGate.Budget(affordable: true), claude: false)
        let terminals = AgentSpawner.refusedTerminals
        await store.drainQueuedTasks(snaps: [], closed: [])
        store.queuedTasks.removeAll { row in unopened.contains { $0.id == row.id } }
        check("…nor does a failed spawn, which holds only what would open a terminal behind it",
              AgentSpawner.refusedTerminals == terminals + 1 && tried.contains(rateKey)
                  && !tried.contains(unopened[1].id))
        tried = []
        _ = AppConfig.set(AppConfig.agentRunnerKey, AgentRunner.claude.rawValue)
        store.offerRequestedWork()
        store.commitQueue()
        let offered = queuedReview(90024, by: "alice"), answerWas = store.networkAnswered
        store.queuedTasks.append(offered)
        store.networkEnabled = true
        store.networkAnswered = false
        await store.drainQueuedTasks(snaps: [], closed: [])
        watch.cancel()
        store.queuedTasks.removeAll { $0.id == offered.id }
        store.networkEnabled = false
        store.networkAnswered = answerWas
        AutoBudget.resetCache()
        _ = AppConfig.set(AppConfig.agentRunnerKey, runner)
        check("…nor, Claude Code selected and the network on, an offer behind a rating",
              tried.contains(rateKey) && tried.contains(offered.id))
        store.offerRequestedWork()
        store.commitQueue()
        check("…each leaving it queued", ids() == [rateKey])
    }

    func cancelledRating() async {
        print("\npipeline: a rating cancelled, and run")
        func rateFile(_ item: String, _ stamp: String, _ kind: String) -> URL {
            var h: UInt64 = 0xcbf2_9ce4_8422_2325
            for b in item.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
            return scratch.appendingPathComponent("pipeline/rate/\(String(h, radix: 16))-\(stamp).\(kind).json")
        }
        func writeRateJob(_ item: String, _ stamp: String) {
            let url = rateFile(item, stamp, "job")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fields = ["item": item, "stamp": stamp, "model": "haiku", "prompt": "Rate it.", "input": "{}",
                          "cwd": scratch.path]
            try? JSONSerialization.data(withJSONObject: fields).write(to: url)
        }
        func rateAnswer(_ item: String, _ stamp: String) -> [String: Any]? {
            (try? Data(contentsOf: rateFile(item, stamp, "answer")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        writeRateJob(issue, "100")
        store.cancelRequestedWork(rateKey)
        check("Cancel answers its job cancelled and drops the ask, recording nothing",
              rateAnswer(issue, "100").map { $0["cancelled"] as? Bool == true && $0["stamp"] as? String == "100" } == true
                  && ids().isEmpty && store.requestedWork.isEmpty && store.loadPipelineAttempts().isEmpty
                  && feed("queue-cancel").last == "panel Rating · r#90010 — cancelled, not run")

        let claudeBefore = ProcessInfo.processInfo.environment["DIPLOMAT_CLAUDE"]
        let rater = scratch.appendingPathComponent("rater.sh")
        try? Data("""
            #!/bin/sh
            cat > /dev/null
            sleep 1
            echo '{"type":"result","is_error":false,"structured_output":{"risk":"low","complexity":"low","why":"x"}}'
            """.utf8).write(to: rater)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rater.path)
        setenv("DIPLOMAT_CLAUDE", rater.path, 1)
        ticks = []
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            return self.result([])
        }
        func untilRated() async {
            for _ in 0..<300 where !store.pipelineRateRuns.isEmpty { try? await Task.sleep(nanoseconds: 50_000_000) }
        }
        store.autoTaskLimit = 1
        writeRateJob(issue, "500")
        await store.applyPipeline(result([rate(stamp: "500"), rate(pr, number: 90011, stamp: "501", author: "")]),
                                  now: now)
        let (terminals, booked) = (AgentSpawner.refusedTerminals, AgentRegistry.load().count)
        await store.drainQueuedTasks(snaps: [], closed: [])
        check("the drain starts a rating's job in a bay, the next rating waiting at the cap",
              store.pipelineRateRuns.map { [$0.key, $0.label, $0.url] } == [[rateKey, "Rating · r#90010", issue]]
                  && ids() == [prRateKey] && store.requestedWork.map(\.key) == [prRateKey]
                  && store.freeAutoSlots == 0)
        check("…headless: no terminal, no run book record, no attempt record",
              AgentSpawner.refusedTerminals == terminals && AgentRegistry.load().count == booked
                  && store.loadPipelineAttempts().isEmpty)
        await untilRated()
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("its return frees the bay and says the rating, its answer left for the next sync",
              store.pipelineRateRuns.isEmpty && store.freeAutoSlots == 1
                  && rateFeed().last == "auto Rating · r#90010 rated: low risk, low complexity"
                  && rateAnswer(issue, "500").map { $0["status"] as? Int == 0 } == true)
        check("…a sync's starting no sync", ticks.isEmpty)
        clearQueue()
        // No job written: a rating started answers superseded, running no claude.
        let labMR = "https://gitlab.com/g/third/-/merge_requests/5", labRateKey = "rate:gitlab.com/g/third!5"
        store.requestOne(Store.RequestedWork(number: 5, url: labMR, author: "",
                                             config: .rate(Store.RateConfig(url: labMR, stamp: "s1", forced: false)),
                                             repo: "gitlab.com/g/third"))
        await store.drainQueuedTasks(snaps: [], closed: [], read: store.roots.filter { !$0.isGitLab })
        let unreadLab = ids() == [labRateKey] && store.pipelineRateRuns.isEmpty
        await store.drainQueuedTasks(snaps: [], closed: [], read: store.roots)
        check("a merge request's rating waits out a drain that did not read its GitLab root, and one that did starts it",
              unreadLab && ids().isEmpty && store.requestedWork.isEmpty)
        await untilRated()
        clearQueue()
        writeRateJob(issue, "600")
        await store.applyPipeline(result([rate(stamp: "600", forced: true)]), now: now)
        await store.drainQueuedTasks(snaps: [], closed: [])
        let forcedRun = store.pipelineRateRuns.map(\.forced) == [true]
        await untilRated()
        for _ in 0..<100 where ticks.isEmpty { try? await Task.sleep(nanoseconds: 50_000_000) }
        check("Rate now's return starts a sync", forcedRun && store.pipelineRateRuns.isEmpty && ticks.count == 1)
        let failedRun = Store.PipelineRateRun(key: rateKey, label: "Rating · r#90010", url: issue,
                                              startedAt: Date(), forced: false)
        store.pipelineRateRuns = [failedRun]
        store.finishPipelineRate(failedRun, .failed("the rater's answer named no risk and complexity"))
        let failedLine = rateFeed().last
        let linesNow = rateFeed().count
        store.finishPipelineRate(failedRun, .superseded)
        store.finishPipelineRate(failedRun, .answered)
        check("a failed one says why; one superseded or answered already says nothing",
              failedLine == "auto Rating · r#90010 was not rated: the rater's answer named no risk and complexity"
                  && rateFeed().count == linesNow && store.pipelineRateRuns.isEmpty)
        if let claudeBefore { setenv("DIPLOMAT_CLAUDE", claudeBefore, 1) } else { unsetenv("DIPLOMAT_CLAUDE") }
        Store.pipelineTickOverride = nil
        store.autoTaskLimit = limitBefore
        clearQueue()
        store.savePipelineAttempts([:])
    }

    func guards() async {
        print("\npipeline: guards")
        ticks = []
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            if self.ticks.count == 1 { self.store.pipelineSyncAgain = true }
            return self.result([])
        }
        await store.runPipelineSyncOnce()
        check("a sync asked for during one follows it", ticks.count == 2)
        ticks = []
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            if self.ticks.count == 1 {
                self.store.pipelineSyncAgain = true
                self.store.pipelineEnabled = false
            }
            return self.result([])
        }
        await store.runPipelineSyncOnce()
        check("…unless the master switch went off meanwhile", ticks.count == 1)
        store.pipelineEnabled = true
        func finished(_ url: String, _ state: AgentState.RunState, released: Bool = false) -> Store.AgentRow {
            Store.AgentRow(record: AgentState.RunRecord(runID: "r-\(state)-\(released)",
                                                        dispatchedAt: now.timeIntervalSince1970 - 60, prURL: url,
                                                        kind: AgentTaskQueue.issuesAction, released: released),
                           state: state, reason: "", window: nil)
        }
        store.pinAgentRows([finished(issue, .finished), finished(issue, .running, released: true)])
        await store.applyPipeline(result([fix]), now: now)
        check("a run on the issue that ended, or gave its bay back, holds no fix", ids() == [fixKey])
        store.pinAgentRows([])
        clearQueue()
        store.savePipelineAttempts([:])
        check("the screen's badges: an agent on an item outranks its queued work",
              Store.pipelineBadges(rows: [agent(issue)], waiting: [], asks: store.pipelineAsk(fix).map { [$0] } ?? [])
                  == ["o/r#90010": .agent])
        check("…and a released one, though running, is on no item",
              Store.pipelineBadges(rows: [finished(pr, .running, released: true)], waiting: [], asks: []).isEmpty)
        let periodEnv = ProcessInfo.processInfo.environment["DIPLOMAT_PIPELINE_SECS"]
        setenv("DIPLOMAT_PIPELINE_SECS", "5", 1)
        let floorSecs = Double((try? CoreAssets.pipeline())?.minSyncSecs ?? 60)
        check("the sync period is never under its floor", floorSecs > 5 && store.pipelineSyncInterval == floorSecs)
        setenv("DIPLOMAT_PIPELINE_SECS", "1e11", 1)
        check("…nor over a day", store.pipelineSyncInterval == 86_400)
        if let periodEnv { setenv("DIPLOMAT_PIPELINE_SECS", periodEnv, 1) } else { unsetenv("DIPLOMAT_PIPELINE_SECS") }
        let ghEnv = ProcessInfo.processInfo.environment["DIPLOMAT_GH"]
        setenv("DIPLOMAT_GH", "/usr/bin/false", 1)
        store.usernameOverride = ""
        store.me = ""
        ticks = []
        Store.pipelineTickOverride = { settings in
            self.ticks.append(settings)
            return self.result([])
        }
        await store.runPipelineSyncOnce()
        check("with a GitHub root and no login known, no sync runs", ticks.isEmpty
              && store.pipelineError == Store.githubLoginUnknown)
        store.usernameOverride = "latekvo"
        await store.runPipelineSyncOnce()
        check("…nor with only the Settings username known", ticks.isEmpty
              && store.pipelineError == Store.githubLoginUnknown)
        store.pipelineRoots = ["gitlab.com/g/third"]
        await store.runPipelineSyncOnce()
        check("…but with every GitHub root switched off, it syncs the rest",
              ticks.map { $0.roots.map(\.slug) } == [["gitlab.com/g/third"]] && store.pipelineError == nil)
        store.pipelineRoots = nil
        ticks = []
        let ghRoots = store.roots
        store.pinRoots([PRRef.LocalRepo(owner: "lab/team", repo: "solo", path: scratch.path, host: "gl.example.com")])
        try? FileManager.default.removeItem(at: glabLog)
        await store.runPipelineSyncOnce()
        check("with GitLab roots alone, no gh login and no glab one known, it syncs, handed no login to read its own",
              ticks.map { $0.roots.map(\.slug) } == [["gl.example.com/lab/team/solo"]]
                  && ticks.first?.roots.map(\.me) == [""] && store.pipelineError == nil)
        check("…once glab was asked who it acts as there",
              (try? String(contentsOf: glabLog, encoding: .utf8))?.contains("gl.example.com") == true)
        store.pinRoots(ghRoots)
        ticks = []
        if let ghEnv { setenv("DIPLOMAT_GH", ghEnv, 1) } else { unsetenv("DIPLOMAT_GH") }
        store.me = "latekvo"
        await store.runPipelineSyncOnce()
        check("…and syncs once it is", ticks.count == 1 && store.pipelineError == nil)
        ticks = []
        store.pinRoots(ghRoots + [PRRef.LocalRepo(owner: "lab/team", repo: "solo", path: scratch.path,
                                                  host: "gl.example.com")])
        store.pipelineRoots = ["o/r", "gitlab.com/g/third"]
        try? FileManager.default.removeItem(at: glabLog)
        await store.runPipelineSyncOnce()
        check("glab is not asked who it acts as on a root switched off",
              ticks.count == 1 && (try? String(contentsOf: glabLog, encoding: .utf8))?.contains("gl.example.com") != true)
        store.pipelineRoots = nil
        store.pinRoots(ghRoots)
        Store.pipelineTickOverride = nil
    }

    func syncPeriod() async {
        print("\npipeline: the sync period")
        let env = ProcessInfo.processInfo.environment["DIPLOMAT_PIPELINE_SECS"]
        unsetenv("DIPLOMAT_PIPELINE_SECS")
        let kept = (store.pipelineSyncMinutes, store.pipelineTimedSyncEnded)
        store.pipelineSyncMinutes = Store.pipelineSyncDefault
        check("the sync is every pipeline.json syncSecs until its setting is set",
              Store.pipelineSyncDefault == 5 && store.pipelineSyncInterval == 300)
        store.pipelineSyncMinutes = 20
        check("…and every pipelineSyncMinutes once it is, which the screen says",
              store.pipelineSyncInterval == 1200
                  && PipelineView.statusText(nil, store: store).contains(" · every 20m"))
        store.pipelineSyncMinutes = 0
        let low = store.pipelineSyncMinutes
        store.pipelineSyncMinutes = 500
        check("…held to 1-120 minutes", low == 1 && store.pipelineSyncMinutes == 120)
        setenv("DIPLOMAT_PIPELINE_SECS", "90", 1)
        check("DIPLOMAT_PIPELINE_SECS wins over it", store.pipelineSyncInterval == 90)
        unsetenv("DIPLOMAT_PIPELINE_SECS")
        store.pipelineSyncMinutes = 5
        store.pipelineTimedSyncEnded = Date().addingTimeInterval(-120)
        let before = store.pipelineSyncWait
        store.pipelineSyncMinutes = 1
        check("a shorter period is due from the last sync's end",
              abs(before - 180) < 2 && store.pipelineSyncWait <= 0)
        let sleeping = Task { () -> Date in
            await store.pipelineSleep.sleep(30)
            return Date()
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let changed = Date()
        store.pipelineSyncMinutes = 2
        check("…and a change wakes the loop's wait", await sleeping.value.timeIntervalSince(changed) < 1)
        (store.pipelineSyncMinutes, store.pipelineTimedSyncEnded) = kept
        if let env { setenv("DIPLOMAT_PIPELINE_SECS", env, 1) }
    }

    func screenContents() async {
        print("\npipeline: what the screen shows")
        let fastIssue = item(issue, .issue, author: "bob")
        var donePR = item(pr, .pr, author: "latekvo")
        donePR.lane = .done
        donePR.stage = .merged
        let lone = item("https://github.com/o/r/issues/90040", .issue, author: "bob")
        let laneResult = PipelineTickResult(
            at: Date(), items: [fastIssue, donePR, lone],
            graph: PipelineGraph(nodes: [.init(id: issue, column: 0, row: 0), .init(id: pr, column: 1, row: 0),
                                         .init(id: lone.id, column: 0, row: 1)],
                                 edges: [.init(from: issue, to: pr, kind: .fixes)]))
        let older = "https://github.com/o/r/issues/10", newer = "https://github.com/o/r/issues/9"
        let fixer = "https://github.com/o/r/pull/11", child = "https://github.com/o/r/issues/12"
        let rows = PipelineLayout.make(PipelineTickResult(
            at: Date(), items: [older, newer, fixer, child].map { item($0, .issue, author: "bob") },
            graph: PipelineGraph(nodes: [.init(id: newer, column: 0, row: 0), .init(id: older, column: 0, row: 1),
                                         .init(id: fixer, column: 1, row: 1), .init(id: child, column: 1, row: 2)],
                                 edges: [.init(from: older, to: fixer, kind: .fixes),
                                         .init(from: older, to: child, kind: .child)])),
                                       lane: nil).cards
        let frames: [CGRect] = [(6, 6), (6, 120), (216, 120), (216, 222)].map {
            CGRect(x: $0.0, y: $0.1, width: 170, height: 88)
        }
        check("groups stack in the core's row order, not by id, each right under the last",
              rows.map(\.item.id) == [newer, older, fixer, child] && rows.map(\.frame) == frames)
        check("a lane keeps each group with any member in it, whole",
              Set(PipelineLayout.make(laneResult, lane: .done).cards.map(\.item.id)) == [issue, pr])
        var minePR = donePR
        minePR.mine = true
        var strayMine = item("https://github.com/o/r/issues/90041", .issue, author: "latekvo")
        strayMine.mine = true
        var ofMine = laneResult
        ofMine.items = [fastIssue, minePR, lone, strayMine]
        let cut = PipelineView.mineOnly(ofMine)
        check("Only mine keeps each group with a card of the operator's, whole, and nothing else",
              cut.items.map(\.id) == [issue, pr, strayMine.id] && cut.graph.nodes.map(\.id) == [issue, pr]
                  && cut.graph.edges == laneResult.graph.edges
                  && PipelineView.mineOnly(laneResult).items.isEmpty)

        // o/r#90050 is fixed by a PR of o/web; OPS's team names no root.
        let mine = "https://github.com/o/r/issues/90050", crossFix = "https://github.com/o/web/pull/90051"
        let webIssue = "https://github.com/o/web/issues/90052", webFix = "https://github.com/o/web/pull/90053"
        let engIssue = "https://linear.app/acme/issue/ENG-90054", opsIssue = "https://linear.app/acme/issue/OPS-90055"
        let labIssue = "https://gitlab.com/g/third/-/issues/90056"
        func inRepo(_ id: String, _ repo: String, _ source: PipelineSource = .github) -> PipelineItem {
            var it = item(id, id.contains("/pull/") ? .pr : .issue, source: source, author: "bob")
            it.repo = repo
            return it
        }
        let (keptRoots, keptResult, keptTeams) = (store.roots, store.pipelineResult, store.pipelineLinearTeamsRaw)
        store.pinRoots(keptRoots + [PRRef.LocalRepo(owner: "o", repo: "web", path: scratch.path)])
        store.pipelineLinearTeamsRaw = "ENG=O/Web, OPS=g/fourth"
        store.pipelineResult = PipelineTickResult(
            at: Date(),
            items: [inRepo(mine, "o/r"), inRepo(crossFix, "o/web"), inRepo(webIssue, "o/web"),
                    inRepo(webFix, "o/web"), inRepo(engIssue, "ENG", .linear), inRepo(opsIssue, "OPS", .linear),
                    inRepo(labIssue, "gitlab.com/g/third", .gitlab)],
            graph: PipelineGraph(nodes: [.init(id: mine, column: 0, row: 0), .init(id: crossFix, column: 1, row: 0),
                                         .init(id: webIssue, column: 0, row: 1), .init(id: webFix, column: 1, row: 1),
                                         .init(id: engIssue, column: 0, row: 2), .init(id: opsIssue, column: 0, row: 3),
                                         .init(id: labIssue, column: 0, row: 4)],
                                 edges: [.init(from: mine, to: crossFix, kind: .fixes),
                                         .init(from: webIssue, to: webFix, kind: .fixes)]),
            notices: ["o/web: a page timed out"])
        func shown() -> [String] { store.pipelineShown?.items.map(\.id) ?? [] }
        store.selectedRepo = "o/r"
        check("the screen shows the picked root's groups whole and those in no root, no other root's",
              shown() == [mine, crossFix, opsIssue]
                  && store.pipelineShown?.graph.nodes.map(\.id) == [mine, crossFix, opsIssue]
                  && store.pipelineShown?.graph.edges == [.init(from: mine, to: crossFix, kind: .fixes)]
                  && store.pipelineShown?.notices == ["o/web: a page timed out"])
        store.selectedRepo = "o/web"
        check("…a Linear issue in the root its team names",
              shown() == [mine, crossFix, webIssue, webFix, engIssue, opsIssue])
        store.selectedRepo = "gitlab.com/g/third"
        check("…and on a GitLab root, its own and those in no root",
              shown() == [opsIssue, labIssue]
                  && PipelineLayout.make(store.pipelineShown!, lane: nil).cards.map(\.item.id) == [opsIssue, labIssue])
        store.selectedRepo = ""
        store.pinRoots(keptRoots)
        store.pipelineLinearTeamsRaw = keptTeams
        store.pipelineResult = keptResult
        var eng = items[2]
        eng.repo = "ENG"
        var ops = items[2]
        ops.repo = "OPS"
        store.pipelineLinearTeamsRaw = "ENG=o/r, OPS=g/third"
        check("a Linear issue's code can be read when its team names a GitHub root; a GitHub item's always",
              store.pipelineRooted(eng) && !store.pipelineRooted(ops) && store.pipelineRooted(items[0]))
        check("…and Rate now is offered on it only then", store.pipelineCanRate(eng) && !store.pipelineCanRate(ops))
        store.pipelineLinearTeamsRaw = "ENG=o/r"
        var theirPR = item(pr, .pr, author: "carol")
        theirPR.writable = false
        var closedIssue = item(issue, .issue, author: "bob")
        closedIssue.state = "closed"
        closedIssue.writable = false
        let myPR = item(pr, .pr, author: "LateKvo")
        check("Rate now: an open issue whose code can be read, my own open PR",
              PipelineView.canRate(items[0], me: "latekvo", rooted: true)
                  && PipelineView.canRate(myPR, me: "latekvo", rooted: true)
                  && !PipelineView.canRate(theirPR, me: "latekvo", rooted: true)
                  && !PipelineView.canRate(myPR, me: "", rooted: true)
                  && !PipelineView.canRate(ops, me: "latekvo", rooted: false)
                  && !PipelineView.canRate(closedIssue, me: "latekvo", rooted: true))
        store.usernameOverride = "alice"
        check("…the PR mine by gh's account, as the sync judges it, not by the Settings username",
              store.pipelineCanRate(myPR) && !store.pipelineCanRate(item(pr, .pr, author: "alice")))
        store.usernameOverride = "latekvo"
        check("why Start fix cannot: assigned, else the hold, else the switch or the scope",
              store.pipelineFixUnknown(heldItems[2]) == "Linear team ENG has no root to fix it in"
                  && store.pipelineFixUnknown(assigned[0]) == "It is assigned to someone else"
                  && store.pipelineFixUnknown(items[2])
                      == "Diplomat has this Linear issue's text only while Open fix PRs is on and Whose issues takes it in")
        var mergedPR = myPR
        mergedPR.writable = false
        mergedPR.state = "merged"
        var humanPR = myPR
        humanPR.stage = .human
        humanPR.lane = .human
        check("writable: the same words for any item, promising no step its stage may not take",
              [humanPR, items[0]].allSatisfy {
                  PipelineTint.access($0) == "Writable: Diplomat may label it and act on it."
              })
        check("read only: said of every item Diplomat may not write, whatever kept it so",
              [mergedPR, theirPR, closedIssue].allSatisfy {
                  PipelineTint.access($0) == "Read only: Diplomat shows it and writes nothing to it."
              })
        var heldBy = theirPR
        heldBy.assignees = ["dave", "erin"]
        check("…and who it is by and assigned to",
              PipelineTint.people(heldBy) == "By @carol · assigned to @dave, @erin"
                  && PipelineTint.people(items[2]) == "By Bob · unassigned")
        heldBy.hold = "@carol is on the prompt-injection ban list"
        check("a hold is said as one",
              PipelineTint.hover(heldBy).components(separatedBy: "\n")
                  .contains("Held: @carol is on the prompt-injection ban list"))
        store.pipelineResult = nil
        check("a sync that read nothing of the picked root says what it did not read",
              PipelineView.emptyText(enabled: true, synced: true, repo: "o/r", unread: true)
                  == "The last sync did not read all of o/r, and found no open issue or PR in what it did.")
        check("…and that it found nothing there",
              PipelineView.emptyText(enabled: true, synced: true, repo: "o/r")
                  == "The last sync found no open issue or PR in o/r."
                  && PipelineView.emptyText(enabled: true, synced: false, repo: "o/r")
                  == "Nothing read yet: the first sync lists every open issue and PR of the repo roots "
                  + "and the tracked Linear teams here."
                  && PipelineView.emptyText(enabled: false, synced: true, repo: "o/r").hasPrefix(
                      "The pipeline is off. Switched on in Settings, it rates every open issue and your own PRs,"))
        check("…and, the pipeline switched off for it, where to switch it on, under the master switch",
              PipelineView.emptyText(enabled: true, synced: true, repo: "o/r", unread: true, off: true)
                  == "The pipeline is off for o/r. Switch it on in Settings → Pipeline → Repos."
                  && PipelineView.emptyText(enabled: false, synced: true, repo: "o/r", off: true).hasPrefix(
                      "The pipeline is off. Switched on in Settings,"))
        check("…and, its cards none of them the operator's, how to see them",
              PipelineView.emptyText(enabled: false, synced: true, repo: "gitlab.com/o/r", unread: true, notMine: true)
                  == "Nothing in gitlab.com/o/r is yours: no issue or PR you opened or are assigned. "
                  + "Turn Only mine off to see everyone's.")
        check("the status line counts every root a sync reads",
              PipelineView.statusText(nil, store: store).hasPrefix("Open issues and PRs of 2 repo roots and Linear ENG · "))
        let cal = Calendar.current
        let synced = cal.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 12, minute: 5))!
        check("the last sync: its time today, its date too on any other day",
              PipelineTint.syncTime(synced, now: synced.addingTimeInterval(3600)) == Fmt.clock(synced)
                  && PipelineTint.syncTime(synced, now: synced.addingTimeInterval(3 * 86400)) == "Nov 20 12:05")

        await PipelineTest.linearLogin(store, check: check)

        if let harness = ProcessInfo.processInfo.environment["DIPLOMAT_PIPELINE_E2E"], !harness.isEmpty {
            await PipelineTest.live(store, harness: URL(fileURLWithPath: harness), check: check)
        }

        print(pass ? "\nPIPELINE TEST: PASS" : "\nPIPELINE TEST: FAIL")
    }

    func finish() {
        Store.pipelineTickOverride = nil
        AgentProbes.pinDump(nil)
        try? FileManager.default.removeItem(at: scratch)
    }
}

/// `DIPLOMAT_PIPELINE_TEST=1`: the app's half of a pipeline sync (the core's is pinned in
/// `DiplomatCoreSmoke`). Composed results go straight to `applyPipeline`, and
/// `Store.pipelineTickOverride` stands in for the core's tick, so no `gh`, `claude` or
/// Linear; only `DIPLOMAT_PIPELINE_E2E` adds real syncs, against stubs (`live`).
///
/// Starts no agent: the queue is drained only by the poll a headless Store never starts.
enum PipelineTest {
    @discardableResult
    @MainActor
    static func run() async -> Bool {
        let run = PipelineTestRun()
        defer { run.finish() }
        run.setUp()
        run.syncSettings()
        run.policy()
        await run.effectAsks()
        await run.sameStamp()
        await run.kindSwitches()
        await run.rootSwitchedOff()
        await run.answeredRun()
        await run.keptRecords()
        await run.cancelledAsk()
        await run.feedToldOnce()
        await run.alreadyRunning()
        await run.gitLabRatings()
        await run.heldForItems()
        await run.masterSwitch()
        await run.forces()
        await run.syncsHeld()
        run.startFix()
        run.screenActions()
        run.severalCards()
        run.connectors()
        run.arrowKeys()
        run.identity()
        await run.controlJson()
        await run.fixScope()
        await run.fixScopeHolds()
        await run.ownAndOtherResults()
        await run.switchedBackOn()
        await run.judgedOldAsk()
        await run.linearFixReadOtherwise()
        await run.unowedAsks()
        await run.concludedRecords()
        await run.whoseWork()
        await run.ratings()
        await run.unowedRatings()
        await run.ratingBay()
        await run.cancelledRating()
        await run.guards()
        await run.syncPeriod()
        await run.screenContents()
        return run.pass
    }

    /// The Settings row's Linear login through the real `LinearLogin`, into the scratch
    /// `DIPLOMAT_PIPELINE_DIR`, with `Store.linearLoginOverride` standing in for the browser
    /// (`StubBrowser`) and Linear.
    @MainActor
    fileprivate static func linearLogin(_ store: Store, check: (String, Bool) -> Void) async {
        print("\npipeline: the Linear login")
        let override = ProcessInfo.processInfo.environment[LinearAPI.envVar]
        unsetenv(LinearAPI.envVar)
        defer {
            if let override { setenv(LinearAPI.envVar, override, 1) }
            Store.linearLoginOverride = nil
        }
        let file = PipelineLog.dir.appendingPathComponent("linear-login.json").path
        func summary() -> String { SettingsView.linearLoginSummary(store) }
        func mcp(secs: Double) -> CoreAssets.PipelineModel.LinearMCP {
            try! JSONDecoder().decode(CoreAssets.PipelineModel.LinearMCP.self, from: Data("""
                {"url": "https://linear.invalid/mcp", "authorize": "https://linear.invalid/authorize",
                 "token": "https://linear.invalid/token", "register": "https://linear.invalid/register",
                 "revoke": "https://linear.invalid/token", "scope": "read write",
                 "redirect": "http://127.0.0.1:{port}/linear/callback",
                 "ports": [41870, 41871, 41872], "signInSecs": \(secs), "refreshMarginSecs": 600}
                """.utf8))
        }
        let granted = (200, #"{"access_token": "a1", "expires_in": 86399, "refresh_token": "r1"}"#)
        var sent: [SlackAPI.Request] = []
        /// Linear's MCP server, OAuth included, and its GraphQL API, which knows only the key
        /// `lin_api_selftest`.
        func linear(token: (Int, String), revoke: Int = 200) -> SlackAPI.Transport {
            { request in
                sent.append(request)
                func json(_ obj: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: obj) }
                let url = request.url.absoluteString
                if url.hasSuffix("/register") { return (201, [:], json(["client_id": "diplomat-selftest"])) }
                // Revocation is at the token endpoint, as Linear's is.
                if url.hasSuffix("/token") {
                    if String(decoding: request.body, as: UTF8.self).contains("token_type_hint=") {
                        return (revoke, [:], Data())
                    }
                    return (token.0, [:], Data(token.1.utf8))
                }
                let call = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
                if url.hasSuffix("/mcp") {
                    let id = call?["id"] ?? NSNull()
                    switch call?["method"] as? String {
                    case "initialize":
                        return (200, ["mcp-session-id": "s1"],
                                json(["jsonrpc": "2.0", "id": id, "result": ["protocolVersion": "2025-06-18"]]))
                    case "notifications/initialized":
                        return (202, [:], Data())
                    case "tools/call" where (call?["params"] as? [String: Any])?["name"] as? String == "whoami":
                        let me = #"{"user": {"id": "u1", "name": "Ada Lovelace"}, "workspace": {"name": "Acme"}}"#
                        return (200, [:], json(["jsonrpc": "2.0", "id": id,
                                                "result": ["content": [["type": "text", "text": me]]]]))
                    default:
                        return (400, [:], Data())
                    }
                }
                guard call?["operationName"] as? String == "Viewer" else { return (400, [:], Data()) }
                guard request.headers["Authorization"] == "lin_api_selftest" else {
                    return (400, [:], json(["errors": [["message": "Authentication required, not authenticated"]]]))
                }
                return (200, [:], json(["data": ["viewer": ["name": "Ada Lovelace"], "organization": ["name": "Acme"]]]))
            }
        }
        /// Runs `during` once `action` is under way (`busy`, for up to 5s), then waits for it to end.
        func underWay(_ action: @escaping @MainActor () async -> Void, busy: () -> Bool,
                      during: () async -> Void) async {
            let running = Task { await action() }
            for _ in 0..<500 {
                await Task.yield()
                if busy() { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            await during()
            await running.value
        }
        /// `during` runs once the sign-in starts, or once its page is handed over (`page`).
        func signIn(_ browser: StubBrowser, secs: Double = 10, token: (Int, String) = granted, page: Bool = false,
                    during: () async -> Void = {}) async {
            Store.linearLoginOverride = (open: browser.open, mcp: mcp(secs: secs), transport: linear(token: token))
            await underWay({ await store.signInToLinear() },
                           busy: { page ? store.linearSignInPage != nil : store.linearSigningIn }, during: during)
        }
        /// Whether the row showed it under way.
        func signOut(revoke: Int) async -> Bool {
            Store.linearLoginOverride = (open: { _ in false }, mcp: mcp(secs: 10),
                                         transport: linear(token: granted, revoke: revoke))
            var busy = false
            Store.linearBusyGate = { busy = store.linearSigningOut }
            await store.signOutOfLinear()
            Store.linearBusyGate = nil
            return busy
        }

        check("not signed in: the row says so", store.linearLogin == nil && !store.linearSigningIn
              && store.linearLoginNote == nil && summary() == "Not signed in")
        setenv(LinearAPI.envVar, "lin_api_selftest", 1)
        check("…and that $DIPLOMAT_LINEAR_TOKEN wins over the login once set",
              summary() == "$DIPLOMAT_LINEAR_TOKEN, which wins over the login")
        unsetenv(LinearAPI.envVar)

        var waiting = ""
        var cleared = false
        var again = 0.0
        var lateOpened = true
        let started = Date()
        store.linearLoginNote = "an earlier sign-in's failure"
        await signIn(StubBrowser(code: nil), page: true) {
            waiting = summary()
            cleared = store.linearLoginNote == nil
            let second = Date()
            await store.signInToLinear()
            again = Date().timeIntervalSince(second)
            store.cancelLinearSignIn()
            let late = URL(string: "https://linear.invalid/late")!
            store.openLinearPage(late)
            lateOpened = store.linearSignInPage?.url == late
        }
        check("signing in: the row waits for the browser it opened, the last note cleared",
              waiting == "Waiting for the browser…" && cleared)
        check("…a second Sign in… meanwhile starts none", again < 1)
        check("…a page handed over once cancelled is not opened", !lateOpened)
        check("Cancel: the sign-in stops at once, and nothing is said to have failed",
              Date().timeIntervalSince(started) < 5 && !store.linearSigningIn && store.linearLogin == nil
                  && store.linearSignInPage == nil && summary() == "Not signed in")

        setenv(LinearAPI.envVar, "lin_api_selftest", 1)
        await signIn(StubBrowser(code: nil), secs: 1) { waiting = summary() }
        check("a browser that never comes back: the sign-in gives up, said over $DIPLOMAT_LINEAR_TOKEN's line",
              waiting == "Waiting for the browser…"
                  && summary() == "Linear sign-in was not finished in the browser in time" && store.linearLogin == nil)
        unsetenv(LinearAPI.envVar)

        let refused = StubBrowser(code: "stale")
        await signIn(refused, token: (400, #"{"error": "invalid_grant", "error_description": "The code expired"}"#))
        check("a code Linear refuses: said, in the row and the browser, and nothing saved",
              summary() == "Linear gave no token: invalid_grant: The code expired"
                  && refused.shown().map { $0.contains("Linear gave no token") } == [true]
                  && store.linearLogin == nil && !FileManager.default.fileExists(atPath: file))

        var ticks = 0
        /// The login the row showed as the last sync began.
        var shown: LinearLogin.Method?
        let counted: @MainActor (PipelineSettings) -> PipelineTickResult = { _ in
            ticks += 1
            shown = store.linearLogin?.method
            return PipelineTickResult(at: Date())
        }
        Store.pipelineTickOverride = counted
        defer { Store.pipelineTickOverride = nil }
        let consented = StubBrowser(code: "c")
        await signIn(consented) { waiting = summary() }
        for _ in 0..<200 where ticks == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        check("signed in: as whom Linear said, saved in the pipeline's directory",
              waiting == "Waiting for the browser…" && !store.linearSigningIn && store.linearLoginNote == nil
                  && summary() == "Signed in as Ada Lovelace (Acme) through Linear's MCP server"
                  && store.linearLogin?.method == .mcp && store.linearLogin?.clientID == "diplomat-selftest"
                  && store.linearLogin?.refreshToken == "r1" && store.linearLogin == LinearLogin.saved()
                  && consented.shown().map { $0.contains("Diplomat is signed in to Linear as Ada Lovelace (Acme).") }
                      == [true])
        check("…and then a sync runs", ticks == 1 && shown == .mcp)
        let kept = try? Data(contentsOf: URL(fileURLWithPath: file))
        try? FileManager.default.removeItem(atPath: file)
        store.linearSigningOut = true
        await store.runPipelineSyncOnce()
        check("a sync during a sign-out leaves the row to it", store.linearLogin != nil)
        store.linearSigningOut = false
        await store.runPipelineSyncOnce()
        check("…any other reads the login again: one the sync forgot is gone", store.linearLogin == nil)
        try? kept?.write(to: URL(fileURLWithPath: file))
        store.refreshLinearLogin()
        Store.pipelineTickOverride = nil

        let busy = await signOut(revoke: 200)
        check("Sign out: busy until Linear answers, then signed out and the login gone",
              busy && !store.linearSigningOut && store.linearLogin == nil && store.linearLoginNote == nil
                  && summary() == "Not signed in" && !FileManager.default.fileExists(atPath: file))

        await signIn(StubBrowser(code: "c"))
        let signedIn = store.linearLogin != nil
        _ = await signOut(revoke: 503)
        check("Linear refusing the revocation: signed out all the same, and said",
              signedIn && store.linearLogin == nil && !FileManager.default.fileExists(atPath: file)
                  && summary() == "Signed out, but Linear answered HTTP 503 to the revocation")

        let exchanging = DispatchSemaphore(value: 0)
        Store.linearLoginOverride = (open: StubBrowser(code: "c").open, mcp: mcp(secs: 10), transport: { request in
            guard request.url.absoluteString.hasSuffix("/token") else { return try linear(token: granted)(request) }
            exchanging.signal()
            Thread.sleep(forTimeInterval: 0.5)
            return (400, [:], Data(#"{"error": "invalid_grant"}"#.utf8))
        })
        await underWay({ await store.signInToLinear() }, busy: { exchanging.wait(timeout: .now()) == .success }) {
            store.cancelLinearSignIn()
        }
        check("Cancel once the browser is back: Linear then refusing the code says nothing",
              store.linearLoginNote == nil && summary() == "Not signed in")

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("diplomat-selftest-\(getpid())"))
        defer { pasteboard.releaseGlobally() }
        let byHand = StubBrowser(code: "c")
        var unopened = ""
        var copied: String?
        await signIn(StubBrowser(code: nil, opens: false), page: true) {
            unopened = summary()
            store.copyLinearPage(to: pasteboard)
            copied = pasteboard.string(forType: .string)
            if let copied, let url = URL(string: copied) { _ = byHand.open(url) }
        }
        check("no browser: still waiting, and Copy link hands over the page",
              unopened == "No browser opened: Copy link and paste it into one"
                  && copied?.hasPrefix("https://linear.invalid/authorize?client_id=diplomat-selftest&") == true)
        check("…whose visit signs in", store.linearLogin?.user == "Ada Lovelace"
              && byHand.shown().map { $0.contains("signed in to Linear") } == [true])
        _ = await signOut(revoke: 200)

        (ticks, shown) = (0, nil)
        Store.pipelineTickOverride = counted
        Store.linearLoginOverride = (open: { _ in false }, mcp: mcp(secs: 10), transport: linear(token: granted))
        sent = []
        store.linearKey = ""
        await store.signInToLinearWithKey()
        check("an API key: a blank one is refused before Linear is asked, the field left open",
              summary() == "No Linear API key was given" && sent.isEmpty && store.linearKey == ""
                  && store.linearLogin == nil)
        store.linearKey = "lin_api_wrong"
        await store.signInToLinearWithKey()
        check("…one Linear refuses: said, left in the field, and nothing saved",
              summary() == "Linear answered HTTP 400: Authentication required, not authenticated"
                  && store.linearKey == "lin_api_wrong" && store.linearLogin == nil
                  && !FileManager.default.fileExists(atPath: file))
        store.linearKey = nil
        let cancelled = summary()
        store.linearLoginNote = "Signed out, but Linear answered HTTP 503 to the revocation"
        store.linearKey = ""
        check("…Cancel closes the field and its note, and opening it clears an older one",
              cancelled == "Not signed in" && summary() == "Not signed in")
        store.linearKey = "  lin_api_selftest\n"
        sent = []
        var saving = false
        Store.linearBusyGate = {
            saving = store.linearSavingKey && store.linearLoginNote == nil && summary() == "Checking the key with Linear…"
            await store.signInToLinearWithKey()
        }
        await store.signInToLinearWithKey()
        Store.linearBusyGate = nil
        for _ in 0..<200 where ticks == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        check("…a good one: busy until Linear answers, a second Save meanwhile asking nothing, then saved trimmed",
              saving && !store.linearSavingKey && sent.count == 1 && store.linearLoginNote == nil
                  && store.linearLogin?.method == .key && store.linearLogin?.accessToken == "lin_api_selftest"
                  && store.linearLogin == LinearLogin.saved())
        check("…the field closed, the row naming the key, and then a sync run",
              store.linearKey == nil && summary() == "Signed in as Ada Lovelace (Acme) with an API key"
                  && ticks == 1 && shown == .key)
        sent = []
        let forgetting = await signOut(revoke: 503)
        check("…Sign out forgets the key and asks Linear nothing",
              forgetting && store.linearLogin == nil && !FileManager.default.fileExists(atPath: file) && sent.isEmpty
                  && store.linearLoginNote == nil && summary() == "Not signed in")
    }

    fileprivate static func segments(in view: NSView?) -> [[String]] {
        guard let view else { return [] }
        let own = (view as? NSSegmentedControl).map { c in (0..<c.segmentCount).compactMap(c.label(forSegment:)) }
        return [own].compactMap { $0 } + view.subviews.flatMap(segments)
    }

    /// Every `T` in `view`'s hierarchy, in drawing order.
    fileprivate static func views<T: NSView>(in view: NSView?) -> [T] {
        guard let view else { return [] }
        return [view as? T].compactMap { $0 } + view.subviews.flatMap { views(in: $0) as [T] }
    }

    /// `DIPLOMAT_PIPELINE_E2E=<dir>`: real syncs (`PipelineTick.run`) of `acme/app`, checked
    /// out at `<dir>/checkout`, through the stubs DIPLOMAT_GH, DIPLOMAT_CLAUDE and
    /// DIPLOMAT_LINEAR_API name, which log to `<dir>/gh.log`, `claude.log` and `linear.log`,
    /// GitHub's state in `<dir>/gh-state.json`. None of these is in the repo: whoever runs it
    /// supplies an operator `op`, the account gh acts as; #1, rated low/low, and op's PR #2
    /// fixing it, fast-tracked and clean at its head; unrated #5, and #6 by mallory, whom the
    /// Linear stub bans at the first sync's re-check of ENG-1, after the core's last read of
    /// the ban list; someone else's PR #4; and Linear's ENG-1, claude rating each low/low.
    /// Reading #2 again before merging it, the stub writes `<dir>/flip-merge` and waits for
    /// control.json to say merge is off; read after its merge, a PR is merged by op, and a
    /// comment on it posts. While the
    /// state's `readErrors` is set, the `Repo` read answers with that error beside its data,
    /// and while its `queuedErrors` is, a `Queued` read fails. The state's `later` holds
    /// low/low #7 and op's draft PR #3 fixing it, likewise clean, and its `more` low/low #8
    /// and #9, its `extra` low/low #10 and #11, its `review` low/low #13 and op's PR #12
    /// fixing it, fast-tracked with no clean marker, its `twins` low/low #30 labelled `wip`,
    /// low/low #31 and high/high #32. While its `holdReads` is above 0, a `Repo` read writes
    /// its ordinal to `<dir>/held` and waits for `<dir>/go` to say the same. `acme/web`,
    /// checked out at `<dir>/checkout-web`, is empty. `<dir>/linear-state.json`'s `later`
    /// adds Linear's low/low ENG-2, its `extra` ENG-3, its `twins` ENG-4, triaged and
    /// attached to #31, and ENG-5, attached to #32; its `done` names the issues Linear no
    /// longer lists, its `text` an issue's edited text.
    @MainActor
    fileprivate static func live(_ store: Store, harness: URL, check: (String, Bool) -> Void) async {
        print("\npipeline: real syncs against the stubs in \(harness.path)")
        func log(_ name: String) -> [Any] {
            let text = (try? String(contentsOf: harness.appendingPathComponent(name), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        }
        func ghWrites() -> [String] {
            log("gh.log").compactMap { $0 as? [String] }
                .filter { $0.first != "api" || $0.contains("-X") }
                .map { $0.joined(separator: " ") }
        }
        func linearWrites() -> [String] {
            log("linear.log").compactMap { ($0 as? [String: Any])?["op"] as? String }
                .filter { !["Issues", "Issue", "Recheck", "Queued", "Labels", "Attached"].contains($0) }
        }
        func truncate() {
            for name in ["gh.log", "linear.log", "claude.log"] {
                try? Data().write(to: harness.appendingPathComponent(name))
            }
        }
        func feed() -> [String] {
            AuditLog.read()
                .filter { $0.action.hasPrefix("pipeline-") || ["queue-drop", "queue-cancel"].contains($0.action) }
                .map { "\($0.source) \($0.action) \($0.detail)" }.reversed()
        }
        func ids() -> [String] { store.queuedTasks.map(\.id).sorted() }
        func prompt(_ key: String) -> String { store.queuedTasks.first { $0.id == key }?.job.prompt ?? "" }
        func ask(_ key: String) -> Store.RequestedWork? { store.requestedWork.first { $0.key == key } }
        func item(_ number: Int, _ kind: String = "issues") -> PipelineItem? {
            store.pipelineResult?.items.first { $0.id == "https://github.com/acme/app/\(kind)/\(number)" }
        }
        func patch(_ change: (inout [String: Any]) -> Void) {
            let state = harness.appendingPathComponent("gh-state.json")
            guard var github = (try? Data(contentsOf: state))
                .flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else { return }
            change(&github)
            try? JSONSerialization.data(withJSONObject: github).write(to: state)
        }
        func assign(_ number: Int, _ who: [String]) {
            patch { github in
                var issues = github["issues"] as? [[String: Any]] ?? []
                for i in issues.indices where issues[i]["number"] as? Int == number { issues[i]["assignees"] = who }
                github["issues"] = issues
            }
        }
        func sync() async {
            // Events are stamped to the second; a sync in a later one tells them apart.
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            truncate()
            await store.runPipelineSyncOnce()
        }
        let banned = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DA_BAN_DIR"] ?? "")
            .appendingPathComponent("banned.json")
        try? FileManager.default.removeItem(at: banned)
        defer { try? FileManager.default.removeItem(at: banned) }

        Store.pipelineTickOverride = nil
        var told: [(queued: [String], held: [String])] = []
        var live = store
        Store.pipelineTickLive = { settings in
            let recorded = live.loadPipelineAttempts().keys.map {
                $0.replacingOccurrences(of: "^pipeline-(fix|review):", with: "", options: .regularExpression)
            }
            let asked = (live.queuedTasks + live.startingTasks).filter { $0.job.counter == .pipeline }.compactMap(\.job.prURL)
            told.append((settings.queued, Set(asked + recorded).sorted()))
        }
        defer { Store.pipelineTickLive = nil }
        store.usernameOverride = "op"
        store.me = ""
        store.pinRoots([PRRef.LocalRepo(owner: "acme", repo: "app",
                                        path: harness.appendingPathComponent("checkout").path)])
        store.pipelineEnabled = true
        store.pipelineRate = true
        store.pipelineMirrorGitHub = true
        store.pipelineMirrorLinear = true
        store.pipelineMirrorGitLab = false
        store.pipelineMirrorScope = .all
        store.pipelineFix = true
        store.pipelineFixScope = .all
        store.pipelineFastTrack = true
        store.pipelineMerge = true
        store.pipelineFracture = false
        store.pipelineLinearTeamsRaw = "ENG=acme/app"
        store.pipelineForce = PipelineSettings.Force()
        store.pipelineResult = nil
        store.requestedWork = []
        store.queuedTasks = []
        store.savePipelineAttempts([:])
        store.pinAgentRows([])
        let feedBefore = feed().count

        let flip = harness.appendingPathComponent("flip-merge")
        let flipper = Task { @MainActor in
            while !FileManager.default.fileExists(atPath: flip.path) && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if !Task.isCancelled { store.pipelineMerge = false }
        }
        truncate()
        await store.runPipelineSyncOnce()
        flipper.cancel()
        let writes = ghWrites()
        print("  sync 1 gh writes:\n" + writes.map { "    gh \($0)" }.joined(separator: "\n"))
        print("  sync 1 hooks: \(log("hooks.log"))")
        let flipped = log("hooks.log").compactMap { $0 as? [String: Any] }.first { $0["flip"] != nil }
        check("sync 1 reads gh's account first", store.me == "op")
        check("sync 1: merge switched off mid-sync reaches the core through control.json, and #2 is not merged",
              (flipped?["control"] as? [String: Any])?["merge"] as? Bool == false
                  && !store.pipelineMerge && !writes.contains { $0.hasPrefix("pr merge") }
                  && store.pipelineResult?.notices == ["Merge is switched off, so this sync took no merge step past that"])
        check("…while gh labels #6, #5 low/low and #2 cleared",
              writes.filter { $0.contains("/issues/") } == [
                  "api -X POST repos/acme/app/issues/6/labels -f labels[]=risk:low",
                  "api -X POST repos/acme/app/issues/6/labels -f labels[]=complexity:low",
                  "api -X POST repos/acme/app/issues/5/labels -f labels[]=risk:low",
                  "api -X POST repos/acme/app/issues/5/labels -f labels[]=complexity:low",
                  "api -X POST repos/acme/app/issues/2/labels -f labels[]=diplomat:cleared",
              ])
        check("…claude rates four, and Linear labels ENG-1 low/low",
              log("claude.log").count == 4 && linearWrites() == ["AddLabel", "AddLabel"])
        let fixKey = "issues:acme/app#5", linearKey = "issues:linear:ENG-1"
        let effects = store.pipelineResult?.effects.map { "\($0.url) \($0.author)" } ?? []
        print("  sync 1 effects: \(effects)")
        check("…#6's fix is emitted under mallory, banned since the core read the list, and not queued",
              effects.contains("https://github.com/acme/app/issues/6 mallory") && ids() == [fixKey, linearKey].sorted()
                  && store.loadPipelineAttempts().keys.allSatisfy { !$0.hasSuffix("/issues/6") })
        check("…the Linear fix's the Linear scope and the pipeline's fix block",
              prompt(linearKey).contains("Take Linear issue ENG-1 (https://linear.app/acme/issue/ENG-1), fix it in acme/app")
                  && prompt(linearKey).contains("Header is blue, should be purple.")
                  && prompt(linearKey).contains("THIS ISSUE IS ON DIPLOMAT'S FAST TRACK"))
        check("…the GitHub fix's the pipeline's fix block, no Linear scope",
              prompt(fixKey).contains("THIS ISSUE IS ON DIPLOMAT'S FAST TRACK") && !prompt(fixKey).contains("Linear issue"))
        let lines = Array(feed().dropFirst(feedBefore))
        print("  sync 1 feed:\n" + lines.map { "    \($0)" }.joined(separator: "\n"))
        check("…and the feed has the notice and each ask once",
              lines.count == 3 && lines.filter { $0.hasPrefix("auto pipeline-fix ") }.count == 2
                  && lines.contains("auto pipeline-notice Merge is switched off, so this sync took no merge step past that"))

        let queued = ids(), attempts = store.loadPipelineAttempts(), fed = feed().count
        await sync()
        check("sync 2, nothing changed: gh, Linear and claude are only read",
              ghWrites().isEmpty && linearWrites().isEmpty && log("claude.log").isEmpty
                  && !log("gh.log").isEmpty)
        check("…nothing more is queued or attempted, and the feed is told nothing",
              ids() == queued && store.loadPipelineAttempts() == attempts && feed().count == fed)
        let six = item(6)
        print("  #6 as shown: \(six.map(PipelineTint.hover) ?? "(not read)")")
        check("…#6 is held for the ban, said as a hold, and Start fix refuses it with that hold",
              six?.hold == "@mallory is on the prompt-injection ban list"
                  && six.map(PipelineTint.hover)?.contains("\nHeld: @mallory is on the prompt-injection ban list\n") == true
                  && six.map { store.pipelineFixEffect(for: $0) == nil && store.startPipelineFix($0) == $0.hold } == true
                  && ids() == queued)

        let error = "Something went wrong while executing your query."
        assign(5, ["carol"])
        patch { $0["readErrors"] = error }
        await sync()
        print("  sync 3 notices: \(store.pipelineResult?.notices ?? []), unread: \(store.pipelineResult?.unread ?? [])")
        print("  #2 as shown: \(item(2, "pull").map(PipelineTint.hover) ?? "(not read)")")
        check("sync 3, acme/app read with an error and #5 assigned to carol: the root is unread, no ask is withdrawn",
              store.pipelineResult?.unread == ["acme/app"] && item(5)?.writable == false
                  && ids() == queued && ghWrites().isEmpty
                  && Array(feed().dropFirst(fed)) == ["auto pipeline-notice acme/app was read in part: \(error)"])
        check("…and #2 says why it waits", item(2, "pull")?.hold == "acme/app was read only in part"
              && item(2, "pull").map(PipelineTint.hover)?.contains("\nHeld: acme/app was read only in part\n") == true)

        patch { $0["readErrors"] = nil }
        let read = feed().count
        await sync()
        let dropped = Array(feed().dropFirst(read))
        print("  sync 4 feed: \(dropped)")
        check("sync 4, read whole again: #5's queued fix is withdrawn, ENG-1's kept",
              ghWrites().isEmpty && store.pipelineResult?.unread == [] && ids() == [linearKey]
                  && dropped == ["panel queue-drop Issues · #5 · deep - the pipeline no longer owes it, not run"])

        assign(5, [])
        await sync()
        let five = item(5)
        check("sync 5, #5 unassigned: its fix is owed again, and not queued while its attempt cools down",
              store.pipelineResult?.effects.contains { $0.url == "https://github.com/acme/app/issues/5" } == true
                  && ids() == [linearKey])
        check("…Start fix queues it by hand",
              five.map { store.startPipelineFix($0) } == .some(nil) && ask(fixKey)?.byHand == true
                  && ids() == [fixKey, linearKey].sorted())
        let off = feed().count
        truncate()
        store.pipelineFix = false
        let withdrawn = Array(feed().dropFirst(off))
        print("  Open fix PRs off: \(withdrawn)")
        check("Open fix PRs off, before any sync: the fix the sync queued is withdrawn, the one Start fix queued kept",
              ids() == [fixKey] && log("gh.log").isEmpty
                  && withdrawn == ["panel queue-drop Issues · ENG-1 · deep - the pipeline no longer owes it, not run"])
        await sync()
        check("sync 6: no fix is emitted, and the Start fix stays while #5 is fixable",
              store.pipelineResult?.effects.isEmpty == true && ids() == [fixKey]
                  && store.pipelineResult?.fixable.contains("https://github.com/acme/app/issues/5") == true
                  && feed().count == off + 1)

        store.pipelineMerge = true
        await sync()
        print("  sync 7 gh writes: \(ghWrites())")
        check("sync 7, merge switched back on: #2 is merged at the head it was cleared at",
              ghWrites().first == "pr merge 2 -R acme/app --admin --squash --match-head-commit " + String(repeating: "a2", count: 20)
                  && ghWrites().dropFirst().map { $0.hasPrefix("pr comment 2 -R acme/app --body ")
                      && $0.contains("merged automatically at " + String(repeating: "a2", count: 20)) } == [true]
                  && feed().last == "auto pipeline-merge #2: merged a2a2a2a with --admin --squash")

        patch { github in
            let later = github["later"] as? [String: Any] ?? [:]
            for key in ["issues", "prs"] {
                github[key] = (github[key] as? [Any] ?? []) + (later[key] as? [Any] ?? [])
            }
        }
        await sync()
        let three = item(3, "pull")
        print("  sync 8 gh writes: \(ghWrites())")
        print("  #3 as shown: \(three.map(PipelineTint.hover) ?? "(not read)")")
        check("sync 8, op's draft #3 fixing #7: re-rated, cleared and marked ready, not merged",
              log("claude.log").count == 1
                  && ghWrites() == ["api -X POST repos/acme/app/issues/3/labels -f labels[]=diplomat:cleared",
                                    "pr ready 3 -R acme/app"]
                  && three?.state == "open" && three?.hold == "marked ready for review; merged at a later sync"
                  && three.map(PipelineTint.hover)?.contains("\nHeld: marked ready for review; merged at a later sync\n") == true)
        await sync()
        print("  sync 9 gh writes: \(ghWrites())")
        check("sync 9: #3 is merged at the head it was marked ready at",
              ghWrites().first == "pr merge 3 -R acme/app --admin --squash --match-head-commit " + String(repeating: "a3", count: 20)
                  && ghWrites().dropFirst().map { $0.hasPrefix("pr comment 3 -R acme/app --body ")
                      && $0.contains("merged automatically at " + String(repeating: "a3", count: 20)) } == [true]
                  && feed().last == "auto pipeline-merge #3: merged a3a3a3a with --admin --squash")

        patch { github in
            let more = github["more"] as? [String: Any] ?? [:]
            github["issues"] = (github["issues"] as? [Any] ?? []) + (more["issues"] as? [Any] ?? [])
        }
        let linearState = harness.appendingPathComponent("linear-state.json")
        try? Data(#"{"later": true}"#.utf8).write(to: linearState)
        store.pipelineFix = true
        await sync()
        let eightKey = "issues:acme/app#8", nineKey = "issues:acme/app#9", eng2Key = "issues:linear:ENG-2"
        check("sync 10, Open fix PRs back on, low/low #8, #9 and ENG-2 read: their fixes are queued",
              ids() == [fixKey, eightKey, nineKey, eng2Key].sorted())

        patch { github in
            var issues = github["issues"] as? [[String: Any]] ?? []
            for i in issues.indices where issues[i]["number"] as? Int == 8 { issues[i]["state"] = "CLOSED" }
            github["issues"] = issues
        }
        try? Data(#"{"later": true, "done": ["ENG-2"]}"#.utf8).write(to: linearState)
        let closed = feed().count
        await sync()
        let gone = Array(feed().dropFirst(closed)).sorted()
        print("  sync 11 feed: \(gone)")
        check("sync 11, #8 closed on GitHub and ENG-2 completed on Linear: their queued fixes are withdrawn",
              store.pipelineResult?.unread == [] && ids() == [fixKey, nineKey].sorted()
                  && gone == ["panel queue-drop Issues · #8 · deep - the pipeline no longer owes it, not run",
                              "panel queue-drop Issues · ENG-2 · deep - the pipeline no longer owes it, not run"])

        patch { $0["readErrors"] = error }
        await sync()
        check("sync 12, acme/app read with an error: nothing is withdrawn",
              store.pipelineResult?.unread == ["acme/app"] && ids() == [fixKey, nineKey].sorted())
        let unreadOff = feed().count
        store.pipelineFix = false
        check("…Open fix PRs off: #9's fix is withdrawn at once though its root is unread, the Start fix kept",
              ids() == [fixKey] && Array(feed().dropFirst(unreadOff))
                  == ["panel queue-drop Issues · #9 · deep - the pipeline no longer owes it, not run"])
        await sync()
        check("sync 13, still unread: nothing comes back", store.pipelineResult?.unread == ["acme/app"] && ids() == [fixKey])
        patch { $0["readErrors"] = nil }

        patch { github in
            let extra = github["extra"] as? [String: Any] ?? [:]
            github["issues"] = (github["issues"] as? [Any] ?? []) + (extra["issues"] as? [Any] ?? [])
        }
        try? Data(#"{"later": true, "done": ["ENG-2"], "extra": true}"#.utf8).write(to: linearState)
        store.pipelineFix = true
        await sync()
        let tenKey = "issues:acme/app#10", elevenKey = "issues:acme/app#11", eng3Key = "issues:linear:ENG-3"
        let owing = [fixKey, tenKey, elevenKey, eng3Key].sorted(), left = [fixKey, elevenKey, eng3Key].sorted()
        check("sync 14, low/low #10, #11 and ENG-3 read: their fixes are queued, and may start",
              ids() == owing && store.drainableTasks.map(\.id).sorted() == owing && ask(eng3Key)?.repo == "acme/app")

        func held(_ n: Int) async -> Bool {
            for _ in 0..<1200 {
                if (try? String(contentsOf: harness.appendingPathComponent("held"), encoding: .utf8)) == "\(n)" { return true }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            return false
        }
        func release(_ n: Int) { try? Data("\(n)".utf8).write(to: harness.appendingPathComponent("go")) }
        store.pipelineEnabled = false
        patch { github in
            var issues = github["issues"] as? [[String: Any]] ?? []
            for i in issues.indices where issues[i]["number"] as? Int == 10 { issues[i]["state"] = "CLOSED" }
            github["issues"] = issues
            github["holdReads"] = 2
        }
        store.pipelineEnabled = true
        check("master off, #10 closed, master on: no queued fix may start before a sync",
              ids() == owing && store.drainableTasks.isEmpty)
        try? await Task.sleep(nanoseconds: 1_100_000_000)
        truncate()
        let back = feed().count
        let syncing = Task { @MainActor in await store.runPipelineSyncOnce() }
        let first = await held(1)
        store.pipelineEnabled = false
        store.pipelineEnabled = true
        await store.runPipelineSyncOnce()
        let again = store.pipelineSyncAgain
        release(1)
        let second = await held(2)
        print("  stale sync applied: queue \(ids()), drainable \(store.drainableTasks.map(\.id)), #10 read: \(item(10)?.state ?? "-")")
        check("…a sync begun before master went off and on again reads #10 closed, yet withdraws nothing and lets nothing start",
              first && again && second && item(10)?.state == "closed" && ids() == owing && store.drainableTasks.isEmpty
                  && !store.pipelineJudged && feed().count == back)
        release(2)
        await syncing.value
        let since = Array(feed().dropFirst(back))
        print("  sync begun since: \(since)")
        check("…the sync begun since withdraws #10's fix and lets the rest start",
              ids() == left && store.drainableTasks.map(\.id).sorted() == left && store.pipelineJudged
                  && since == ["panel queue-drop Issues · #10 · deep - the pipeline no longer owes it, not run"])

        store.pinRoots([PRRef.LocalRepo(owner: "acme", repo: "app",
                                        path: harness.appendingPathComponent("checkout").path),
                        PRRef.LocalRepo(owner: "acme", repo: "web",
                                        path: harness.appendingPathComponent("checkout-web").path)])
        let appOld = "pipeline-fix:https://github.com/acme/app/issues/77"
        let linearOld = "pipeline-fix:https://linear.app/acme/issue/ENG-77"
        let webOld = "pipeline-fix:https://github.com/acme/web/issues/78"
        var seeded = store.loadPipelineAttempts()
        for key in [appOld, linearOld, webOld] {
            seeded[key] = ReviewAttempt(requestedAt: "fix", lastDispatchedAt: Date().addingTimeInterval(-2 * 86400),
                                        attempts: 1)
        }
        store.savePipelineAttempts(seeded)
        patch { $0["readErrors"] = error }
        await sync()
        let kept = Set(store.loadPipelineAttempts().keys)
        print("  sync 17 unread: \(store.pipelineResult?.unread ?? []), records: \(kept.sorted())")
        check("sync 17, acme/app read with an error beside acme/web: a lapsed record in acme/app or its Linear team stays, acme/web's goes",
              store.pipelineResult?.unread == ["acme/app"] && kept.isSuperset(of: [appOld, linearOld]) && !kept.contains(webOld))
        patch { $0["readErrors"] = nil }
        await sync()
        let after = Set(store.loadPipelineAttempts().keys)
        check("sync 18, read whole: they go too",
              store.pipelineResult?.unread == [] && after.isDisjoint(with: [appOld, linearOld, webOld]))

        store.pipelineLinearTeamsRaw = "ENG=acme/web"
        let moved = feed().count
        await sync()
        let requeued = Array(feed().dropFirst(moved))
        print("  sync 19 feed: \(requeued), ENG-3 in \(ask(eng3Key)?.repo ?? "-")")
        check("sync 19, Linear's ENG moved to acme/web: ENG-3's queued fix is queued again there",
              ids() == left && ask(eng3Key)?.repo == "acme/web" && prompt(eng3Key).contains("fix it in acme/web")
                  && requeued == ["auto pipeline-fix Issues · ENG-3 · deep queued again: its repo or text changed"])
        let edited = "Typing any letter drops focus."
        try? Data(#"{"later": true, "done": ["ENG-2"], "extra": true, "text": {"ENG-3": "\#(edited)"}}"#.utf8)
            .write(to: linearState)
        await sync()
        check("sync 20, ENG-3 edited on Linear: its queued fix is queued again with the new text",
              ids() == left && ask(eng3Key)?.repo == "acme/web" && prompt(eng3Key).contains(edited)
                  && feed().last == "auto pipeline-fix Issues · ENG-3 · deep queued again: its repo or text changed")

        patch { github in
            let review = github["review"] as? [String: Any] ?? [:]
            for key in ["issues", "prs"] {
                github[key] = (github[key] as? [Any] ?? []) + (review[key] as? [Any] ?? [])
            }
        }
        await sync()
        let twelveKey = "review:acme/app#12", twelve = "https://github.com/acme/app/pull/12"
        let owedReview = "pipeline-review:\(twelve)", elevenFix = "pipeline-fix:https://github.com/acme/app/issues/11"
        func owes() -> [String] {
            store.pipelineResult?.effects.map(\.key).filter { [owedReview, elevenFix].contains($0) }.sorted() ?? []
        }
        check("sync 21, op's PR #12 fixing #13, fast-tracked and not clean at its head: its review is queued",
              ids() == (left + [twelveKey]).sorted() && owes() == [elevenFix, owedReview])
        let called = feed().count
        let cancelLines = [elevenKey, twelveKey].map { key in
            "panel queue-cancel \(store.queuedTasks.first { $0.id == key }?.job.label ?? key) — cancelled, not run"
        }
        store.cancelRequestedWork(elevenKey)
        store.cancelRequestedWork(twelveKey)
        print("  cancelled: \(Array(feed().dropFirst(called)))")
        check("…Cancel on #11's queued fix and #12's queued review takes both off the queue",
              ids() == [fixKey, eng3Key].sorted() && Array(feed().dropFirst(called)) == cancelLines)
        var aged = store.loadPipelineAttempts()
        for key in [elevenFix, owedReview] {
            aged[key]?.lastDispatchedAt.addTimeInterval(-ReviewReconcile.retryMaxBackoff)
        }
        store.savePipelineAttempts(aged)
        await sync()
        await sync()
        let records = [elevenFix, owedReview].map { key in
            store.loadPipelineAttempts()[key].map { "\($0.requestedAt) \($0.attempts) concluded \($0.concludedAt != nil)" } ?? "-"
        }
        print("  syncs 22, 23 records: \(records)")
        check("syncs 22 and 23, past every backoff, still owing both: neither is queued again",
              ids() == [fixKey, eng3Key].sorted() && owes() == [elevenFix, owedReview]
                  && Array(feed().dropFirst(called)) == cancelLines)
        let pushedHead = String(repeating: "c3", count: 20)
        patch { github in
            var prs = github["prs"] as? [[String: Any]] ?? []
            for i in prs.indices where prs[i]["number"] as? Int == 12 { prs[i]["head"] = pushedHead }
            github["prs"] = prs
        }
        await sync()
        let pushedLines = Array(feed().dropFirst(called + cancelLines.count))
        print("  sync 24 feed: \(pushedLines)")
        check("sync 24, a new head pushed to #12: its review is asked for again, at that head",
              ids() == [fixKey, eng3Key, twelveKey].sorted()
                  && store.loadPipelineAttempts()[owedReview].map { $0.requestedAt == pushedHead && $0.attempts == 1 } == true
                  && pushedLines.filter { $0.hasPrefix("auto pipeline-review ") }.count == 1)

        func emptied() {
            for key in ids() { store.cancelRequestedWork(key) }
            store.requestedWork = []
            store.queuedTasks = []
            store.savePipelineAttempts([:])
        }
        // A renamed root: configured as acme-old/app, which GitHub answers as acme/app.
        emptied()
        let checkout = harness.appendingPathComponent("checkout").path
        store.pinRoots([PRRef.LocalRepo(owner: "acme-old", repo: "app", path: checkout)])
        await sync()
        let renamedKey = "issues:acme/app#11"
        let renamedFix = store.pipelineResult?.effects.first { $0.key == elevenFix }
        let renamedLink = store.queuedTasks.first { $0.id == renamedKey }?.job.prURL
        print("  sync 25 #11 effect: \(renamedFix.map { "\(Store.pipelineRepo($0)) \($0.url)" } ?? "-"), run link \(renamedLink ?? "-")")
        check("sync 25, acme-old/app answered as acme/app: #11's fix is queued to run on its effect's link",
              renamedFix.map(Store.pipelineRepo) == "acme-old/app"
                  && renamedLink == "https://github.com/acme/app/issues/11")
        store.cancelRequestedWork(renamedKey)
        var agedRenamed = store.loadPipelineAttempts()
        agedRenamed[elevenFix]?.lastDispatchedAt.addTimeInterval(-ReviewReconcile.retryMaxBackoff)
        store.savePipelineAttempts(agedRenamed)
        await sync()
        let renamedRecord = store.loadPipelineAttempts()[elevenFix]
        print("  sync 26 queue: \(ids()), #11 record concluded: \(renamedRecord.map { $0.concludedAt != nil } ?? false)")
        check("sync 26, past every backoff, still owing it: the cancelled fix is not queued again",
              !ids().contains(renamedKey) && renamedRecord?.concludedAt != nil
                  && store.pipelineResult?.effects.contains { $0.key == elevenFix } == true)

        // A root holding more open issues than a sync reads of it.
        emptied()
        store.pinRoots([PRRef.LocalRepo(owner: "acme", repo: "app", path: checkout)])
        store.pipelineRate = false
        let stamp = ISO8601DateFormatter().string(from: Date())
        patch { github in
            github["issues"] = (github["issues"] as? [Any] ?? []) + [20, 21].map { n -> [String: Any] in
                ["number": n, "title": "Capped \(n)", "body": "It is broken.", "updatedAt": stamp,
                 "labels": ["risk:low", "complexity:low"], "author": "reporter"]
            }
        }
        await sync()
        let readKey = "issues:acme/app#20", pastKey = "issues:acme/app#21"
        check("sync 27: #20's and #21's fixes are queued", Set(ids()).isSuperset(of: [readKey, pastKey]))
        // #22 past the cap too, with a lapsed attempt record and no ask.
        let lapsedKey = "pipeline-fix:https://github.com/acme/app/issues/22"
        var lapsed = store.loadPipelineAttempts()
        lapsed[lapsedKey] = ReviewAttempt(requestedAt: "fix", lastDispatchedAt: Date().addingTimeInterval(-2 * 86400),
                                          attempts: 1)
        store.savePipelineAttempts(lapsed)
        patch { github in
            var issues = github["issues"] as? [[String: Any]] ?? []
            let past = issues.filter { $0["number"] as? Int == 21 }
            issues.removeAll { $0["number"] as? Int == 21 }
            for i in issues.indices where issues[i]["number"] as? Int == 20 { issues[i]["assignees"] = ["bob"] }
            let filler = (1000..<1300).map { n -> [String: Any] in
                ["number": n, "title": "Filler \(n)", "body": "", "updatedAt": "2026-01-01T00:00:00Z",
                 "labels": [] as [String], "author": "reporter"]
            }
            let lapsedIssue: [String: Any] = ["number": 22, "title": "Capped 22", "body": "It is broken.",
                                              "updatedAt": stamp, "labels": ["risk:low", "complexity:low"],
                                              "author": "reporter"]
            github["issues"] = issues + filler + past + [lapsedIssue]
            github["queuedErrors"] = true
        }
        await sync()
        let pastURL = "https://github.com/acme/app/issues/21"
        let readNow = store.pipelineResult?.read ?? []
        let readCapped = [20, 21, 22].map { readNow.contains("https://github.com/acme/app/issues/\($0)") }
        print("  sync 28 unread: \(store.pipelineResult?.unread ?? []), read \(readNow.count), "
              + "#20, #21, #22 read \(readCapped), queue \(ids()), notices \(store.pipelineResult?.notices ?? [])")
        check("sync 28, acme/app read past its cap: #20, read and assigned away, is withdrawn; #21, past the cap and not read by id, stays",
              store.pipelineResult?.unread == ["acme/app"] && readCapped == [true, false, false]
                  && store.pipelineResult?.notices.contains { $0.hasPrefix("\(pastURL), which an ask, an attempt record or a merge whose end no read saw names, could not be read: ") } == true
                  && !ids().contains(readKey) && ids().contains(pastKey))
        check("…and #22's lapsed record, its item unread, is kept", store.loadPipelineAttempts()[lapsedKey] != nil)
        store.pipelineRate = true

        store.usernameOverride = "alice"
        await sync()
        let twelveAsk = store.pipelineResult?.effects.first { $0.key == owedReview }.flatMap(store.pipelineAsk)
        var twelveMe: String?
        if case .review(let cfg)? = twelveAsk?.config { twelveMe = cfg.me }
        print("  sync 29 notices: \(store.pipelineResult?.notices ?? []), #12's review asked as @\(twelveMe ?? "-")")
        check("sync 29, Settings naming @alice: the sync judges by @op, gh's account, and so do the screen and the asks",
              store.pipelineResult?.notices.contains(
                  "gh acts as @op, not the @alice Settings names, so Diplomat judges by @op") == true
                  && item(12, "pull").map(store.pipelineCanRate) == true
                  && item(4, "pull").map(store.pipelineCanRate) == false && twelveMe == "op")
        store.usernameOverride = "op"

        // A relaunch with old asks held, acme/app still read past its cap.
        let oldAsks = store.requestedWork.filter(\.config.isPipeline).map(\.key).sorted()
        Store.headlessLaunchJSON = store.headlessJSON
        let reborn = Store()
        Store.headlessLaunchJSON = nil
        reborn.headlessJSON = store.headlessJSON
        reborn.usernameOverride = "op"
        reborn.me = ""
        reborn.queueAutoRun = true
        reborn.pinRoots([PRRef.LocalRepo(owner: "acme", repo: "app", path: checkout)])
        reborn.pipelineEnabled = true
        reborn.pipelineRate = true
        reborn.pipelineMirrorGitHub = store.pipelineMirrorGitHub
        reborn.pipelineMirrorLinear = store.pipelineMirrorLinear
        reborn.pipelineMirrorGitLab = store.pipelineMirrorGitLab
        reborn.pipelineMirrorScope = store.pipelineMirrorScope
        reborn.pipelineFix = true
        reborn.pipelineFixScope = store.pipelineFixScope
        reborn.pipelineFastTrack = true
        reborn.pipelineMerge = true
        reborn.pipelineFracture = false
        reborn.pipelineLinearTeamsRaw = store.pipelineLinearTeamsRaw
        reborn.offerRequestedWork()
        reborn.commitQueue()
        live = reborn
        check("a relaunch: the asks stored are queued again, none of them free to start before a sync",
              reborn.queuedTasks.map(\.id).sorted() == oldAsks && oldAsks.contains(pastKey) && reborn.drainableTasks.isEmpty)
        func relaunched() -> (free: [String], judged: [String]) {
            let unread = Set(reborn.pipelineResult?.unread ?? []), read = Set(reborn.pipelineResult?.read ?? [])
            let asks = reborn.requestedWork.filter { oldAsks.contains($0.key) }
            return (reborn.drainableTasks.map(\.id).filter(oldAsks.contains).sorted(),
                    asks.filter { !unread.contains($0.repo.lowercased()) || read.contains($0.url) }.map(\.key).sorted())
        }
        func againSync() async {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            truncate()
            await reborn.runPipelineSyncOnce()
        }
        await againSync()
        let after1 = relaunched()
        print("  relaunched sync 1: unread \(reborn.pipelineResult?.unread ?? []), free \(after1.free), "
              + "judged \(after1.judged), queue \(reborn.queuedTasks.map(\.id).sorted())")
        check("…its first sync, #21 left unread past the cap: #21 does not start, each old ask it read may",
              reborn.pipelineResult?.unread == ["acme/app"] && !after1.free.contains(pastKey) && after1.free == after1.judged
                  && !after1.free.isEmpty)
        patch { $0["queuedErrors"] = nil }
        let rebornFed = feed().count
        await againSync()
        let after2 = relaunched()
        let readPast = reborn.pipelineResult?.read.contains(pastURL) == true
        let dropped2 = Array(feed().dropFirst(rebornFed))
        let lapsedRead = reborn.pipelineResult?.read.contains("https://github.com/acme/app/issues/22") == true
        print("  relaunched sync 2: #21, #22 read \([readPast, lapsedRead]), free \(after2.free), feed \(dropped2)")
        // A root read past its cap holds every fix, as a PR fixing it might not be seen.
        check("…the next reads #21 by id: owed no fix past the cap, its ask is withdrawn, never started",
              readPast && !after2.free.contains(pastKey) && !reborn.queuedTasks.map(\.id).contains(pastKey)
                  && dropped2.contains("panel queue-drop Issues · #21 · deep - the pipeline no longer owes it, not run")
                  && after2.free == after2.judged)
        check("…and #22, read by id for its record, past the cap still: the record goes",
              lapsedRead && reborn.pipelineResult?.unread == ["acme/app"] && reborn.loadPipelineAttempts()[lapsedKey] == nil)
        patch { github in
            github["issues"] = (github["issues"] as? [[String: Any]] ?? []).filter { ($0["number"] as? Int ?? 0) < 1000 }
        }
        await againSync()
        let after3 = relaunched()
        print("  relaunched sync 3: unread \(reborn.pipelineResult?.unread ?? []), free \(after3.free)")
        check("…and one that read acme/app whole lets every old ask still queued start",
              reborn.pipelineResult?.unread == [] && !after3.free.isEmpty
                  && after3.free == reborn.queuedTasks.map(\.id).filter(oldAsks.contains).sorted())
        live = store

        // #12's review starting, then running: its spawn took the ask, its agent holds the PR.
        if let task = store.queuedTasks.first(where: { $0.id == twelveKey }) { store.beginStarting(task) }
        await sync()
        let whileStarting = told.last
        store.endStarting(twelveKey)
        store.requestedWork.removeAll { $0.key == twelveKey }
        store.pinAgentRows([Store.AgentRow(record: AgentState.RunRecord(runID: "r-run", dispatchedAt: Date().timeIntervalSince1970,
                                                                        prURL: twelve, kind: AgentTaskQueue.reviewAction),
                                           state: .running, reason: "", window: nil)])
        await sync()
        let whileRunning = told.last
        print("  syncs 30, 31 told: \(whileStarting?.queued ?? []), \(whileRunning?.queued ?? [])")
        check("syncs 30 and 31: each is told of #12 while its review is starting, then running, which is not queued again",
              whileStarting?.queued.contains(twelve) == true
                  && whileRunning?.queued.contains(twelve) == true && !ids().contains(twelveKey))
        store.pinAgentRows([])

        print("  told: \(told.map(\.queued))")
        check("each of the 34 syncs is told exactly the items asks and attempt records are held for",
              told.count == 34 && told.allSatisfy { $0.queued == $0.held })

        store.pipelineLinearTeamsRaw = "ENG=acme/app"
        patch { github in
            let twins = github["twins"] as? [String: Any] ?? [:]
            github["issues"] = (github["issues"] as? [Any] ?? []) + (twins["issues"] as? [Any] ?? [])
        }
        try? Data(#"{"later": true, "done": ["ENG-2"], "extra": true, "text": {"ENG-3": "\#(edited)"}, "twins": true}"#.utf8)
            .write(to: linearState)
        await sync()
        /// Rate now and Fracture on `it`, as the screen gates them.
        func actions(_ it: PipelineItem?) -> [String] {
            guard let it, let result = store.pipelineResult else { return ["(not read)"] }
            let d = PipelineActions(it, in: result, store: store)
            return [d.canRate ? "Rate now \(d.rateEnabled ? "on" : "off"): \(d.rateTip)" : "no Rate now",
                    d.canFracture ? "Fracture \(d.fractureEnabled ? "on" : "off"): \(d.fractureTip)" : "no Fracture"]
        }
        func linear(_ key: String) -> PipelineItem? {
            store.pipelineResult?.items.first { $0.id == "https://linear.app/acme/issue/\(key)" }
        }
        let rateOn = "Rate now on: Queue its rating from a sync started now, past the ones a sync asks for itself"
        let splitOn = "Fracture on: Split it into low-complexity child issues in a sync started now"
        let twin4 = "it is tracked on Linear as ENG-4: triaged as Triage"
        let twinned = [item(30), item(31), linear("ENG-4"), linear("ENG-5"), item(32)]
        let shownNow = twinned.map(actions)
        print("  sync 32 #30, #31, ENG-4, ENG-5, #32: \(shownNow), holds \(twinned.map { $0?.hold ?? "-" })")
        check("sync 32, #30 labelled wip: Rate now and Fracture are off, saying the core's refusal",
              shownNow[0] == ["Rate now off: it carries the label wip", "Fracture off: it carries the label wip"])
        check("…#31, its Linear twin ENG-4 triaged: held for it, Fracture off saying so, Rate now on",
              item(31)?.hold == twin4 && shownNow[1] == [rateOn, "Fracture off: \(twin4)"])
        check("…ENG-4 itself: Fracture off, triaged, Rate now on",
              shownNow[2] == [rateOn, "Fracture off: triaged as Triage"])
        check("…ENG-5, tracked on GitHub as #32: Fracture off saying so, Rate now on",
              shownNow[3] == [rateOn, "Fracture off: it is tracked on GitHub as acme/app#32"])
        check("…and #32, its twin holding nothing, high/high: both on",
              item(32)?.hold == nil && shownNow[4] == [rateOn, splitOn])
        let remaining = ids()

        store.pipelineEnabled = false
        check("master off: none of the queued asks may start",
              ids() == remaining && store.drainableTasks.isEmpty)
        store.requestedWork = []
        store.queuedTasks = []
        store.savePipelineAttempts([:])
        let fedOff = feed().count
        truncate()
        await store.runPipelineSyncOnce()
        if let last = store.pipelineResult { await store.applyPipeline(last) }
        check("…and nothing syncs or is queued", log("gh.log").isEmpty && ids().isEmpty
              && store.loadPipelineAttempts().isEmpty && feed().count == fedOff)
    }
}

/// The browser a sign-in opens: it comes back to the page's redirect with `code` through
/// curl, as a browser does on consent, or, with no `code`, never does.
private final class StubBrowser: @unchecked Sendable {
    private let code: String?
    private let opens: Bool
    private let lock = NSLock()
    private var curls: [(Process, Pipe)] = []

    init(code: String?, opens: Bool = true) {
        self.code = code
        self.opens = opens
    }

    func open(_ page: URL) -> Bool {
        guard opens, let code else { return opens }
        let query = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func param(_ name: String) -> String? { query.first { $0.name == name }?.value }
        var back = URLComponents(string: param("redirect_uri") ?? "")
        back?.queryItems = [URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: param("state"))]
        let curl = Process()
        let answer = Pipe()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["-s", "--noproxy", "*", "--max-time", "30", back?.string ?? ""]
        curl.standardOutput = answer
        guard (try? curl.run()) != nil else { return false }
        lock.lock()
        curls.append((curl, answer))
        lock.unlock()
        return true
    }

    /// Each page the sign-in answered the browser with, once curl has exited.
    func shown() -> [String] {
        lock.lock()
        let all = curls
        lock.unlock()
        return all.map { curl, answer in
            let page = String(decoding: answer.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            curl.waitUntilExit()
            return page
        }
    }
}
