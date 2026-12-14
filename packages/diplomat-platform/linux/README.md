# Diplomat - Linux app (Qt6 / PySide6)

The Linux port of the macOS app: a **regular desktop window** with the
same dense panel of six `software-mansion/argent` triage tools, reverse lookup,
the Review-PRs / Fix-issues / Resolve-conflicts / Full-E2E-test wizards, the full autonomous
monitor stack, a Devices view of the device-allocator pool, a Machines view of the
remote machines agents offload work to, and settings. It's a thin UI renderer over the shared [`assets/`](../../diplomat-core/assets)
assets — and it doesn't re-implement prompt assembly at all: it shells out to the
`diplomat-core` Swift binary, so the two front-ends are identical by construction.

**Still macOS-only:** the per-row **Merge** button; the **clickable session rows** of
the [Agent tasks](#agent-tasks) list — a spawn here is a detached `Popen` with no
window handle to track it by, so a running agent gets a row but no window to focus.
The window, and not the row's status: both front-ends resolve a run through the same
`agentstate`, and *awaiting input* is read here off the agent's own tmux pane. Also
macOS-only: reading/typing into *arbitrary* terminal windows — Linux
has no portable hook for that, so the API-error watcher drives **tmux panes**
instead. Every SPAWN opens its agent in a tmux session of its own wherever tmux is
installed, so the watcher reaches them; an agent started any other way is outside it.

Closing the window hides it and the app keeps working in the background - the
monitors, the queue and the agents it dispatches; quitting is explicit. Where the
desktop hosts a system tray (Qt6's `QSystemTrayIcon`, StatusNotifierItem / XEmbed:
**XFCE**'s Notification Area / Status Notifier plugin, **KDE**, **GNOME** with an
AppIndicator extension), a tray icon reopens the window and shows the Comms and ban
notifications. Without one the app runs the same, minus the icon and the
notifications.

## Agent tasks

The left pane heads with what this machine is doing, what it is about to do, and how
much room it has left: the automatic agents it is **running**, the work it is
**holding**, and an empty bay per free slot of its
[task cap](../../../docs/automation.md#autonomous-monitors). The section is always there. Its
header counts the tasks and captions them with the machine's state — an idle one with
a cap of two reads `0`, `2 free`, over two empty bays; a saturated one with three
more owed reads `5`, `3 queued`, over two running agents and the queue behind them.

Rows read in the order of the bay's own filling: **running**, **starting**, **free
slots**, then the **queue** that has no bay yet.

- **Running** is an automatic agent up on this machine, drawn in the bay it took,
  with the label its dispatch logged and how long it has been going. A spawn here is
  a detached `Popen` in a terminal the applet does not own, or in none when agents
  run headless, so the row is a status and nothing more — there is no window to
  click. The status itself is the one macOS
  draws, *awaiting input* included, read off the agent's own tmux pane.

  An agent found only by the `ps` scan — no in-flight record behind it, which is
  what an applet restart leaves — still gets a row, marked *untracked* and drawn by
  its PR number, because it holds a bay while it works, up to the run deadline when
  one is set. The agent a finished task leaves behind is drawn only while it works
  again, holding no bay.
- **Starting** is a task between the queue and its agent: the click (or the drain)
  has taken it, and the spawn has not answered yet. Seconds, and a row for all of
  them, so *execute now* never reads as the click deleting the task. It holds a bay
  from the moment it starts, and the running row it becomes takes its place.
- **Free slots** are the rest of the cap, an empty bay each on one row. Each running
  automatic agent takes one - including a task from a sweep, which the queue merely
  picked the moment for - and so does a Pipeline rating while it runs; an agent a wizard
  press opened on the spot takes none. Queued work starts here on the next poll.
- **Auto-execute queue** is the *auto-execute* switch in the queue's header (default
  **on**): off,
  nothing starts by itself and every row waits for *execute now*. The monitors keep
  finding work and queueing it either way. It stays on screen while it is off even
  with the list empty — otherwise the state that empties the list would be the one you
  cannot leave.
- **Queued** rows are auto-fixes, auto-reviews, `!Diplomat` asks and the reviews,
  issue fixes, ratings and investigations asked for that nothing
  has started yet, one line each in one card. Each
  carries **execute now**, its ▶ — start it immediately,
  past whatever is holding it but an unreadable ban list, on a row naming an author — and a
  drag grip: drop a row on another to set the order the queue runs in. That order is
  honoured at the top of the next poll, *before* the monitors go looking for more
  work, so a slot that just freed goes to whatever you put first rather than to
  whichever PR GitHub happened to list first.
- **Requested work** - the reviews and issue fixes asked for, such as one row per PR
  of a Review-PRs sweep or per issue of a Fix-issues sweep - runs after every auto-fix
  and auto-review, reviews ahead of the conflict and CI fixes and issue fixes after
  them, because what the monitors find is a debt other people can see and a sweep is
  work you started when you had the time for it. Each also carries **cancel**, the ✕
  beside ▶: nothing GitHub does takes a swept one off the list while its PR is open,
  and nothing does at all for a swept fix.
- **`!Diplomat` asks** - one row per PR or issue with a [`!Diplomat`
  comment](../../../docs/automation.md#autonomous-monitors) of yours, labelled
  `!Diplomat · #N` - wait in the first band, with the review requests and review replies
  the monitors find, ahead of every sweep: each is an ask of the moment, not a backlog. Each carries **cancel**.
- **Ratings** - the [Pipeline's](../../../docs/pipeline.md#ratings), one row per
  item - wait in a band of their own between the requested reviews and the conflict
  and CI fixes: a rating takes minutes and decides whether a fix is owed at all. One
  runs headless, its row reading *running* until it returns. **cancel** keeps the
  Pipeline from asking again until **Rate now**.
- **Resolve-conflicts** and **Fix CI** rows share a band after the ratings and ahead
  of the requested issue fixes, whatever order the monitors found them in, and no drag
  lifts one out of its band (that drag is refused rather than sprung back on the next
  poll). An agent working the same branch lands its own merge on the way, so a conflict
  or CI fix waits for the work most likely to make it unnecessary; it goes ahead of the
  issue fixes because it holds up a PR already written.
- **Investigations** - [Comms'](../../../docs/comms.md), one row per Slack message -
  wait in a band of their own after the requested issue fixes, last of all: each is a
  triage's reading of a Slack message, not an ask of a known PR or issue. Each carries
  **cancel**.

Eight things hold work. The cap holds what there is no slot for, and releases it as
slots free. The [free-disk floor](../../../docs/automation.md#the-free-disk-floor)
holds everything while the disk agents write to is nearly full, and the
[free-memory floor](../../../docs/automation.md#the-memory-floors) while this
machine's memory is short; under its lower mark, the automatic agent holding the most
memory is stopped. The [spending budget](../../../docs/automation.md#the-spending-budget) holds
everything priced in an account too low to afford another agent, and releases it when a
window refills or the balance is topped up. A **monitor you switched off** holds its
own work indefinitely: it
keeps polling and keeps listing what it finds (reading *❚❚ monitor off*), but
nothing starts by itself — only *execute now* does, or a [Comms](../../../docs/comms.md)
ping that asked for that work. So the toggles decide who starts
the work, not whether you get to see it, and turning both off does not stop the
3-minute GitHub poll. **Auto-execute queue** holds every kind at once, the work
asked for included — which no monitor toggle speaks for, the Pipeline's own asks
aside. While the
**ban list** cannot be read, every task naming an author is held, whoever asked for it
(reading *❚❚ ban list unreadable*). The
**author allowlist** holds every review request from outside it, whoever asks and
whatever else is free; it is the only one of the eight that drops the work rather than
listing it, because nothing about it changes on the next poll.

The queue is a view of what the monitors would re-offer, not a second copy of their
state: it is rebuilt from live GitHub evidence on every poll, so a task drops out the
moment the work is taken by an agent, resolved, or its author banned or outside the
auto-review list. Every poll also re-checks the rows it is about to run against the
fetch it has just made — a conflict fix on a PR GitHub no longer calls conflicting, a
CI fix on a head whose checks no longer fail, or a reply on threads that have been
answered, leaves the list instead of opening an agent
on work somebody already did. The key
order is remembered (in `QSettings`), so your arrangement survives the rebuild and a
restart. *Execute now* keeps the task automatic in every other
respect: same label, same auto-handled counter, same retry record, and once
running it occupies a slot like any other automatic agent, so the rest of the queue
waits behind it.

The exception is the work asked for, such as the ratings and investigations above
or the work **you** ask for by sweeping your PRs in the Review
wizard or your issues in the Fix-issues wizard, which queues one task per PR or
issue instead of handing them all to a single agent. Nothing on GitHub records that a PR was swept, so those asks are remembered
(`QSettings`, beside the arrangement) and re-offered every poll until each is
dispatched, they carry your own label rather than `Auto · `, and each row has a
**cancel** beside *execute now* — short of a ban on the author, nothing else retires
a swept one while its PR is open, nor a swept fix at all. They wait in bands behind
the monitors' finds - requested reviews and ratings ahead of the conflict and CI
fixes, requested issue fixes and investigations after them - so a fifty-draft sweep
never holds up a review GitHub is already owed. A `!Diplomat` ask waits in the first band instead.

The rules the list obeys — the queue key, the arrangement, one drag, the free-slot
count — are `AgentTaskQueue` in
[`AgentTasks.swift`](../../diplomat-core/Sources/DiplomatCore/AgentTasks.swift), with
a twin in `autofix.py` that the tests on both sides pin case for case. What macOS has
on top is `AgentTaskStatus`, the sort that files spawned sessions above the bays;
here there are no session rows to sort, so the list starts at that order's *starting*
— what is spawning, then the bays, then the queue.

## Requirements

- Python 3.10+
- PySide6 (`pip install -r requirements.txt`)
- GitHub CLI `gh`, authenticated (`gh auth login`). Agents can run on a narrower
  token than that login instead - see
  [A narrow GitHub token for agents](../../../docs/settings.md#a-narrow-github-token-for-agents)
  (on Linux it is read from the file `agentTokenFile` names). That token is GitHub's
  alone: agents on a GitLab root use your full `glab` login
- For a GitLab repo root, the GitLab CLI `glab`, signed in to that root's host
  (`glab auth login --hostname <host>`)
- The `diplomat-core` binary for prompt assembly — build it with
  `./install/build-core.sh` (needs a Swift toolchain once), or point
  `DIPLOMAT_CORE_BIN` at a prebuilt one
- A terminal emulator for the wizards' SPAWN (auto-detected:
  `x-terminal-emulator`, `xfce4-terminal`, `gnome-terminal`, `konsole`, `kitty`,
  `alacritty`, `xterm`)
- **tmux**, strongly recommended. A spawn runs the agent under your interactive
  shell, so your rc is sourced and a `claude` alias resolves — which also means an
  rc that starts every terminal inside tmux (`exec tmux new-session`, guarded on an
  empty `$TMUX`) would replace the agent's command with an empty session. Diplomat
  opens that session itself, which satisfies the guard and is also the only way the
  API-error watcher can see the agent. Each such session runs on a tmux server of its
  own, so a `tmux kill-server` inside it ends that session and none of yours. Without
  tmux the agent runs directly under `$SHELL -i`, and such an rc swallows it

## Run

```bash
cd linux
pip install -r requirements.txt
./diplomat                 # opens the window
DIPLOMAT_BACKGROUND=1 ./diplomat   # starts with no window (what every unattended launch sets)
```

Closing the window keeps the app running; reopen it from the tray icon, the
application menu, or by running `./diplomat` again (newest-wins replaces the running
instance). Quit from **File ▸ Quit** (Ctrl+Q), the header's ⏻ button or the tray
icon's menu. `pkill -f "python3? -m diplomat_app"`
stops it too, but reads as a crash: with the watchdog installed (below) it is back within 5 minutes.

## Autostart on login

```bash
./install/install-autostart.sh    # autostart + app-menu .desktop entries, the update and watchdog timers; starts it now
./install/uninstall-autostart.sh  # removes all of it and stops the app
```

Installs `~/.config/autostart/diplomat.desktop` so Diplomat starts at every
login with its window hidden (`DIPLOMAT_BACKGROUND=1`; the cross-desktop analogue
of the macOS LaunchAgent), and `~/.local/share/applications/diplomat.desktop`, the
application-menu entry that opens the window.

It also installs a **systemd user timer** (`diplomat-update.timer`) that fires
daily at **06:00** and runs the launcher headless (`DIPLOMAT_SELF_UPDATE=1`):
fetch, merge if behind, rebuild `diplomat-core`, and relaunch a running app
onto it, window hidden - none of it while the checkout's volume is below the
[free-disk floor](../../../docs/automation.md#the-free-disk-floor). `Persistent=true`, so a 06:00 missed while the machine was off
runs at the next boot. A merge the launcher cannot start the two jobs from (a
broken `PYTHONPATH`, a module that no longer imports) is rolled back before
anything is built, and that upstream is skipped until it moves, so the fix still
reaches the checkout. Without `systemctl` the install warns and carries on —
only the schedule is lost, the Settings ▸ UPDATE button still works. Manage it
alone with `./install/install-autoupdate.sh` / `./install/uninstall-autoupdate.sh`.

A second timer, `diplomat-watchdog.timer`, runs the launcher headless every 5
minutes (`DIPLOMAT_WATCHDOG=1`) and launches the app, window hidden, if none is
up, onto the display the last instance recorded at startup; the 06:00 run does the
same. Neither brings back an app you quit yourself (File ▸ Quit, ⏻, the tray menu,
Ctrl-C): that leaves
`~/.local/state/diplomat/operator-quit`, which the next launch clears. A
hand-over to a newer instance leaves no mark, and the watchdog only acts when there
is no instance at all, so it never contends with newest-wins or an update's
relaunch. Manage it with `./install/install-watchdog.sh` /
`./install/uninstall-watchdog.sh`.

## Settings

A two-pane screen matching macOS. Most persist via `QSettings`
(`~/.config/diplomat/…`); the exceptions are the repo roots, the agent runner, its
model and whether it runs headless, the automatic-task cap, the spending budget's
four knobs and the run deadline beside the cap, which live in the shared `~/.diplomat/config.json` ([`appconfig.py`](../../diplomat-runtime/diplomat_runtime/appconfig.py)):

- **GitHub username** — overrides the `gh`-authenticated login for the "My …" tools
  (on a GitLab root "me" is `glab`'s user on that host, which the override does not change).
- **Repo roots** — the local checkouts Diplomat watches and spawned agents `cd`
  into, one row each with **Choose…**, **↑** (the first is the primary) and **✕**,
  plus **Add…**. None = `~/dev/<repo>` for the repo `assets/config.json` targets;
  `DIPLOMAT_REPO` outranks the list with a single root. A row warns when its path
  isn't absolute, has no `.git` (the spawn's `cd` is best-effort, so the agent would
  otherwise start in `$HOME` unnoticed) or has no GitHub or GitLab remote. Every automatic job
  covers every root; the panel works on the one picked in its header. Not in
  `QSettings`: it lives in the shared `~/.diplomat/config.json` (`appconfig.py`),
  which every spawn re-reads.
- **Auto-queue fixes for my PRs / Auto-queue reviews that request me** — the two
  monitor toggles with live
  status, and under the review-requests one the **author allowlist** (*Only these
  authors*, blank = anyone), the **review depth** (default standard) with its
  **per-author depth** table (login → depth, the first row naming the PR's author
  winning; it starts as *me* at max), the **auto-approve** master toggle
  plus its three withhold-the-verdict suppressors (SKILL / installer / community),
  and the **soft-approve** toggle (default ON — a clean comments-only review is
  submitted as a COMMENT review with a friendly thank-you body, never an APPROVE). A monitor switched off keeps
  polling and keeps listing what it finds under [Agent tasks](#agent-tasks); what
  stops is the automatic start — which is why the allowlist stays editable while it
  is off, since it is what decides which requests get listed, and so do the depth
  rows, since *execute now* runs the reviews it queues at them.
- **Fix new community issues** — the [new-community-issue
  monitor](../../../docs/automation.md#autonomous-monitors) (default **ON**). Unlike the two
  toggles above, switched off it queues nothing, and issues filed while it is off
  are left for a Fix-issues sweep.
- **Act on my !Diplomat comments** - the [`!Diplomat` comment
  monitor](../../../docs/automation.md#autonomous-monitors) (default **ON**). Switched
  off it reads nothing; back on, it runs every command of the last 30 days without your
  👀, those left while it was off included.
- **Run at most N automatic tasks at a time** — this machine's hard cap on
  concurrent automatic agents (default **2**, range 1–16), spanning every monitor
  above and the work a sweep, the Pipeline or Comms queues. The
  agent a wizard press opens on the spot is never capped and doesn't count against
  it; work over the cap is not dropped — it waits in the [Agent tasks](#agent-tasks)
  list, in the order you put it, and whatever is left of the cap shows there as empty
  slots. In `~/.diplomat/config.json`, like the repo roots.
- **Hold work when the limit runs low** - the
  [spending budget](../../../docs/automation.md#the-spending-budget) (default **on**),
  with the confidence level of the bound a task must fit under (default **95%**) and what to
  keep in hand while the ledger cannot price one yet - a share of a window (default
  **20%**) under Claude Code, or dollars on the account (default **$1.00**) under a
  runner billed in money, once a task has been charged here in the last 14 days. Priced from the same per-task figure the Telemetry screen
  shows, against the 7-day rate-limit window or both of the OpenRouter ceilings. Held work waits under [Agent tasks](#agent-tasks) and
  starts when a window refills or the balance is topped up; *execute now* overrides
  it, a wizard spawn that
  starts on the spot is never gated, and nothing is held at all while the
  usage probe cannot read a window. In `~/.diplomat/config.json`, like the cap above.
- **Pipeline** - the [Pipeline](../../../docs/pipeline.md) (default **off**): the master
  switch, one per thing it may do, each repo root's fast-track limits, the Linear teams,
  and the Linear login, an API key or a sign-in through the browser
  (`$DIPLOMAT_LINEAR_TOKEN` wins over it).
- **Claude API errors** — the tmux watcher toggle, plus a count of nudges sent.
- **Tools — colour & visibility** — retint or hide any tool card. (SKILL.md PRs
  and Installer/CLI PRs ship hidden.)
- **Spawn terminal** — which terminal SPAWN AGENT opens. Headless (AGENT RUNNER)
  opens none: the agent runs in a detached tmux session (`tmux -L <it> attach`, its
  server being a `diplomat-*` socket in tmux's socket directory), which ends with its
  run if nothing is attached to it then; without tmux it opens windowed.
- **Device allocator (MCP)** - install/uninstall the bundled allocator daemon +
  MCP server (drives the Node installer in `../../device-allocator/`), with status.
- **Update** — bring this checkout up to the latest GitHub commit (merging when
  you have local commits of your own), rebuild the `diplomat-core` binary, and
  relaunch the app in place with its window open (the fresh instance replaces the
  running one, newest-wins).

## Headless self-tests (no display needed)

```bash
DIPLOMAT_DUMP=1        python -m diplomat_app   # real fetch+filter, prints all 6 tools
DIPLOMAT_LOOKUP=337    python -m diplomat_app   # reverse-lookup one number
DIPLOMAT_PRINT_PROMPT=mine python -m diplomat_app  # assemble a Review prompt (mine|user|single)
                                                       #   conflicts-mine|conflicts-user|conflicts-single → Resolve-conflicts prompt
                                                       #   issues[-single][-features] → Fix-issues prompt

DIPLOMAT_SELF_UPDATE=1 python -m diplomat_app       # the unattended 06:00 update, run once
DIPLOMAT_WATCHDOG=1 python -m diplomat_app          # launch the app if none is up, run once
DIPLOMAT_UPDATE_PROBE=1 python -m diplomat_app      # import those two and exit 0 (the merge check)

# Snapshot a panel state to PNG (no real display required):
DIPLOMAT_RENDER=panel DIPLOMAT_RENDER_OUT=/tmp/p.png \
    QT_QPA_PLATFORM=offscreen python -m diplomat_app   # panel|lookup|wizard|issues|conflicts|audit|devices
                                                       #   settings[-explain] (-explain opens every row's
                                                       #   long-form paragraph, the only state that draws them)
                                                       #   devices-screen[-remote[-away]|-off] (the Devices
                                                       #   screen: no pool, signing in, away, daemon off)
                                                       #   machines-screen[-idle|-off] (the Machines
                                                       #   screen: daemon running, idle, not installed)
                                                       #   network-screen[-starting|-failed|-down|-unsaved|-off]
                                                       #   (the Network screen: in pools, daemon coming up, no
                                                       #   tor and no docker, daemon not answering, a change
                                                       #   that would not save, switched off)
                                                       #   network-panel (the main panel saying what of the
                                                       #   network does not work)
                                                       #   pipeline (the Pipeline screen over a synthetic
                                                       #   last.json in a scratch dir, read back through
                                                       #   diplomat-core pipeline-last)
DIPLOMAT_REFRESH_SECS=30 ./diplomat            # faster auto-refresh, for tuning
```

The modes are `diplomat_app/headless.py`'s `MODES`. A variable that asks for one this
build does not run - a `DIPLOMAT_*` name ending `_TEST`, `_DUMP`, `_SCAN` or `_POLL`
that is not listed (every macOS self-test), or a flag set to anything but `1` - stops
the launcher with exit 64 before it can start the GUI.

Also overridable: `DIPLOMAT_REPO` (the agents' working dir — outranks Settings ▸
*Repo roots* with one root, whose own default is `~/dev/<repo>`), `DIPLOMAT_CONFIG` (where the
shared `config.json` lives),
`DIPLOMAT_CORE_BIN`, `DIPLOMAT_AUTOFIX_SECS` (floor 30s), `DIPLOMAT_APIWATCH_SECS`
(floor 5s), `DIPLOMAT_DIPLOMACY_NETWORK_DIR` (the `diplomacy-network` package whose installer starts the
daemon), `DIPLOMAT_SHELL`, `DIPLOMAT_NPM`.

## Tests

```bash
python -m pytest tests            # full suite
python tests/test_logic.py        # the logic tests, dependency-free (no pytest)
```

- `tests/test_logic.py` - filters, reverse lookup, prompt assembly, PR-ref
  parsing, the allocator bridge.
- `tests/test_golden_prompts.py` - every prompt mode is driven through the
  `diplomat-core` bridge, from its Python config where it has one, and compared byte-for-byte against the
  shared `diplomat-core/Tests/fixtures/prompts/` files (generated by the Swift smoke test), so the
  bridge can only drift from Swift by failing CI. Fails, rather than skips, without a
  `diplomat-core` binary.
- `tests/test_autofix.py` - the monitors' pure decisions: the dispatch gate,
  edge/level triggers, backoff, the device's automatic-task cap, the
  rate-limit budget's arithmetic, and the queue behind that cap (what a refusal defers, what a switched-off monitor
  holds, the drain order, "execute now", and what a task being started is while its
  spawn runs). Pinned against the Swift twin.
- `tests/test_agent_tasks_panel.py` - the panel half of that queue: the rows it
  draws, and the click and the drop that reach the store.
- `tests/test_requested_work.py` - the work a sweep asks for, one review per PR
  or one fix per issue: what one press queues, the list that remembers the asks
  across a restart, what re-offers them and what finally takes each off - including
  that a fix is keyed in the issue number space, so the PR of the same number
  neither collides with it nor retires it.
- `tests/test_apiwatch.py` - the API-error matcher + the tmux watcher's backoff
  and two-scan stall confirmation.
- `tests/test_activity.py` - the audit feed: action → category taxonomy, filtering.
- `tests/test_telemetry_parity.py` - one ledger folded through both the Swift core
  and this applet, diffed field for field (floats included), so the two Telemetry
  screens cannot disagree about what a ledger means. Needs `DIPLOMAT_CORE_BIN`.
- `tests/test_telemetry.py` - the ledger's IO and the two gatherers: what a poll
  or Refresh records, what it clears, incremental transcript scanning, per-task
  attribution.
- `tests/test_telemetry_view.py` - the screen's own judgement: the empty state, the
  no-quota-readings fallback, the thin-sample warning, what a range flip re-scopes,
  the last reading a silent probe did take, and (by rendering the widget and reading
  its pixels) the rate-limit axis spanning the lookback rather than the readings.
- `tests/test_review_author.py` - the wizard's author poll and the toggles it hides.
- `tests/test_selfupdate.py` - fetch/merge/rebuild/relaunch, incl. the divergence case.
- `tests/test_allocator_update.py` - when a launch installs the device allocator,
  when it refreshes a stale one, and when it must leave an uninstall alone.
- `tests/test_network.py` - the Diplomacy Network gate's pure half: what a job is offered
  as, what this machine admits, how the daemon's snapshot reads. Mirrored case for case by
  the core's `NetworkSmoke.swift`.
- `tests/test_network_parity.py` - one fixture through `network.py` and the core's
  `diplomat-core network`: the hours, the pool a git remote names, offer kinds, the task a
  snapshot holds for an offer, the pools list and the panel's line must come out the same.
- `tests/test_network_wiring.py` - the Store behind the switch against a stand-in daemon on
  a socket: every spawn site offering instead, the cycle's posts, withdrawals, the retired
  mesh node, and a settings file that cannot be read.
- `tests/test_network_view.py` - the Network screen and the panel's line about the network,
  over the stores the render modes seed.
- `tests/conftest.py` - redirects `QSettings`, the shared `~/.diplomat/config.json`,
  the activity feed and `~/.claude` to per-test temp dirs (and switches the quota
  probe off), so tests never read your transcripts, spend your token on a live
  request, or scribble on your config.

## Layout

```
diplomat_app/
  __init__.py     puts ../../diplomat-runtime on sys.path - done here because the
                  modules below import the runtime at their own top level, and this
                  package runs from a checkout, not an install
  store.py        state, QSettings, tool catalog, row mapping, lookup
  conflicts.py    ConflictConfig
  cifix.py        CIFixConfig
  audit.py        AuditConfig - the Full E2E test
  probes.py       the only thing that LOOKS: ps, tmux panes, gh/glab merge state,
                  each answering present / unavailable / unsupported so a failure to look
                  is never mistaken for an answer. Tracks its own health
  agentdump.py    DIPLOMAT_AGENTS=1 — every record, every probe's raw answer, every verdict
                  and the one fact that decided it
  autofixmonitor.py  the monitors' GitHub and GitLab reads (monitor-prs / review-requests)
  bans.py         the allocator daemon's prompt-injection ban list
  selfupdate.py   fetch/merge, rebuild diplomat-core, relaunch (button + 6AM timer)
  migrate.py      brings an installed login entry up to what install-autostart.sh writes
  glyphs.py       monochrome tool glyphs, size-normalised and tinted
  deviceallocator.py  bridge to the allocator daemon's state.json + Node installer
  diplomacynetwork.py  bridge to the Diplomacy Network daemon: its socket, its installer's
                  daemon verbs, the switch as last read, the retired mesh node
  networkview.py  the Network screen: the daemon's status, the hours, one card per pool
  telemetryview.py  the Telemetry screen: the bell curves, the rate-limit windows, the backlog and finished-work series, the token split
  pipelineview.py the Pipeline screen: the picked repo's open issues and PRs as a graph, Only mine and lane filters, an item's actions and detail
  widgets.py      cards, chips, rows
  panel.py        the main window (header, search, grid, results, agent tasks, devices)
  settingsview.py two-pane settings screen
  wizardview.py   Review-PRs wizard
  conflictwizardview.py  Resolve-conflicts wizard
  auditwizardview.py     Full-E2E-test wizard
  selftest.py     headless dump / lookup / prompt self-tests
  headless.py     the headless modes, and the refusal of one this build does not run
  singleton.py    newest-wins pidfile
  render.py       headless PNG snapshots (UI checks)
  app.py          lifecycle, background launches, the tray icon
  __main__.py     entry point: headless modes or the GUI
diplomat        the launcher (what the autostart .desktop execs)
install/        build-core.sh + the autostart / auto-update (un)installers
tests/          the offline, headless pytest suite — this applet's, and the shared
                runtime's and diplomat-core's parity tests along with it
```

Everything below the UI - the assets loader, PR triage, the run book, token accounting,
the spawner - is [`diplomat-runtime`](../../diplomat-runtime/README.md).
The macOS app renders the Swift twins of it.

`argent-utils` is a deprecated launcher shim kept only so pre-rename installs keep
working; it forwards to `./diplomat`.
