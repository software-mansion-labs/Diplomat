---
name: diplomat-remote-machines
description: Submit builds, test runs, renders and any other artifact-producing work as jobs to the machines on the local network that the diplomat-remote-machines MCP server lists. Use before running a build, test suite, bundler, compiler, renderer, container build or benchmark, or when this machine is slow, hot or out of memory.
---

# Running work on remote machines

**This machine is shared by many agents at once.** Anything that produces an artifact - a
build, a binary or app bundle, a test or lint run, a package, a container image, a render
or video, generated docs, a dataset, a benchmark - should run as a job on a remote machine.

Jobs wait in one queue for all agents, and each starts once a machine has room for what it
declared. You never run work over SSH yourself: SSH is for setting up a template.

## 1. Pick machines

Call `list-machines`. It lists the remote machines best first, each with its OS, CPU, GPU,
RAM, toolchains and load, a `NOTE` from the operator on what suits it, `WARNING:` lines,
the templates it has and the room it has for jobs. Every machine that can do the work is a
candidate, not only the one with room now: the queue takes the first that frees up.

## 2. Set up a template, once per project and machine

A template is a folder on a machine with what the jobs of a project need: packages,
toolchains, checkouts, caches. Each job starts in a fresh copy of it, so what one job does
never reaches the next. Use one that is there already if it fits.

1. `setup-template` with a machine, a name (`argent-node`) and the minutes you need. It
   answers with the folder and the ssh and rsync commands to use.
2. Put the packages in, with that folder as the only place you touch. Downloading and
   installing only: a build, a test or a render is a job, even the first one.
3. `save-template`. Your SSH use of the machine ends here. If the time runs out before, the
   folder is deleted; `extend-setup` moves it.

- A plain `ssh <target> <command>` is not a login shell: its PATH lacks Homebrew and other
  toolchains. Use `ssh <target> '$SHELL -l -s' <<'EOF'`, and give a command that reads stdin
  (`ssh`, `docker run -i`, `read`) `</dev/null`, or it swallows the lines after it.
- A job's copy is at another path each time. What cannot be moved, like a Python venv, is used
  from `$DIPLOMAT_TEMPLATE`, the template itself, which jobs only read.
- `$DIPLOMAT_CACHE` is a folder kept with the template and not copied, for what makes the next
  build faster. Several jobs may use it at once, so put there only caches made for that
  (ccache, sccache, Gradle, npm). A tool that rebuilds when its path changes needs its sources
  there too: `rsync` them in and build there, under a lock.
- Leave the project's own files out of the template. Inputs only add to it, so a file deleted
  since would still be there.
- Tests that need the git history: `git clone` the project into a folder of the template, and
  have the command `git fetch` and `git checkout` the pushed commit in it.
- To change a template, set it up again under the same name. Jobs that start from it wait.

## 3. Submit the job

`submit-job` takes:

- `command`: shell commands, run with the login PATH in the job's folder. It stops at the
  first that fails.
- `machines`: all that can run it. `template`: what it starts from.
- `inputs`: a folder here, packed at once and laid over the template. In a git checkout
  that is what git tracks or would: no `.git`, nothing ignored.
- `outputs`: what to keep: folders, kept whole, or files, like `dist` or `out/*.png`. There is
  no `**` and no `{a,b}`. Everything else is deleted.
- `cores`, `memoryGb`, `minutes`: **its quota. Over its memory or its time it is killed**, over
  its cores slowed down to them, or killed where the machine cannot do that. Take the time
  on the slowest machine you listed, and a margin. Ask for no more than that, as a smaller
  job starts sooner. Most tools take every core they see, so pass them `$DIPLOMAT_CORES`.
- `gpu`: whether it keeps the GPU busy.
- `vm`: whether its work runs in a container or virtual machine. Without it that CPU use counts
  a second time, as other work, and fewer jobs start.
- `progress`: for a long task, a command that prints how much is done, and the total.
  Without it the job can never be extended.

A container the command starts is outside the quota and outlives the job, so give `docker run`
`--rm`, `--cpus` and `--memory`.

## 4. Wait for it

`submit-job` answers with a wait command. Run that in the background and go on with other
work: it exits when the job has ended, and when it needs a look because it stalled, seems to
hang or, if it can be extended, has used most of its time.

- `job-status` shows what a job waits for, what it uses and the end of its log.
- `extend-job` gives a running job more time, for a render that takes longer than planned. It
  reads the progress at that moment and refuses a job that stalled, slowed to a crawl or
  declared none.
- `cancel-job` ends one that hangs or is not needed.

## 5. Get the results

`get-job-results` brings the outputs and the log into a folder here and deletes the job
there. Do it for failed and killed jobs too: the log says why.

## When to stay on this machine

- `list-machines` lists no machine that can do it.
- The work needs something only this machine has: its simulators and emulators (those go
  through `request-device`), its GUI, its local services, credentials that must not leave it.

## Rules

- Never send secrets (`.env` files, keys, tokens, credentials) to a remote.
- Never install system-wide software on a remote without being asked.
- A machine listed as "host key never accepted" or "SSH refused our keys" is not yours to
  use; do not try to get around that.