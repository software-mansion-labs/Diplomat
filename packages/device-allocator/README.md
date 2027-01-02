# Diplomat Device Allocator

An **arbitrator for the simulators and emulators on one machine.** Several AI coding
agents running at once will otherwise all reach for the same iPhone simulator, and
the result is not a crash — it is two agents interleaving taps on one screen,
navigating each other's app, and each debugging the other's actions for an hour. This
hands out exclusive devices, reclaims them when an agent dies or goes idle, and makes
every agent ask first.

An MCP server, so agents talk to it in the one protocol they all speak. It does not
need Diplomat: point any MCP client at `src/mcp.js` and it works. Diplomat installs
and updates it, and renders its pool in the Devices panel, but that is a convenience
on top rather than a dependency underneath.

## Standing on its own

One runtime dependency — `@modelcontextprotocol/sdk`, and only `src/mcp.js` imports
it, so the daemon runs on a bare Node with nothing installed. No build step, no
transpile: `src/*.js` is what runs, with the socket daemon, its client and the Claude
Code install it shares with [remote machines](../remote-machines/README.md) imported
from the sibling [`daemon-core`](../daemon-core/README.md).

```bash
npm ci
node src/install.js --install    # register with Claude Code, start the daemon
node src/install.js --check      # what's installed, and whether it's current
node src/install.js --uninstall  # take it all back off
```

Everything it owns lives under `~/.diplomat/device-allocator/` (`DA_BASE_DIR`
redirects it, which is how the tests never touch a real pool).

## The three pieces

| | |
|---|---|
| [`src/daemon.js`](src/daemon.js) | the **arbiter**: one per machine, HTTP over a unix socket. Owns the pool, the leases, the reaper and the idle sweep. |
| [`src/mcp.js`](src/mcp.js) | the **per-agent MCP server**: one per Claude Code session, a thin forwarder that auto-starts the daemon. |
| [`src/install.js`](src/install.js) | the **installer**: registers the server, lays down the skill and the always-on rule, injects the CLAUDE.md block, starts the daemon. |

The MCP process is deliberately disposable: it lives exactly as long as its agent
session, so the daemon uses **its PID as the ownership token**. When the agent dies,
its server dies, and the reaper frees whatever it held. Nothing has to be trusted to
clean up after itself.

## The tools an agent sees

| tool | |
|---|---|
| `request-device` | reserve one exclusively — the call every other one presumes |
| `await-device` | block until a refused request could be met |
| `free-device` | release it |
| `change-device` | swap platform/format/version in one step |
| `report-device-broken` | quarantine one that won't boot; a repair is dispatched and, if the limits allow, a replacement handed over |
| `report-prompt-injection` | ban an author from automated review (or, with `source: "slack"`, a Slack sender from Comms), capture the evidence, and terminate the targeted agent |

## A remote device pool

Real devices from a device farm can come before the local simulators/emulators. The
pool itself is a **provider module** outside this package: point Diplomat's
`deviceRemoteProvider` setting (`~/.diplomat/config.json`) at it, and
[`src/remote.js`](src/remote.js) loads it and documents its contract — `acquire` a
lease, `attach` it to this machine (an adb serial on a local port), `release` it, plus
a `status` for the snapshot and, optionally, `signIn` and `devices` for the panel.
[`docs/examples`](../../docs/examples/README.md) has one for Argent Fleet.

A request tries the pool first and falls back to a local device, saying why in
`remoteSkipped`; `source: 'remote' | 'local'` pins it to one side (a `deviceId` claim
is always local). The fallback is
bounded (`DA_REMOTE_ACQUIRE_BUDGET_MS`, 11 min by default, room for a browser sign-in),
and a lease that lands after it is handed straight back. A remote device:

* stays out of the local quota, which guards this machine, not the pool;
* goes back to its pool on every path a local device would be shut down — free, reap,
  idle, kill, change, daemon stop — and on `report-device-broken` instead of being
  quarantined, since the pool resets what it gets back, always through the provider that
  lent it, even after `deviceRemoteProvider` has changed. A release the pool does not
  confirm (offline, or cut short by a daemon stop) is kept in `remote-releases.json` and
  retried every minute, by this daemon and the next, for up to a day;
* drops out of the table, with an audit line, when the pool ends the lease under its
  holder;
* is reattached when the daemon dies without stopping (a crash, a SIGKILL) and comes
  back, on the same port while it is still free, so the agent's serial keeps working;
* is idle-swept like a local device, with the frame hashed on the device so only the
  hash crosses the tunnel.

The snapshot lists the devices the pool has free (`devices()` rows in state `ready`,
listed every 30 s, `DA_REMOTE_POOL_INTERVAL_MS`) as `source: 'remote'`, `status: 'free'`
rows ahead of the local ones; a device leased here leaves that listing at once.

`state.json` carries `remote: {provider, state, ...}` and a `source` on every device;
`POST /remote/sign-in` and `POST /remote/devices` let a UI drive the pool. Tests use
[`test/lib/fake-provider.mjs`](test/lib/fake-provider.mjs), and a fake device pool
never loads the configured provider, so no test leases a real device.

## Making agents actually use it

A tool an agent may ignore is a tool that collides with another agent, so the
installer applies the coercion at every layer at once — the MCP handshake's
`instructions` field (always connected, therefore always injected), an
`alwaysApply` rule in `~/.claude/rules/`, a managed block in `~/.claude/CLAUDE.md`,
a skill in `~/.claude/skills/`, and the MUST-allocate-first contract restated in
every tool description. `request-device` is marked `alwaysLoad` so progressive
tool-loading can never hide it.

## Staying current

Every one of those is a **copy** of something in this checkout, and a `git pull`
moves the originals alone. So `--check` compares them by content and reports
`outdated` with a `drift` list naming what no longer matches; `--install` rewrites
all of them, and is therefore also the repair. Both applets run that check on launch
and re-install a stale copy — but never an install the user deliberately removed,
which is the one distinction worth getting right
([`test/install-drift.mjs`](test/install-drift.mjs)).

The MCP registration is judged by *which file* it names rather than how the path is
spelled: this checkout is reachable as both `~/dev/diplomat` and `~/dev/Diplomat` on
a case-insensitive volume, and a string compare there is a permanent, self-inflicted
"out of date" on every launch. It names Homebrew's node by its `<prefix>/opt/<formula>`
link, which follows an upgrade: the real path is one version's, and `brew upgrade`
deletes it ([`test/node-upgrade.mjs`](test/node-upgrade.mjs)).

## Reclaiming

Three independent ways a device comes back, because an agent that promises to free
one is exactly the thing that just died:

* **the reaper** (every 10s) frees anything whose owning PID is gone;
* **the idle sweep** (every minute) frees a lease whose screen has not changed for
  30 min, and shuts down a booted device nobody holds after 5 min without a change -
  a repair agent's cold boot, a lease freed without a shutdown, an emulator started by
  hand. Both limits are Diplomat settings (`deviceIdleLeasedMinutes`,
  `deviceIdleFreeMinutes` in `~/.diplomat/config.json`, re-read every sweep; 0 = never).
  The screenshot it compares leaves out the status bar, whose clock ticks every minute;
* **a repair TTL** (2h) returns a quarantined device to the pool even if the repair
  agent never reports back — without it, one broken report holds a slot forever.

Leases are capped at 5 across all agents (`DA_QUOTA`). The *pool* is unbounded - agents
create devices on demand - so this caps how many are held at once, not how many exist. A
device in repair holds its slot until it is back in the pool: a broken report with every slot
taken is answered `exhausted`, like any request. What may be booted has a limit of its own.

## How many devices run at once

At most 5 devices are booted at once, simulators and emulators together, as they share this
machine's cores and memory (`deviceMaxRunning` in `~/.diplomat/config.json`, a whole number
from 1 to 10, re-read on every request). Every booted one counts as one: leased, free, being
repaired, or started by hand.

With `deviceLimitsFollowLoad` on (off by default), a boot also waits while

* another device is booting, or one booted less than 60 s ago (`DA_BOOT_SETTLE_MS`), since
  the load average takes about that long to show it;
* the 1-minute load average is above 2.0 per core (`DA_MAX_LOAD_PER_CORE`);
* memory is short, by [the rule automatic agents start by](../../docs/automation.md#the-memory-floors).

With nothing booted one boot is always allowed, so agents cannot wait forever on load that
is not the devices'. Only boots are refused: a booted free device is handed out at any load,
and nothing is shut down because of load. Vega and remote devices are outside all of this.

A refused `request-device` answers `exhausted` with the `limit` that refused it and the
`reason` in words, and `await-device` returns once that request could be met.

`state.json` carries the same numbers, refreshed every 8 s (`DA_POOL_INTERVAL_MS`):

```json
"limits": {
  "followLoad": true,
  "max": 5,
  "effective": 3,
  "running": 3,
  "held": "load is 12.3 per core, above 2.0",
  "loadPerCore": 12.3
}
```

* `max` is the setting and `running` what is booted or booting. `running` can be above `max`,
  as a lowered setting shuts nothing down.
* `held` is why no device may boot now, or `null`. Being at `max` is not `held`.
* `effective` is how many may run now: `max`, or while `held` no more than are running, and 1
  with nothing booted.
* `loadPerCore` is the 1-minute load average over the number of cores, or `null` before the
  first reading.

To decide how many agents to start, start one while `effective` is above `running` and wait
for its device to show in `running` before the next. `effective - running` is not a number to
start at once: while following load, each boot can hold the one after it. Agents already
waiting for a device are not in these numbers.

## Tests

```bash
npm test                  # files run concurrently, each one's output in one block
DA_TEST_JOBS=1 npm test   # one at a time
```

No real simulators or emulators: `DA_FAKE_DEVICES` points enumeration at a JSON pool,
so the full request / change / broken / free / reap / idle path runs on Linux CI.
Each test drives the daemon over its real unix socket rather than importing it, so
what is exercised is the process an agent actually talks to.

[`test/run-all.mjs`](test/run-all.mjs) **discovers** `test/*.mjs` rather than listing
them, and CI runs that same `npm test` — so there is no enumeration anywhere that a
new test can be left out of, and a file dropped in `test/` runs from that moment. A
test that exists but is never run is indistinguishable from one that passes, which is
the failure mode worth designing out rather than watching for.
