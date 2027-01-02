# Diplomat

**Diplomat automates the maintainer's job.** It runs a team of coding agents against your GitHub
repos, around the clock: they review PRs, keep your branches mergeable, reproduce and fix incoming
issues, and act on what people ask you on Slack. You decide; they do the legwork.

<img alt="The Diplomat panel" src="docs/img/panel.png" />

## Why

| | |
|---|---|
| **Time** | A review is written before you open the PR. Conflicts, failing CI and review threads on your own PRs are fixed and pushed. A new issue from outside the team is reproduced and, if it is real, comes back as a draft PR. A Slack "can you look at #412?" is queued before you have read it. |
| **Money** | Every task is priced from your real usage, and automatic work holds before your rate limit or credit runs dry. Telemetry shows what each task costs. Work spreads over the machines and devices you already have. |
| **Power** | One maintainer, a swarm: agents in parallel, each with its own simulator; full-repo audits ranked by severity; every open issue and your own PRs rated, and the ones within each repo's limit (low/low by default) fixed, reviewed and merged with nobody in the loop, if you let it. |

## How it fits together

Every source of work feeds one queue. One gate decides what runs, and everything that runs is
tracked.

```mermaid
flowchart TB
  GH["GitHub monitors<br/>review requests · your PRs · new issues · !Diplomat comments"] --> Q
  SL["Comms<br/>Slack asks, triaged"] --> Q
  PL["Pipeline<br/>GitHub + Linear, rated · fast-tracked within limits"] --> Q
  YOU["You<br/>panel · wizards"] --> Q
  Q["One queue · priority bands"] --> GATE{"Budget gate + task cap"}
  GATE --> AG["Agents in real terminals<br/>a simulator each · heavy work offloaded to your other machines"]
  AG --> OUT["Reviews · pushes · draft PRs"]
  AG --> TEL["Telemetry<br/>cost · throughput"]
  OUT -. "new commits, threads" .-> GH
  OUT -. "fix PRs, clean reviews" .-> PL
  TEL -. "prices the next task" .-> GATE
```

### Pipeline - every issue and your PRs, rated and routed

Every open issue of your GitHub and GitLab repos and Linear teams, and every open PR of yours, is rated
for risk and complexity, kept on this machine and labelled where you choose. Outside GitLab, an issue
within its repo's limit (low/low by default) gets a fix PR; that PR, within it too, is reviewed until clean, rated again
if the review changed it, and merged with your admin rights. Anything else is left to you, unless you hand it to
Diplomat whatever its rating. Issues, sub-issues, the PRs fixing them and the PRs stacked on those
are drawn as one graph.
Off by default, every repo and every step its own switch. [More](docs/pipeline.md)

<img alt="The Pipeline screen" src="docs/img/pipeline.png" />

### Comms - Slack, handled before you read it

A DM, an @-mention, a keyword or a reply in a thread you are in becomes a ping, and each conversation's
new pings are triaged together. Triage turns a request into work: a review or fix is
queued, queued work is bumped, a bug report gets an agent reproducing it, and a sender trying to
hijack an agent is banned. [More](docs/comms.md)

<img alt="Comms" src="docs/img/comms.png" />

### Telemetry and the budget gate - spend you can see

Cost and rate limit per task, what is left of the window, backlog and throughput. The same figures
drive the gate that holds automatic work before the limit runs out. [More](docs/telemetry.md)

<img alt="Telemetry" src="docs/img/telemetry.png" />

### Diplomacy Network - a pool per repository, shared with the machines you invite

Switched on, Diplomat machines that work on the same repository share one pool of jobs over Tor.
Whichever has room takes a job and runs it in a locked-down docker container that holds no
credential; everything it does on the forge is done by the machine that asked, in its operator's
name, and only what that job needs. [More](docs/network.md)

<img alt="The Network screen" src="docs/img/network.png" />

### Devices - one simulator per agent

A bundled MCP server gives every agent a simulator or emulator of its own, so parallel agents never
share one, and can lend them devices from a remote pool. [More](docs/devices.md)

<img alt="Devices" src="docs/img/devices.png" />

## Billing

Under the Claude Code runner, use usage-based Anthropic API billing only: an `ANTHROPIC_API_KEY` from
the [Anthropic Console](https://console.anthropic.com), under the
[Commercial Terms](https://www.anthropic.com/legal/commercial-terms). Don't use a personal Claude
Free, Pro or Max plan ([Consumer Terms](https://www.anthropic.com/legal/consumer-terms)): Diplomat
runs unattended background agents, which is service-style use. The same goes for any provider whose
plan is sold for interactive personal use. Under OpenCode or Hermes, your provider's bill and terms
apply; Diplomat never holds that credential.

There's no warranty. You're responsible for what you spend, for the commits and pushes the agents
make, and for following your provider's terms.

## Install

```bash
npx szpont                       # or:  pip install szpont && szpont
```

macOS 26+ and Linux. It clones Diplomat into `~/.diplomat/checkout`, builds it, starts it, and
updates it in place. You need git, a Swift toolchain (Xcode on macOS,
[swiftly](https://swift.org/install) on Linux), python3 on Linux, and a logged-in
[`gh`](https://cli.github.com). A GitLab repo root also needs [`glab`](https://gitlab.com/gitlab-org/cli)
signed in to its host. Optional: Node.js for the device allocator and the Diplomacy Network, `tor`
and docker for the Diplomacy Network, tmux for Ghostty windows or on Linux.

```bash
szpont --plan          # print what it would do, and do none of it
szpont --no-update     # start the checkout as it stands
DIPLOMAT_SELF_REPO=~/dev/diplomat szpont   # use your own checkout (never pulled)
```

<details>
<summary><b>Defaults</b> - the monitors open real terminal windows and push to your PR branches</summary>

Each row is a setting (⚙︎); [Settings](docs/settings.md) lists every one with its range.

| Behaviour | Default |
|---|---|
| Fix my PRs: conflicts, failing CI and review threads | **on**, 3 tries per conflicting commit |
| Review PRs that request me | **on**, from any author (an allowlist narrows it) |
| Depth of those reviews | **standard**; my own PRs **max** (a per-author table sets others); replies to threads on my PRs **deep** |
| Approve or request changes | **off**, a neutral `COMMENT` review |
| Thank-you note on a clean PR (a comment, never an approval) | **on** |
| Act on my `!Diplomat` comments on PRs and issues | **on**, any of the last 30 days without your 👀 |
| Start queued tasks automatically | **on** |
| Automatic agents running at once | **2** (1-16) |
| Check GitHub | every **3 minutes** |
| Hold automatic work when the limit runs low | **on**: 95% confidence; until a task can be priced, keeps 20% of a window (or $1 of credit once Hermes has billed a task) |
| Hold automatic work below free memory / free disk | **20%** / **5 GiB**; stop the heaviest agent below **5%** memory |
| Continue agents stalled on Claude API errors | **on** |
| Count a silent agent as done | after **20 minutes** |
| Give up on an automatic run | **on**, after **4 h** |
| Agent | **Claude Code** (or OpenCode, Hermes), on the model it picks |
| Where agents run | **a terminal window each** (or headless, in tmux) |
| Open at login, reopen after a crash, update daily at 06:00 | as installed; `install-autostart.sh` turns all three on |
| Offer every job to the Diplomacy Network | **off** |
| Watch Slack (Comms) | **off**; checks every 5 minutes once on |
| Act on my `c.c. Diplomat` Slack messages, while Comms watches | **on**, any of the last 7 days without your `:diplomat-is-working-on-this:` |
| Pipeline: rating, fix PRs, fast track, merges with admin rights | **off**, each switch |

Agents use your full `gh` login unless you give them
[a narrower token](docs/settings.md#a-narrow-github-token-for-agents) limited to contents and pull
requests, which is safer. That token is GitHub's alone: agents on a GitLab root use your full
`glab` login.
</details>

<details>
<summary><b>Running from a checkout</b></summary>

```bash
# macOS
cd packages/diplomat-platform/macos
./install/build-app.sh && open ./Diplomat.app
./install/install-autostart.sh   # start at login, update daily at 06:00, restart after a crash

# Linux - a Qt6 desktop app (a tray icon too, where the desktop has a tray)
cd packages/diplomat-platform/linux
pip install -r requirements.txt && ./install/build-core.sh && ./diplomat
```

Linux has everything except the per-row Merge button and clickable agent rows. See
[its README](packages/diplomat-platform/linux/README.md).
</details>

<details>
<summary><b>Layout</b></summary>

Both apps are thin UIs over one shared core. GraphQL queries, filters and prompt fragments live in
[`assets/`](packages/diplomat-core/assets/README.md), and golden-prompt tests on both platforms fail
CI if the prompts drift apart.

| Package | |
|---|---|
| [`diplomat-core`](packages/diplomat-core) | the shared assets, plus Foundation-only Swift that builds on macOS and Linux |
| [`diplomat-ui`](packages/diplomat-ui/README.md) | the SwiftUI pieces a macOS app here is drawn with |
| [`diplomat-runtime`](packages/diplomat-runtime/README.md) | the Python side of everything below the UI, with no Qt or AppKit |
| [`diplomat-platform`](packages/diplomat-platform) | the macOS SwiftUI app and the Linux PySide6 applet |
| [`device-allocator`](packages/device-allocator/README.md) | the one-device-per-agent MCP server and its daemon |
| [`remote-machines`](packages/remote-machines/README.md) | the MCP server that lists the machines reachable over SSH and their live load, and queues the jobs agents run on them |
| [`diplomacy-network`](packages/diplomacy-network/README.md) | the Diplomacy Network daemon: pools over Tor, jobs in containers, forge actions in the requester's name |
| [`daemon-core`](packages/daemon-core/README.md) | what those three share: the socket daemon and its client, and for the two MCP servers their install into Claude Code |
| [`szpont`](packages/szpont/README.md) / [`szpont-npm`](packages/szpont-npm/README.md) | the `szpont` launcher on PyPI and npm |
</details>

## Docs

[The panel](docs/panel.md) · [Actions](docs/actions.md) · [Automatic work](docs/automation.md) ·
[Settings](docs/settings.md) · [Telemetry](docs/telemetry.md) · [Comms](docs/comms.md) ·
[Pipeline](docs/pipeline.md) · [Devices](docs/devices.md) · [Diplomacy Network](docs/network.md) ·
[Development](docs/development.md)
