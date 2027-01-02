# Development

Running from a checkout, the headless self-tests, and how the repository is put together.

## Design

**Two front-ends, one brain.** The macOS SwiftUI app and the
[Linux Qt6/PySide6 applet](../packages/diplomat-platform/linux/README.md) are thin UI renderers over a shared,
language-neutral [`assets/`](../packages/diplomat-core/assets/README.md): the GraphQL queries, tool catalog,
filter constants and prompt fragments are single-sourced, and golden-prompt tests
on both sides fail CI on prompt drift. Both applets run the full autonomous
monitor stack. See **[Architecture](#architecture)**.

**One pipeline, two triggers.** A wizard's SPAWN button and an auto-monitor's
poll tick are two *triggers* for the very same dispatch pipeline
(`Store.dispatchAgent` / `store.dispatch_agent`): the ban check, in-flight
dedup, spawn, run registration, and counters live in exactly one place per platform.
The only trigger asymmetries are the documented ones in `AgentDispatchGate`
(its Python twin `autofix.dispatch_decide`): manual spawns come to the
foreground (macOS) and never hit the
[automatic-task cap](automation.md#autonomous-monitors); the monitors' finds - not the
work asked for - get the `Auto · … · retry N` label, and only they bump the
auto-handled counters.
Parity tests on both sides pin that matrix.

**One answer about what the agents are doing.** Whether a PR is in flight, how
many bays of the device's [task cap](automation.md#autonomous-monitors) are full, which rows
the panel draws, which record is retired and whose window is closed with it (a
backstop's verdict, or an automatic run's own report) are six *projections* of a
single resolved tick (`AgentState` / `agentstate.py`), not
six derivations that can drift apart. Evidence reaches it typed - each probe
answers *present*, *unavailable* or *unsupported* - and the ladder never reads
"I could not look" as "it is gone": a run ends only on positive evidence (its
sentinel, or its pid missing from a process table that was actually read), and
anything else resolves to `unknown`, which keeps its
slot and says so. The one rung that ends a run on a CLOCK rather than on evidence
about that run is the [four-hour deadline](automation.md#giving-up-on-a-run) an operator can
switch off, and it is the last rung of the ladder rather than one in the middle. A run is identified by the pid the shell that runs the
agent writes into
`~/.diplomat/agents/<run-id>/pid` before handing over to it, and the book survives
a restart on both platforms. `DIPLOMAT_AGENTS=1 python -m
diplomat_app` prints the whole chain: every record, every probe's raw answer,
every verdict and the one fact that decided it.

## Run

From a checkout you already have. (No checkout? [`npx szpont`](../README.md#install) makes one
and does everything below for you.)

```bash
cd ~/dev/diplomat/packages/diplomat-platform/macos
swift run Diplomat    # launches the app and opens its window
```

> The app is its own Swift package; the shared core is the one next door
> (`packages/diplomat-core`), which builds the Linux-buildable `DiplomatCoreSmoke`
> self-test and the `diplomat-core` prompt CLI the Linux front-end shells out to.
> The core holds more than one executable, so name the target there.

Quit with ⌘Q or the panel's ⏻ button, which ask first, or the Dock icon's Quit, which
does not; closing the window leaves the app running, and a
click on its Dock icon (or Window ▸ Diplomat, ⌘0) brings the window back. `pkill Diplomat` leaves no operator-quit marker, so
the [watchdog](#autostart-on-login), if installed, relaunches the app within five minutes.

**On Linux?** See [`packages/diplomat-platform/linux/README.md`](../packages/diplomat-platform/linux/README.md)
- `cd packages/diplomat-platform/linux && ./diplomat`.

**First run from a terminal** (`swift run`, interactive TTY) offers to set itself up
as a login daemon:

```
┌─ Diplomat setup ─────────────────────────────────────────
│ Install as a background daemon? This will:
│   • build Diplomat.app inside this checkout
│   • delete any Diplomat.app in /Applications or ~/Applications
│   • add a per-user LaunchAgent so it starts on login
│   • start it now (it replaces this foreground instance)
│   • ask macOS for permission to control your terminal (SPAWN)
└──────────────────────────────────────────────────────────────
Accept [y/N]
```

Accept and it runs `install-autostart.sh` for you (and the daemon takes over via the
newest-wins singleton). The prompt is skipped when launched non-interactively
(`open`, launchd) or once already installed. On first launch it also pokes the
chosen terminal once so macOS shows the *"control <terminal>"* permission prompt
up front, instead of on your first SPAWN.

### Double-clickable app (recommended)

Everything in this section runs from the macOS package,
`packages/diplomat-platform/macos` - the bundle is built beside it, not at the
repo root.

```bash
./install/build-app.sh     # produces ./Diplomat.app
open ./Diplomat.app
```

To have it back at every login, use the autostart script below: it starts the bundle
in place. Do not copy it to `/Applications` or `~/Applications` - the next install
deletes a copy there, and **Update** rebuilds only the bundle in the checkout.

The bundle is signed with *Diplomat Local Signing*, a self-signed certificate
`install/sign-app.sh` makes on the first build, in a `diplomat-signing` keychain it adds to
your keychain list. macOS ties what you allow an app (App Management, access to your
folders) to its signature, and with this one every build keeps it.

### Autostart on login

```bash
./install/install-autostart.sh     # rebuilds, installs the app + all three LaunchAgents, starts it now
./install/uninstall-autostart.sh   # removes all three LaunchAgents and stops the app
```

Installs a per-user LaunchAgent at `~/Library/LaunchAgents/com.ignacy.diplomat.plist`
(`RunAtLoad`), so the app starts on every login. launchd starts the bundle where
`build-app.sh` writes it, `packages/diplomat-platform/macos/Diplomat.app`, so the
instance that greets you at login is the one **Update** rebuilds; nothing is copied to
`/Applications`.

It also installs a **second** agent, `com.ignacy.diplomat.autoupdate`, which fires
daily at **06:00**, or at the time `install-autoupdate.sh --at=HH:MM` gave it (Settings → General →
**Every day at** passes it; a run without `--at` keeps the installed time), and runs the app binary
headless (`DIPLOMAT_SELF_UPDATE=1`):
merge upstream if the bundle's build is behind, rebuild the bundle, and relaunch a
running instance onto it - unless the checkout's volume is below the
[free-disk floor](automation.md#the-free-disk-floor), when it logs a `skip:` and does
neither. It's the unattended twin of **Update** in Settings → General, and it logs to
`~/Library/Logs/diplomat-autoupdate.log`. Manage it on its own with:

```bash
./install/install-autoupdate.sh    # (also called by install-autostart.sh)
./install/uninstall-autoupdate.sh
```

A **third**, `com.ignacy.diplomat.watchdog`, runs the binary headless every 5 minutes
(`DIPLOMAT_WATCHDOG=1`, `StartInterval`) and launches the app if no instance is up -
after a crash, a force-quit, a kill or a failed update. The 06:00 run does the same.
Neither brings back an app you quit yourself (⌘Q, the ⏻ button, the Dock's Quit,
`osascript … quit`, Activity Monitor's Quit): that leaves `~/.diplomat/operator-quit`, which the next
launch clears. Each launch also sets 1 MiB aside beside it (`operator-quit.reserve`),
which a quit gives up when a full disk refuses the mark itself. A hand-over to a newer instance leaves no mark, and the watchdog only
acts when there is no instance at all, so it never contends with the newest-wins
singleton or an update's relaunch. It launches the bundle the updater builds, and logs
what it launched to the same file. Manage it with `./install/install-watchdog.sh` /
`./install/uninstall-watchdog.sh`.

The login agent alone is `./install/install-login-entry.sh` /
`./install/uninstall-login-entry.sh`, which neither load it nor boot it out: a load
would start a second instance now, and a bootout would end the one it started at this
login. The next login goes by whether the plist is there. The app (Settings → General → **Open at
login**, **Reopen after a crash**, **Update automatically**) turns each of the three on and off
through these same scripts, and reads one as on while its plist is
there - the updater and the watchdog only while launchd also has them loaded.

Those three starts - login, the 06:00 relaunch and the watchdog's - are unattended:
each passes `DIPLOMAT_BACKGROUND=1`, so the app comes up with no window and leaves the
frontmost app in front. Click the Dock icon to open the window. Any other launch (Finder,
`open`, **Update**, `szpont`, `install-autostart.sh`) opens it. The watchdog's check
answers before AppKit starts, so it never registers as an app. A login agent an
older installer wrote, without `DIPLOMAT_BACKGROUND`, gets it at the next GUI launch.

launchd starts each of the three as `~/Library/Application Support/Diplomat/Diplomat
<the bundle's binary>`, where that file is a link to `/usr/bin/env` the installers make
(`install/agent-launcher.sh`). macOS ties an agent loaded at login to its program's code
signature and kills a start whose signature has changed since (`Launch Constraint
Violation`, with a crash report), and every build signs the binary anew; env
never changes. The link is outside the checkout, so no checkout or revert takes it from
the agents, and Login Items lists each agent by its name. A bundle path holding `=` is
started directly, as env would take it for a variable. Every GUI launch makes or repairs
the link while an agent is installed, and has an agent an older installer wrote, starting
the binary itself, start it through the link. It then loads the updater and the watchdog
again, since until the next login launchd refuses to start an agent loaded at login whose
plist has changed since: each once its run in progress ends, waiting up to a minute, and
one still running then at a later GUI launch.

### Logs

`~/Library/Logs/diplomat.log` records what the app did, when, and how long it took, one
line per event: `<local time> [<pid>] <category> <message>`.

| Category | Lines |
|---|---|
| `app` | launch (binary, its modification time, parent), each quit request and who sent it, exit, the singleton ending an older instance |
| `system` | sleep and wake, displays asleep, awake or rearranged, screen lock and unlock, Space switches |
| `window` | each open, judged 0.4 s later: `show ok`, or `show FAILED` with the window's state when it is not on screen, covered or still transparent. Then each close |
| `hang` | the main thread answering 0.5 s or more late: how long, whether it was computing or waiting, the polls in flight while it was late. One still going at 2 s gets its own line and a `sample` into `~/Library/Logs/diplomat-hangs/` (at most one per 10 minutes, newest 20 kept) |
| `timing` | a poll that took 10 s or more |
| `alive` | every 15 minutes: uptime, memory, hangs (and one still going on), each poll's count, average and worst, what is in flight |
| `activity` | the lines this app adds to the activity feed (the daemon's and agents' appear only in `audit.jsonl`) |
| `update` | the 06:00 updater and the watchdog, as in `diplomat-autoupdate.log` |

At 8 MB the file moves to `diplomat.log.1`. Every line also goes to the unified log,
where it sits beside WindowServer's and AppKit's own:
`log show --predicate 'subsystem == "com.ignacy.diplomat"' --last 1h`. Other headless
runs (self-tests, renders, dumps) write only there, unless `DIPLOMAT_LOG_DIR` names a
directory for the file.

### Headless self-test

Every mode runs the real pipeline once, prints, and exits - none of them start
the monitors or touch a terminal (except `TRACK_TEST` and `SPAWN_FOCUS_TEST`, whose
point is exactly that; and `RENDER=live` and `RENDER=live-pipeline`, which open a
window and stay up until you stop them). `packages/diplomat-platform/macos/Sources/Diplomat/Headless.swift` is the one list that
decides what counts as headless. A variable that asks for a mode the build does not
run - a `DIPLOMAT_*` name ending `_TEST`, `_DUMP`, `_SCAN` or `_POLL` that is not on
the list, a Linux-only mode, or a flag set to anything but `1` - stops the binary with
exit 64 before it can start as the live app:

```bash
DIPLOMAT_DUMP=1 swift run Diplomat            # real fetch+filter pipeline, prints all 6 tools, exits
DIPLOMAT_LOOKUP=337 swift run Diplomat        # reverse-lookup one number through the real Store
DIPLOMAT_PRINT_PROMPT=mine swift run Diplomat # assemble + print a prompt: mine|user|single (append
                                                     #   -final for the verdict pass), conflicts[-user|-single],
                                                     #   issues[-single] (append -features),
                                                     #   audit[-issues|-prs|-all]
DIPLOMAT_SETTINGS_DUMP=1 ./Diplomat.app/Contents/MacOS/Diplomat  # resolved persisted settings
DIPLOMAT_QUEUE_TEST=1 swift run Diplomat      # self-test: the queue behind the automatic-task cap
                                                     #   (capture, dedup, arrangement, what a paused
                                                     #   monitor holds, free slots, what a task being
                                                     #   started is while its spawn runs). Spawns nothing;
                                                     #   redirects its own audit writes.
DIPLOMAT_LOWDISK_TEST=1 swift run Diplomat    # self-test: the free-disk floor against a real
                                                     #   volume (scripts/full-volume.sh) filled and drained,
                                                     #   through the dispatcher and the 06:00 updater.
                                                     #   Spawns nothing; skips where no volume can mount
                                                     #   unless DIPLOMAT_FULL_VOLUME_REQUIRED=1.
DIPLOMAT_LOWMEMORY_TEST=1 swift run Diplomat  # self-test: the memory floors, through the dispatcher
                                                     #   and the stop, against fake agents holding up to 2.2 GiB.
DIPLOMAT_LOST_ASSET_TEST=1 swift run Diplomat # self-test: spawn, sweep and drain on prompts whose
                                                     #   asset does not load, with DIPLOMAT_CORE naming a
                                                     #   copy of the assets whose conflicts.json,
                                                     #   review.json and issues.json do not decode.
                                                     #   Spawns nothing.
DIPLOMAT_RENDER=panel    ./Diplomat.app/Contents/MacOS/Diplomat  # snapshot a screen to PNG (out
                                                     #   path: DIPLOMAT_RENDER_OUT). States: panel|panel-procs
                                                     #   natural|approved
                                                     #   unban-confirm
                                                     #   activity[-filtered] (audit feed + its filter chips)
                                                     #   wizard[-other|-specific[-mine|-theirs]|-wrong|-banned]
                                                     #   devices[-open|-procs]|conflicts[-other|-specific|-wrong]
                                                     #   devices-screen[-remote[-away]|-off] (the Devices screen)
                                                     #   network-screen (the Network screen over a synthetic
                                                     #   daemon snapshot: three pools, one of them left);
                                                     #   network-screen-starting (a daemon still coming up, no
                                                     #   pool yet); network-screen-failed (no tor and no docker
                                                     #   to use); network-screen-down (the daemon not
                                                     #   answering); network-screen-unsaved (a change the
                                                     #   config refused, hours that leave this machine none of
                                                     #   its own jobs); network-screen-off (the switch off);
                                                     #   network-panel (the main panel saying what of the
                                                     #   network does not work)
                                                     #   audit[-issues|-prs|-all]
                                                     #   telemetry (the screen over a synthetic ledger, written to a
                                                     #   scratch dir); telemetry-panel (the same inside the panel)
                                                     #   comms (the Comms screen over a synthetic events.jsonl in a
                                                     #   scratch dir); comms-panel; comms-badge (the main panel with
                                                     #   unread pings); comms-empty (no Slack login yet);
                                                     #   pipeline (the Pipeline screen over a fixture sync, a held
                                                     #   PR selected); pipeline-issue (the fast lane, an issue
                                                     #   selected); pipeline-asked (a takeover asked);
                                                     #   pipeline-everyone (Only mine off); pipeline-theirs (no
                                                     #   card the operator's); pipeline-panel; pipeline-empty
                                                     #   (switched off)
                                                     #   settings[-<page>] (General, or a page of settings.json);
                                                     #   settings-search (a search for DIPLOMAT_RENDER_QUERY,
                                                     #   default "memory"); settings-unsaved (a change
                                                     #   config.json refused)
                                                     #   app (the REAL window root at the width that shows
                                                     #   the whole panel, incl. the legacy scroller lane;
                                                     #   DIPLOMAT_RENDER_HEIGHT sets
                                                     #   the window height, default 800)
                                                     #   window-<state> (any state above through a real
                                                     #   window: ImageRenderer draws no AppKit control, so
                                                     #   window-settings is the only faithful Settings shot)
                                                     # DIPLOMAT_RENDER_THEME=light|dark snapshots the other
                                                     #   appearance without switching the machine over
                                                     #   live (the real window ON-SCREEN, left running, to
                                                     #   drive the queue's drag + execute now with a mouse;
                                                     #   its queued rows resolve in-flight, so no spawn)
DIPLOMAT_TRACK_TEST=1    ...                     # E2E of session tracking via a real throwaway terminal
                                                     #   window and a headless session; exits non-zero on failure
DIPLOMAT_SPAWN_FOCUS_TEST=1 ...                  # E2E that background spawns keep focus and foreground ones
                                                     #   don't - drives two throwaway windows; exit code = verdict
DIPLOMAT_DEVICE_DUMP=1   ...                     # device-allocator paths + daemon state, printed, plus the
                                                     #   installed version and what (if anything) has drifted
DIPLOMAT_ALLOCATOR_TEST=1 ...                    # the launch-time allocator decision: reinstall a stale copy,
                                                     #   leave an uninstalled one alone; the Devices screen's
                                                     #   actions against a stand-in installer in a scratch
                                                     #   dir, and its poll stopping while hidden (flashes a
                                                     #   2pt window at the screen's edge); exit code = verdict
DIPLOMAT_AUTOFIX_POLL=1  ...                     # one real monitor poll: prints its dispatch decisions and
                                                     #   the exact prompts it would spawn, opens nothing
DIPLOMAT_APIWATCH_SCAN=1 ...                     # dry-run the API-error watcher over live sessions, sends nothing
DIPLOMAT_COMMS_POLL=1    ...                     # one real Slack poll with real triage: prints each ping and what it
                                                     #   would queue, queues nothing (docs/comms.md)
DIPLOMAT_COMMS_TEST=1    ...                     # self-test: what each triage answer does to the queue, the switches,
                                                     #   the ban, started/finished. Spawns nothing, reaches no Slack
DIPLOMAT_PIPELINE_TEST=1 ...                     # self-test: what each pipeline effect queues, the attempt
                                                     #   records that keep it from queueing twice, the master
                                                     #   switch, the forces. Spawns nothing, runs no gh/claude/Linear;
                                                     #   DIPLOMAT_PIPELINE_E2E=<dir> adds real syncs through
                                                     #   stubs of those three you supply (see PipelineTest.live)
DIPLOMAT_NETWORK_TEST=1  ...                     # self-test: the Diplomacy Network through the Store against a
                                                     #   stand-in daemon on a scratch socket (DN_BASE_DIR): what is
                                                     #   posted each cycle, a job offered and never spawned, a run
                                                     #   withdrawn, priced and retired, the switch going off.
                                                     #   Starts no daemon, opens no terminal; exit code = verdict
DIPLOMAT_APIWATCH_TEST=1 ...                     # self-test: who a scan may type into (an agent's session,
                                                     #   including one a terminal only shows through tmux;
                                                     #   never a plain shell), and reading and reaping a Ghostty
                                                     #   run's own tmux server.
                                                     #   Reads no terminal; types only into tmux servers of its own
DIPLOMAT_SELF_UPDATE=1   ...                     # the unattended 06:00 update: merge if the build is behind,
                                                     #   rebuild, relaunch a running instance, launch a dead one
DIPLOMAT_WATCHDOG=1      ...                     # the 5-minute check: launch the app if no instance is up
                                                     #   and the operator did not quit it
DIPLOMAT_WATCHDOG_TEST=1 ...                     # self-test: who brings a dead app back and who leaves it
                                                     #   closed, over fixture job steps; exit code = verdict
DIPLOMAT_UPDATE_TEST=1 ...                       # self-test: Update and the 06:00 run measure the build the
                                                     #   app runs against upstream, not the checkout, and how
                                                     #   a rebuild ends; scratch checkout, real git, a login
                                                     #   bash under a scratch HOME; exit code = verdict
DIPLOMAT_RELAUNCH_TEST=1 ...                     # self-test: a relaunch is judged on the instance `open`
                                                     #   started, which gets no headless marker; opens only
                                                     #   throwaway bundles; exit code = verdict
DIPLOMAT_REPOPATHS_TEST=1 ...                    # self-test: which checkout the bundle names, from inside
                                                     #   it or from a copy; scratch dirs; exit code = verdict
DIPLOMAT_WINDOW_TEST=1 ...                       # self-test: the launch mode and the window's shape, with
                                                     #   no window ordered in; older agent plists rewritten,
                                                     #   on scratch copies, and reloaded, against a stand-in
                                                     #   launchctl; exit code = verdict
DIPLOMAT_REOPEN_TEST=1 ...                       # self-test: a window closed on Settings reopens on the
                                                     #   panel; no window ordered in; exit code = verdict
DIPLOMAT_APPLOG_TEST=1 ...                       # self-test: the diagnostic log's lines and rotation, a busy
                                                     #   and a waiting hang and the sample, the window's show
                                                     #   and close lines; scratch dir; exit code = verdict

# The shared core itself is independently buildable & testable (also on Linux):
swift run DiplomatCoreSmoke                    # loads assets/, runs filter + prompt + golden-file assertions
DIPLOMAT_DUMP=1 swift run DiplomatCoreSmoke    # + live gh dump, cross-checks the Linux front-end
DIPLOMAT_GOLDEN_WRITE=1 swift run DiplomatCoreSmoke  # regenerate Tests/fixtures/prompts/ after an intentional change
```

The `SETTINGS_DUMP` / `RENDER` checks read UserDefaults, so run them through the
`.app` bundle's binary (it shares the GUI's `com.ignacy.diplomat` domain).

### GUI checks run in a VM

Anything that shows a window, takes focus or clicks runs in a macOS VM, never on the
machine you are working on. `scripts/macos-vm-test.sh` builds the bundle from the
checkout, boots a [tart](https://tart.run) VM headless (cloned on first use, ~25 GB),
and drives the real app there through the VM's own VNC server: an attended launch
opens the window and takes focus, ⌘, opens Settings, ⌘W leaves the app running, a
second launch or ⌘0 brings the window back, ⌘Q asks first, an
unattended start (the login agent, the watchdog) opens no window and leaves the
frontmost app in front, and the 06:00 relaunch keeps the app on its kept-in-Dock tile.
Its exit code is the verdict, and it keeps a screenshot per step:

```bash
scripts/macos-vm-test.sh            # KEEP_VM=1 leaves the VM up afterwards
```

Cadences and paths are overridable too, for tuning: `DIPLOMAT_AUTOFIX_SECS`,
`DIPLOMAT_APIWATCH_SECS`, `DIPLOMAT_PROC_POLL_SECS` (min 2s),
`DIPLOMAT_CORE` (where the shared `assets/` live), `DIPLOMAT_DEVICE_ALLOCATOR_DIR`,
`DIPLOMAT_DIPLOMACY_NETWORK_DIR` (the `diplomacy-network` package whose installer starts the
daemon), `DN_BASE_DIR` (the daemon's directory, its socket in it),
`DIPLOMAT_NODE` (the `node` to use),
`DIPLOMAT_REPO` (a single repo root for the agents - outranks Settings → Repositories),
`DIPLOMAT_CONFIG` (where that shared `config.json` lives), and for the
[Pipeline](pipeline.md) `DIPLOMAT_PIPELINE_SECS` (its sync, 60 seconds to a day),
`DIPLOMAT_PIPELINE_DIR` (its `~/.diplomat/pipeline`), `DIPLOMAT_LINEAR_API` (Linear's GraphQL
endpoint) and `DIPLOMAT_LINEAR_TOKEN` (a personal Linear API key, over the Linear login).

## Architecture

The triage logic is single-sourced in
[`packages/diplomat-core/assets/`](../packages/diplomat-core/assets/README.md) -
language-neutral GraphQL queries, the tool catalog, filter constants, and the
prompt fragments for all four actions. Both front-ends load it and assert their
assembled prompts byte-for-byte against `Tests/fixtures/prompts/`, so they can only
drift from each other by failing a CI job. Both also run the full monitor stack;
what stays macOS-only is the per-row **Merge** button, the clickable *session* rows
of the [Agent tasks](panel.md#agent-tasks) list (a Linux spawn is a detached `Popen` with no
window handle, so a running agent gets a row there but not a window to focus), and
reading arbitrary terminal windows (the Linux watcher drives tmux panes instead -
which is also how Linux reads *awaiting input*).

This repository is a **monorepo of independent parts**: everything lives in
`packages/`, one directory per package, and CI is arranged to keep them
independent rather than merely to say they are. Each package that could stand
alone gets a job that installs *only* what that package needs, so a dependency
creeping back in fails a build instead of going unnoticed:
the [`szpont`](../packages/szpont/README.md) launcher is tested with nothing but
pytest installed, and
[`device-allocator`](../packages/device-allocator/README.md),
[`remote-machines`](../packages/remote-machines/README.md) and
[`diplomacy-network`](../packages/diplomacy-network/README.md) with nothing but Node.

CI ([`.github/workflows/ci.yml`](../.github/workflows/ci.yml)) is nine test jobs:
`swift-macos` (build the Swift packages + the core smoke + headless panel and
telemetry renders + the helper self-tests), `swift-core-linux` (proves the core builds on
Linux), `core-bin-linux` (a static `diplomat-core` binary), `python-linux` (pytest
against that binary, so the golden-prompt parity is proven across languages),
`szpont` (the launcher, and the built
wheel installed into a venv that has never seen the checkout), `szpont-npm` (the
same launcher in JavaScript, held to the Python one's plan machine shape for
machine shape), `node-device-allocator`, `node-remote-machines`, and
`node-diplomacy-network`. A pull request runs only the jobs whose inputs it changes
([`ci_changes.py`](../.github/scripts/ci_changes.py) lists them), and `CI ok`, the one
check every pull request gets, passes once each of those has.

A second workflow,
[`diplomacy-network-e2e.yml`](../.github/workflows/diplomacy-network-e2e.yml), runs the
Diplomacy Network daemon against the real docker engine on every change under
`packages/diplomacy-network` or `packages/daemon-core`, and against the real Tor network when
dispatched by hand with `tor` set. The forge is a stand-in, and the cases that need a model
credential print SKIP.

```
packages/
  device-allocator/            ← the `diplomat-device-allocator` MCP server + daemon (see its README),
                                 arbitrating simulator/emulator allocation between the agents on this
                                 machine (request/await/free/change/broken + repair; leases persist across
                                 daemon restarts in ~/.diplomat/device-allocator/, idle leases reclaimed
                                 after 30 min and idle unheld devices shut down after 5, both settings;
                                 a prompt-injection report bans the author and terminates
                                 the reporting agent). Standalone: any MCP client can point at src/mcp.js

  remote-machines/             ← the `diplomat-remote-machines` MCP server + daemon (see its README): the
                                 machines this one reaches over SSH (ssh config, mDNS, known_hosts; only
                                 hosts whose key is already trusted), their load re-read every minute and
                                 capabilities every 5, and the steering that sends artifact-producing work to them

  diplomacy-network/           ← the Diplomacy Network daemon (see its README): pools over Tor, jobs in
                                 containers, forge actions in the requester's name

  daemon-core/                 ← what both MCP daemons share: the unix-socket client and singleton server,
                                 atomic writes, the Claude Code installer layers, the test runner

  diplomat-core/               ← the shared triage brain: everything both front-ends agree on
    assets/                    ← the language-neutral source of truth (see its README): GraphQL queries,
                                 tool catalog, filter constants, prompt fragments
    Sources/
      DiplomatCore/            ← Foundation-only Swift; loads assets/. Builds on macOS AND Linux.
        CoreAssets.swift           resolves + decodes assets/ (config, catalog, filters, review, conflicts, ci, audit, comms, graphql)
        GH.swift                   gh CLI shell-out (GraphQL via assets/graphql)
        Models.swift               domain models, Filters, Fmt, API
        ToolKind.swift             tool catalog enum + DisplayItem/LookupResult + pure ToolData engine
        Review.swift               ReviewDepth + ReviewConfig prompt builder + VerdictPolicy (assets/review.json)
        Conflict.swift / Audit.swift  ConflictConfig + AuditConfig prompt builders (assets/conflicts.json, assets/audit.json)
        CIFix.swift                which failing checks a PR owes a fix (CIRead) + the CIFixConfig prompt builder (assets/ci.json)
        PRRef.swift / PRTarget.swift  single-PR reference parsing + the whose-PRs axis shared by the wizards
        Autofix.swift              PRSnapshot + the monitor's edge-trigger diff, AgentDispatchGate
                                   (the task cap and the rate-limit budget), AutofixWork
        AgentTasks.swift           the Agent-tasks list's sort order + the queue behind the task cap
        ReviewReconcile.swift      pure retry/backoff/dedup decisions for the monitors
        ReviewAudit.swift          a retired review run's review: left PENDING, or split over several
        AgentActivity.swift        terminal-tail classification: running vs awaiting input
        AgentCompletion.swift      the turn report: the hooks a run is spawned with, and reading them back
        AgentRunner.swift          which agent CLI a spawn runs, and the one command that runs it
        OpenCodeAPI.swift          reading an OpenCode run's own session: whose it is, mid-turn or not, spend
        HermesStore.swift          the same, for a Hermes run's session in its SQLite store
        AgentState.swift           the one resolver: typed evidence -> a state per agent run,
                                   and its projections (dedup, cap, rows, retirement, reaping)
        AgentRegistry.swift        the durable run book both applets read/write (~/.diplomat/agents)
        ProcessTable.swift         a `ps` listing read into the resolver's evidence
        DevicePool.swift           the device allocator's snapshot (state.json), decoded
        ApiErrorMatch.swift        "is this a Claude API error?" matcher for the watcher
        AuditCategory.swift        audit action verb → activity-feed filter category (mirrors assets/audit-categories.json)
        Comms.swift                Comms (the Slack watcher): its types, the triage answer's validation, what
                                   each answer does, and the investigate prompt (assets/comms.json)
        SlackAPI.swift             Slack's MCP server under Claude Code's login (profiles, search) + who becomes a ping
        CommsWatch.swift           one watcher tick: search, watermark, the triage queue and its
                                   `claude -p` classifier, one call per conversation
        CommsLog.swift             ~/.diplomat/comms/events.jsonl, both applets' log, folded for the screen
        LoginShell.swift           locating a CLI through the operator's login shell, past any alias
        Network.swift              the Diplomacy Network as the applets see it: what an offer carries, the
                                   pools and the room posted each cycle, the daemon's snapshot decoded, the
                                   hours, and what of the network does not work (NetworkTrouble)
        Pipeline.swift             the Pipeline's model: items, stages, lanes, the graph, effects, settings
        PipelineTick.swift         one pipeline sync: read, rate, fast-track, split, merge, the effects owed
        PipelineRead.swift         a sync's GitHub, GitLab and Linear reads, and the edges between what they read
        PipelineGate.swift         the floor a PR's diff puts under its rating, and the merge holds
        PipelineRater.swift        the sandboxed `claude -p` rating and split calls (assets/pipeline.json)
        PipelineRateJob.swift      a rating a sync asked for, as the queued job a front-end runs
        PipelineLayout.swift       the graph's grid layout
        PipelineLog.swift          ~/.diplomat/pipeline: the log, the last sync, its state, cached ratings and live switches
        Telemetry.swift            folds the telemetry ledger + every figure on the Telemetry screen: window
                                   calibration, the distribution + its confidence interval, the quota readings,
                                   the pending and finished series, the timings, the token split
      DiplomatCoreSmoke/       ← Linux-buildable core self-test (filters + prompts + golden files + live dump)
      DiplomatCoreCLI/         ← thin `build-prompt` CLI over the core (ships as the `diplomat-core` binary),
                                 so the Linux front-end shells out for Review/Issues/Conflicts/Audit prompts
                                 instead of reimplementing them; `tool-data`, `telemetry` and `network` expose
                                 the engines the Linux side reimplements, and `pipeline-teams` its parse of the
                                 Linear teams setting, so the parity tests can diff them;
                                 `comms-tick`, `comms-auth`, `comms-feed` and `comms-effect` run Comms for the Linux applet,
                                 and `pipeline-tick`, `pipeline-last` and `pipeline-rate` the Pipeline
    Tests/fixtures/            ← test inputs and expected outputs, not shipped
      prompts/                   expected prompt outputs (`<mode>.expected.txt`), asserted byte-for-byte by BOTH platforms' tests

  diplomat-ui/                 ← `DiplomatUI`, the SwiftUI pieces a macOS app here is drawn with (see its README)
    Sources/DiplomatUI/
      Components.swift           cards, headers, chips, badges, tooltips
      Color+Hex.swift            Color ↔ "#RRGGBB"
      HeadlessRender.swift       a view as a PNG, through ImageRenderer or an off-screen window

  diplomat-runtime/            ← the platform-neutral Python half: the twin of diplomat-core plus
                                 everything below the UI that has no Swift counterpart
    diplomat_runtime/            no Qt, no AppKit - the assets loader, PR triage, the run book, token
                                 accounting, the spawner. The Linux applet imports it.
                                 `network.py` is the twin of the core's `Network.swift`

  diplomat-platform/           ← the platform wrappers: one UI each over that same core
    macos/                     ← macOS SwiftUI app - thin UI over the core
      Sources/Diplomat/
        DiplomatApp.swift          @main entry + app delegate + menu commands + quit flow + the headless self-test entry points
        MainWindow.swift           the one AppKit-owned window, its SwiftUI root, LaunchMode (unattended starts), the Dock icon
        Headless.swift             the single "are we a one-shot self-test?" env-var list
        ContentView.swift          two-column panel (left: monitoring lists, right: grid + wizards/results)
        Exports.swift              re-exports DiplomatUI to every file here
        WizardComponents.swift     what the wizards share beyond DiplomatUI: the whose-PRs picker, the ban warning
        ReviewWizard.swift         Review-PRs wizard + AgentSpawner (staged prompt file, done sentinel, Ghostty/iTerm/Terminal)
        IssueWizard.swift          the Fix-issues wizard
        ConflictWizard.swift / AuditWizard.swift   the Resolve-conflicts and Full-E2E-test wizards
        SettingsView.swift         the Settings screen, drawn from assets/settings.json
        Store.swift                ObservableObject; settings + the monitor/watcher loops; logic in ToolData
        AutofixMonitor.swift       the monitors' GitHub and GitLab reads (monitor-prs / review-requests queries)
        AutofixStatus.swift        the monitor heartbeat behind the status pill
        ApiErrorWatcher.swift      iTerm/Terminal/tmux screen reader + continue-nudge sender
        AgentProbes.swift          the outside world, typed: `ps`, screens, sentinels -> Evidence
        AgentWindows.swift         where each run's terminal window is, so a row click can raise it
        AgentSessionProbe.swift    asks each run's own agent what it is doing, through its runner's store
        OpenCodeProbe.swift        dials an OpenCode run's own 1.x server (free port, session list, messages) or the 2.x service
        HermesProbe.swift          reads a Hermes run's session out of ~/.hermes/state.db, read-only
        TrackTest.swift            E2E self-test of the run book + this platform's probes (DIPLOMAT_TRACK_TEST)
        QueueTest.swift            self-test of the deferred-task queue (DIPLOMAT_QUEUE_TEST)
        LowDiskTest.swift          self-test of the free-disk floor on a real volume (DIPLOMAT_LOWDISK_TEST)
        LowMemoryTest.swift        self-test of the memory floors (DIPLOMAT_LOWMEMORY_TEST)
        LostAssetTest.swift        self-test of prompts whose asset does not load (DIPLOMAT_LOST_ASSET_TEST)
        SweepTest.swift            self-test of asking each runner's own store (DIPLOMAT_SWEEP_TEST)
        ApiWatchTest.swift         self-test of who the API-error watcher may type into (DIPLOMAT_APIWATCH_TEST)
        PublishTest.swift          self-test of what a resolved tick hands the panel (DIPLOMAT_PUBLISH_TEST)
        BanList.swift / AuditLog.swift   ban list (the daemon's banned.json) + the unified activity feed (audit.jsonl)
        DeviceAllocator.swift      allocator daemon client + installer bridge
        DeviceFocus.swift          click an in-use device → focus the holding agent's terminal
        DevicesScreen.swift        the Devices screen: devices, allocator, remote pool
        Daemon.swift               first-run login-daemon opt-in (TTY Accept [y/N])
        Render.swift               the headless snapshots' fixtures, for UI checks
        CommsMonitor.swift         the Slack watcher: the poll loop, applying each triage answer to the queue
        CommsView.swift            the Comms screen: conversations, the jobs they queued, the watcher's status
        CommsTest.swift            self-test of what each triage answer does to the queue (DIPLOMAT_COMMS_TEST)
        PipelineMonitor.swift      the pipeline's sync loop, applying each effect to the queue, its attempt records
        PipelineView.swift         the Pipeline screen: the graph of issues and PRs, its zoom and multi-select, Only mine, lanes, the picked cards' actions and detail
        PipelineTest.swift         self-test of what each effect does to the queue (DIPLOMAT_PIPELINE_TEST)
        DiplomacyNetwork.swift     bridge to the Diplomacy Network daemon: its socket's routes, its installer's daemon verbs, the screen's words
        NetworkMonitor.swift       the daemon's lifecycle, the per-cycle pools and admit posts, the Network screen's actions
        NetworkScreen.swift        the Network screen: the daemon's status, the hour settings, one panel per pool
        NetworkTest.swift          self-test of offers, runs and the switch against a stand-in daemon (DIPLOMAT_NETWORK_TEST)
        TelemetryView.swift        the Telemetry screen: the bell curve, the rate-limit windows, the backlog and finished-work series, the token split
        TelemetryLog.swift         writes/reads ~/.diplomat/pr-monitor/telemetry.jsonl (append-only, rotated)
        UsageScan.swift            Claude Code transcript scanner: repo-vs-other tokens, per-task attribution
        Quota.swift                the OAuth usage probe - what is left of the 7-day window
        Spend.swift                the OpenRouter balance probe - dollars left on the key cap and the credits
        AutoBudget.swift           ledger + probe + knobs -> may another automatic task start here?
        SelfUpdate.swift           fetch/merge upstream, rebuild, relaunch (Update button + the 06:00 run)
        AppLog.swift               the diagnostic log (~/Library/Logs/diplomat.log), timed polls, the session's system events
        HangWatch.swift            the main-thread hang watch, its samples, the 15-minute heartbeat
        AppLogTest.swift           self-test of both (DIPLOMAT_APPLOG_TEST)
        MemoryGuard.swift          stops the heaviest automatic agent under the memory stop floor
        RepoPaths.swift            locate this app's own checkout (DIPLOMAT_SELF_REPO → the checkout the bundle sits in → the one it recorded → ~/dev/diplomat),
                                   the sibling packages it reaches for, and the agents' repo roots
        AppConfig.swift            the cross-process settings file (~/.diplomat/config.json), shared with the
                                   Linux applet, the two MCP daemons and the Diplomacy Network daemon;
                                   the network's switch as last read from it (~/.diplomat/network-switch.json)
      install/                 ← build-app + the autostart / auto-update (un)installers (launchd)
      tests/                   ← installers.sh: what those two installers write, run against stubs
    linux/                     ← Linux Qt6/PySide6 desktop app (see its README)
      diplomat_app/            ← what is this front-end's own: screens, wizards, the Store driving
                                 them, its self-update and single-instance guards, and probes.py -
                                 this platform's evidence gatherer, twin of AgentProbes.swift
      install/                 ← build-core + the autostart / auto-update (un)installers (XDG + systemd)

  szpont/                      ← what `szpont` means on PyPI (see its README): the `szpont` command
    szpont_launcher.py         ← clone/build/launch Diplomat, out of the standard library alone

  szpont-npm/                  ← what `szpont` means on npm (see its README): the same launcher, in
                                 JavaScript, for `npx szpont`
    test/scenarios.mjs         ← the machines both launchers are held to, as a directory tree to probe and
                                 as fact sets to plan from; parity-with-python.mjs runs every one through
                                 both and demands the same facts and the same plan

.github/workflows/ci.yml       ← swift-macos · swift-core-linux · core-bin-linux · python-linux · szpont ·
                                 szpont-npm · node-device-allocator · node-remote-machines ·
                                 node-diplomacy-network, gated by changes and summed up by CI ok
.github/workflows/diplomacy-network-e2e.yml  ← the Diplomacy Network daemon against real docker, and
                                               real Tor on request
.github/workflows/release-szpont.yml     ← every push to main → the next minor on PyPI + npm, from one
                                           verified commit; tag szpont-v* to release what a tree states
```
