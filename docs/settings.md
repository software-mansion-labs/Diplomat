# Settings

The header **⚙︎** button (next to ↻, the Network, Comms, Pipeline and Telemetry buttons and ⏻), or
⌘, on macOS, swaps the panel to Settings: a sidebar of twelve pages, each a grouped form, and a
search field that finds a row on any page. Every row shows a line of help, and its **(i)** opens the
longer text where it has one. A row under a switch that is off is dimmed.

The pages, their rows, the help text and the controls come from
[`assets/settings.json`](../packages/diplomat-core/assets/settings.json), which both front-ends
draw. Below, each row is given with its default and range, and its key where another doc or a hand
edit needs it. Where each is kept: [Where settings are kept](#where-settings-are-kept).

## General

- **GitHub username** (blank) - the handle the *My …* tools and the Review wizard take as yours, and
  whose reviews the monitors owe. Blank is the account `gh` is signed in as (`viewer.login`),
  resolved at launch. The [Pipeline](pipeline.md) and whose `!Diplomat` comments count always go
  by `gh`'s account. On a GitLab repo root "me" is `glab`'s user on that host, which this does
  not change.

**Startup** and **Updates** switch the three pieces of
[Autostart on login](development.md#autostart-on-login) (Linux:
[its README](../packages/diplomat-platform/linux/README.md#autostart-on-login)) through the same
install scripts, and each reads as on while its piece is installed. `install-autostart.sh`, which
macOS's first-run setup prompt runs, installs all three.

- **Open at login** - the login entry: the app starts at every login, with no window.
- **Reopen after a crash** - the watchdog: every 5 minutes it opens Diplomat if no instance is up.
  Quitting it yourself (⌘Q, ⏻) keeps it closed.
- **Update automatically** - the daily update: merge upstream into the checkout, rebuild and
  relaunch. A failed build keeps the running version, and below the
  [free-disk floor](automation.md#the-free-disk-floor) the day is skipped.
- **Every day at** (**06:00**) - when it runs. Kept while the switch is off (`autoUpdateAt`).
- **Version** - how many commits the running build is behind and ahead of upstream, a ↻ re-check,
  and **Update**: fetch and merge (fast-forward when strictly behind, a merge commit when you have
  local commits of your own), rebuild, and reopen the rebuilt app (the newest-wins singleton hands
  over). Uncommitted changes block it, and a conflicting merge is aborted with "merge by hand"
  rather than resolved unattended. Needs the source checkout on disk (`DIPLOMAT_SELF_REPO`).

**Notifications**

- **When a sender is banned** (**on**) - a notification when someone whose PR, issue or Slack message
  tried to give an agent orders is [banned](comms.md#bans), whether or not Comms is on. Off, the
  bans are still made and listed (`notifyBans`).
- **On new Slack pings** (**on**) - a notification per conversation with new pings, while
  [Comms](comms.md) watches Slack (`commsNotify`).

## Agents

- <a id="agent-runner"></a>**Agent** (**Claude Code**; OpenCode, Hermes) - the CLI every agent
  runs. Only the agent command changes: the prompt, the staged file, the completion sentinel, the
  pid a run is identified by and every monitor above it are the same whichever it is. Any of the
  three can be watched and typed into, [headless](#headless) or not. The runner a run started under
  is written into its run directory, so switching mid-flight can't interrogate a live agent through
  the wrong store (`agentRunner`). How each is started, watched and priced:
  [Agent runners](#agent-runners).
- **Model** (Claude Code; blank) - passed to every agent as `--model`. Blank, or a value holding
  a space or anything but printable ASCII, leaves the choice to Claude Code's own settings
  (`claudeModel`).
- **Model** (OpenCode, Hermes; blank) - a model id such as `openrouter/moonshotai/kimi-k2` or
  `ollama-cloud/glm-5.2`. Blank leaves the choice to that runner rather than overriding it with a
  guess: its own picker, or for an OpenCode 2.x run the service's configured `model` (else its
  first available one). A 2.x pin is split the way 2.x itself splits one - the provider before the
  first `/`, the model after it, and a `#variant` suffix from the last `#` on (`agentModel`).
  - **Connect a provider…** opens that runner's own login wizard in a terminal (`opencode auth
    login`, which 1.x also accepts as an alias of `providers login`; `hermes setup`). Diplomat
    has no API-key field: each runner knows its whole provider catalog, which entries take OAuth
    rather than a key, and where each one's credentials belong, and writes them to the store its
    agent reads from. **No provider credential is ever stored by Diplomat**, which matters because
    `~/.diplomat/config.json` is world-readable.
- <a id="claude-code-accounts"></a>**Claude Code accounts** (Claude Code; none = `~/.claude`
  alone) - the Claude Code config directories (`CLAUDE_CONFIG_DIR`) agents may run under, each
  signed in to its own account beforehand (`CLAUDE_CONFIG_DIR=~/.claude-work claude`, then
  `/login`; Claude Code keys the sign-in by the directory as typed, so no trailing slash). One row
  each: a name, the directory, and what its probe reads. A spawn exports the chosen directory, or
  unsets the variable for `~/.claude`, right before the agent command. Before that it marks the
  agent's folder trusted and Claude Code's first-run setup done in that account's `.claude.json`,
  and the run's `--settings` skip the bypass-permissions warning, so no agent waits at those
  screens (`claudeAccounts`).
- **Which account an agent starts under** (**The one that resets soonest**; In order) - with two or
  more accounts, which gets the next task: the soonest 7-day reset spends what an account has left
  before its window wipes it; in order drains the first before the rest
  ([details](automation.md#claude-code-accounts); `claudeAccountStrategy`).

**Windows**

- <a id="headless"></a>**Where agents run** (**A window each**; Headless) - headless runs each agent
  in a tmux session of its own that nothing is attached to (`tmux -L diplomat-<id> new-session
  -d`), read, nudged and reaped through it as a Ghostty run is. On macOS the session is started from
  your login shell, as a window's would be, and clicking the run's row opens a window on it in the
  **Terminal** below; a second click raises that one. Linux rows are not clickable: each run's server
  is a `diplomat-*` socket in tmux's socket directory, `tmux -L <it> attach`. A run that is over
  (not merely its PR merged) with no window attached ends its session, so a headless one nobody is
  watching ends with its turn; one a window is on is left to you. Needs tmux; without it agents open
  windowed. The provider-login wizard and the device allocator's repair agents always open a window
  (`agentHeadless`).
- <a id="spawn-terminal"></a>**Terminal** - the app an agent's window, or a clicked headless row,
  opens in. On macOS **Ghostty**, **iTerm** or **Terminal**, the first of them that can be driven
  by default, with Terminal the always-present fallback. Ghostty leads because its window is
  created *with* the agent command in it, so there is no window sitting empty for the command to be
  typed into and dropped - the other two are driven by typing, which is what the five-second input
  settle is for. The trade is that Ghostty can be told to open a window but never asked what is in
  one, so its agents are run inside **tmux**, each on a server of its own (`tmux -L <session>
  attach`), and read with `capture-pane`; without tmux on the box Ghostty is not offered, because
  a run whose screen cannot be read holds its task-cap slot until a human closes the window. Where an
  rc has put the iTerm or Terminal shell in tmux, the agent gets a server of its own there too, so
  its `tmux kill-server` cannot end your sessions. On Linux, the installed ones of
  `x-terminal-emulator`, XFCE Terminal, GNOME Terminal, Konsole, kitty, Alacritty and xterm, the
  first installed by default. The device allocator opens its repair agents in the same terminal: the
  app publishes the one its spawns resolve to as `spawnTerminal` in `~/.diplomat/config.json`.

**GitHub access**

- **Token agents use** (none: your `gh` login) - a GitHub token limited to what agents need,
  instead of your full login: [A narrow GitHub token for agents](#a-narrow-github-token-for-agents).
  GitLab roots always use `glab`'s login.

**When an agent stalls**

- **Continue after Claude API errors** (**on**) - the
  [API-error watcher](automation.md#autonomous-monitors): a Claude Code agent stalled on a transient
  API error (a 529 overload and the like) gets the **Message** below typed into its session. An
  out-of-quota stall is left alone, and a session with no agent behind it is never typed into.
  OpenCode and Hermes agents that hit an error read as idle instead, and the monitor that owed the
  work starts it again (`apiWatchEnabled`).
- **Message** (blank = "Go on, there was a Claude API error, continue as normal") - the line typed.
  Line breaks in it become spaces, since a newline would submit what follows as a line of its own
  (`apiWatchMessage`).
- **Count a silent agent as done after** (**20 minutes**; 5 minutes to 4 hours) - the stillness
  backstop: a run whose screen has not changed this long (bar the terminal's own clock) is over
  whatever its status bar still claims, its slot freed and its window closed. That ends a session
  wedged mid-turn (`agentQuietMinutes`, any whole number 5-240 by hand).
- **Give up on an automatic task** (**on**) and **After** (**4 hours**; 1 hour to 3 days) -
  [the last-resort backstop](automation.md#giving-up-on-a-run): an automatic run that has gone on
  this long, and that every rung reading the run itself still calls working, is called done, its
  window closed and its slot freed. Only while a spending limit can be read and has room left; never
  an agent you started by hand, nor one already back at its prompt (`runDeadline`,
  `runDeadlineHours`, any whole number 1-72 by hand).

## Repositories

- **Repos Diplomat works on** (none = `~/dev/<repo>` for whichever repo
  [`assets/config.json`](../packages/diplomat-core/assets/config.json) targets) - the local
  checkouts Diplomat watches and every spawned agent `cd`s into, in order; the first is the
  *primary*, where an agent whose task names no repo starts. Every automatic job (the monitors,
  [Comms](comms.md)) runs on every root; the panel works on the one picked in its
  [header](panel.md#layout). `DIPLOMAT_REPO` in the app's environment outranks the list with a
  single root (`repoRoots`; an older single `repoRoot` is read as a one-root list).
  - Each root is known by one GitHub or GitLab repo, read from its remotes: the `assets/config.json`
    repo if its GitHub `upstream` or `origin` (any GitHub remote, with neither) names it or a
    GitHub repo of the same name under another owner (a fork's `origin`, an old owner's URL), else
    its first GitHub remote (`upstream`, then `origin`, then the rest). Only a checkout with no
    GitHub remote is a GitLab root, by the same order. A remote is GitLab on gitlab.com, on any host
    whose first label is `gitlab` (`gitlab.example.com`), and on every host `glab` is
    configured for (the `hosts:` of its `config.yml`), where a host's `ssh_host` names that
    host too; a GitLab project's owner is its whole namespace (`group/sub`).
  - A GitLab root is read through `glab`, signed in to its host, and "me" there is glab's user on
    that host, not the GitHub username, read again whenever that host's entry in glab's
    `config.yml` changes (`glab auth login` as another account rewrites it); its agents are told
    to use `glab`, and the [Pipeline](pipeline.md#gitlab) only rates and labels there.
    GitHub-only whatever the roots: the review audit, the username override and
    [the narrow agent token](#a-narrow-github-token-for-agents).
  - A reading older than a minute is taken again when next asked, so a checkout that appears later
    is picked up by the next poll. A row warns when the path isn't absolute, has no `.git`, or has
    no GitHub or GitLab remote - such a root is not watched, and two roots naming the same repo count
    once. A GitHub repo and a GitLab project of the same `owner/repo` are two roots, each with its
    own queue rows, records and links; here and in the header's picker the GitLab one is named
    `host/owner/repo`. A lone root stands for the `assets/config.json` repo even then; with
    several and none resolving, the monitors stand down, and while the first does not resolve, Comms
    waits (a bare `#N` would name the next root's issue).
- **Other checkouts** - more local checkouts, never watched. A PR or issue link (URL or
  `owner/repo#N`) pasted into a wizard may name any of them or any repo root: the prompt targets
  that repo and its agent starts in that checkout. Each is known by its GitHub and GitLab remotes,
  so a fork clone takes links to both. The one shown is its first GitHub remote, `upstream` then
  `origin`, else its first GitLab one. A link naming no host (`owner/repo#N`) takes the repo
  picked in the panel header when that one fits, else the GitHub one when it fits both a GitHub and
  a GitLab remote. Bare numbers and sweeps target the repo picked in the panel header.

## Automatic work

- **Start queued tasks automatically** (**on**) - the same switch as the queue's
  [Auto-execute queue](panel.md#agent-tasks). Off, nothing automatic starts on this machine: the
  monitors keep finding work and queueing it, and a row starts only on *execute now*
  (`queueAutoRun`).
- **Run at most** (**2 at a time**; 1-16) - this machine's cap on concurrent automatic agents,
  across every monitor and the work a sweep, the Pipeline or Comms queues. The agent a wizard press
  opens on the spot is never capped and doesn't count against it; work over the cap waits in the
  queue, not dropped ([details](automation.md#autonomous-monitors); `autoTaskLimit`).
- **Check GitHub every** (**3 minutes**; 1 minute to 1 hour) - how often the PR, review-request and
  `!Diplomat` monitors poll. Sooner finds work faster and spends more of GitHub's hourly API
  limit. `DIPLOMAT_AUTOFIX_SECS` wins over it (`githubPollMinutes`, any whole number 1-60).

**My PRs**

- **Fix my PRs** (**on**) - the [PR auto-fix monitor](automation.md#autonomous-monitors): agents
  push fixes to your PR's own branch. Off, what it finds is still queued, and runs on *execute now*
  (`prAutofixEnabled`).
- **Fix**: **Merge conflicts**, **Failing CI**, **Review threads** (each **on**) - which kinds it
  starts on its own; a kind switched off is still found and queued (`prAutofixConflicts`,
  `prAutofixCI`, `prAutofixThreads`).
- **Depth of replies to review threads** (**deep**; quick, standard, deep, max) - the
  [depth](actions.md#review-prs) of the run that answers review threads on your PRs
  (`autofixThreadsDepth`).
- **Tries at a conflict, per commit** (**3**; 1, 2, 3, 5 or 10) - the runs one head of a conflicting
  PR gets; after that the PR waits for a new commit (`conflictAttempts`, any whole number 1-10).

**My comments**

- **Act on my !Diplomat comments** (**on**) - the
  [`!Diplomat` comment monitor](automation.md#autonomous-monitors): a comment of yours opening with
  `!Diplomat`, on any PR or issue of a repo root, closed ones included, gets your 👀 and an agent
  that does what it asks. Only comments by the account `gh` or `glab` is signed in as, edited by
  nobody else, and without your 👀 yet. Off, it reads nothing; back on, it runs the commands left
  meanwhile (`diplomatCommentsEnabled`).
- **Read comments from the last** (**30 days**; 1, 3, 7, 14 or 30 days) - how old a comment may be
  and still run, so how far back a root's first read goes. Further back costs that read more API
  calls (`diplomatCommentsLookbackDays`, any whole number 1-30).

## Reviews

- **Review PRs that request me** (**on**) - the
  [review-request monitor](automation.md#autonomous-monitors): a review at the depth below, inline
  comments, hands off the branch. A review that never lands is retried. Off, requests are still
  queued, and run on *execute now* (`reviewRequestsEnabled`).
- **Only these authors** (blank = anyone) - logins, commas between them. It narrows this monitor
  alone: conflicts, your own review threads, sweeps and the Review wizard still take anyone. It
  decides which requests are listed, so it counts with the monitor off too (`reviewAllowlistRaw`).

**Depth**

- **Review depth** (**standard**; quick, standard, deep, max) - what a review request's review runs
  at (`autoReviewDefaultDepth`).
- **Per author** (one row: *me* at **max**) - rows of login → depth that override it, the first row
  naming the PR's author winning; *me* is whoever you are in the PR's repo
  (`autoReviewOverrides`).

Both apply with the monitor off too, since *execute now* runs its queued reviews at them.

**Verdicts**

- **Approve or request changes** (**off**) - lets an automatic review submit a verdict. Off, each is
  a neutral `COMMENT` review and the verdict stays with you
  ([Auto-approvals](automation.md#auto-approvals-default-off); `autoApproveEnabled`).
- **Except on PRs that**: **Edit a SKILL**, **Edit the installer**, **Come from outside the org**
  (each **on**) - PRs that stay comments-only with verdicts on: one touching a SKILL, one touching
  the installer or CLI, one whose author is outside `trustedAssociations` in
  [`assets/filters.json`](../packages/diplomat-core/assets/filters.json)
  (`verdictWithholdSkill`, `verdictWithholdInstaller`, `verdictWithholdCommunity`). The monitor
  reads a PR's first 60 files, so one changing more can slip a path past the first two
  ([page caps](#definitions--heuristics-where-its-deliberately-loose)).
- **Thank-you note on clean PRs** (**on**) - a comments-only review that finds nothing submits one
  `COMMENT` review saying so, never an approval
  ([Soft-approvals](automation.md#soft-approvals-default-on); `softApproveEnabled`).

## Budget

- **Hold work when the limit runs low** (**on**) - the
  [spending budget](automation.md#the-spending-budget). Each task is priced from what similar ones
  cost you (the per-task figure [Telemetry](telemetry.md) shows): against the 7-day rate-limit
  window under Claude Code, or, under a runner billed in money, against both OpenRouter ceilings.
  Held work waits in the queue and starts when a window refills or the balance is topped up.
  *Execute now* overrides it, a wizard spawn that starts on the spot is never gated, and nothing is
  held while no limit can be read (`autoBudgetGate`).
- **Start a task only if it fits, with** (**95%**; 50, 80, 90, 95, 99) - the one-sided confidence of
  the bound a task's price must fit under. Higher is stricter (`autoBudgetConfidence`).
- **Until a task can be priced, keep** (**20%**; 0-100%) - of the 7-day window, under Claude Code
  (`autoBudgetFloorPct`).
- **…and keep on the account** (**$1.00**; $0-100) - of your credit, under a runner billed in money,
  once it has been charged here in the last 14 days (`autoBudgetReserveUsd`).

<a id="this-mac"></a>
## This Mac / This computer

The page is *This computer* on Linux. Unset, each floor is the one in
[`assets/config.json`](../packages/diplomat-core/assets/config.json), and an environment variable
wins over both ([details](automation.md#the-memory-floors)).

- **Don't start agents below** (**20%** of memory free; 0-90%, 0 off) - below it, or while macOS
  reports memory pressure, automatic work waits (`minFreeMemoryPct`,
  `DIPLOMAT_MIN_FREE_MEMORY_PCT`).
- **Stop the heaviest agent below** (**5%**; 0-50%, 0 off) - below it, or at critical pressure, the
  automatic agent whose processes hold the most memory is stopped with its whole process tree,
  builds included. Panel runs are never stopped. While the floor above is on, this one is at most
  it (`memoryStopPct`, `DIPLOMAT_MEMORY_STOP_PCT`).
- **Hold work and updates below** (**5 GiB** free; 0-500 GiB, 0 off) - the
  [free-disk floor](automation.md#the-free-disk-floor): automatic work, and the daily update, wait
  while the volume of any repo root or of `~/.diplomat` has less free (`minFreeDiskGiB`,
  `DIPLOMAT_MIN_FREE_DISK_MIB`).

## Pipeline

The [Pipeline](pipeline.md); every switch but a repo's is off by default. Each row is described in
[Pipeline → Settings](pipeline.md#settings).

- **Run the Pipeline** (**off**) - reads every open issue and PR of the repos and Linear teams
  below. What it may do about them is the switches below; with all of them off it only reads.
- **Sync every** (**5 minutes**; 1 minute to 2 hours) - `DIPLOMAT_PIPELINE_SECS` wins over it
  (`pipelineSyncMinutes`).
- **Repos** (each **on**) - a switch per repo root.

**Ratings**

- **Rate issues and PRs** (**off**) - risk and complexity, each by one model call with read-only
  tools, kept on this machine.
- **Model for issues** (blank = `sonnet`) - also splits big issues (`pipelineIssueModel`).
- **Model for PRs** (blank = `opus`) - a PR's rating decides whether it merges on its own
  (`pipelinePRModel`).
- **Write ratings as labels on**: **GitHub**, **GitLab**, **Linear** (each **off**) - as `risk:`
  and `complexity:` labels.
- **Label** (**My PRs**; My PRs and issues, Everything rated) - which items those labels go on.

**What it may do** (only on issues unassigned or assigned to you, and your own PRs into the default
branch; GitLab repos are only rated)

- **Open fix PRs** (**off**)
- **Whose issues** (**Everyone**; Mine, Contributors) - opened by or assigned to you, or filed from
  outside the org (`pipelineFixScope`).
- **Fast-track my PRs** (**off**)
- **Merge cleared PRs** (**off**) - with admin rights, past branch protection: no person approves
  first.
- **Split big issues** (**off**)

**Limits per repo**

- **Fast-track limits** (low risk, low complexity, at deep) - the highest rating each repo's fast
  track takes on, and how deep its fix and review runs go.

**Safety floor** - limits on a PR's diff past which its rating is raised, and the PR held off the
fast track ([the diff floor](pipeline.md#the-diff-floor)).

- **Medium complexity past** (**6** files; 1-100) - files changed in all (`pipelineFloorFiles`).
- **…or past** (**2** source files; 1-50) - tests excluded (`pipelineFloorSourceFiles`).
- **…or past** (**30** source lines; 1-10,000) (`pipelineFloorSourceLines`).
- **…or past** (**300** test lines; 1-100,000) (`pipelineFloorTestLines`).
- **Skip issues labelled** (blank = `pipeline.json`'s `triageLabels`) - such an issue is no
  candidate for a fix (`pipelineSkipLabels`).
- **Leave alone anything labelled** (blank = `pipeline.json`'s `stopLabels`) - such an issue or PR
  is not rated, reviewed, fixed, split or merged (`pipelineStopLabels`).

**Linear**

- **Teams** (blank) - `ENG=owner/repo, OPS=owner/other`: each team key and the repo root its
  issues are fixed in (`pipelineLinearTeams`).
- **Linear account** - an API key, or a sign-in through Linear's MCP server
  ([Linear](pipeline.md#linear)). `DIPLOMAT_LINEAR_TOKEN` wins over it.

## Slack

The [Slack watcher](comms.md), **off**; each row is described in
[Comms → Settings](comms.md#settings).

- **Watch Slack** (**off**) - DMs, @-mentions, replies in your threads and keywords become pings on
  the Comms screen, triaged before you read them.
- **Check every** (**5 minutes**; 1 minute to 1 hour) - also how long new pings gather before they
  are triaged together. `DIPLOMAT_COMMS_SECS` wins over it (`commsPollMinutes`).
- **Keywords** (blank) - commas between them; one may be a phrase, and `argent*` matches any
  ending.
- **Only these senders** (blank = anyone in your workspace) - Slack handles or user IDs.

**Asks**

- **Act on asks for**: **Reviews and fixes**, **Bumps of queued work**, **Investigations** (each
  **on**) - off, that kind of ask is only a ping.
- **Depth of asked reviews and fixes** (each wizard's default, **deep**; quick, standard, deep,
  max) - what the reviews and issue fixes Comms queues run at (`commsDepth`).
- **Act on my c.c. Diplomat messages** (**on**) - [your own asks](comms.md#your-own-asks-cc-diplomat)
  of the last 7 days.

**Triage**

- **Model** (blank = `haiku`) - any model id `claude --model` accepts.
- **Slack login** - borrowed from Claude Code's Slack MCP login, read on each check and never
  stored. `DIPLOMAT_SLACK_TOKEN` wins over it.

Notifications of new pings are under [General](#general).

## Devices

- **Device allocator** - install or uninstall the bundled allocator daemon and MCP server (see
  [`packages/device-allocator/README.md`](../packages/device-allocator/README.md)), with install
  status, the installed version, and whether it is still current. It registers as
  **`diplomat-device-allocator`**; installing also clears the old `argent-device-allocator`
  registration. Both apps install it on first run and refresh it when a `git pull` has moved the
  skill, rule, CLAUDE.md block or registration out from under an installed copy - the status then
  reads **Out of date** and names what drifted. An allocator you uninstall here stays uninstalled;
  only an existing install is ever refreshed.
- **Devices running at once** (**5**; 1-10) - simulators and emulators together, in use or not.
  An agent that would need one more waits (`deviceMaxRunning`).
- **Run fewer while this computer is busy** (**off**) - devices boot one at a time, and the next waits
  while load is high or memory short. Nothing running is shut down (`deviceLimitsFollowLoad`; [the
  rules](../packages/device-allocator/README.md#how-many-devices-run-at-once)). The line under it is
  what runs now, and why the next boot waits.
- **Shut down an unused device after** (**5 minutes**; 0-60, 0 never) - a booted device no agent
  holds (`deviceIdleFreeMinutes`).
- **Take back an idle reserved device after** (**30 minutes**; 0-240, 0 never) - a device an agent
  holds, which then counts as free (`deviceIdleLeasedMinutes`).

The last two count minutes with nothing changing on the device's screen, and the daemon re-reads them
every minute. The [Devices screen](devices.md) holds the same controls, the device list and the remote
device pool.

## Network

The [Diplomacy Network](network.md), **off**.

- **Offer every job to the Diplomacy Network** (**off**) - no agent is started in a terminal, but
  for [your own Slack asks](comms.md#your-own-asks-cc-diplomat) and [remote machine
  cleanups](automation.md#autonomous-monitors): every other job is offered to the pool of its
  repository and runs in a locked-down docker container, on this machine or another in the pool.
  What it does on GitHub is still done by you (`networkEnabled`).
- **Hours a job of yours may take** (**12 h**; 12 h to 30 days) - counted from when a machine takes
  it; only machines that take jobs this long run yours (`networkRequiredMinimumH`).
- **Longest job this machine takes** (**12 h**; 12 h to 30 days) - a job that may take longer is
  left to the pool's other machines (`networkMaximumAcceptedH`).
- **Let jobs use this machine's devices** (**off**) - a job running here can use the Android devices
  and emulators on this machine's adb, a USB phone included. One switch for every pool this machine
  is in, applied to jobs started afterwards (`networkDevices`).

The hours are whole hours, 12 to 720; anything else written by hand is rounded and held to that
range. Diplomat keeps the switch as it last read it in `~/.diplomat/network-switch.json`, for a
launch that finds a `config.json` it [cannot read](network.md#the-network-screen).

## Panel

- **Tool cards** - a color well to retint each tool, and a switch to hide it; a hidden tool drops out
  of the grid and the reverse-lookup checklist. **SKILL.md PRs** and **Installer/CLI PRs** are
  hidden by default. Hiding the selected tool selects the first one still shown.

## Agent runners

OpenCode 1.x and 2.x are both supported, and are told apart by `opencode
--version` (major 2 or later is 2.x; no answer is 1.x), asked of the `opencode`
a spawned agent would run: the one the user's login shell, running an
interactive one, finds on its `PATH` - so an install only `~/.zprofile` or only
an rc names still counts. That path is re-resolved once it is gone or a minute
old, and the version re-asked whenever the binary changes on disk. They share
almost nothing below the setting. A 1.x run is its own server: the TUI is started
as `opencode --port <n> [-m <model>] --prompt "…"`, with the permission grant in
`OPENCODE_PERMISSION`. 2.x has one per-user background service that every client
talks to, a TUI with no `--port` or `-m`, and a `--prompt` that fills the composer
without submitting it (upstream anomalyco/opencode#51135) - so a 2.x run is
started through the service instead: Diplomat mints a fresh `ses_diplomat_<hex>`
session id, stages its create and prompt bodies beside the prompt file (the
checkout, an allow-all permission ruleset, and the pinned model if any), and runs
`opencode api session.create … && opencode api session.prompt … || exit; opencode
--session <id>` - the turn is already running when the TUI attaches to it, and the
TUI is the process the run's pid file names.

**How a run is watched.** Both foreign runners are *asked* whether their turn is
over rather than having it read off their status bar - positive evidence, instead
of whether someone else's `esc interrupt` hint happened to be drawn when the poll
looked. They answer from different places. An OpenCode 1.x agent is spawned with
`--port <n>` on a port Diplomat reserved for it, so it serves its own session on
loopback while it works; the port is unauthenticated (OpenCode's server takes a
password but its own TUI sends none), so it is reachable by other users of the
same machine and nothing else. A turn is over there when two things agree - the
server is running no turn in that session, and the last message it wrote carries
a completion stamp. It takes both: OpenCode writes one message per *step* of a
turn and stamps each as it completes, so the stamp alone calls a turn over in the
gaps between steps, while the status alone calls a session idle in the moment
before its first turn starts. An OpenCode 2.x run is asked of the per-user
service, found through `opencode/service.json` under the `$XDG_STATE_HOME` that
same shell reports (else `~/.local/state`) and authenticated with the password in
it: its session is busy while the service lists it as running - 2.x keeps a
session listed from the start of a turn to its end, with no gaps between steps -
and idle once it is not listed *and* carries the `time.idle` stamp a finished
turn leaves, which a session created but not yet running has not got. Closing a
2.x run's window does not stop its turn, which runs on in the service, so
Diplomat interrupts the turn whenever it closes one (a backstop reaping a wedged
run, or an automatic run retired on its own report) and whenever it retires one - booked or found in the process table - with no
2.x TUI attached to its session left in the process table (a window closed by
hand, a TUI that quit or crashed); one retired with its TUI still open, its PR
merged mid-turn, keeps working as a 1.x or Claude Code agent would. An idle
session ignores the interrupt. Hermes serves no such port, and needs none: it
writes every session and message to `~/.hermes/state.db` as it goes, which
Diplomat opens read-only. A turn is over there when the agent stamps its own
message `finish_reason` (`tool_calls` is mid-turn, `stop` is the end) *and*
nothing is still coming back to it - `delegate_task(background=true)` runs its
subagents on an executor of their own and hands the turn straight back, reporting
later as a fresh user turn, so a fan-out whose result is still undelivered holds
the run open exactly as an unfinished message does. A Hermes or OpenCode 1.x
session is matched to the run by the staged prompt, which both store verbatim as
the session's opening message - the only exact key, since neither keeps a store
per run: Hermes' is the machine's, OpenCode's is the checkout's and every worktree
of it, and a busy one holds hundreds of sessions that are not this run's. A 2.x
session Diplomat spawned needs no match: it chose the id and bound it to the run
before the spawn. The `ps` scan for agents the applet holds no pid for finds no
prompt in a 2.x TUI's argv (`opencode --session <id>`), so it takes the session
from the process table and matches it by the opening prompt the service holds for
it. And either way the answer *ends* the run, exactly as a Claude Code hook's
does: it is the same fact from the same kind of source, the agent's own word
rather than a screen read for signs of one. The exception is a 2.x agent with no
run of its own - one the scan found on a PR, not dispatched - which only leaving
the process table ends: idle, it reads as awaiting input. A run that cannot be reached - the
port was taken, the server or service has not come up, the store is not there -
falls back to the status bar exactly as a Claude Code run does.

**How a run is priced.** OpenCode reports a turn's cost per message, so a
finished run is summed from its session export when it ends, not from the poll -
`opencode export <session>` on 1.x, `opencode session export <session>` on 2.x. Hermes keeps running totals on the session row, so it is simply read. Both
count input + output + cache *writes*, the same three the Claude Code transcript
scan sums, so one ledger holds every runner in one unit. What those tokens are
*not* is a share of a rate-limit window: that window is the Anthropic account's,
priced from Claude Code's own usage probe, so **limit per task** counts the tasks
that ran on Claude Code and leaves a foreign run to the token figures beside them.
The [spending budget](automation.md#the-spending-budget) gates every runner, each in its
own currency: Claude Code against its windows, any other runner in dollars - what
its tasks were charged, against what is left on the OpenRouter key and balance.
Only Hermes reports what a task was charged, and the dollar gate prices a runner
from its own tasks billed here in the last 14 days, so it holds nothing until that
runner has been billed in that span.

The [Claude API-error watcher](automation.md#autonomous-monitors) does not carry over: its banners
are Claude Code's. A foreign agent that errors reads as idle, so it gives its task-cap slot back and
the monitor that owed the work dispatches it again.

## Where settings are kept

Every setting persists across launches: in UserDefaults (`com.ignacy.diplomat`) on macOS and
`QSettings` on Linux, under the same keys but for **Other checkouts** (`localRepoPaths`,
`otherRepoPaths`), except the ones other processes read too, which live in the shared
`~/.diplomat/config.json`
([`AppConfig.swift`](../packages/diplomat-platform/macos/Sources/Diplomat/AppConfig.swift),
[`appconfig.py`](../packages/diplomat-runtime/diplomat_runtime/appconfig.py)): the repo roots, the
agent runner, both models, headless, the Claude Code accounts and their strategy, where the agent
token is read from (never the token), the task cap, the budget's four settings, the run deadline and
its length, the stillness timeout, the memory and disk floors, the device allocator's limits
and the Diplomacy Network's four settings. A value written there by hand outside its range is
held to it, or read as the default. The three startup switches are read off what is installed.

## Definitions / heuristics (where it's deliberately loose)

- **"only open"** - all PR tools query `states: OPEN`; the issues tool queries open issues.
- **"ready for review for >10 days"** - `isDraft == false` and the last
  `ReadyForReviewEvent` (or `createdAt` if it was opened ready) is older than 10 days.
- **"member of the SWM org"** - derived from GitHub `authorAssociation`
  (`MEMBER`/`OWNER` = org; anything else = external). Reliable without org-admin API access.
- **"unaddressed"** (issues) - no comment from a `MEMBER`/`OWNER`/`COLLABORATOR` **and** no assignee.
- **"mine"** - authored by the *effective* handle: the **GitHub username** setting when set,
  otherwise the authenticated `gh` user (`viewer.login`); in a GitLab repo root, `glab`'s user
  on its host. A `!Diplomat` comment is mine only when that signed-in account wrote it: the
  setting can name anyone.
- **"approved"** - GitHub's aggregate `reviewDecision == APPROVED`.
- **"unaddressed review"** - a `reviewThread` where `viewerCanResolve` (so it *can* be
  marked resolved) is true, `isResolved` is false, and the **last** comment isn't yours -
  i.e. a reviewer pinged and you neither replied nor resolved it.

All of these constants are data-driven from [`assets/filters.json`](../packages/diplomat-core/assets/filters.json) -
retune them there and every front-end picks them up. (The Swift `Filters` shim lives
in `packages/diplomat-core/Sources/DiplomatCore/Models.swift`.)

Every definition above is also bounded by the queries' page caps in
[`assets/graphql/`](../packages/diplomat-core/assets/graphql): the tools see the 100 newest open PRs (100 files
each); the monitors see 30 PRs and 30 review requests, with
only the first 60 changed files - so a PR touching more than 60 files can slip a
SKILL or installer path past the [verdict exceptions](#reviews). On GitLab, both see a merge
request's first 100 discussions.

## Auto-refresh

The tool data refreshes every **5 minutes**. Override the interval (seconds, min 5)
for tuning/testing:

```bash
DIPLOMAT_REFRESH_SECS=30 open ./Diplomat.app   # refresh every 30s
```

Each refresh also re-checks every tracked, unmerged PR (one `gh pr view` apiece) so
a run whose PR has landed ends there and then, whatever its process is still doing,
and its row leaves the Agent-tasks list. The [autonomous
monitors](automation.md#autonomous-monitors) are separate, on their own schedule
(**Check GitHub every**, 3 minutes by default).

## A narrow GitHub token for agents

By default a spawned agent uses whatever `gh auth login` stored, which is usually
`repo, workflow, gist`: push access to every repository you can push to, and
`workflow` lets a commit add a GitHub Actions workflow that runs with the
repository's secrets. Review, fix and conflict runs need only `contents` and
`pull-requests`; a [CI fix](automation.md#autonomous-monitors) also reads a failed
job's log and re-runs a flaky one, which takes `actions`. To give agents just that (phase 1 of
[#139](https://github.com/latekvo/Diplomat/issues/139)):

1. **Mint** a fine-grained personal access token at
   <https://github.com/settings/personal-access-tokens/new>: *Only select
   repositories* (the ones Diplomat works on), **Contents: Read and write**,
   **Pull requests: Read and write**, and for CI fixes **Actions: Read and write**
   and **Commit statuses: Read**, nothing else. An organization may have to
   approve it before it works on the org's repositories.
2. **Store** it where only you can read it. On macOS, in the login Keychain
   (`-w` last makes `security` prompt for it, so it stays out of your shell history):
   ```bash
   security add-generic-password -a "$USER" -s diplomat-agent-gh -w
   ```
   On Linux, in a file only you can read:
   ```bash
   (umask 077; read -rs t; printf '%s\n' "$t" > ~/.diplomat/agent-token)
   ```
3. **Name** it in **Agents → Token agents use**: the Keychain item on macOS
   (`diplomat-agent-gh`), the file on Linux (`~/.diplomat/agent-token`). Only the name is kept,
   in `~/.diplomat/config.json` (`agentTokenKeychainItem`, `agentTokenFile`), since that file is
   world-readable.

Every spawn on the machine then reads it - panel and automatic runs on both
platforms - inside the spawned shell, and exports
it as `GH_TOKEN`, which `gh` ranks above its own login. The agent's `git` over HTTPS
to github.com gets it too, from `gh auth git-credential`, instead of any credential
helper you configured (macOS git ships `osxkeychain`, which holds your broad login).
The token itself is never in an AppleScript, an argv `ps` can show, a prompt file or
the activity feed; the feed marks each run started on it with `· agent GH token`.
Whitespace in the item or file (a trailing space or CRLF from a paste) is dropped. A
token that cannot be read (a missing item, one empty or blank, a missing or blank file)
starts nothing rather than falling back to the broad login: the spawn fails, and the
work stays owed. Clear the setting to go back.

What it does not cover: `git` over SSH still pushes with your SSH keys, a
`GH_TOKEN` or `GIT_CONFIG_COUNT` your shell rc exports replaces this one, because the
agent's shell sources your rc after Diplomat sets it, and an agent on a GitLab root runs
`glab` on your full login and `git` on your own credentials, which no token here narrows.
To check it took, run `gh auth status` inside a spawned agent's window: it names `GH_TOKEN`
as the source.
