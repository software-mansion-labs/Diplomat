// What agents have on remote machines, kept in manifests.json. An agent declares what it
// puts on a machine and for how long, updates that when it needs longer, and ends it once it
// has removed everything. A manifest whose time runs out first is due a cleanup: Diplomat
// takes it with takeCleanup() and starts an agent on the prompt it answers with, which ends
// the manifest in turn.

import { randomBytes } from 'node:crypto';
import { atomicWrite, readJson } from '../../daemon-core/src/fsio.js';
import { CLEANUP_RETRY_MS, MANIFESTS_PATH, MANIFEST_KEEP_MS, MAX_MINUTES, SOCKET_PATH } from './paths.js';

const DAY_MS = 24 * 60 * 60 * 1000;

const kept = readJson(MANIFESTS_PATH)?.manifests;
// {id, machineId, target, task, owns, declaredAt, until, cleanups, cleanupAt}; times are ISO,
// `cleanups` counts the cleanups started and `cleanupAt` dates the last.
let manifests = Array.isArray(kept) ? kept : [];

export const openManifests = () => manifests;

function fail(statusCode, message) { throw Object.assign(new Error(message), { statusCode }); }

// On disk before in memory: an agent is never told of a manifest a restart would lose.
function save(next) {
  try { atomicWrite(MANIFESTS_PATH, { version: 1, manifests: next }); }
  catch (e) { fail(507, `not recorded: ${e.message}`); }
  manifests = next;
}

function replace(m) {
  save(manifests.map((x) => (x.id === m.id ? m : x)));
  return m;
}

function find(id) {
  return manifests.find((m) => m.id === id)
    ?? fail(404, `no open manifest ${id}: it was ended, or what it listed was cleaned up`);
}

function untilIn(minutes) {
  if (typeof minutes !== 'number' || !(minutes >= 1 && minutes <= MAX_MINUTES)) {
    fail(400, `minutes must be a number from 1 to ${MAX_MINUTES}`);
  }
  return new Date(Date.now() + minutes * 60000).toISOString();
}

// One line each: they are quoted in lists and in a cleanup agent's prompt.
const line = (s) => (typeof s === 'string' ? s.replace(/\s+/g, ' ').trim() : '');

function entries(owns) {
  const list = Array.isArray(owns) ? owns.map(line) : [];
  if (!list.length || list.includes('')) {
    fail(400, 'owns must list what you put on the machine: directories, processes, containers');
  }
  return list;
}

/// `machine` is the snapshot's view of the machine used.
export function declare(machine, { task, owns, minutes }) {
  if (!line(task)) fail(400, 'task is required: a few words on what you are doing there');
  const m = {
    id: `m-${randomBytes(4).toString('hex')}`,
    machineId: machine.id,
    target: machine.target,
    task: line(task),
    owns: [...new Set(entries(owns))],
    declaredAt: new Date().toISOString(),
    until: untilIn(minutes),
    cleanups: 0,
    cleanupAt: null,
  };
  save([...manifests, m]);
  return m;
}

/// Moves the end to `minutes` from now, adds `owns`, or both.
export function update({ id, minutes, owns }) {
  const m = find(id);
  if (m.cleanups) {
    fail(409, `the time of ${id} ran out and a cleanup agent is removing what it listed. `
      + 'Declare your use again for anything you still need there, and check what is left of it');
  }
  if (minutes === undefined && owns === undefined) fail(400, 'give minutes, owns, or both');
  return replace({
    ...m,
    ...(minutes === undefined ? {} : { until: untilIn(minutes) }),
    ...(owns === undefined ? {} : { owns: [...new Set([...m.owns, ...entries(owns)])] }),
  });
}

export function end({ id }) {
  const m = find(id);
  save(manifests.filter((x) => x !== m));
  return m;
}

export const isOverdue = (m, now = Date.now()) => now >= Date.parse(m.until);

// A cleanup that has not ended its manifest is started again after CLEANUP_RETRY_MS, then
// twice that, and so on up to a day.
function isDue(m, now) {
  return isOverdue(m, now) && (!m.cleanups
    || now >= Date.parse(m.cleanupAt) + Math.min(CLEANUP_RETRY_MS * 2 ** (m.cleanups - 1), DAY_MS));
}

// Only on `machines`, the ones agents can use: one that does not answer or that the operator
// took out of the pool is cleaned up once it is back.
const machineOf = (m, machines) => machines.find((x) => x.id === m.machineId);

/// The cleanups to start now.
export function dueCleanups(machines, now = Date.now()) {
  return manifests.filter((m) => isDue(m, now) && machineOf(m, machines)).map((m) => ({
    id: m.id,
    label: `Cleanup · ${m.task} on ${machineOf(m, machines).target}`,
    attempt: m.cleanups + 1,
  }));
}

/// Hands one due cleanup to the caller, and to no one else until it is due again: the
/// manifest, with the `prompt` for its agent.
export function takeCleanup({ id }, machines) {
  const m = find(id);
  const machine = machineOf(m, machines);
  if (!machine || !isDue(m, Date.now())) fail(409, `${id} is not due a cleanup`);
  const taken = replace({ ...m, cleanups: m.cleanups + 1, cleanupAt: new Date().toISOString() });
  return { ...taken, prompt: cleanupPrompt(taken, machine) };
}

/// Drops the manifests no cleanup has ended for MANIFEST_KEEP_MS past their time (a machine
/// that never came back), and returns them.
export function dropAbandoned(now = Date.now()) {
  const gone = manifests.filter((m) => now >= Date.parse(m.until) + MANIFEST_KEEP_MS);
  if (gone.length) save(manifests.filter((m) => !gone.includes(m)));
  return gone;
}

const shq = (s) => `'${s.replace(/'/g, "'\\''")}'`;
const bullets = (list) => list.map((s) => `- ${s}`).join('\n');

function cleanupPrompt(m, machine) {
  const others = manifests.filter((x) => x.machineId === m.machineId && x.id !== m.id).flatMap((x) => x.owns);
  const done = `curl -sS --unix-socket ${shq(SOCKET_PATH)} -X POST http://localhost/manifest/end`
    + ` -H 'content-type: application/json' -d '${JSON.stringify({ id: m.id })}'`;
  return `An agent used the remote machine ${machine.target} and left without cleaning up: the time it declared for "${m.task}" ran out at ${m.until}. Remove what it left there.

It declared these as its own:
${bullets(m.owns)}

Reach the machine with \`ssh ${machine.target}\`. Relative paths are under ${machine.home}. Run commands through a login shell (\`ssh ${machine.target} '$SHELL -l -s' <<'EOF'\`), as a plain \`ssh ${machine.target} <command>\` lacks the PATH the agent had.

1. Look at what is left of each entry, and at the processes and containers still running from it.
2. Stop those, then delete the files. Its time is up, so work still running is stopped too.
3. Look again to confirm that nothing of it is left.

The machine is shared with other agents and people. Remove only what is listed above and what was clearly started from it. Leave an entry alone, and say so in your report, if it is a home or system directory or you cannot tell it from someone else's.${others.length ? `

Other agents are using these on the same machine, so leave them alone:
${bullets(others)}` : ''}

Do not declare a use of the machine yourself. When every entry is removed, or deliberately left, run this here, not on ${machine.target}:

${done}

If the machine could not be reached or something would not go away, do not run it: the cleanup is then tried again later. Finish with a short report of what you removed and what you left.`;
}
