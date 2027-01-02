# Pipeline

Every open issue of the GitHub and GitLab repo roots it is [on for](#settings) and the tracked Linear
teams, and every open PR of yours, rated for risk and complexity and routed: an issue within its repo's
[limit](#the-fast-track-limit), low/low by default, goes down the **fast track**, from issue to fix PR
to merge with no person reading the change; everything else is left to a person, unless you
[hand it to Diplomat](#takeover). A [GitLab root](#gitlab)'s items are only rated and labelled.
It ships **off**, every step's switch too, and its state is the ratings it keeps on this machine and
the trackers' own labels.

## What it does

Every five minutes while it is on (**Sync every** in its settings), a **sync**:

1. **Reads** each GitHub root's open issues and PRs (`gh api graphql`, a page at a time), each GitLab
   root's open issues and merge requests (`glab api graphql`) and the tracked Linear teams' open
   issues, and links them: an issue to the PR that fixes it, a parent to its children, a PR to the PR
   stacked on it.
2. **Rates** items, by the [definitions below](#ratings): each rating is a queued job, whose answer
   the next sync keeps on this machine, as labels too where you [mirror](#settings) it and Diplomat
   [may write](#who-diplomat-may-write-to).
3. **Routes** a `candidate` issue down the [fast track](#the-fast-track): its fix PR, that PR reviewed
   until clean, rated again at the clean head if the review changed it, brought up to date with its base,
   and merged.
4. **Splits** one issue more complex than its repo's limit into low-complexity
   [sub-issues](#fracturing).

Labels, child issues and the merge are done by the sync itself, in code. The fix and review runs are
agents and each rating a headless `claude -p` job, all queued like a sweep's asks: behind the [task cap](automation.md#autonomous-monitors), the
[spending budget](automation.md#the-spending-budget) and the disk and memory floors, and held while the ban list cannot be
read and, after a launch, the pipeline going on or **Whose issues** changing, until a sync since has judged their item. A run is asked for once (a review
once per head, a new head's no sooner than an hour after the last one was queued or, if it ran, began),
retried on the monitors' backoff when a run dies, and taken off the queue when a later
sync no longer owes it - one you started with Start fix only once a sync that read its repo in full
finds its issue held or no candidate; any other by a sync that could not read its repo in full only
if it read that item, never by one that only read and showed the repo. One a sweep or Slack asks for
too is theirs, which nothing of the pipeline's holds or withdraws.
An item whose author is on the
prompt-injection ban list, as read right before each step, and every issue Diplomat split from one, is
not rated, labelled, split or fixed, nor a PR closing it reviewed or merged; a Linear issue's author is
its creator's display name. Nor is a part whose parent's author is unknown, nor, with a notice, any
item once the ban list (`~/.diplomat/pr-monitor/banned.json`) could not be read in a sync; a missing
one bans no one. The activity feed gets a line for each ask
queued or withdrawn, each merge and split, each new notice, and the sync failing or recovering.

What it does not do:

- write to anything that is not [yours to write to](#who-diplomat-may-write-to) - that is shown, read only;
- rate someone else's PR: it shows the labels a person put on it;
- lower a rating but [one you set](#setting-a-rating): a label already on an item is its rating or can
  only raise the one kept for it, and a new rating is the higher of those, the model's answer and a
  PR's [diff floor](#the-diff-floor);
- approve a PR: GitHub does not let you approve your own, so the clean review is a COMMENT and the
  merge uses your [admin rights](#the-merge);
- fast-track a PR of yours that closes no issue or one that is not a `candidate`, or that a person
  took a fast-track label off, unless you take it over;
- comment on, assign or close a Linear issue, or hand its login to an agent;
- fix, fast-track, review, merge, split or take over a GitLab item: it only [rates and labels](#gitlab)
  one.

## Stages

An issue, the first row that holds from the bottom up:

| Stage | When | Lane |
|---|---|---|
| `unrated` | no rating yet | Unrated |
| `candidate` | rated within its limit and not triaged, or [taken over](#takeover), and Diplomat may write to it | Fast |
| `human` | rated past its limit or triaged, either unless taken over, or within it but assigned to someone else, tracked on GitHub, or held by a Linear issue tracking it | Human |
| `fractured` | labelled `diplomat:fractured`, or it has sub-issues (Linear: children) | Fractured |
| `fixing` | an open PR fixes it | the PR's: Fast while it is on the fast track, else Human |
| `closed` | closed, and linked from a merged or closed PR on the graph or read for an ask waiting on it | Done |

A PR:

| Stage | When | Lane |
|---|---|---|
| `unrated` | no rating yet | Unrated |
| `human` | rated, and not on the fast track; every PR that is not yours, once a person labelled it | Human |
| `fast-track` | yours, labelled `diplomat:fast-track`, with **Fast-track my PRs** on, closing only `candidate` issues, and unless taken over at least one and within its [limit](#the-fast-track-limit); no clean marker at its head | Fast |
| `clean` | the same, with a clean marker at its head | Fast |
| `cleared` | labelled `diplomat:cleared`, clean at its head, and rated within its limit again there by this Diplomat (its state or log says so), or, taken over, labelled so there by this Diplomat; or at a later head carrying that one's change [unchanged](#the-merge) | Fast |
| `merged`, `closed` | one of the repo's 20 merged or closed PRs updated last, carrying a pipeline label, or read for an ask waiting on it or a merge whose end no read saw | Done |

An issue labelled `wontfix`, `wont fix`, `won't fix`, `duplicate`, `invalid`, `question`,
`enhancement`, `feature`, `feature request`, `improvement`, `discussion`, `proposal` or `rfc` in any
case and by its letters and digits alone, before or after a `prefix:` or `prefix/` (`type: Feature`,
`kind/feature`, `enhancement: pending triage`, `feature-request`; `pipeline.json` `triageLabels`, or the
**Skip issues labelled** setting's list in their place, on Linear too), of a GitHub issue type other than
Bug, or in a Linear triage or duplicate state, is
**triaged**: never a `candidate` unless taken over, nor split, and its hold is `triaged as <that label, type or state>`.
Nothing carrying a [stop label](#the-merge), matched the same way (`[WIP]`, `🚧 wip`), is rated, split,
fixed, reviewed or merged, nor a PR closing it merged; an item carrying one is held
`carries the label <label>`. A Linear issue an attachment links to a GitHub issue is that issue's work:
never a `candidate` nor split, and held `it is tracked on GitHub as <owner/repo#N>`. The GitHub issue
carries that Linear issue's other holds, held `it is tracked on Linear as <ID>: <its hold>`; and while
a Linear team was not read whole, no issue in the repo it maps to is fixed, split or closed by a merge.

### The fast track

1. A `candidate` issue gets a [Fix-issues](actions.md#fix-issues) run (**Open fix PRs**, of the
   issues **Whose issues** takes in) at its repo's [depth](#settings), told it is on the fast track:
   the smallest fix, a regression test that fails on the base branch, and the closing reference kept
   so the PR links to the issue. The run first reads the issue again and stops if it is closed,
   assigned to someone else, or an open PR already fixes it. A Linear issue's run is not given the
   Linear login, so the sync reads the issue again right before asking, and holds it if it is no
   longer a candidate or its links changed; the run gets its text as that read found it, checks only
   for an open PR naming it, works in the root its team names and puts `Fixes ENG-12` in its PR's
   description.
2. The PR is rated on its own (**Rate issues and PRs**), from its text and diff; its
   [diff floor](#the-diff-floor) is kept beside the rating. Every open PR of yours is rated, not only the ones Diplomat opened.
3. Rated within its limit, its diff floor too, and closing only `candidate` issues (the fast track is
   for the fixes the pipeline asks for), it is labelled `diplomat:fast-track` (**Fast-track my PRs**)
   at the first sync that finds it so, up to 10 PRs a sync (`pipeline.json`
   `labels.fastTrackPerSync`), whenever it was rated. A label the tracker refused is tried again 1,
   2, 4 ... syncs later, and a PR that would also close an issue no read judged waits until it would
   not, both with a hold saying so. A review run at its repo's depth is queued for its head. It
   reviews the PR and fixes what it finds on the branch until a full pass over its
   [review diff](actions.md#review-prs) at the head finds nothing, LOW findings included, then
   posts one COMMENT review whose body begins `Clean at <head sha>`: the **clean marker**. A marker counts only on your own review, submitted
   at the commit it names.
4. At the clean head the PR keeps its rating when its change there is the one rated, as the
   [merge](#the-merge) compares a change it carries: the review changed nothing, or only merged its
   base in. Else it is rated again, once per head, and that rating replaces the one kept (below):
   the answer is recorded as it arrives, so a sync stopped before acting on it never asks again for
   that head. Still within its limit, it is labelled `diplomat:cleared`; past it, it holds there
   until its limit takes that rating in.
5. A cleared PR is [merged](#the-merge) (**Merge cleared PRs**) once nothing holds it, its base
   merged into it first whenever it is behind, one PR per repo at a time.

Each step is judged by the switches and limits as they stand at that sync. A PR on the fast track
they leave out (**Fast-track my PRs** off, its rating, a re-rate or its diff floor past its limit, an
issue it closes no longer a `candidate`) is held in the Human lane with its labels on, neither
reviewed, rated again, cleared nor merged, until they take it in again.

While **Fast-track my PRs** is on, a rated PR of yours off the fast track is held naming every rule
that keeps it off, its diff floor with what in the diff raised it past the limit.

A head no clean marker names, as after a push, takes `diplomat:cleared` off, and the PR goes back
to `fast-track` for a review of that head, unless it carries the cleared change
[unchanged](#the-merge). If `gh` fails to take it off and the read after cannot tell whether it went,
the label found gone later counts as a person's removal. A person who takes `diplomat:cleared` off a PR before
Diplomat does takes it off the fast track until you [take it over](#takeover): Diplomat neither
labels, reviews nor merges it again, and takes `diplomat:fast-track` off too, so the labels say so. One who
takes `diplomat:fast-track` off leaves it to a person: Diplomat puts that label back only for a takeover.
Diplomat writes as you, so it reads that off the PR's label history: the label was on it, and no
removal of Diplomat's took it off.

An issue's rating covers its title and body when rated, though its fix run also reads later edits
and comments: what merges is judged on the PR itself, by its rating, its diff floor, the review and
the rating at the clean head.

### Takeover

**Authorize takeover** on the screen hands Diplomat an item it leaves to a person, **whatever its
rating, triage or diff floor**:

- An issue becomes a `candidate`: its fix is asked for as any candidate's (**Open fix PRs**, whatever
  **Whose issues** says, else **Start fix**), and it is split only if you press **Fracture**. The PR
  that fix opens is rated on its own, and goes down the fast track only if within its limit or taken
  over itself.
- A PR of yours, with **Fast-track my PRs** on, is labelled `diplomat:fast-track` and reviewed until
  clean. It may close no issue, and each it closes counts as taken over, but must be one Diplomat may
  fix. It is cleared at its clean head with no second rating, and so merges (**Merge cleared PRs**)
  **at any rating or [diff floor](#the-diff-floor)**: a change to CI, a lockfile or a secret included,
  with no person reading it. Every other [hold](#the-merge) still stands.

What kept a PR off the fast track before, a re-rating or a label a person took off, no longer
counts. A takeover is refused for an item Diplomat may not write to, one carrying a stop label or of
a banned author, one in a root read in part or whose Linear team has no root, while the ban list
cannot be read, an issue split already, fixed by an open PR, tracked on GitHub or held by a Linear
issue tracking it, and a PR closing an issue Diplomat may not fix. **Revoke takeover** takes it back,
a PR off the fast track until taken over again, or withdraws a takeover still asked. Pressed while a sync runs, it reaches that sync
too, through `control.json`: no merge or ask after it acts on the takeover. A takeover also ends once a sync that reads every source whole finds its item
closed, and a PR's when a person takes a fast-track label off it.

## Ratings

Two dimensions, each `low`, `medium` or `high`, by these definitions (`pipeline.json` `levels`). The
rater gets them word for word and is told to rate what the change can break, not what the code around it
is about, going to a higher level only when it can name how the change causes that level's damage:

| | low | medium | high |
|---|---|---|---|
| **Complexity** - the surface of the change | a fix restoring clearly intended behaviour; at most 2 source files and 30 source lines; no new abstraction; no interface change | any feature or refactor, or a change a maintainer could reasonably disagree with; or one internal interface changed | several features at once, a redesign of internals other features rely on, or a change that breaks a public interface or data already stored |
| **Risk** - the cost of that change being wrong | a mistake stays within what the change fixes or adds, shows in normal use, and a revert undoes it | a mistake can quietly break behaviour beyond what the change fixes or adds | a mistake can leak a secret, lose or corrupt stored data, let code run or merge unreviewed, harm the machine or other programs, or break a path every user goes through |

A rating is one `claude -p` call: `sonnet` for an issue, `opus` for a PR, whose rating decides a
merge (`rater.model`, `rater.prModel`), unless **Model for issues** or **Model for PRs** in its
settings names another. It runs in the root's checkout (for a Linear issue, its
team's root) with the read-only tools `Read`, `Grep` and `Glob`, none of them pre-approved, so
`claude -p` lets them read nothing outside the checkout; no MCP servers, no slash commands and no
settings. It answers only through a JSON schema: `risk`, `complexity` and one sentence of `why`.
The title and body (up to 6000 characters), and a PR's diff at the head its rating is saved under (up
to 20,000), are on its stdin, fenced as untrusted data. A longer diff is also handed whole, as a
file in a folder of its own that the rater may read too. A rating keeps the model and limits it
was asked with: none is asked again for a setting changed since.

A sync asks for ratings until four wait past the ones you asked for with **Rate now**, in this
order, newest first within each: your fast-track PRs clean at their head and awaiting the second
rating, your unrated open PRs and those to be rated again, unrated issues Diplomat may write to,
other unrated issues. An issue
already split or being fixed is not rated, nor is a Linear issue whose team has no repo root. Until
its answer is applied, an item is neither fixed nor merged. An ask its item has moved past (a PR
pushed to or retargeted, an item labelled or closed meanwhile) is dropped, its answer unread, and a
PR asked about again; one you cancel in the queue is not made again until **Rate now**. One whose
item gets a [stop label](#the-merge) meanwhile is not queued while the label is on, nor takes one of
the four slots, and its answer is applied once the label is off. A failed
call is a notice, and the item is tried again 1, 2, 4 ... syncs later (a day at most), taking none
of the four slots meanwhile.

Each answer is kept on this machine as it arrives, so it is not paid for again, and labels can only
raise it; on an item with none kept, labels for both dimensions are its rating (two of one dimension:
the higher). A rated item is not rated again but for the fast track's second rating, a first rating
pushed past (below), a PR rated under an older scoring, or when you ask. A PR's new rating at a head
or base other than the one its kept rating was made at rates another diff, so it replaces that
rating, lower too: only levels a person labelled above the kept rating raise it, and where mirrored
its labels are written over. So does a rating of your PR made under an older `scoring` (the
version of how ratings are made, in `pipeline.json`): each rating keeps it as the internal label
`diplomat-meta:scoring-v<N>` in `ratings.json`, and no `diplomat-meta:` label is written to a tracker
or read from one. A rating you set is never rated again for it. Any other
new rating is the higher of the labels already there, the model's answer and the rating kept, a
dimension at a time. One a sync could not
apply holds a PR off the fast track, and an issue from its fix, until a later sync does, tried again
1, 2, 4 ... syncs later, unless a PR's diff at its head floors it past that rating and the floor it was
rated with: then it is dropped, and the PR
is rated by its labels again, or rated anew without them. A first rating waits while Diplomat may not
write to the PR. A PR pushed to or retargeted meanwhile has it finished there, unless it is a first
rating made while **Fast-track my PRs** was on, within its limit as is the floor of the PR's files,
the switch is on still, and the PR wears no rating or fast-track label and would close only
`candidate` issues: then the PR is rated again instead, and that rating is still its first,
or with **Rate issues and PRs** off and no **Rate now** for it, it is finished there.

Where you [mirror](#settings) ratings, a finished one's labels are written at once, and a sync labels
up to 10 more kept ratings an item does not wear yet (`pipeline.json` `labels.mirrorPerSync`), your
PRs first, then the newest; a write the tracker refuses is a notice, tried again 1, 2, 4 ... syncs
later. Higher labels a person put on stay, and raise the rating; a mirror switched off leaves the
labels it wrote.

### Setting a rating

A [`!Diplomat` comment](automation.md#autonomous-monitors) asking for other rating labels has its
agent set that rating: a file in `set/` holding `{"item": <its URL>, "risk": <level>,
"complexity": <level>}`. The next sync that reads the item keeps it as the item's rating, lower
too, withdraws any rating asked for it, and deletes the file; one a sync reading everything did not
find, or read merged or closed, is dropped with a notice. Until the item wears it, its labels do not raise it and, where
mirrored, are written over; then they raise it as any rating's. The diff floor still holds a PR off
the fast track, and a fast-track PR is still rated again at its clean head, never below it.

### The diff floor

An open PR's files, as GitHub lists them (a GitLab merge request's, as GitLab's compare at the head
being rated lists them), put a floor beside its rating in code (`pipeline.json` `floor`, its limits
replaced by the **Safety floor** settings where set: `pipelineFloorFiles`, `pipelineFloorSourceFiles`,
`pipelineFloorSourceLines` and `pipelineFloorTestLines`):

| The diff | Floor |
|---|---|
| a denied path: a directory such as `.github`, `.claude`, `fastlane`, `vendor` or `node_modules` anywhere in it, or a file such as `package.json`, a lockfile, `Dockerfile*`, `Makefile`, a CI or release config, a toolchain pin, `AndroidManifest.xml`, `*.plist`, `.env*`, `*.pem`, `CODEOWNERS` or `CLAUDE.md` | risk high |
| a changed file the read did not list (it lists 100) | risk high |
| no test file changed | risk medium |
| a file added outside a test directory, deleted, renamed or copied (anything but modified) | risk medium |
| a file with no changed lines (binary, or a mode change) | risk medium |
| more than 6 files | complexity medium |
| more than 2 files, or more than 30 lines (added + deleted), outside tests | complexity medium |
| more than 300 test lines | complexity medium |

A test file is one under a `test`, `tests`, `__tests__` or `testdata` directory, or named like
`test_*`, `*_test.*`, `*.test.*`, `*_spec.*` or `*.spec.*`. Rating a PR also floors it by its diff:
a moved submodule, a binary file's change, a Git LFS file's new content or a denied path renamed away
makes risk high. The floor is not part of the rating: the labels
carry the model's rating, the PR's card its floor, and Diplomat neither puts a PR whose floor is past
its limit, or at high risk whatever the limit, on the fast track nor merges it, whatever its labels
say, unless you [take it over](#takeover).
The fast track's second rating is kept with the floor at that head folded in, as it is what clears
and merges the PR.

### The fast-track limit

Each GitHub and GitLab root has one: the highest risk and complexity its fast track takes, low/low
unless **Fast-track limits** in Settings → Pipeline raises it. On a GitLab root it only sorts issues
into Fast and Human: nothing there is fixed, fast-tracked or merged. Both go up to `high`; risk asks
before it does, and a PR its diff floor holds at high risk still goes down the fast track only
[taken over](#takeover). A Linear issue
goes by the root its team maps to. An issue is a `candidate`, and a PR fast-tracked, cleared and
merged, only with its rating, and a PR's diff floor and re-rates, within the limit as it stands at
that sync, unless taken over: a limit raised takes in a PR rated past the one before, and one
lowered holds a fast-track PR where it is, its labels on. **Split big issues** splits only an issue
more complex than it. A limit lowered while a sync runs stops that sync's fix, fast-track and merge
steps.

## Who Diplomat may write to

Diplomat labels, splits, fixes and merges only:

- a GitHub or GitLab issue with no assignee, or assigned to you alone;
- a Linear issue with no assignee, or assigned to the Linear login's user;
- your own PR (GitLab: merge request), from a branch of the repository itself (not a fork), into its
  default branch, with no assignee or assigned to you alone.

Each label, part and merge waits on a read of its item made right before it, and is not made if
that read fails or the item is no longer one of these.

"You" is the account `gh` (on GitLab, `glab`) acts as in that root, and a notice says so when the
[GitHub username](settings.md#general) names another on GitHub. Everything else
is read, shown with a lock, and left alone: a rating Diplomat made of it stays on this machine, and
someone else's PR is rated only by the labels a person put on it. A PR of yours into another branch
(stacked on another PR) is never fast-tracked.

## Labels

| Label | Meaning |
|---|---|
| `risk:low`, `risk:medium`, `risk:high` | the risk rating |
| `complexity:low`, `complexity:medium`, `complexity:high` | the complexity rating |
| `diplomat:fast-track` | your PR rated within its limit, closing only `candidate` issues, or taken over; reviewed until clean |
| `diplomat:cleared` | rated within its limit again at its clean head by this Diplomat, or put on there for a takeover: only the [holds](#the-merge) stand before the merge |
| `diplomat:fractured` | an issue split into sub-issues, labelled before the first is filed |

They are read case-insensitively, the `diplomat:` ones the pipeline's state, and a person can set or
remove any of them, but a rating label can only raise a rating Diplomat keeps, a `diplomat:cleared`
this Diplomat did not give counts for nothing, and taking either fast-track label off a PR takes it
off the [fast track](#the-fast-track). A missing GitHub or GitLab label is created in its repo on
first use; on Linear the team's label of that name in any case is used, else the workspace's, made if
there is neither.

## Fracturing

With **Split big issues** on, a sync splits at most one issue Diplomat may write to that is more complex
than its repo's limit and not high risk unless that limit is, not triaged or taken over, with no stop label, no sub-issues, no open PR fixing it (nor, on
Linear, attachments past what one read lists), and a repo root to read its code in that this sync
read whole. **Fracture** on the screen splits one at once, whatever its
rating. One `claude -p` call (an issue's rating model, sandboxed as a rating is) reads the code and answers two to
six parts, each low complexity by itself, together exactly what the issue asks, each one fix or a
group of fixes that only work together, independent of the others, as none is fixed waiting for
another to merge - or no parts, and why, as for an issue asking for anything new. One part is no split.

The parent is labelled `diplomat:fractured` first, the split recorded in `state.json` before that,
then each part becomes a real child, so the trackers themselves keep the graph: on GitHub an issue
made a **sub-issue** of the parent, on Linear an issue created with the parent as its **parent**.
Each child's title and body are the model's, stripped of HTML comments and clean markers, cut to 200
and 4000 characters, its mentions, issue references and GitHub links made inert so it notifies and
links no one, and the body ends with
`Part of <the parent's URL>`, then a hidden `<!-- Diplomat: part <n> of <the parent's URL> by
<author> at <when the model answered> -->`: the parent's author (a part's, its own marker's), whom the ban list checks the part by,
read only in an issue you opened, which is a part when it carries one or a `Part of` line linking
the issue it is a sub-issue (Linear: child) of. A part that a failed call made all the same is taken, not filed again: on GitHub the one
carrying its marker among your 50 newest issues in the repo, looked for before each part is filed
and after a create fails; on Linear the parent's one new child. The parent stays on the graph in
the Fractured lane, its children joined to it; they enter `unrated`, and each one's fix PR joins
under it. An issue that would not split is not tried again unless you press Fracture; a
split that stops after filing a part, linked as a sub-issue or not, keeps the label and is never
tried again.
Either way, why is its hold, unless it is a `candidate`, whose fix is asked for instead if **Whose issues** takes it in. A call that fails, a label the tracker refuses, or a split that files
nothing takes the label off again, even if a switch went off meanwhile, once a read right before
shows Diplomat may still write to the issue, and is tried again 1, 2, 4 ... syncs later, a day at
most. The model's answer is saved before the first part is filed: a sync stopped mid-split (the app
quit, the sync timed out) after it, or a split whose first part's create failed with no read showing
it unmade, leaves the next sync that reads its code in full filing the rest of those parts, with
**Split big issues** on or the split forced, each only if the issue may be split now;
one stopped before it, the next sync taking the label off.

## The merge

**Merge cleared PRs merges with your admin rights, past the review requirement.** GitHub does not let
you approve your own PR, so a fast-track PR never has an approval. The merge is `gh pr merge <n>
--admin --squash --match-head-commit <head>` (`--merge`, else `--rebase`, where the repo or a pull
request rule on its base branch allows no squash). `--admin` merges a PR that does not meet the branch's requirements, a person's approving
review included, so leave this off wherever a second person's review is required.

Only a `cleared` PR is merged. Right before that the sync reads Linear's issues it would close and
those attached to each GitHub issue it would close, then the PR again, last, with its commits, its head's checks, the checks its base branch requires
and each issue it would close, and merges it only if its head is the one the sync read, it is still
cleared there, and nothing holds it. A draft never ready for review before is marked ready (`gh pr
ready`) instead when nothing holds it but missing, skipped or required checks, as CI may skip drafts,
and merged at a later sync once nothing holds it; or right before its base is merged into it
(below). The issues it would close are
GitHub's closing references, each one a closing word names in its title or a commit message, and
each Linear issue its title, body or a commit message closes or that links it. The holds (those on
its commits, its base branch and the checks it requires read only for a PR nothing else holds but
checks GitHub never started):

- its repo's read returned errors this sync, on any page, or Linear was not read for a team mapped
  to it;
- not open; not yours; from a fork; not into the default branch, or into one with a merge queue;
- anyone but you or a bot reviewed or commented, or it has more reviews or comments than one read lists;
- you commented (in a review thread too) or reviewed yourself, not through Diplomat;
- a review is requested;
- it was turned back into a draft after it was ready for review;
- a commit authored or committed by anyone but you (GitHub's own committer of a web commit aside), or
  more commits than one read lists, by the accounts GitHub maps their emails to (whoever wrote them,
  the head merged is the one the review run found clean and, unless taken over, Diplomat rated within its limit again,
  or one carrying its change unchanged);
- changes requested; an unresolved review thread;
- a stop label: `do not merge`, `do-not-merge`, `don't merge`, `blocked`, `on hold`, `wip` or
  `work in progress`, matched as triage labels are (`pipeline.json` `stopLabels`, or the
  **Leave alone anything labelled** setting's list in their place);
- it lacks either fast-track label, a re-rate is past its repo's limit, or it is off the fast track
  until you take it over;
- it closes no open issue (unless taken over), or one that is not a `candidate`, carries a stop
  label, or is held by a Linear issue tracking it, as read right before the merge, or one a merge
  this sync asked for may have closed;
- it would close an issue no read judged: one this sync did not read, more than the closing
  references one read lists, one a closing word names that GitHub does not list among them, or a
  Linear issue of a team not tracked or that could not be read; with Linear teams set, also when
  Linear cannot say which issues link it or an open GitHub issue it would close, or one that does is
  of a team not tracked or could not be read;
- its rating, or its diff floor, is past its repo's limit, unless it is taken over;
- it conflicts with its base, is behind it or could not be compared with it, or GitHub has not computed
  whether it can merge;
- its base branch lost commits it had when the PR was cleared (a force-push) that the PR has too,
  which its merge would bring back unreviewed, or whether it did could not be read;
- CI was read for an older commit, is still running, or failed (the hold names the checks, and why
  GitHub started no job, as it says when billing locks an account); it has no checks (so a repo without
  CI never merges), or every check was skipped. Checks GitHub never started read as failed, and are
  started again (below). A failing check its base branch does not fail too gets the
  [PR auto-fix](automation.md#autonomous-monitors) monitor's Fix-CI agent, unless GitHub never
  started it, and a head it pushes is judged as any other;
- a status check its base branch requires (branch protection or a ruleset) has not succeeded on its
  head, a skipped or never reported one included, or those checks could not be read;
- its base branch is locked, restricts pushes or requires deployments; requires linear history and the
  PR merges with a merge commit; requires signatures and the PR rebases or a commit is not signed and
  verified; has any other ruleset rule but pull request reviews, required status checks,
  non-fast-forward, deletion and creation; or its rules could not be read (branch protection reads in
  full only for a repo admin);
- it is assigned to anyone but you;
- its repo allows none of squash, merge or rebase, or the pull request rules on its base branch allow
  none of those it allows.

With **Fast-track my PRs** on too, a cleared PR whose hold, read again, is being behind its base has
its base merged into it once nothing else would hold it up to date, being a draft or having no checks
aside (CI still running at its head would, as would no checks at the PR the queue waits on), and its
repo's update queue (below) waits on no other PR: a draft is
marked ready first, so that the CI the merge starts is not a draft's, then `gh api -X PUT
repos/<repo>/pulls/<n>/update-branch` at the head read, GitHub making the merge commit, logged
`asked`. A later sync keeps it cleared at any head it moves to
that carries the change cleared: its diff against its base (GitHub's compare) changes the same files
to the same contents as at the head cleared, each in the same mode, and its base changed none of
those files since; what cannot be read whole, a compare of 300 files (GitHub's most) or a tree GitHub
cuts short, counts as a change. CI then runs at that head, and the PR merges once nothing holds it,
its base merged in again whenever it falls behind first. A head carrying any other change takes
`diplomat:cleared` off, for a review of it.

A cleared PR held only by checks GitHub never started, each failed one's annotation opening `The job
was not started because`, has them started again: by merging its base in, as above, when it is behind
it, else by `gh api -X POST repos/<repo>/actions/runs/<run>/rerun-failed-jobs` for each of their
workflow runs, logged `asked`. While GitHub still starts none they are asked again 1, 2, 4 ... syncs
later, a day at most, until CI passes. One check that ran and failed holds the PR as any failure does.

Each repo's **update queue** starts the checks of one cleared PR at a time, either way, so that each
merge does not start every other cleared PR's CI over. Its cleared PRs line up by when a sync first
found each cleared, then by number, and the first behind its base, or whose checks GitHub never
started, that nothing else would hold goes: the PR in flight, kept in `state.json`. The others wait,
held `is behind its base branch; waits for #140 to merge first`, while it is open and cleared and what holds it is a step of
its merge: being behind (its base is merged in again), CI running, not reported yet or read for an
older commit, being a draft (marked ready once its CI passed), mergeability not computed yet, its
head moved since the sync read it, or what a read
could not tell (its compare, its base's rules or required checks, the PR itself, its repo read in
part). Once it is merged or closed the next goes, in the same sync; anything else (CI failed, a
conflict, a person's review or comment, a stop label, off the fast track, a head carrying another
change) passes it over, logged `held`, and the next goes in that sync too. So do 3 hours
(`pipeline.json` `updateWaitSecs`) since its checks were last started, unless it is behind again
at a head since. One passed over lines up again as if cleared then. A cleared PR up to date
with nothing holding it merges whatever the queue: it starts no CI.

A hold shows on the card and is logged each time it changes. A merge `gh` refuses (no admin rights, a
head that moved) is a notice, and the next sync tries again. The PR is read again after every merge,
by a later sync if that read fails or the sync ends first, as `gh` exits 0 on one merged already:
it counts as Diplomat's merge only if GitHub then shows it merged at that head by you and, read
only by a later sync, `gh` had said it merged; any other merge is a notice. On its own merge,
Diplomat then comments on the PR why it merged: its rating within its repo's limit, or your takeover
(`pipeline.json` `mergeComment`). A comment `gh` fails to post is a notice, and is not tried again.

## The Pipeline screen

The header's **Pipeline** button opens it, in both apps. It shows the repo the header's
[picker](panel.md#layout) chose: each group with a card in it, a Linear issue counting as its
team's repo, and each group with no card in any root, whole.

- **Status line** - when the last sync ran (on macOS also what it reads, how often, and which
  switches are off), and **Sync now** to run one at once. Under it, why no sync can run, if none
  can (no repo root resolves or is switched on, or with a GitHub root the GitHub login is unknown), and the last
  sync's notices: a source
  that could not be read, a rating that failed, no Linear login.
- **Only mine** - on unless switched off: only the groups with an issue or PR you opened or are
  assigned (on Linear, the signed-in user), whole.
- **Lanes** - **All**, **Fast**, **Human**, **Unrated**, **Fractured** and **Done**, with their
  counts. A lane shows every group with a card in it, whole.
- **The graph** - each connected group below the one before (on macOS on a band of its own, with a
  gap between bands), left to right along its edges: a parent
  to its children (dashed), an issue to the PR fixing it (solid), a PR to the PR stacked on it, whose
  base is its head branch (dotted), the arrowhead at the second. Groups with an unrated or fast card
  come first and those with only merged or closed items last, newest first otherwise; at most 300
  items, whole groups.
- **A card** - `#12` (the first root), `owner/repo#12` (another; `host/owner/repo#12` on GitLab
  when another root has its `owner/repo`), `!12` or `owner/repo!12` (a GitLab
  merge request) or `ENG-12` (Linear), the title,
  risk and complexity (green low, orange medium, red high, `?` unrated) and the stage. A mark flags
  a hold, a lock an item Diplomat may not write to, **agent** or **queued** the queue's work on it;
  merged and closed cards are dimmed.
- **Zoom** - the wheel, a trackpad scroll or a pinch zooms about the pointer, from 30% to 200%, and
  a drag pans; the zoom's chip puts back 100%. Below 80% a card drops its title, below 50% all but
  its stage, its chips growing to keep their size on screen.
- **Several cards** - ⌘-click (Ctrl on Linux) adds or drops a card, ⇧-click adds the run from the
  card last clicked or ⌘-clicked, and a ⇧-drag the cards its band touches; a click off the cards
  picks none. The detail lists them, and each action acts on every picked card it applies to at
  once, its button saying on how many and its tooltip why it skips the rest.
- **The selected card** - a click picks it, an arrow key the nearest card that way; its link; its
  rating, whether its labels set or raised it or it was rated here, the rater's sentence and the
  diff floor; its hold; who may act on it, who opened it and
  who it is assigned to, and for a PR its head and whether a clean marker names it; its
  **traversal**, newest first: each step the sync took or saw (`rated`, `labelled`, `fast-track`,
  `clean`, `rerated`, `cleared`, `merged`, `held`, `fractured`, `child`, `asked`, `takeover`); a
  sync's errors are its notices, under the status line. Above it, its actions, every one always
  there and greyed out, saying why, where it does not apply or something stops it:
  - **Open** - the issue or PR in the browser.
  - **Rate now** (your open PR, or an open issue whose code a sync can read) - its rating asked for
    by a sync started at once, past the four, even with **Rate issues and PRs** off, and applied
    by a sync started as its job returns.
  - **Fracture** (an issue Diplomat may write to, not split or being fixed, whose code a sync can read) -
    split the same way, whatever its rating.
  - **Start fix** (a `candidate` issue no hold stops, or held only as its fix run reported back
    or was cancelled) - its fix queued at once, past its attempt record, to wait for a bay like
    every ask. A Linear issue's only while **Open fix PRs** is on and **Whose issues** takes it in,
    since its text reaches the fix run through the sync.
  - **Authorize takeover** (an open item Diplomat may write to, unrated or a person's) - a
    [takeover](#takeover) by a sync started at once; **Revoke takeover** once it is taken over or
    asked.

A repo the pipeline is off for shows no cards, only that it is off. Every action but **Open** is
disabled while the pipeline is off, and **Rate now**, **Fracture** and
**Authorize takeover**, with the reason, where the last sync found it would refuse them.

## Settings

All of them are on the **Pipeline** page of Settings, every switch but a repo's **default off**; the rows under
the master switch are dimmed while it is off. A switch turned on syncs at once. One turned off (a repo's too),
or **Label** narrowed, also stops a sync already running, which reads the switches again (`control.json`)
before every step it takes and every `claude` call.

- **Run the Pipeline** - the sync itself. With every switch below off it only
  reads: no label, no `claude` call, but for **Rate now**, **Fracture** and taking back a split's
  label when the split filed nothing. Off, it reads nothing,
  and the work it queued waits.
- **Sync every** - five minutes unless set, from 1 minute to 2 hours. `DIPLOMAT_PIPELINE_SECS` wins
  over it.
- **Repos** - a switch per repo root: the roots the pipeline reads and acts on. Every root is on
  until one is switched off; a root added after that, or not resolving then, starts off. One
  switched off is not read, nor are the Linear teams mapped to it, and the pipeline's queued work
  there is withdrawn; its takeovers stand.
- **Rate issues and PRs** - the ratings, kept on this machine. **Each rating is one `claude -p` call**,
  allowed five minutes, run from the queue like the fix and review runs, at most four waiting past
  the ones you force. Off, a sync drops the ones waiting that you did not force.
- **Model for issues** (blank = `sonnet`, which also [splits](#fracturing) issues) and **Model for
  PRs** (blank = `opus`) - any model id `claude --model` accepts.
- **Write ratings as labels on** **GitHub**, **GitLab**, **Linear** - each
  [rating](#ratings) as labels on that tracker, onto the items **Label** takes in. A mirror switched
  off leaves the labels it wrote.
- **Label** - of the items Diplomat [may write to](#who-diplomat-may-write-to), **My PRs** (the
  default), **My PRs and issues** (also the issues you opened or are assigned; on Linear, created by
  or assigned to the Linear login's user) or **Everything rated**.
- **Open fix PRs** - a Fix-issues run for each `candidate` issue **Whose issues** takes in that no
  open PR fixes.
- **Whose issues** - **Everyone** (the default), **Mine** (opened by or assigned to you; on Linear,
  created by or assigned to the Linear login's user) or **Contributors** (a GitHub issue whose author
  association is neither `OWNER` nor `MEMBER`, `filters.json`'s `orgAssociations`, as in the
  [Fix-issues](actions.md#fix-issues) wizard; never a Linear issue). A [part](#fracturing) goes by its
  nearest ancestor the sync read that is no part, else by whose text it carries: yours as Mine, anyone
  else's as Everyone only. An issue [taken over](#takeover) is fixed whoever's it is, and **Start fix**
  fixes any `candidate` but a Linear one it leaves out. Changing it syncs at once; the fixes queued, but a
  **Start fix**, and anything queued meanwhile wait for a sync begun after the change, which withdraws the
  fixes it leaves out.
- **Fast-track my PRs** - `diplomat:fast-track` on each PR of yours rated within its limit
  that closes only `candidate` issues, or taken over, a review run per head until clean, and `diplomat:cleared` taken
  off a PR whose head no marker names and carries no cleared change unchanged. Off, no PR on the fast
  track is reviewed, cleared or merged.
- **Merge cleared PRs** - [the merge](#the-merge), with your admin rights, while **Fast-track my
  PRs** is on too, its base merged into a cleared PR behind it first, one PR per repo at a time.
- **Split big issues** - [fracturing](#fracturing): one issue and one `claude -p` call a sync.
- **Fast-track limits** - a complexity and a risk slider per GitHub and GitLab root:
  [the fast-track limit](#the-fast-track-limit). Moving one syncs at once. Beside them, on a GitHub
  root, the [Fix-issues](actions.md#fix-issues) and [Review-PRs](actions.md#review-prs)
  depth (quick, standard, deep or max) of the root's fix and review runs, `deep` unless set; a run
  already queued keeps the depth it was asked at.
- **Safety floor** - the limits of [the diff floor](#the-diff-floor), global to every root:
  **Medium complexity past** 6 files (1-100), **…or past** 2 source files (1-50), 30 source lines
  (1-10,000) or 300 test lines (1-100,000).
- **Skip issues labelled** and **Leave alone anything labelled** - labels between commas or new
  lines, replacing `pipeline.json`'s [triage](#stages) and [stop](#the-merge) labels whole; blank
  keeps the file's.
- **Teams** - `ENG=owner/repo, OPS=owner/other`, commas, semicolons or new lines between
  them: each Linear team key (ASCII letters and digits, read in capitals as Linear spells it) and the
  GitHub repo root its issues are fixed in. An entry that is not `KEY=owner/repo` is listed in red
  and not tracked; a team named twice keeps its first repo. Blank = repo roots only.
- **Linear account** - who Diplomat is signed in to Linear as, and how, with **Sign in…**, **Use API
  key…** and **Sign out**; see [Linear](#linear).

A changed model, limit or label list asks for no rating again: a rating, and the floor its diff put
beside it, keep what stood when it was asked, while labels, and a GitHub PR's files, are judged by
the settings as they stand at each sync.

The whole fast track, issue to merge, takes **Rate issues and PRs**, **Open fix PRs**,
**Fast-track my PRs** and **Merge cleared PRs**. These settings are in UserDefaults (macOS) and
QSettings (Linux) under the same keys: `pipelineEnabled`, `pipelineSyncMinutes`, `pipelineRoots` (a
JSON list of the roots switched on, missing until one is switched off), `pipelineRate`, `pipelineMirrorGitHub`,
`pipelineMirrorLinear`, `pipelineMirrorGitLab`, `pipelineMirrorScope`, `pipelineFix`, `pipelineFixScope`,
`pipelineFastTrack`, `pipelineMerge`, `pipelineFracture`, `pipelineLinearTeams`, `pipelineLimits`
and `pipelineDepths` (JSON, each root's limit or depth by its `owner/repo`, on GitLab
`host/owner/repo`, lowercased). So is the policy each sync is handed, global to every root:
`pipelineIssueModel` and `pipelinePRModel` (blank for `pipeline.json`'s), `pipelineFloorFiles`,
`pipelineFloorSourceFiles`, `pipelineFloorSourceLines` and `pipelineFloorTestLines` (each held to
its `settingsRanges` range), and `pipelineSkipLabels` and `pipelineStopLabels` (blank for the
file's triage and stop labels).

## Linear

Linear is read and written as you, by either of two logins:

- **Use API key…** takes a personal API key (Linear's Settings → Account → Security & Access) and
  keeps it once Linear accepts it. It reaches all of Linear's API, but a workspace's admins may keep
  members from making one.
- **Sign in…** signs in through Linear's MCP server, which any member may. It opens Linear's consent
  page in the browser, which hands the login back on `127.0.0.1` (the first free of ports 29170 to
  29172). While it waits, up to 5 minutes, **Copy link** copies the page for any browser and
  **Cancel** gives up. The server's tools answer less than the API: a sync reads each issue changed
  since it last did with two more calls, and since they cannot list every Linear issue linking a PR,
  no PR is merged while Linear teams are set.

The login is kept in `~/.diplomat/pipeline/linear-login.json`, and a sign-in is refreshed by the
sync; it reaches only `curl`, in a config on its stdin (staged in an owner-only temp file, removed
before curl starts), never in an argv. No agent shell, nor `gh` or `claude` a sync starts, has it or
`DIPLOMAT_LINEAR_TOKEN` in its environment, though the Linux app's own `gh` calls inherit one you
export. A fix run for a Linear issue gets the issue's text as Diplomat read it, not the login,
though it runs as you and so could read the login where Diplomat does. **Sign out** forgets it, and
asks Linear to revoke a sign-in; a key stays valid until it is revoked in Linear's settings.

1. **Sign in**, or **use an API key**, under **Linear account**, for the workspace of the teams you track. Its user is "you" on
   Linear: an issue assigned to them is one Diplomat may write to.
2. **Map** each team under **Teams**: `ENG=owner/repo`, the key as Linear spells it and a
   GitHub repo root. A team whose repo is no root here is read and shown, but its issues are neither
   rated, split nor fixed.

`DIPLOMAT_LINEAR_TOKEN`, a personal API key, wins over the login. With teams set and no login, or
one Linear no longer accepts (revoked, or a sign-in not refreshed for 25 days), Linear is skipped
with a notice and the repo roots still sync, but a root a team maps to is only read and shown, and
no PR is merged.

A sync reads the tracked teams' issues in any state but completed or canceled. A PR closes a Linear
issue when one of the issue's attachments links it, or when its title or body names the issue right
after one of Linear's closing words (any form of close, fix, resolve, complete or implement, or
`Linear issue`), by identifier or link, alone or in a list: `Fixes ENG-12, ENG-13 and #4`. A bare
mention closes nothing, and only a PR in the root its team maps to fixes it as a `candidate`. An issue is known by its link without the title's slug, so a
retitle keeps what Diplomat recorded of it.

## GitLab

A GitLab repo root is read through `glab`, as the account `glab` acts as on its host. A sync reads its
open issues and merge requests, rates them as it rates a GitHub root's, and with **Write ratings as
labels on** GitLab on writes the ratings as labels, making a label the project lacks first. A merge request is
rated from its text and its diff against its target branch at its head, as GitLab's
`repository/compare` answers it. That compare also lists the files its [diff floor](#the-diff-floor)
is read from, as GitLab's read names no change types; a patch GitLab leaves out past its size limits,
or a compare it stops past its time limit, makes risk high.

Nothing else happens there: no fix, fast track, review, merge, split or takeover. An issue within its
root's limit is a `candidate` held `on GitLab, Diplomat only rates and labels`, and a merge request is
a person's, whatever labels it carries. A merge request is linked to the merge request stacked on it
and to the [Linear](#linear) issues it closes, not to the GitLab issues it closes, nor a GitLab issue
to its parent or children, so a GitLab issue being fixed is rated as any other. A merge request's
card shows the diff floor its last rating read. A Linear team maps to a GitHub root
only.

## Where it keeps things

`~/.diplomat/pipeline/` (`DIPLOMAT_PIPELINE_DIR` moves it), readable by you alone. Besides the
trackers' labels, this is what a sync needs:

- `log.jsonl` - every step a sync took or saw, which the traversals are drawn from and whose
  re-rates and clears back `state.json`'s; trimmed to its newest half past 2 MB.
- `last.json` - the last sync's result, which the screen shows until the next one.
- `ratings.json` - the ratings Diplomat made, each with the rater's sentence, a PR's diff floor and its scoring label, and those you set.
- `set/` - the ratings you [set](#setting-a-rating) that no sync has taken yet.
- `state.json` - the labels made per repo, the items taken over, and the guards against repeating a step: each PR's
  re-rates by head, which prove a `cleared` label this Diplomat's own, and the head it was cleared
  at, which alone does for a PR taken over; the later heads that carry
  that clear, their change the one cleared, and its base branch's tip at the clear or the latest carry; the PRs Diplomat took off the fast track, and those a person took its label off; the items
  whose rating, its labels, fast-track label, split or checks' start failed, and when to
  try again; the issues that would not split and why, and those being split with the parts the
  model answered and those filed so far; and the issues Diplomat filed as parts, with the ban each
  carries; the ratings asked for and not yet applied, and the items whose rating was cancelled in
  the queue; each repo's [update queue](#the-merge): when each cleared PR lined up, and the PR in
  flight, with the head its checks were started at and when. An item missing from a read keeps these until it is read merged or closed, or goes 90 days unseen. Also each
  merge asked of `gh` whose end no read after it saw, until one does or for 90 days, and what was last
  logged, so the log does not repeat itself. A `state.json` or `ratings.json` that is there but
  cannot be read leaves every sync reading and showing only, with a notice.
- `rate/` - each rating asked for: the call its job makes, a diff past its cut whole, and the
  answer it leaves for the next sync, until the sync no longer asks for it.
- `control.json` - the switches, the roots switched on, **Label**, **Whose issues** and the limits as the app has them, and the revokes
  asked that no sync has answered, rewritten whenever one changes, a takeover or revoke is asked, and
  before each sync.
- `linear-login.json` - the [Linear login](#linear): its key or tokens, and who it is.
- `linear-mcp-cache.json` - under a sign-in through Linear's MCP server, the issues it read whole,
  each by when it last changed, so an unchanged one is not read again; **Sign out** forgets it.

The fix and review asks' attempt records are the app's own (`pipelineAttempts`): a run of the
pipeline's that reported back (a PR, a clean marker or nothing) concludes its ask, which is not made
again while syncs owe it, its card held saying so (a fix's in the words of the run's comment on its
GitHub issue, when it left one), nor for 30 days after. Another asker's run, or one
started from a wizard, concludes none, so the pipeline still asks for its own. On Linux a sync is
`diplomat-core pipeline-tick`, the same core, stopped when the app quits.

`DIPLOMAT_PIPELINE_SECS` overrides the sync period setting (`pipelineSyncMinutes`, 1-120 minutes,
five by default) with 60 seconds to a day,
`DIPLOMAT_LINEAR_API` Linear's GraphQL endpoint, and `DIPLOMAT_CLAUDE`, `DIPLOMAT_GH` and
`DIPLOMAT_GLAB` the binaries.

## Limits

- Per root: the 300 open issues and the 300 open PRs created last, read 100 issues and 12 PRs a
  page; a page GitHub or GitLab times out on is read again at half its size, down to 3, and the
  root's later pages keep that size. A GitHub root renamed or moved is first read by its configured name,
  which GitHub follows; its later reads, writes and links use the name it answers. GitLab's read
  follows no rename: a moved GitLab project is read once its checkout's remote names it. Each GitHub
  PR's first 100 files, last 40 reviews, last 40 comments, first 50 review threads and first 10
  closing references (more of any of the last four holds its merge), and when it is read again to
  merge, its first 100 commits and each review thread's first 50 comments (more holds it); and the 20
  merged or closed PRs updated last, with the closed issues of the repo they link to. On GitLab, the
  20 merged or closed merge requests updated last.
- Linear: the 300 open issues of the tracked teams updated last, and each one's first 10 attachments
  (more holds it).
- Past either cap a notice says so. An item these reads miss (closed, archived on Linear, or past a cap) is read by
  itself when an ask, an attempt record or a merge whose end no read saw names it. A source that cannot be read,
  or is read only in part, is a notice, and the sync goes on without what it missed: a root read past its cap fixes and splits
  none of its issues, one read with errors, or whose Linear team was not read, is only read and
  shown, and an item missing from a read keeps its guards.
- One sync at a time: another started meanwhile reads nothing, with a notice in the activity feed,
  shown with the last sync's result if there is one. One pipeline per repo is
  assumed: two Diplomats syncing the same repo can race each other's writes.
- Ratings and splits need Claude Code's `claude` on the machine, whichever agent runner you use.
