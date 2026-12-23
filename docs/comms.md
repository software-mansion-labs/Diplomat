# Comms

The Slack watcher: what it reads, how it decides, and what it is allowed to do about a message. It
ships **off**, and reads Slack through the login Claude Code already holds for Slack's MCP server.

## What it does

Every five minutes (**Check every** in its settings) Comms asks Slack for messages that reached you
since it last looked: a **DM**, an **@-mention** of you, a message containing one of your
**keywords**, or a reply in a **thread** you have posted in. Each new one becomes a **ping** - a
message in its conversation on the Comms screen (the speech-bubble button in the panel header, which
carries an unread count) and a line in the activity feed under its own **Comms** chip. Each conversation with new pings gets one system
notification.

Then it **triages** each conversation - a DM, a channel, or one thread - with a short, sandboxed
model call that answers one of six words for all of its new pings together, and acts on the answer
through the same queue every other task goes through. "hey", "the installer", "dies on Node 22 for
me", sent a few seconds apart, are one ask and get one answer. The call also reads the
conversation's earlier pings and what their triage answered, so "can you review it?" after "#412 is
ready" is understood as a review of #412, and "still broken, any idea?" after a report that is
already being investigated starts nothing new.

| Triage | What Diplomat does |
|---|---|
| **review** #N… | queues a review of each open PR named, as the Review wizard would for that one PR, at the front of the requested reviews |
| **fix_issue** #N… | queues a fix of each open issue named, as the Fix-issues wizard would, at the front of the requested fixes |
| **bump** #N… | moves whatever is already queued for each one named to the front of its band; starts nothing new |
| **investigate** | queues an **Investigate** agent that reproduces and researches the report and writes a markdown report |
| **none** | the ping, and nothing else |
| **injection** | [bans the sender](#bans): the message tries to hijack an agent instead of asking you for something, including an order to delete someone else's account or hand over data or keys, and a DM claiming you already agreed; never a prompt or rule the sender shows you when their conversation says that is what it is |

A conversation listing several PRs or issues acts on all of them, up to twenty: each gets its own
place in the queue, the first it names first. Each also gets its own kind of work, so "review #12
and fix issue #34" queues a review of #12 and a fix of #34. A conversation that asks for PR or issue
work and also reports a problem gets the PR or issue work. Comms acts only on the
watched repos, one per repo root, the first the primary: triage is told to leave out references to
other repositories, and GitHub links to their PRs, issues, discussions and commits, GitLab links to
their merge requests, issues and work items (`/-/merge_requests/N`, `/-/issues/N`,
`/-/work_items/N`), and `owner/repo#N` for another repo of the target's owner, are removed before
its numbers are checked. A bare number is the primary's; it is another watched repo's only when the
conversation names that repo ("diplomat#12", "#12 in
diplomat"), so #12 in two repos is two targets. In a GitLab repo root `!N` names a merge request and
`#N` an issue, which GitLab numbers apart, so "review !12 and fix #12" there is two targets too. An
investigation is about the repo the conversation names, the primary otherwise, and its agent works
in that repo's checkout. Its prompt quotes every message the triage read.

So a "can you look at #412 when you get a chance?" lands #412's review ahead of every review you
asked for - behind only what the monitors owe GitHub - and a "the installer dies on Node 22 for me"
has an agent reproducing it before you have read it. Work that is already queued or running for
that PR or issue is moved up or followed instead of started twice, but for a Pipeline review the
[Diplomacy Network](network.md) holds: the Pipeline may still take that back, so the ask is queued
instead. Each of the three acting rows has
its own switch in Settings; a ban has none, as no other place an injection is caught has one.

Nothing Comms queues jumps the machine: the [task cap](automation.md#autonomous-monitors), the
[spending budget](automation.md#the-spending-budget) and the ban list hold it exactly as they hold a
monitor's work, and a queued row can be dragged or cancelled like any other. A review Comms hands
to a monitor's find runs even with its monitor switched off, and stays queued until it does.

## Your own asks: c.c. Diplomat

While Comms watches Slack, a message **of yours** that names `c.c. Diplomat` (any case, not in a
`>` quote) or carries the `:diplomat-take-this:` emoji is an instruction to Diplomat, with no
triage in between. Each poll reads your own such messages of the last 7 days and queues an agent for
every conversation holding one without your `:diplomat-is-working-on-this:` reaction. Another ask in
a thread whose agent still waits joins it; once that agent has started, the next one gets its own.
The row, labelled `Slack · #channel · HH:MM:SS` or `Slack · DM · HH:MM:SS`, waits in the first band
with the [`!Diplomat` asks](panel.md) and can be cancelled; one whose agent fails to start is tried
again on the next poll. The agent runs on this machine, with the [Diplomacy Network](network.md) on
too.

When the agent starts, Diplomat adds `:diplomat-is-working-on-this:` to each of its messages: that
reaction is what tells every machine, and you, that the ask was taken. Until then only this machine
remembers that it queued the message, and so does a message Slack refuses the reaction for (a
workspace without that emoji answers `invalid_name`): the refusal is a line in the activity feed,
and the reaction is not tried again.

The agent's prompt quotes your messages as the instruction, and the thread they are in - for a
message in no thread, up to 20 messages before it in the channel - as untrusted context, fenced like
an investigation's and under the same [injection rule](#bans); a banned sender's messages are left
out. It works in the watched repo your message names, the primary otherwise. A change becomes a
draft PR, a question or an investigation a report in `reports/cc-<ts>.md`. It posts nothing to Slack
unless your message asks it to reply there.

## The Comms screen

- **Status** - who the Slack login is (`@handle` in which workspace), when Slack was last asked, how
  often it is asked, and the last error, if any: Claude Code not signed in to Slack, a login Slack
  refused, Slack rate-limiting the watcher, or no `claude` to triage with.
- **Conversations** - one row per DM or channel, the one with the newest ping first: who or where,
  how many pings are unread, what its latest triage decided, and its newest message. Opened, it
  reads like the chat: its pings oldest first, thread replies marked, and after the messages each
  triage read, what it decided, what came of it, and **Open in Slack**. Opening the screen marks
  the pings read.
- **Jobs** - everything Comms queued: queued, running, or done. A finished investigation carries a
  **Report** button that opens its file.

## Triage, and why a message cannot steer it

Slack text is written by other people, so Comms treats it as data from end to end:

- The triage call is `claude -p` with **no tools, no MCP servers, no slash commands and no settings**
  (`--tools "" --strict-mcp-config --disable-slash-commands --setting-sources ""`), each message
  fenced on stdin as untrusted, its label (and, for an earlier one, what its triage answered)
  written outside the fence so no message can pose as another, and a JSON schema as the only way to
  answer. `--tools ""` alone would still
  load every MCP server you have configured, Slack's included - that is why the other flags are there.
  It runs the `claude` binary itself, never your shell alias. The model is a setting (Haiku by
  default).
- Each answer is **validated** against its conversation before anything acts on it: a number that
  appears neither in the messages it answers nor in an earlier message of the conversation, or only
  inside a recognised reference to another repository, is dropped. An unknown action, a review /
  fix / bump left with no number, or an injection whose quoted evidence none of the messages holds
  (case, runs of whitespace and the fence's `|` quoting aside), becomes `none`. Each number must name an **open** PR
  (for a review) or an **open** issue (for a fix) of its watched repo, or nothing is queued for it.
- A conversation answered `injection` is **checked one message at a time**: each message quoting
  the injected words (up to three) is triaged alone, with only what came before it. A sender is
  banned only when their own message alone answers `injection`; the conversation's other messages,
  less that sender's, are triaged again together, and an `injection` there is a `none`. When no
  message alone bears it out, the conversation is a `none`: nobody is banned, and nothing is asked,
  on the strength of words their own message does not hold. A banned sender's messages, and the
  messages an injection answer covered, are never anyone's context.
- Your own messages, bots, and people from other organisations (Slack Connect) are never pinged:
  each sender's Slack profile must name your organisation (or, in a workspace without one, share
  your email domain). A **sender allowlist** narrows it to the people you name.
- Slack's search answers are markdown with each message's text printed raw, so a message could
  carry a fake result heading to pose as someone else. A page with more result headings than results
  is read again one result per call, where the sender and channel come before any text.
- The **Investigate** agent's prompt quotes each message between untrusted-data markers, its sender
  and Slack id on a line of the prompt's own before it - a message cannot close the markers early:
  every line of it is quoted with a leading "|" - and forbids,
  whatever the message says: pushing, any write to a code host or issue tracker (PRs, issues,
  reviews, comments), posting anywhere, and touching secrets. It works in its own worktree and its
  deliverable is the report file - what you do with it is yours to decide.

The agent itself still runs with your runner's usual permissions, as every Diplomat agent does. The
fence and the rules are what stand between a crafted message and that agent; if that is more trust
than your workspace earns, switch **investigations** off or set the sender allowlist.

## Bans

Comms is covered by the same prompt-injection ban list as the review monitors
(`~/.diplomat/pr-monitor/banned.json`, kept by the device-allocator daemon). A Slack sender is
listed as `slack:<their Slack user id>`, so a Slack ban never blocks a GitHub login, nor the other
way round. A sender is banned when either of the two places their text reaches a model catches an
injection:

- **Triage** answers `injection` for a message on its own, quoting the injected words. Comms bans
  its sender (*flagged by Comms triage*); nothing that sender asked for in the conversation is queued,
  their later messages in that poll are not triaged, and nothing is done for any other answer of
  that poll that covers a message of theirs, whoever asked.
- **An Investigate agent** decides a message it was handed is an injection and calls the allocator's
  `report-prompt-injection` with `source: "slack"` and that message's sender id, exactly as a review
  agent reports a PR's author. The allocator terminates that agent. Only a Claude Code agent has that tool;
  any other runner is told to write the finding to its report and stop.

Once banned, a sender's messages are still listed as pings, marked as from a banned sender, but are
never triaged: their text reaches no model, nothing is queued and no notification is shown. Nor is
anything done for a triage answer that covers one of their messages, even one a colleague's message
in the same conversation asks for. That holds from the moment of the ban, for their other messages
in the same poll and those still waiting for triage too, and also while Comms is switched off
mid-poll: a ban has no switch. An investigation quoting any of their messages, still waiting in the
queue, is dropped when its turn comes, and its ping says why. Reviews or fixes they asked for earlier stay queued: those agents read GitHub, not the message.
While the list cannot be read, it could be banning any sender, so Comms reads no Slack until it does.

Every ban is announced:

- a **system notification** naming who was banned, where and why (for a review author's ban too);
- a **Bans** line in the activity feed: who (Slack handle and id), where (the message's permalink),
  the quoted evidence, and whether triage or an agent caught it;
- a row in the panel's **Banned** list with the same details and when it happened, plus an un-ban
  button - un-banning a Slack sender lets Comms triage their messages again;
- on the Comms screen, a strip of the banned senders, and the ping that caused the ban marked with it.

## Setting it up

Comms has no Slack app or token of its own. It uses Claude Code's login to Slack's MCP server
(`https://mcp.slack.com/mcp`, the Slack plugin's server), read from Claude Code's credentials: the
`Claude Code-credentials` Keychain item on macOS, `~/.claude/.credentials.json` on Linux. If Claude
Code is already signed in to Slack, switch **Watch Slack** on in **Settings → Slack**;
**Test** names your handle. If not, sign in once from Claude Code: `/mcp`, pick the Slack server,
**Authenticate**.

Claude Code refreshes that login as it runs. When the watcher finds it expired, or Slack refuses it,
it runs `claude mcp list` (which refreshes it) at most once every ten minutes.

The first poll only records where "now" is: nothing already in Slack is triaged, so turning it on does
not unleash a day of old DMs. Later, a poll catches up on whatever arrived while Comms was off or the
machine asleep - up to 24 hours of it. Past that it starts again from "now" and says so in the
activity feed.

## Settings

All of them are on the **Slack** page of Settings, dimmed while **Watch Slack** is off.

- **Watch Slack** (**default off**) - the watcher itself. The page's state line says whether it is
  watching, or the last error.
- **Check every** (**5 minutes**, 1 minute to 1 hour) - how often it reads Slack, and so how long a
  conversation's pings gather before their triage.
- **Keywords** - words or phrases, commas or new lines between them, that make a message a ping
  wherever you can read it. Matched as whole words, case-insensitive; `argent*` matches any ending.
  Each one costs one more Slack search a poll.
- **Only these senders** - Slack handles or user IDs (`U…`); blank means anyone in your workspace, a
  list means only those people.
- **Act on asks for**: **Reviews and fixes**, **Bumps of queued work**, **Investigations** (**default
  on**) - one switch per acting triage answer. Off, that answer is still shown in its conversation,
  with which switch held it; nothing is queued.
- **Depth of asked reviews and fixes** (blank = each wizard's default, **deep**) - quick, standard,
  deep or max, for the reviews and issue fixes Comms queues.
- **Act on my c.c. Diplomat messages** (**default on**) - [your own asks](#your-own-asks-cc-diplomat).
  Off, none of your messages are read.
- **Model** (blank = **`haiku`**) - the triage model: any model id `claude --model` accepts.
- **Slack login** - where Claude Code's login is read from, and **Test**, which asks Slack who it is.

**On new Slack pings** (**default on**), under **General → Notifications**, posts a system
notification per conversation with new pings, as they land.

`DIPLOMAT_SLACK_TOKEN` overrides Claude Code's login with a Slack MCP access token,
`DIPLOMAT_COMMS_SECS` the **Check every** setting (`commsPollMinutes`) with 20 seconds to a day,
and `DIPLOMAT_CLAUDE` the `claude` binary triage and the login refresh run.

## Where it keeps things

`~/.diplomat/comms/` (`DIPLOMAT_COMMS_DIR` moves it), readable by you alone - it holds your DMs:

- `state.json` - the watermark (the newest Slack timestamp already handled), the ids seen near it,
  the pings waiting for triage or for another try at it, who the Slack login is, when the login
  was last refreshed, and which of your own asks of the last 7 days this machine queued.
  Delete it and the next poll starts again from "now"; the pings that were waiting stay untriaged.
- `events.jsonl` - the module's own log: one line per ping, triage answer, action, start and finish
  (and per poll failure, once on the way in). It is what the Comms screen is drawn from, and it is
  trimmed to its newest half past 2 MB.
- `reports/<id>.md` - the investigations' reports; `reports/cc-<ts>.md` your own asks'.

To check the login and see what triage would do with the last hour of Slack, without queueing
anything or touching the files above:
`DIPLOMAT_COMMS_POLL=1 ./Diplomat.app/Contents/MacOS/Diplomat` (Linux: `DIPLOMAT_COMMS_POLL=1
./diplomat`). It exits non-zero when the poll fails. With `DIPLOMAT_COMMS_DIR` set it polls that
directory instead: it moves its watermark like a real poll and appends the ping and triage lines
to its `events.jsonl`, but acts on none of them, so pointed at the live directory it uses up those
messages without queueing their asks.

## Limits

- Slack's search index can trail a message by a while, so the watcher looks ten minutes behind "now"
  and remembers what it has already seen there. A ping can therefore arrive a minute or two late.
- One poll takes at most 100 new messages; the rest wait for the next poll, oldest first. It reads
  at most 100 matches per search; anything older than those is reported in the activity feed, not
  triaged.
- A ping waits for its triage, and so for the review or investigation it asks for, until the next
  poll: up to one **Check every** period, plus however late Slack's search shows it. Longer while
  Slack is failing, as a poll that cannot reach Slack triages nothing. One poll spends at most three
  minutes starting triage calls; the conversations left wait for the next one.
- A message sent just as a poll runs can land in the next poll, a conversation's burst then being
  two triages; the second reads the first as already triaged.
- A conversation with more new text than about 10,000 tokens is triaged in consecutive parts, each
  reading the parts before it.
- The context is earlier **pings** only: what Comms already saw of the conversation. Your own replies
  and messages that were not pings are not in it.
- Threads are followed once you have posted in them: a thread that only @-mentions you pings that
  message, not the replies after it.
- On Linux the Slack calls go through `curl`, which must be installed.
- Two machines watching Slack under one login can both queue an ask neither has started: the
  reaction lands only when the first agent starts.
- A triage call that fails - no `claude`, a usage limit, a timeout - leaves its conversation's pings
  undecided, and the conversation's newer pings wait with them; it is made again at the first poll a
  minute later, then after twice as long each time, up to an hour apart. The status
  shows the error while any ping waits. Five days after the first failure Comms gives up: those pings
  show the failure and nothing is acted on.
- Triage needs Claude Code's `claude` on the machine whichever agent runner you use; without it every
  message is still pinged and its triage fails.
