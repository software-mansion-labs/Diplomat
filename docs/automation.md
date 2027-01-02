# Automatic work

The monitors that dispatch agents without being asked, the task cap, how a run is known to be over, the free-disk floor that holds work when the disk runs low, the memory floors that hold it and stop the heaviest agent when memory does, and the spending budget that holds work when the account does.

## Autonomous monitors

The applets don't just render lists - they act on them. Four background
monitors ship **ON by default** (opt out in Settings → [Automatic work](settings.md#automatic-work)
and [Reviews](settings.md#reviews)). Know what that means
before running it: they **spawn real terminal windows** running agents (tmux
sessions nothing shows, [headless](settings.md#headless)),
and the auto-fix agents **push to your PR branches**. Those background windows
open **without stealing focus** - a monitor spawn opens the terminal behind
whatever you're working in and bounces focus straight back; only a spawn *you*
trigger (SPAWN AGENT, a panel button) brings the terminal forward. (The API-error
nudge opens no window at all - it types into a session that already exists.)

Each monitor below covers every [repo root](settings.md#repositories): one poll asks each
root's repo in turn and acts on what they found together, and each agent starts in the
root its PR or issue belongs to.

A prompt-injection ban list (`~/.diplomat/pr-monitor/banned.json`) that cannot be read
could be banning anyone: until it reads, work naming an
author waits in the queue, the [Review wizard](actions.md#review-prs) refuses a
*Specific PR* its author poll found to be someone else's, the
[Resolve-conflicts wizard](actions.md#resolve-conflicts) refuses a *Someone else's*
sweep, and a ban or un-ban fails rather than write over it.

- **PR auto-fix** - polls my open PRs every 3 minutes (**Check GitHub every**), plus immediately on
  toggle-enable, on ↻ and, on macOS, on wake from sleep. A PR that turns CONFLICTING
  gets a Resolve-conflicts agent; one carrying review threads gets a
  fix-on-branch review agent; one whose CI fails a check its base branch does not
  gets a Fix-CI agent. It's a level-triggered reconciler, not just an
  edge-trigger diff: a conflict, review or failing check that already existed when
  the monitor first looked (landed overnight, spawn failed, window closed) still
  gets an agent - deduped by in-flight sessions plus an exponential retry backoff
  (5m → 10m → … → 3h) that survives applet restarts. Conflicts and CI are *only*
  level-triggered (the conflict edge event is a deliberate no-op).
  - **Conflicts** - a head is asked at most three times (**Tries at a conflict, per commit**, 1-10), and not again once a run its
    CLI reported over leaves it conflicting. A new head waits an hour after the last
    dispatch, then starts over.
  - **Failing CI** - a check failed or cancelled at the PR's head counts only where
    its base branch does not fail it too, judged by the newest pass or failure the
    check has across the base's five newest commits (the newest often has none yet):
    a check the base fails as well is the repo's own, and one that runs only on PRs
    counts. A run GitHub never started (the account locked over billing, an Actions budget
    spent) counts as a failure on neither, and what an older run of the check found at the
    same commit still stands. A head whose every failing check the base fails too gets a
    comment saying so, once. The agent reads the failed job's log, then fixes the change,
    merges the base in where the base has fixed it since, or re-runs a flaky or cancelled
    job (which an agent token needs Actions access for - see [the narrow
    token](settings.md#a-narrow-github-token-for-agents)). It is asked once per head:
    a run its CLI reported over is not retried at that head until the base has failed
    all its failing checks too and then passed one, and a new failing head
    waits an hour after the last dispatch, longer once several heads in a row failed
    (the backoff above, carried across them). GitHub only - a GitLab merge request's
    pipeline is not read.
- **Review requests** - polls PRs requesting *my* review and dispatches a review at
  the Settings **Review depth** (**default standard**, one focused review of the change
  and affected callers) - or the depth a **Per author** row gives the PR's author,
  the first row naming them winning - with formal per-line comments, hands strictly
  off the branch. Re-requests check intervening PR changes and open findings.
  GitHub's timestamps determine when a review is owed (request newer than my last
  review), so a genuine re-request
  re-qualifies, and a review left unaddressed (agent died, window closed) is
  retried on the same 5m→3h backoff until the review actually lands. Force-push
  dedup: a push re-stamps the review request, which would double-spawn - a new
  request within 1h of a dispatch is treated as churn and suppressed. GitLab keeps a
  request only as a note: one older than the merge request's last 100 activity notes is
  answered when GitLab's review state says I reviewed, approved or requested changes,
  and otherwise reads as made at the oldest of those notes. Banned
  authors are never auto-reviewed, and Settings carries an **author allowlist**
  (*Only these authors*) that narrows the monitor further: blank means anyone who
  requests me, a list means only those logins and everyone else is left to me. It
  speaks for this monitor alone - conflicts, my own review threads, a sweep and a
  wizard press are untouched by it, so the Review wizard still reviews anyone. The
  ban wins where both apply.
- **`!Diplomat` comments** - on each poll, reads the PR and issue comments left on each
  root since its last read (merge request and issue notes on GitLab) and queues an agent on each PR or issue where a
  comment of mine opens with the word `!Diplomat` (any capitalisation) and carries no 👀 of
  mine. Mine means written by
  the account `gh` or `glab` is signed in as, never the [username override](settings.md#general),
  and edited by nobody else. GitHub's conversation and inline review comments are read, not
  a review's summary body; on GitLab every note, diff notes included. Each comment it queues
  gets my 👀, which is what marks it taken: you see it, and no later read, on any machine,
  runs it again (put 👀 on one yourself and it never runs). Any such comment of the last 30
  days (**Read comments from the last**, 1-30 days) runs: a root's first read goes back that far, and one after the machine or the
  switch was off goes back to the read before. A PR or issue gets one ask: a later comment on it while the ask
  waits joins it, so one agent handles them in order. The ask waits in the queue
  with the monitors' finds - an ask of the moment, not a backlog - labelled
  `!Diplomat · #N` rather than `Auto · `, and cancellable. One on a PR that merges or closes
  before its turn is dropped. The agent does what each comment asks - on a PR it pushes
  plain commits to the branch, on an issue it opens a draft PR unless the comment asks for
  something else, and asked for other `risk:*` or `complexity:*` labels it
  [sets that rating](pipeline.md#setting-a-rating) - and replies to each comment with what
  it did, or why it did nothing when the comment is unclear or cannot be done. Switched
  off, it reads nothing.
- **Claude API-error watcher** - Claude Code runs only; the banners it matches are
  Claude Code's, and an OpenCode or Hermes agent that errors reads as a finished
  turn instead - its runner says so, so the run is retired, its bay and its PR are
  freed, and whichever monitor owed the work dispatches it again. Every ~20s it
  reads each agent session's visible tail (macOS: iTerm and Terminal sessions, plus
  the tmux panes neither of them shows - which is every Ghostty agent, since Ghostty
  can be told to open a window but never asked what is in one; Linux: **tmux panes
  only** - there's no portable way to read or type into an arbitrary Linux emulator,
  so the Linux spawner opens each agent in a tmux session on a server of its own and
  an agent started outside tmux is not watched). A screen with
  nobody's agent behind it is never written to, whatever it happens to show: the
  nudge is submitted as a line of input, so in a plain shell it would run as a
  command. The process table decides that, since nothing on a screen can - a shell
  can be showing a banner because it printed one. On macOS the session a terminal
  reports is often not the one the agent is on (tmux, or a shell wrapper), so the
  walk that a row click uses to find an agent's window decides it there - which
  resolves to the terminal the agent's session is displayed in, so the line lands in
  that session's active pane. The spawner gives each agent a session of its own,
  which is what keeps those the same screen. An agent
  stalled on a transient API error (overloads, connection failures, a turn cut
  short mid-stream, bare `429` rate-limits, status-page errors) gets a continue
  nudge (its **Message** in Settings → [Agents](settings.md#agents)) typed into that exact session, with a per-session 2m → 3h backoff so a
  persistently broken one isn't hammered. A single erroring scan never nudges:
  the tail must come back **byte-identical on the next scan** before it counts
  as a stall, so the real floor is ~2 scans. An **out-of-quota** banner is never
  nudged - it's not transient - and it suppresses any API error sharing the same
  tail. An org **budget cap** (`403 … budget limit exceeded`) counts as one of
  those, whatever its status code: it holds until the window rolls over or an
  admin raises it.

**Remote machine cleanups** go into the same queue, ahead of everything else. An agent sets
up a [template](../packages/remote-machines/README.md#templates-what-jobs-start-from) on a remote
machine over SSH, for a time it declares. When that time runs out and it has neither extended
the setup nor saved the template, a poll queues an agent on this machine that deletes the
folder and stops what runs from it. One that leaves the setup open is followed by another after
an hour, then two, up to a day. The work itself runs as
[jobs](../packages/remote-machines/README.md#jobs-one-queue-for-every-machine), which end and
are cleaned up on their own.

Poll failures (gh / auth / network) surface in Settings and the activity log
rather than silently freezing stale counts. Rate-limit note: the GitHub GraphQL
budget (5000 points/hr) is shared with the agent swarm and these searches aren't
cheap - the 3-minute default cadence (**Check GitHub every**, 1-60 minutes) is deliberate;
responsiveness comes from the immediate poll on wake/enable/↻, not from a tight loop. Both
cadences are overridable for tuning (`DIPLOMAT_AUTOFIX_SECS`, over that setting, floor 60s;
`DIPLOMAT_APIWATCH_SECS`, floor 5s).

**At most 2 automatic agents run at once** (**Run at most**, 1-16). The two PR monitors above
are level-triggered over everything GitHub currently owes, so one poll of a busy
day would otherwise dispatch every pending unit in a single pass - a terminal
window and an agent session per conflicted or failing PR and per owed review, all at the
same moment. The cap is the *machine's*, not a monitor's: it spans every monitor,
the work a sweep or [Comms](comms.md) queues and the Pipeline's agents and
[ratings](pipeline.md#ratings), each rating a headless `claude -p` job holding a bay until
it returns, and it counts
agents that are really running (`ps`, so it survives an applet restart) rather than
a tally that can drift. The agent a wizard press opens on the spot is outside it;
what a press leaves in the queue instead - the reviews of a
whose-PRs sweep, the fixes of a Fix-issues one - is on the cap like every other
queued task.

An agent is spawned into an *interactive* session, so finishing its work is not
exiting - it waits at its prompt until someone closes the window, and `ps` shows
it either way. What frees its bay is therefore the turn, not the process, and the
agent reports its own: a Claude Code spawn is handed hooks
(`AgentCompletion`, staged into the run directory and passed with `--settings`)
that append one line to the run's `activity` file as each turn opens and closes,
and the last line is the answer. `Stop` is not taken at face value - a turn that
dispatched subagents or backgrounded a shell hands control back while they are
still running, so the hook writes *busy* instead whenever the payload it is given
still lists background tasks.

A runner with no hooks is asked rather than read: an OpenCode agent's session is
served over loopback while it works (by the run's own server on 1.x, by the per-user
service on 2.x) and a Hermes agent writes its to SQLite, and
either one reporting the turn over ends the run exactly as a hook does - the same
fact from the same kind of source. Only a run nothing answers for - a Claude spawn
whose settings would not stage, a server that never came up - falls back to the
CLI's own status bar (`AgentActivity`) read off whatever each platform can see of a
terminal - iTerm/Terminal sessions and tmux panes on macOS, tmux panes on Linux; an agent whose
status bar shows the CLI back at its prompt reads *awaiting input* and gives its
slot back while keeping its row. That is the one source here that cannot end a run:
it is an inference from someone else's UI, not a report. Behind all three sits a
twenty-minute stillness backstop (**Count a silent agent as done after**, Settings →
[Agents](settings.md#agents), 5-240 minutes): a screen that has not changed in that long -
bar the terminal's own clock, which is not the agent moving - is over whatever its status bar still claims, and its
window is closed. That ends a session wedged mid-turn.
A run its CLI reported over retires on the spot, and an automatic one has its window
closed with it - what it produced is on GitHub or in its report, not on the screen -
while one you started from the panel keeps its session, unless that is a tmux session
no window is attached to (a [headless](settings.md#headless) run's), which ends with
it. An agent a finished run
leaves at its prompt (a panel run's, a merged PR's, or one whose window would not
close) becomes a *released* record - holding no bay and no PR, left off the
[Agent tasks](panel.md#agent-tasks) list unless it starts working again - until that
backstop closes it.

(Only positive evidence counts. An agent that reports nothing and whose terminal
can't be read - one outside tmux, or a dump that failed - keeps its bay: the
failure direction is deferring work, never doubling up on it. Its PR stays
in-flight regardless, since that session still holds the context, so nothing else
is dispatched onto the same PR.)

<a id="giving-up-on-a-run"></a>
**Giving up on a run.** Every rung above reads the run itself, so a run none of them
can reach - a runner with no hooks, settings that would not stage, an agent wedged
behind a screen nothing can dump - holds its bay until you close the window. One
switch answers that (Settings → [Agents](settings.md#agents) → **Give up on an automatic task**,
**default on**): an automatic run this machine is executing that has gone on for four
hours (**After**, 1-72 hours) and that the ladder above
still calls *working* is called done anyway, its record retired and its window closed
with it.

It is the last rung of the ladder, not the first, and that is the whole of its
safety. Every answer above it is a better one than a clock, so each of them wins:
a run that ended the ordinary way is already retired by the rung that saw it,
a pid missing from a table that
was actually read ends the run for that reason instead (the reaper walks out of the
*remembered* tty, and `pts/<n>` is recycled freely), a session already back at its
prompt has handed its bay back and is holding a finished task worth reading, and a
tick whose process table could not be read at all resolves `unknown` and ends
nothing. It fires only while a spending limit both reads and has room left - agents
parked waiting for a window to refill age exactly like wedged ones, so the day a
limit ran out the whole board would otherwise be given up on at once, and a machine
with no limit it can read leaves the backstop off entirely. An agent found by the
scan rather than dispatched is not touched (retiring one only has the next tick find
it again), nor is one you started by hand from the panel - that never took a bay of the
automatic cap, so there is nothing to hand back. Four hours by default because the longest runs
measured here - a swarm review, an issue reproduced from scratch - are hours long.

Nothing is dropped - work over the cap gets no attempt record, so
the next 3-minute tick offers it again as soon as a bay comes back, and it waits
visibly in the panel's [Agent tasks](panel.md#agent-tasks) list meanwhile, where it can be
reordered or started by hand. Whatever is left of the cap shows there too, as an
empty bay per free slot. Saturation shows up as one `at-capacity` row in the
activity feed per episode.

### Auto-approvals (default OFF)

Whether an auto-dispatched review may *ever* submit a verdict (approve / request
changes) on my behalf is a master toggle in Settings, **Approve or request changes** -
**default OFF**, so every auto-review's review is a neutral `COMMENT` one and the final call stays with me. When
opted in, three independent suppressors (each default ON) still withhold the
verdict for a PR that touches a SKILL, touches the installer/CLI, or comes from a
community author (outside `trustedAssociations` in `assets/filters.json`) - those
classes stay comments-only even with approvals enabled. A review that may submit a
verdict runs at the same depth as one that may not.

### Soft-approvals (default ON)

A separate toggle, **Thank-you note on clean PRs**, governs what a *comments-only* review does when it finds a PR
free of behavioral findings - **default ON**. The agent submits a
`COMMENT` review with no inline comments whose body describes what it actually
checked, thanks the contributor, and may include one optional coverage suggestion.
A soft-approval is that review alone - it **never** carries an `APPROVE` action;
it's just an acknowledgement. It's independent of the verdict toggle above and is
moot on any PR that gets a real verdict (that takes precedence). Turn it off to
skip the thank-you review when there is nothing to report.

### One review per PR, submitted

Every review of someone else's PR goes through GitHub's review lifecycle: the
agent opens a pending review, adds every finding (and every reply on an existing
thread) inside it, then submits it once. When a review agent this machine dispatched
and ran itself finishes, Diplomat reads my reviews on its PR and warns in the
activity feed (`warn`) if the run left a review PENDING - unsubmitted, so nobody but
me can see it - or spread its findings over several reviews instead of one.

## The free-disk floor

An agent makes a worktree and installs dependencies into it, so one started on a
nearly full disk cannot finish and pushes the machine toward ENOSPC - where swap
cannot grow and macOS freezes. Automatic work is held while the volume of any repo
root, or of `~/.diplomat`, has less free than the floor: **5 GiB**, set in
`packages/diplomat-core/assets/config.json` (`minFreeDiskGiB`) for both platforms,
replaced by Settings → [This Mac](settings.md#this-mac) → **Hold work and updates below**
(the same key in `~/.diplomat/config.json`, 0-500), and overridable over
both with `DIPLOMAT_MIN_FREE_DISK_MIB`. Free means what `statfs` reports
available to an ordinary writer, not the larger figure macOS quotes with purgeable
space counted in.

It is held like the cap holds it - queued, no attempt record, offered again next
poll - and it is checked first, ahead of the cap and the budget: a freed bay frees no
space, so the disk is the hold you have to act on. The feed carries one `low-disk`
line per episode naming the volume, its free space and the floor. *Execute now* and
a wizard SPAWN go past it. The [06:00 update](development.md#autostart-on-login)
skips its merge and build below the same floor, since a merge that runs out of space
halfway leaves a half-updated checkout.

## The memory floors

Automatic work is held the same way, checked right after the disk, while less than
**20%** of memory is available, macOS reports memory pressure, or memory is under the
stop floor; the feed carries one `low-memory` line per episode. Under **5%**, or at
critical pressure, the automatic agent whose processes hold the most memory (1 GiB at
least) is frozen and killed with every process of its tree and its terminal session, at
most once a minute, and the feed says which and how much in a `low-memory-stop` line.
Panel runs are never stopped. An OpenCode 2.x run's tool calls run under the shared
OpenCode server, not its agent, and count as its own, with what they start, by the session
OpenCode (2.0.19 on) names in their environment. A subagent's calls name its own session
and are not counted, nor is what a call leaves running outside OpenCode, such as a daemon.
A run whose session one of OpenCode's own processes names, as a service a call started
does, has none of its calls counted. On macOS the OS's own programs, such as `/bin/zsh` and
`xcodebuild`, withhold their environment: one under a counted call counts with it, but one
that runs a call, as OpenCode's `/bin/zsh` does, is not counted, though what it starts is.
Both floors are in `config.json` (`minFreeMemoryPct`, `memoryStopPct`), replaced by Settings →
[This Mac](settings.md#this-mac) → **Don't start agents below** and **Stop the heaviest agent
below** (the same keys in `~/.diplomat/config.json`, 0-90 and 0-50), and overridable over both with
`DIPLOMAT_MIN_FREE_MEMORY_PCT` and `DIPLOMAT_MEMORY_STOP_PCT`; 0 turns one off. While the
first is on, the stop floor in effect is at most the first.

## The spending budget

The cap bounds how many automatic agents run at once. The budget bounds whether any
of them should start at all - because a machine can have three empty bays and 4% of
its weekly window left, and spending that on an auto-review is how you find the
limit gone the next time you sit down to work.

What a task costs is measured, not guessed. The Telemetry ledger already prices
every finished agent as a share of the 7-day window (*Limit per task*),
so the question has a statistical answer - and the one worth asking is about the
**next** task, not the average one. The distribution is right-skewed (most small, a
few enormous), so a gate set at the mean would wave the expensive tail through every
time. Diplomat therefore computes a one-sided upper **prediction bound**,
`mean + z·sd·√(1 + 1/n)`, with `z` the normal quantile for the confidence you pick.
Costs are not normal, and `z` takes a short ledger's spread as exact, so the
confidence sets how strict the gate is rather than how many tasks overrun it: on real
ledgers, when the bound is priced from twenty tasks or more, more than 1% of tasks
overrun the 99% bound they are gated on, and fewer than 20% overrun the 80% one.

**Two currencies, because there are two ways an agent is paid for.** Which one
applies follows from the [runner](settings.md#agent-runner) a spawn uses (a
[Pipeline rating](pipeline.md#ratings) is always Claude Code's), and the two never
substitute for each other - a Hermes task held against a Claude window is gated on a
limit it never touches, and a machine not logged into Claude Code at all would have
no gate whatsoever.

- **Claude Code** spends the Anthropic 7-day **rate-limit window**, which that
  account publishes only as a percentage. A task has to fit inside what is left of
  it, bounded from the same distribution the Telemetry screen draws.
- **Hermes** (and any other runner billed by a provider) spends **money**. Hermes
  prices each of its own sessions against the model it ran on, so the ledger carries
  what the task cost in dollars and which model's rates it was charged at - and the
  gate prices the next task from the selected runner's runs on that model alone, since
  rates differ by two orders of magnitude and a mean across models describes no task
  that ever ran, and another runner's bills say nothing about this one's provider. What
  is left is read from OpenRouter: the **key limit** (the cap on the API key itself,
  which resets on whatever period the account chose) and the **credit balance** (what
  was bought less what has been spent, which does not reset at all). Both gate, and
  the tighter one answers. The key comes from `~/.hermes/.env`, where Hermes' own
  login wizard puts it - Diplomat stores the choice of runner and model, never a
  secret.

What is *left* comes from the live probe rather than the ledger's last sample:
samples are 15 minutes apart, and several agents' worth of spending fits in that gap.

<a id="claude-code-accounts"></a>**Several Claude Code accounts.** With more than one
[account](settings.md#claude-code-accounts) listed, each window is probed on its own and
the next task goes to the first account that can afford it, in the order **Which account an
agent starts under** sets:

- **The one that resets soonest** (`reset`, default) - accounts by how soon their
  7-day window resets, so what one has left is spent before its reset wipes it.
  An account the probe cannot read comes after the ones it can.
- **In order** (`ordered`) - the list's order: the first is drained, the
  rest take over only while it is empty.

The gate holds work only when no account can afford the task, and its feed line names
the account closest to affording it. A wizard spawn, *execute now* and a gate switched
off skip accounts that are empty. An account with no stored sign-in, or no
`.claude.json` for a spawn to mark its setup done in, is never picked. Comms triage
and Pipeline ratings follow the account last picked.

Each account trusts folders on its own, so a spawn marks its folder trusted there first
([details](settings.md#claude-code-accounts)). An agent on another account that still
stops at Claude Code's trust prompt ("Quick safety check: Is this a project you
created or one you trust?"), in a folder `~/.claude` already trusts, is answered "Yes,
I trust this folder" (tmux-hosted runs: headless and Ghostty) and the feed says so. The
trust prompt elsewhere, the first-run theme picker and the bypass-permissions warning
are left to you with one feed line; the run keeps its slot of the cap meanwhile, for up
to the run deadline (4 hours unless set otherwise), so no further agent piles up behind
it.

Four knobs, on Settings → [Budget](settings.md#budget), and in `~/.diplomat/config.json` beside
the task cap:

- **Hold work when the limit runs low** (`autoBudgetGate`, on) - the master switch.
- **Start a task only if it fits, with** (`autoBudgetConfidence`, `95`) -
  50 / 80 / 90 / 95 / 99. Higher is stricter. A hand-edited value the table has no
  quantile for rounds *up*, never down.
- **Until a task can be priced, keep** (`autoBudgetFloorPct`, `20`) - what a
  window must still have left while the ledger is too thin to price a task. Until at
  least five auto-tasks have finished and been priced, this is the whole of the
  answer, so a fresh install spends down to 20% and no further. It answers too when
  the ledger prices a task above the whole window, which one count far beyond what a
  task can spend does: no window could cover that price, so nothing would start for
  the whole lookback.
- **…and keep on the account** (`autoBudgetReserveUsd`, `1.00`) -
  the same, in dollars, for a runner billed in money. A separate knob because a
  percentage of a credit balance is a percentage of however much was last topped up.

Two failure directions, both deliberate:

- **No reading at all is no opinion.** A probe can be off (`DIPLOMAT_QUOTA_PROBE=0`,
  `DIPLOMAT_SPEND_PROBE=0`), logged out, or simply offline. Nothing is held then -
  a gate that read silence as "no budget" would take a machine's automatic work down
  with the network every time it dropped. **A machine that has never been charged a
  dollar is the same silence**: the reserve engages only once the selected runner has
  actually been billed here, so a runner pointed at a local model - or one Diplomat cannot
  price - is not held against an account it never draws on merely because a key for
  that account is sitting on disk.
- **A refusal defers, it never drops.** Held work writes no attempt record, so the
  next poll offers it again; it sits in the Agent-tasks list and starts when the
  window refills. *Execute now* overrides the budget exactly as it overrides the
  cap - you are looking at the row and know something the ledger does not. A wizard
  SPAWN that starts on the spot is never gated at all: spending your own
  last slice of the limit is your call. A review that same wizard queues instead is
  priced like the rest of the queue, because what starting it costs is the same
  whoever wanted it.

The feed carries one `no-budget` line per episode in each currency, quoting which
window is short and against what, and another when the next episode begins - not
one per PR per poll.

The queue is a view of what the monitors would re-offer, not a second copy of
their state: it is rebuilt from live GitHub evidence on every 3-minute poll, so a
task drops out the moment the work is taken by an agent, resolved, or its author
banned or outside the auto-review list. Every poll also re-checks the rows it is about to run against the fetches it
has just made - a conflict fix on a PR GitHub no longer calls conflicting, a CI fix
on a head whose checks no longer fail, or a reply on threads that have been answered,
leaves the list instead of opening an
agent on work somebody already did. GitLab rechecks a merge request's merge status only
when asked, so each of mine it reads as undecided is asked once more per poll, and one
still undecided keeps its conflict fix. **A PR that has merged or closed retires every
kind of row that names it**, whoever queued it: waiting for a bay can take a day at
two at a time, and a review of a landed diff is one nobody will read. (A queued fix
is numbered in the ISSUE space and no PR speaks for it, so that pass steps over it:
the fix's own prompt re-reads the issue when its turn comes and stops if somebody has
closed it since.) The key order is remembered, so your
arrangement survives the rebuild and a restart.

The exception is the work asked for, such as a [rating](pipeline.md#ratings),
an [investigation](comms.md) or the work **you** ask for by sweeping - a review per
PR, or a fix per issue (see [Review PRs](actions.md#review-prs) and [Fix
issues](actions.md#fix-issues)): nothing on GitHub records that a PR or an issue was
swept, so those are remembered instead of re-derived, offered on every poll until
each is dispatched (or the Pipeline no longer owes one of its own), wear your own
label rather than `Auto · `, and carry a
**cancel** button beside *execute now* because otherwise only a ban on the author
would retire a swept one while the PR is open - and nothing at all would retire a
swept fix. They
wait in bands of their own - requested reviews, then ratings, then requested issue
fixes, then investigations - all behind everything GitHub is already owed (a review
requested of you, a thread waiting on your reply), the reviews and ratings ahead of
the conflict and CI fixes and the issue fixes and investigations after them - so
sweeping fifty drafts does not bury a review request behind them for a day, and
sweeping fifty issues does not bury a swept review. A swept PR that lands before its
turn comes is dropped and forgotten, with a line in the feed saying so - a row that
vanished silently would read exactly like one that ran. A [`!Diplomat`
comment's](#autonomous-monitors) ask is remembered the same way, since each comment is
queued once, and carries **cancel** too, but waits in the first band. So does your own
[Slack ask](comms.md#your-own-asks-cc-diplomat).

*Execute now* keeps the task automatic in every other respect:
same label, same auto-handled counter - the cap, the free-disk and memory
floors and the rate-limit budget are the four holds it overrides. The agent it starts
occupies a slot of the cap like any other automatic one.
