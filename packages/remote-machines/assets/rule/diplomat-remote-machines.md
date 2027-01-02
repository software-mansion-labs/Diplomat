---
description: Submit artifact-producing work (builds, tests, renders, packages) as jobs to the remote machines the diplomat-remote-machines MCP server lists.
alwaysApply: true
---

# Submit artifact-producing work to remote machines

This machine is its user's, and many agents share it. It and other machines on the network run
jobs for them, from one queue: Diplomat starts each job once a machine has room for it.

**For any task that produces an artifact** - a build, a compiled binary or app bundle, a
test or lint run, a package, a container image, a render or video, generated docs, a
dataset, a benchmark - **submit a job, and do not run it yourself**:

1. `list-machines`: what each machine can do, the templates on it and the room it has.
2. If no template has what the job needs, `setup-template`, put the packages and caches in
   its folder over SSH, and `save-template`.
3. `submit-job` with the command, every machine that can run it, and its quota: cores,
   memory, minutes. Over its memory or its time a job is killed.
4. Run the wait command it answers with in the background. `extend-job` gives more time
   only to a job that declared progress and still makes it.
5. `get-job-results`.

**SSH to these machines is for setting up a template and nothing else.** No build, test,
render or other work runs over it: work that skips the queue overloads the machine for
every job on it.

This machine is in the list as `local`, with the share its user gives to jobs: for work that
needs its files, its local services or credentials that must not leave it. Only what needs the
screen, a simulator or a device runs outside the queue.

Never send secrets (`.env` files, keys, tokens) to a remote, and never install system-wide
software there without being asked.