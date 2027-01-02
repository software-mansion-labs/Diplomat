# Diplomat Remote Machines

**The machines agents can run work on, and the queue they run it through.** One laptop
running a dozen agents is fully used, while the machine on the next desk sits idle. This MCP
server keeps a live table of every machine this one can reach over SSH: what it can do (OS,
CPU, GPU, RAM, toolchains, free disk) and how loaded it is right now. Agents submit anything
that produces an artifact (builds, test runs, renders, packages, images) as a job, and each
job starts when a machine has room for it.

It is built like the [device allocator](../device-allocator/README.md): a per-agent
stdio MCP server, a daemon shared by all of them on a unix socket, and an installer.
The three are built on [`daemon-core`](../daemon-core/README.md), which both packages
share. Point any MCP client at `src/mcp.js`; Diplomat is not needed.

```bash
npm ci
node src/install.js --install    # register with Claude Code, start the daemon
node src/install.js --check      # what's installed, and whether it's current
node src/install.js --uninstall  # take it all back off
```

Everything it owns lives under `~/.diplomat/remote-machines/` (`RM_BASE_DIR` redirects it).

## What an agent sees

`list-machines` returns this machine first, for comparison, then the usable remote machines
best first, then one line on the rest:

```
1. radoniusz (also radoniusz.local) - radoniusz@radoniusz.local
   macOS 27.0 arm64 · Apple M3 Pro, 11 cores (5 performance) · GPU Apple M3 Pro (14-core) · 18 GB RAM
   load 1.04 now, 1.72 over 5 min, 1.21 since the last scan (0.16 per core over 5 min) · 10 spare cores · 5.9 GB RAM available · swap 5.0 GB of 6.0 GB used · 14 GB disk free
   tools on the login PATH: git, gh, node v26.7.0, npm, python3, docker, swift, java, ffmpeg, Xcode 27.1 · home /Users/radoniusz
   WARNING: low disk: 14 GB free
   room for jobs now: 5 of 9 cores, 3.9 GB of 16.2 GB · jobs: 1 running (4 cores, 8 GB), 2 waiting
   templates: argent-node (3.2 GB, used 2 h ago)
   load read 12 s ago
```

`refresh: true` rediscovers machines and re-reads everything before answering. The
steering is applied at every layer the allocator uses, so no agent can miss it: the
`instructions` on the MCP handshake, an `alwaysApply` rule in `~/.claude/rules/`, a
managed block in `~/.claude/CLAUDE.md`, a skill in `~/.claude/skills/`, and the tool
description. All of them say the same thing: set up a template, submit
artifact-producing work as a job, and keep off SSH otherwise. They also say when to stay
local: when no machine can do the work, or when it needs this machine's devices, GUI,
services or secrets.

## Jobs: one queue for every machine

An agent does not run work on a machine itself. It hands the daemon a command with its
quota and the machines it can run on, and the daemon starts it once one of them has room.
So a machine is never planned past 100%, and a job that hangs ends at its own limit.

| tool | |
|---|---|
| `submit-job` | `command`, `machines`, `template`, `inputs`, `outputs`, the quota (`cores`, `memoryGb`, `minutes`, `gpu`) and, for a long task, `progress` |
| `job-status` | why it waits, what it uses, how far it is, the end of its log |
| `extend-job` | more time, if its progress earns it |
| `get-job-results` | its outputs and log, into a folder here; the job's folder there is deleted |
| `cancel-job` | |

`node src/cli.js wait <id>`, which an agent runs in the background, exits when a job has
ended (0 done, 1 anything else) or needs a look (3: it stalled, seems to hang, or has used
80% of its time and can be extended).

**Room** ([`src/schedule.js`](src/schedule.js)). A machine gets jobs until 90% of its cores
are in use, by its jobs and everything else, on average over the last minute. A job counts at
what it declared for its first 90 seconds and then at what it uses. As most use less than they
declare, a job starts if all would use up to 1.25 times the cores with it, and together the jobs
of a machine may declare up to 1.5 times its cores. Memory cannot be shared that way: a job counts
there at 1.25 times its peak, at no less than half of what it declared, and 10% stays free (at
least 1 GB). No single job gets the last 15% of the cores (at least one). The load
average does not stop a machine from taking jobs, as it also counts threads that wait or are
held back by a quota. A machine takes none while its memory pressure is critical or under 10 GB
of its disk is free, and one job at a time has its GPU. A round comes every 15 s
(`RM_JOB_POLL_MS`) and after a job was submitted, started, extended or cancelled.

**This machine** is one of them, named `local` and ranked last. Its user sets how much of its
cores and memory jobs may use (`remoteMachineLocalShare`, in percent; 0 for none). With systemd
its jobs run in `agents-jobs.slice`, inside `agents.slice`, which the kernel holds to that
share of the cores and lets the desktop go before.

**Order.** First come, first served. A job passes one that came before only if its own
quota ends before the other could start anyway, if it takes another machine than the one
where the other can start first, or if what the other waits for is not a job.

**On the machine** ([`src/job.sh`](src/job.sh)). A job gets `~/offload/jobs/<id>/work`: a
copy of its template (a clone on APFS, a reflink where the disk has them) with its inputs
over it. Of the template only `.shared`, which the job knows as `$DIPLOMAT_CACHE`, is not
copied: jobs keep build caches there. A supervisor there ends the job, with every process it
started, when it goes over its time or memory or leaves under 3 GB of disk. It needs nothing
from this side, so the limits hold while the daemon or the network is down. Where systemd runs
the user's processes, the kernel holds the job to its memory and cores as well; that needs
lingering, which the supervisor turns on for its own user. Elsewhere the supervisor also ends
a job that uses over 1.25 times its cores for a minute (at least half a core more). When the
command ends, what `outputs` names is kept and the rest is deleted.

Two things get past it. A container is the container runtime's process, not the job's, so
agents are told to give it limits of its own. And where systemd does not run the processes, a
program that leaves its parent within seconds and overwrites its environment (`redis-server
--daemonize yes`) is not recognised as the job's.

**More time.** `extend-job` runs the job's progress command and judges what it printed so
far: no extension for a job that stalled (no step for twice what a step takes it, and three
minutes at least), slowed to under a quarter of its pace or needs over a day more. Otherwise
it gets what it asks for, up to what it still needs at its pace and a quarter more.

Jobs are kept in `jobs.json`, with packed inputs in `jobs/` until they start. A job goes on
while its machine does not answer or is paused by the operator. One whose folder, supervisor
or machine is gone for good ends as `lost`. Results nobody fetched are deleted after three
days (`RM_JOB_KEEP_MS`).

## Templates: what jobs start from

A template is a folder on a machine, `~/offload/templates/<name>`, with the packages and
caches a project's jobs need. Setting one up is the only direct SSH use of a machine.

| tool | |
|---|---|
| `setup-template` | opens `machine` for `minutes`, up to a day, to make the template `name` or change it |
| `extend-setup` | more `minutes`, counted from now |
| `save-template` | jobs can start from it; `discard` deletes it |

Jobs that start from a template wait while it is being changed. One no job started from for
two weeks (`RM_TEMPLATE_KEEP_MS`) is deleted. They are kept in `templates.json`.

An open setup is a manifest in `manifests.json`. Past its time it is listed under `cleanups`
in the snapshot, and Diplomat queues an agent for it ahead of its other work; without
Diplomat nothing is cleaned up. `POST /manifest/clean {id}` hands the cleanup to one caller,
with a prompt to remove the folder and what runs from it, and end the manifest. From then on
the setup cannot be extended or saved. A cleanup that has not ended its manifest is offered
again after an hour (`RM_CLEANUP_RETRY_MS`), then two, and so on up to a day. While the
machine does not answer or is out of the pool, nothing is offered. A manifest nothing ended
is dropped a week past its time (`RM_MANIFEST_KEEP_MS`).

## Finding machines

[`src/discovery.js`](src/discovery.js) collects candidates from four places, without
connecting to any:

| source | |
|---|---|
| `remoteMachineHosts` in `~/.diplomat/config.json` | ssh targets to list on any network (a cloud box, say) |
| `Host` aliases in `~/.ssh/config` (and its `Include`s) | patterns skipped |
| `_ssh._tcp` over mDNS | `dns-sd` on macOS, `avahi-browse` on Linux |
| plain-text entries in `known_hosts` | hashed entries cannot be read back |

Each is resolved with `ssh -G`, so the user's own config decides the user, port and host
name. Outside `remoteMachineHosts`, only hosts on this network count: single-label and
`.local`/`.lan`/`.home`/`.home.arpa`/`.internal` names, tailnets (`.ts.net`, 100.64/10)
and private or link-local addresses. Candidates naming the same host and port merge into
one, keeping the target of the first source in the table's order (so an ssh-config alias,
with the user it sets, beats the bare names known_hosts and mDNS give). After probing, two names
reaching the same machine id merge too.

**Only a host whose key is already in `known_hosts` is ever contacted**, and every
probe runs with `StrictHostKeyChecking=yes`, whatever the user's config says. A host
nobody vetted could accept any client key and receive whatever an agent offloads to it.
Probing would also offer our keys to every laptop advertising SSH on an office network.
Such hosts are listed as `untrusted`; `ssh <host>` once by hand to vet one. A host whose
key changed since it was accepted is listed as `key-changed`, and stays unused until its
old key is removed from `known_hosts`. A host reached through a `ProxyJump` or
`ProxyCommand` is listed as `proxied` and never probed: the hop is a second ssh that
the probe's options do not reach, so it would accept a new key.

## Taking a machine out of the pool

Two keys in `~/.diplomat/config.json` take machines out of the pool, which Diplomat's
Machines screen writes. An entry is a target or host name (case-insensitive), or an alias,
which also catches its host under any other name it is found by.

| key | |
|---|---|
| `remoteMachineExclude` | a list: for good. Such a machine is never contacted. |
| `remoteMachineExcludeUntil` | `{name: ISO time}`: until then. Such a machine is still read, so its load stays on show. |

The daemon checks the file every second (`RM_CONFIG_POLL_MS`) and republishes when it
changes or a time in it passes; while the file cannot be read, the settings last read
stand. An excluded machine is listed under `excluded`, not `machines`, with
`excluded: {until, by}`: `until` is null for good, and `by` lists the entries that name
it, so a UI can take back exactly those. The agent output names it as not usable. A
machine excluded under one name stays excluded under all of them, across restarts too:
the daemon keeps the machine id each name last reached in `machine-ids.json`, with the
host key known_hosts held then, so a different machine later accepted at one of those
names is not taken for it.

## Notes on machines

`remoteMachineNotes` in `~/.diplomat/config.json` is `{name: text}`: a sentence on what a
machine is good for or cannot do ("Termux on a phone: compiles fine, but Blender and QEMU
do not run"). Diplomat's Machines screen shows and writes it, and an agent reads it on the
machine's `NOTE` line in `list-machines`. It advises; it does not reorder or hide a machine.

Entries name machines as the exclusion keys do, and are applied as promptly. Each machine in
the snapshot carries `note: {text, by}` or null, `by` listing the entries that name it. When
there are several, the first gives the text.

## Reading a machine

[`src/probe.sh`](src/probe.sh) is fed to `ssh <target> sh -s` (and to a local `sh` for
this machine). It installs nothing and changes nothing. A `load` probe reads the load
averages, memory (macOS `kern.memorystatus_level` and pressure level, Linux
`MemAvailable`), swap, free disk in `$HOME`, boot time, machine id, NVIDIA GPU usage and
the number of SSH sessions open on it (other than the probe's own; on macOS, only those of
the user it logs in as, since other users' process titles are hidden).
A `full` probe adds the OS, CPU, GPUs, Xcode, and which of a list of common tools are on the
login shell's PATH (the one jobs run with).

The daemon re-reads the load of every machine that has answered every minute
(`RM_PROBE_INTERVAL_MS`), including one that has since stopped; a machine that answered
and then fails at once (a `.local` name that briefly does not resolve) is retried a second
later before it is marked lost. Every 5 minutes (`RM_DISCOVERY_INTERVAL_MS`) it also
rediscovers, re-reads capabilities and retries the machines that never answered.

**Load since the last scan** needs nothing on the machine. The 5-minute load average is
an exponential moving average of the run queue with a 300 s time constant, on macOS and
Linux alike. Given two readings a minute apart, `L5(t) = L5(t0)·e^(-dt/300) +
(1 - e^(-dt/300))·n` can be solved for `n`, the near-uniformly weighted mean run queue
between them ([`meanLoadBetween`](src/probe.js)). Readings closer than 45 s apart are too
coarse for this, so a refresh right after a scan keeps the previous value.

A machine gets warnings for load above its core count, memory pressure (or under 10%
free), swap over 75% used where there is no pressure reading (Linux; macOS keeps the swap
files it grew, so its used/total stays high on a healthy machine), and under 20 GB of
free disk. Machines without warnings come
first, then the rest, each group ordered by spare cores weighted by the ARM bias:
`remoteMachineArmBias` in `~/.diplomat/config.json` (0-100, default 70, set by the
Machines screen's slider) is the percentage an ARM machine's spare cores count, and the
rest is what any other machine's count. At 70, an x86 machine needs over 7/3 the spare
cores of an ARM one to be listed above it; at 50 the order is by spare cores alone. The
bias reorders machines and changes nothing else; a change to it is applied within a
second (`RM_CONFIG_POLL_MS`).

Each machine in the snapshot carries `usage`, the two fractions the ranking and the
warnings judge it by: `cpu`, the 1-minute load per core (above 1 when overloaded), and
`memory`, the share of RAM not available. Every reading of them, with the SSH session
count, also goes into `history.json` as `{machines: {<id>: [[ms, cpu, memory, sessions],
...]}}`, keyed by the `id` each machine in the snapshot carries and kept for a day
(`RM_HISTORY_MS`). The daemon reads nothing while it is not running, so the history has
gaps where there was no agent session, open setup or unfinished job.

## Lifetime

The daemon serves agent sessions and the jobs they left it. Each session's MCP server
attaches its pid when it starts, which also starts the daemon, so the table is warm by
the first call. The daemon exits once there has been no attached session, open
setup or unfinished job for 10 minutes (`RM_IDLE_EXIT_MS`), and kills any ssh it still has in
flight on the way out. Each probe runs in its own process group, killed whole at
`RM_PROBE_TIMEOUT_MS`, and never uses ControlMaster or the user's forwards. A remote command
a timed-out probe started can still finish on the remote, since a channel without a pty gets
no hangup.

## Tests

```bash
npm test                  # files run concurrently, each one's output in one block
RM_TEST_JOBS=1 npm test   # one at a time
```

[`test/lib/fake-ssh.mjs`](test/lib/fake-ssh.mjs) stands in for `ssh` (`RM_SSH`), with
`RM_SSH_CONFIG`, a sandboxed `known_hosts` and mDNS off, so no test reaches a real host.
Under it, `probe.sh` and `job.sh` still run for real on the test machine, jobs in a home folder
of the fake host's own.
