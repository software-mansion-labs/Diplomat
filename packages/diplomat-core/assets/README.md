# `assets/` — the shared, language-neutral source of truth

Everything in here is consumed **verbatim** by both front-ends:

- the macOS SwiftUI app (`../Sources/DiplomatCore` loads it), and
- the Python runtime both front-ends run (`diplomat-runtime/diplomat_runtime/core.py` loads it).

The two UIs differ only in *rendering*. All the triage logic — what to query,
how to filter, what the prompts say — lives here once. Change a query or a
threshold in one file and both platforms pick it up; the golden-prompt tests
(below) fail CI if either front-end drifts from them by a byte.

| File | What it holds |
|------|---------------|
| `config.json` | repo coordinates (`owner` / `repo`); `minFreeDiskGiB`, the default free-disk floor automatic work and the scheduled self-update hold to (`../Sources/DiplomatCore/DiskFloor.swift`, `diplomat_runtime/diskfloor.py`); and `minFreeMemoryPct` / `memoryStopPct`, the default memory floors under which automatic work waits and the heaviest automatic agent is stopped (`../Sources/DiplomatCore/MemoryFloor.swift`, `diplomat_runtime/memfloor.py`) |
| `graphql/viewer.graphql` | `{ viewer { login } }` |
| `graphql/prs.graphql` | open-PR query, 25 a page (uses `$owner`/`$name` variables, `$after` the previous page's cursor); the callers read four pages |
| `graphql/issues.graphql` | open-issue query (uses `$owner`/`$name` variables) |
| `graphql/monitor-prs.graphql` | the PR auto-fix monitor's snapshot of my open PRs (search query in `$q`): mergeability, review verdict, per-thread resolution, base branch and the head's checks |
| `graphql/pr-threads.graphql` | one PR's review threads after a cursor (`$owner`/`$name`/`$number`/`$after`), 100 a page: the rest of a PR whose `prs` or `monitor-prs` read holds only its first page |
| `graphql/base-checks.graphql` | the checks of a base branch's 5 newest commits (`$owner`/`$name`, `$ref` as `refs/heads/<branch>`), read once per base branch that a PR failing a check targets |
| `graphql/check-annotations.graphql` | the first annotation of each failed check run (`$ids`, node ids) in a `monitor-prs` or `base-checks` answer: what tells a job GitHub never started from one that failed |
| `graphql/review-requests.graphql` | PRs requesting my review (`$q`), with the request/last-review timestamps; `$withFiles` optionally pulls changed paths for the verdict gate |
| `graphql/my-reviews.graphql` | my reviews on one PR (`$owner`/`$name`/`$number`/`$me`), PENDING ones included: what the check a retiring review run gets reads |
| `graphql/commands-verify.graphql` | the operator's `!Diplomat` comments a REST read of a GitHub root found (`$ids`, their node ids), read again for the author, last editor and body REST does not give, and for my 👀, which marks one an agent took (`../Sources/DiplomatCore/Commands.swift`) |
| `graphql/commands-react.graphql` | 👀 on one queued `!Diplomat` comment (`$id`, its node id); `gitlab-commands-react` is its GitLab twin (`$id`, the note's gid), whose refusal is in the payload's `errors` (`CommandRead.refusal`) |
| `graphql/closed-prs.graphql` | the PRs that have recently merged or closed (`$q`) — numbers only, which is all the Agent-tasks queue needs to drop a row whose PR has landed. The cheapest query here (1 point) and the only one whose cap makes it "closed lately" rather than "closed ever" |
| `graphql/gitlab-*.graphql` | the GitLab twins of `viewer`, `prs`, `issues`, `monitor-prs`, `closed-prs` and `review-requests`, plus `gitlab-mr` (one merge request's state and author) and `gitlab-commands` (the notes of the merge requests and issues updated since `$since`, with their award emoji and the signed-in user, the `!Diplomat` read, which its adapter turns into `CommandRead`'s neutral JSON instead), run through `glab api --hostname <host> graphql` with the project's full path as `$path`. `../Sources/DiplomatCore/GitLab.swift` and `diplomat_runtime/gitlab.py` turn each answer into its GitHub twin's shape, so the same parsers read both; `../Tests/fixtures/gitlab/` holds the input/expected pairs both assert |
| `catalog.json` | the six tools: `id`, `title`, `subtitle`, icon (`sfSymbol` for macOS, `linuxGlyph` for Linux; `emoji` is legacy but required), colour (`color` name for macOS, `colorHex` for Linux), in display order |
| `settings.json` | the Settings screen both front-ends draw: pages, blocks and rows with their text, controls, ranges and options, each row's id naming the Store setting it binds; the live parts (state and status lines, `{tokens}`) come from the front-ends |
| `filters.json` | filter constants: skill-file suffix, installer path prefixes, team/org/trusted associations, stale-ready day threshold, the `APPROVED` sentinel |
| `review.json` | the Review-PRs prompt model: depth levels + scope/action text blocks the wizard assembles |
| `conflicts.json` | the Resolve-conflicts prompt model: scope templates + the merge/resolve action blocks the wizard assembles |
| `ci.json` | the Fix-CI prompt model: the one-PR scope sentence and the action blocks the PR auto-fix monitor's CI job assembles (`../Sources/DiplomatCore/CIFix.swift`), its `{checks}` the checks it read failing |
| `command.json` | the `!Diplomat` comment prompt model: the PR or issue scope sentence and the blocks an agent queued for the operator's own `!Diplomat` comments on one item carries, each comment quoted (`../Sources/DiplomatCore/Commands.swift`) |
| `issues.json` | the Fix-issues prompt model: the depth ladder, the one-issue scope sentence (`scope.single`), and the filter + action blocks the wizard assembles |
| `audit.json` | the Full-E2E-test prompt model: scope + action blocks (find-only / fix open bug issues / open a PR per finding), plus the always-on HIGH/MEDIUM/LOW severity classification |
| `models.json` | the exception lists behind `../Sources/DiplomatCore/AgentModel.swift`, which names the model a spawn will run on in the attribution tag every posted comment opens with (`[Diplomat, Opus 5]: …`): ids stated outright because the name is not in the id, ids that name no single model, leading id segments that name a vendor rather than a model, and the whole segments that are initialisms. The general shape of an id is handled by rules in that file, so only what no rule can derive lives here |
| `audit-categories.json` | the **activity-feed** taxonomy (unrelated to `audit.json`): maps each raw audit action verb to one of the categories the panel's filter chips toggle, with per-platform icon + tint. Canonical mirror of `../Sources/DiplomatCore/AuditCategory.swift`, which stays the source of truth for the exhaustive Swift switch |
| `telemetry.json` | the Telemetry screen's model: where the ledger and the transcript-scan cursor live, how often a quota sample is taken and how much history is kept, the lookback ranges (7/14/30/60, default 14), the histogram/series resolution, the confidence level — and the 13 metrics with their per-platform icon + tint. The arithmetic over the ledger is `../Sources/DiplomatCore/Telemetry.swift`, mirrored by `diplomat_runtime/telemetry.py` and diffed field-for-field by `diplomat-platform/linux/tests/test_telemetry_parity.py` |
| `comms.json` | Comms, the Slack watcher (`../Sources/DiplomatCore/Comms.swift`, `CommsWatch.swift`, `SlackAPI.swift`): the default poll period and its floor, how many messages one tick takes and how long its triage may run, how a conversation too long for one triage call is split, how a failed triage call is tried again, how far the watermark trails Slack's search index, how far back a tick catches up, how much of one query it pages through, how it borrows and refreshes Claude Code's Slack MCP login, the time and profile reads one tick may spend on Slack, the search calls' keywords and filters (DMs, mentions, replies in threads the operator posted in, one per keyword), the sandboxed classifier's instructions + stdin block + JSON answer schema, and the investigate agent's prompt blocks. Linux reaches the rest through the `diplomat-core` CLI (`comms-tick`, `comms-auth`, `comms-feed`, `comms-effect`, `build-prompt` kind `investigate`) and reads only its own timings and the default triage model it shows (`pollSecs`, `minPollSecs`, `model`, and the ones that bound how long it lets `comms-tick` run: `triageBudgetSecs`, `injectionSuspects`, `classifierTimeoutSecs`, `httpTimeoutSecs`, `slackBudgetSecs`, `loginRefreshTimeoutSecs`) from the file itself |
| `pipeline.json` | the Pipeline (`../Sources/DiplomatCore/Pipeline*.swift`): the default sync period and its floor, how much one sync shows, logs and reads, the rating labels and the fast-track/cleared/fractured ones, the risk and complexity level definitions, the triage labels that keep an issue off the fast track and the stop labels that hold an item, how long a repo's update queue waits on the PR whose base it merged in last, the floor a PR's diff puts beside its rating (limits, denied and test paths), the sandboxed rater's and fracture call's instructions + JSON answer schemas, the clean marker a fast-track review posts, the prompt blocks a Linear fix, a fast-track fix (with its re-check of the issue) and a fast-track review carry, and Linear's MCP server, which the Linear login signs in to and a sync under it calls. Linux reaches the rest through the `diplomat-core` CLI (`pipeline-tick`, `pipeline-last`, `pipeline-rate`, `linear-login`, `linear-login-key`, `linear-logout`, `linear-whoami`, `build-prompt` with `linear` / `pipeline` / `fastTrack`) and reads only `syncSecs`, `minSyncSecs`, the seven that bound how long it lets `pipeline-tick` run, `rater.asks`, `rater.timeoutSecs`, `fracture.maxChildren`, `githubPage.issues`, `githubPage.prs`, `githubPage.least` and `githubMaxItems`, the floor's four limits and `settingsRanges`, which hold its policy settings, and the two that bound a sign-in, `httpTimeoutSecs` and `linearMCP.signInSecs`, from the file itself |
| `graphql/pipeline-repo.graphql` | one sync's reads of one root (`$owner`/`$name`), picked by `operationName`: `Repo` (the account `gh` acts as, its name as GitHub has it now, the default branch and merge methods allowed, the first page of open issues with their author's association, parent and sub-issues and of open PRs with what the floor and the merge gate read - files, head commit's CI, review threads, reviews and comments - and the 20 merged or closed PRs updated last), `Issues` and `PullRequests` (the pages after it; each page `$issues` or `$prs` long), `PullRequest` (one PR read again before it is marked ready or merged, with its checks, the rules on its base branch with the checks they require and the merge methods they allow, and its commits, and after it is merged, with who merged it), `Item` (one issue or PR read again right before Diplomat writes to it), `Queued` (one an ask, an attempt record or a merge whose end no read saw names that the reads above missed), and `Parts` (the parts of a split filed before) |
| `graphql/pipeline-gitlab.graphql` | its twin for a GitLab root (`$path`, the project's full path), run through `glab api --hostname <host> graphql` and picked by `operationName`: `Repo` (the account `glab` acts as, the project's path as GitLab spells it, its default branch, the first page of open issues and merge requests, and the 20 merged and 20 closed merge requests updated last), `Issues` and `MergeRequests` (the next page), and `Issue` and `MergeRequest` (one by iid, read again right before a label is written, or named by an ask the read missed). Only what rating and labelling read: a GitLab root is never fast-tracked, merged or split |
| `graphql/pipeline-add-sub-issue.graphql` | makes a split issue's child its sub-issue (`$issueId`, `$subIssueId`) |
| `graphql/linear.graphql` | every Linear operation the pipeline runs, picked by `operationName`: `Viewer` (who a new login is), `Issues` (the tracked teams' open issues, a page at a time, and the viewer), `Issue` (one issue read again right before a write, and each one a PR about to merge would close or that is attached to a GitHub issue it would close), `Recheck` (the issues a fix is about to be asked for, read again by id), `Queued` (the issues asks or attempt records name that `Issues` missed, archived or not), `Attached` (the issues an attachment links a PR from, and each GitHub issue it would close, read before it merges), `Labels`, `LabelCreate`, `AddLabel`, `RemoveLabel`, `IssueCreate` |
| `gitlab.json` | `promptNote`, the paragraph every review, issue, conflict and audit prompt whose repo is a GitLab root carries right after its opening line (`{host}`, `{owner}`, `{repo}` filled in): read GitLab and `glab` wherever the prompt says GitHub and `gh`, with the `glab` equivalents |

## Contract notes

- **GraphQL variables, not interpolation.** The PR/issue queries declare
  `$owner`/`$name` and the monitor queries `$q` (+`$withFiles`); each front-end
  passes them via `gh api graphql -f …` so the query text stays repo-agnostic.
  Both applets run the monitors, so both execute all seven.
- **Icons/colours are intentionally dual.** `sfSymbol`+`color` are the macOS
  (SF Symbols + SwiftUI semantic colours) assets; `linuxGlyph`+`colorHex` are the
  Linux assets. These are rendering choices, not logic — both are kept here so
  the catalog stays a single list.
- **`_comment` keys** are documentation only; loaders ignore unknown keys.
- **The six tool lists are the one thing NOT single-sourced.** `ToolData.items`
  (`../Sources/DiplomatCore/ToolKind.swift`) and `Store.items_for`
  (`diplomat-platform/linux/diplomat_app/store.py`) each render the same six lists, down to the text
  of every row, because the lists are rebuilt on every render and neither side can
  afford a shell-out per render the way prompt assembly can. What stands in for
  single-sourcing is `diplomat-platform/linux/tests/test_tooldata_parity.py`: it drives both
  implementations over one fixture (via `diplomat-core tool-data`) and diffs the
  rows, so a format, filter, sort or pluralisation change on one platform fails CI
  until it is made on the other. **Change one, change both.**
- **Prompt assembly is single-sourced in Swift.** `buildPrompt` in `DiplomatCore`
  is the only implementation: the Linux applet does *not* re-implement it in
  Python, it shells out to the `diplomat-core` CLI
  (`diplomat-runtime/diplomat_runtime/promptcore.py` → `../Sources/DiplomatCoreCLI`), so the two
  front-ends are identical by construction rather than by convention. The
  expected prompts in `../Tests/fixtures/prompts/` (regenerated with
  `DIPLOMAT_GOLDEN_WRITE=1 swift run DiplomatCoreSmoke`) are asserted on both
  sides as the regression net over that one builder (and over the Python→CLI
  bridge): a drift fails a CI job before it ships. Build the binary with `packages/diplomat-platform/linux/install/build-core.sh`.
- **The known-author single-PR tier** in `review.json`
  (`specific.mineOnly` / `specific.reviewerFindingsFirst`
  and `blocks.noVerdict`) goes into every single-PR review whose author is known;
  only a wizard whose author poll is unresolved spawns the CASE A/B prompt. Its goldens,
  `review-fast-track` and `review-single-theirs`, hold all of it between them.
