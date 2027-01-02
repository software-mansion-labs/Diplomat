// The job queue: agents hand over a command with the quota it needs and the machines it can
// run on, and it starts once one of them has the room (schedule.js decides). On the machine
// job.sh runs it and ends it at its quota, whatever happens here meanwhile; this side starts
// jobs, reads how they are doing, extends them and brings their results back.
//
// A job is waiting, then starting, running and ended. Its results stay on the machine until
// they are fetched or JOB_KEEP_MS is over. Kept in jobs.json.

import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';
import { setTimeout as delay } from 'node:timers/promises';
import { atomicWrite, readJson } from '../../daemon-core/src/fsio.js';
import { mapLimit } from './discovery.js';
import { fields, onMachine } from './probe.js';
import {
  INPUTS_MAX_BYTES, JOBS_DIR, JOBS_PATH, JOB_KEEP_MS, JOB_LOST_S, JOB_POLL_MS, JOB_RETRY_MS,
  MAX_MINUTES,
} from './paths.js';
import { capacity, judge, pace, place, room, span } from './schedule.js';
import { changingTemplates, noteTemplateUse, templatesOf, templatesOn } from './templates.js';

const JOB_SH = fs.readFileSync(new URL('./job.sh', import.meta.url), 'utf8');
const OUTSIDE_MS = 60 * 1000; // how long a reading of other work on a machine counts
const PATIENCE_MS = 20 * 1000; // how long an agent's call waits for the round it set off
const TAIL_BYTES = 50_000; // the most of a log's end that an agent is shown
const COLLECTED_MS = 24 * 60 * 60 * 1000; // how long a fetched job is still known by its id

const kept = readJson(JOBS_PATH)?.jobs;
let jobs = Array.isArray(kept) ? kept : [];
const readings = new Map(); // machine id -> {at, busy, load1, availableMb, freeMb, critical, others: [[ms, cores]]}
const leftAlone = new Map(); // machine id -> until when, after a start failed there
const sending = new Set(); // ids of the jobs being sent to their machine right now
let why = new Map(); // job id -> why it did not start in the last round

const fail = (statusCode, message) => { throw Object.assign(new Error(message), { statusCode }); };
const save = () => atomicWrite(JOBS_PATH, { version: 1, jobs });
const folder = (id) => path.join(JOBS_DIR, id);
const isActive = (j) => j.state === 'starting' || j.state === 'running';
const totalMb = (m) => Math.round((m.memory?.totalBytes ?? 0) / 2 ** 20);
const line = (s) => (typeof s === 'string' ? s.replace(/\s+/g, ' ').trim() : '');

export const hasOpenJobs = () => jobs.some((j) => j.state !== 'ended');
export const isCopying = (name, machineId) => jobs.some((j) => j.template === name && j.machineId === machineId
  && (j.state === 'starting' || (j.state === 'running' && j.run?.preparing)));
export const jobsUsingTemplate = (name, machineId) => jobs.some((j) => j.template === name
  && (j.state === 'waiting' ? j.machineIds.includes(machineId) : isActive(j) && j.machineId === machineId));

function find(id) {
  const j = jobs.find((x) => x.id === id) ?? fail(404, `no job ${id}`);
  if (j.fetchedTo !== undefined) fail(410, `${id} is over: ${j.fetchedTo ? `its results are in ${j.fetchedTo}` : j.detail}`);
  return j;
}

let set; // {machines, answering, isExcluded, resolve, log, publish}: what the daemon lends
/// `machines()` are the usable ones, best first, and `answering()` also the paused ones, whose
/// jobs are looked after to their end; `isExcluded(id)` says which are out for good;
/// `resolve(name)` finds a usable one or throws.
export function openQueue(lent) {
  set = lent;
  for (const name of readdir(JOBS_DIR)) if (!jobs.some((j) => j.id === name)) fs.rmSync(folder(name), { recursive: true, force: true });
  setInterval(tick, JOB_POLL_MS);
  tick();
}
const readdir = (dir) => { try { return fs.readdirSync(dir); } catch { return []; } };

// ---- submitting -------------------------------------------------------------

function number(v, name, least, most, whole = false) {
  if (typeof v !== 'number' || !(v >= least && v <= most) || (whole && !Number.isInteger(v))) {
    fail(400, `${name} must be a ${whole ? 'whole ' : ''}number from ${least} to ${most}`);
  }
  return v;
}

// Relative to the job's folder, never out of it and not the folder itself: they are moved on
// the machine, unquoted. sh has no ** and no {a,b}, and would take them for something else.
function patterns(outputs) {
  const list = outputs === undefined ? [] : outputs;
  const ok = Array.isArray(list) && list.every((p) => typeof p === 'string' && p.trim() && !/[\n\r`$\\{}]|\*\*/.test(p) && path.normalize(`${p.trim()}/`) !== './'
    && !p.startsWith('/') && !p.startsWith('~') && !p.split('/').includes('..'));
  if (!ok) fail(400, 'outputs must list paths inside the job\'s folder, like "dist" or "out/*.png", with no ** and no {a,b}: a folder is kept with all that is in it');
  return list.map((p) => p.trim());
}

/// Puts a job in the queue, with its inputs packed as they are now.
export async function submit({ task, command, machines: names, template, inputs, outputs, cores, memoryGb, minutes, gpu, vm, progress }) {
  if (!line(task)) fail(400, 'task is required: a few words on what the job does');
  if (typeof command !== 'string' || !command.trim()) fail(400, 'command is required');
  if (template !== undefined && !templatesOn(template).length) fail(404, `no template is called ${template}: set it up first with setup-template`);
  let on;
  if (names === undefined && template !== undefined) {
    const has = templatesOn(template);
    on = set.machines().filter((m) => has.includes(m.id));
    if (!on.length) fail(404, `no machine with the template ${template} answers right now`);
  } else {
    if (!Array.isArray(names) || !names.length) fail(400, 'machines must list the machines it can run on, as list-machines names them');
    on = [...new Map(names.map(set.resolve).map((m) => [m.id, m])).values()];
    const without = template === undefined ? [] : on.filter((m) => !templatesOn(template).includes(m.id));
    if (without.length) fail(404, `the template ${template} is not set up on ${without.map((m) => m.target).join(', ')}`);
  }
  number(cores, 'cores', 1, 1024, true);
  number(memoryGb, 'memoryGb', 0.1, 4096);
  number(minutes, 'minutes', 1, MAX_MINUTES);
  for (const m of on) {
    if (m.load?.last1m == null) fail(400, `${m.target} runs no jobs: its load cannot be read`);
    const most = capacity({ cores: m.cores, totalMb: totalMb(m) });
    if (cores > most.cores || memoryGb * 1024 > most.memoryMb) {
      fail(400, `${m.target} can never run it: jobs there can have up to ${most.cores} cores and ${Math.floor(most.memoryMb / 102.4) / 10} GB`);
    }
  }
  if (progress !== undefined && (typeof progress?.command !== 'string' || !progress.command.trim() || !(progress.total > 0))) {
    fail(400, 'progress needs a command that prints how much is done, and the total it prints at the end');
  }
  const wanted = patterns(outputs);
  const id = `j-${randomBytes(4).toString('hex')}`;
  if (inputs !== undefined) {
    try { await pack(inputs, id); } catch (e) { fs.rmSync(folder(id), { recursive: true, force: true }); throw e; }
  }
  const job = {
    id, task: line(task), command, template: template ?? null,
    machineIds: on.map((m) => m.id), machines: on.map((m) => m.target),
    cores, memoryMb: Math.round(memoryGb * 1024), minutes, gpu: gpu === true, vm: vm === true,
    progress: progress ? { command: progress.command, total: progress.total } : null,
    outputs: wanted, inputs: inputs !== undefined,
    state: 'waiting', submittedAt: new Date().toISOString(), limit: Math.round(minutes * 60), extended: 0,
  };
  jobs.push(job);
  try { save(); } catch (e) { jobs = jobs.filter((j) => j !== job); fail(507, `not recorded: ${e.message}`); }
  await shortly(tick());
  return view(job);
}

// Packs a folder: of a git checkout what git tracks or would, its submodules included, of any
// other everything but what a machine makes for itself. Untracked .env files stay here.
async function pack(dir, id) {
  if (typeof dir !== 'string' || !path.isAbsolute(dir) || !fs.statSync(dir, { throwIfNoEntry: false })?.isDirectory()) {
    fail(400, 'inputs must be the absolute path of a folder on this machine');
  }
  if (!fs.readdirSync(dir).length) fail(400, `${dir} is empty`);
  fs.mkdirSync(folder(id), { recursive: true });
  const git = (args) => collect('git', ['-C', dir, 'ls-files', '-z', ...args]);
  const secret = (f) => /(^|\/)\.env(\.[^/]*)?$/.test(f);
  // Gone ones are listed too, and a repository git was not told of as a folder, which tar would
  // take whole.
  const isFile = (f) => { try { return !fs.lstatSync(path.join(dir, f)).isDirectory(); } catch { return false; } };
  const tracked = await git(['-c', '--recurse-submodules']);
  const args = ['-czf', '-', '-C', dir];
  let list = [];
  if (tracked.code === 0) {
    const files = [...tracked.stdout.split('\0'), ...(await git(['-o', '--exclude-standard'])).stdout.split('\0').filter((f) => !secret(f))];
    list = [...new Set(files)].filter((f) => f && isFile(f));
  }
  // Of a folder that git ignores it lists nothing: that one is packed like any other.
  if (list.length) args.push('--null', '-T', '-');
  else args.push('--exclude', 'node_modules', '--exclude', '.git', '--exclude', '.env', '--exclude', '.env.*', '.');
  let size = 0;
  const upToMost = async function* (chunks) {
    for await (const c of chunks) {
      if ((size += c.length) > INPUTS_MAX_BYTES) fail(413, `${dir} packs to over ${Math.round(INPUTS_MAX_BYTES / 2 ** 20)} MB, the most a job can bring. Put what does not change in the template`);
      yield c;
    }
  };
  const r = await collect('tar', args, {
    input: list.join('\0'), to: (stdout) => pipeline(stdout, upToMost, fs.createWriteStream(path.join(folder(id), 'inputs.tgz'))),
  });
  if (r.code !== 0) fail(500, `could not pack ${dir}: ${r.stderr.trim().split('\n').pop()}`);
}

/// {code, stdout, stderr} of a local command, whatever its output's size. `to` takes its stdout
/// instead.
async function collect(bin, args, { input = '', to } = {}) {
  // Or macOS's tar adds a ._ file for each one with extended attributes.
  const child = spawn(bin, args, { stdio: ['pipe', 'pipe', 'pipe'], env: { ...process.env, COPYFILE_DISABLE: '1' } });
  let stdout = '';
  let stderr = '';
  const closed = new Promise((resolve) => {
    child.on('error', (e) => { stderr += e; resolve(-1); });
    child.on('close', resolve);
  });
  child.stderr.setEncoding('utf8').on('data', (c) => { if (stderr.length < 10_000) stderr += c; });
  child.stdin.on('error', () => {});
  child.stdin.end(input);
  if (to) await to(child.stdout);
  else child.stdout.setEncoding('utf8').on('data', (c) => { stdout += c; });
  return { code: await closed, stdout, stderr };
}

// ---- the round --------------------------------------------------------------

let round = null; // the one under way
let next = null; // the one after it

// A round reads machines, and one of them may take a minute not to answer.
const shortly = (promise) => Promise.race([promise, delay(PATIENCE_MS)]);

/// One round: read the machines that have or could take a job, then start what fits. One at a
/// time; a call during a round gets the one after it.
function tick() {
  if (round) return (next ??= round.then(() => { next = null; return tick(); }));
  round = runRound().catch((e) => set.log('queue round failed', String(e.stack ?? e))).finally(() => { round = null; });
  return round;
}

async function runRound() {
  expire();
  const waiting = jobs.filter((j) => j.state === 'waiting');
  const active = jobs.filter(isActive);
  if (!waiting.length && !active.length) return;
  const machines = set.machines();
  const answering = set.answering();
  const due = answering.filter((m) => active.some((j) => j.machineId === m.id) || (machines.includes(m) && waiting.some((j) => j.machineIds.includes(m.id))));
  await mapLimit(due, 8, read);
  for (const j of active) markSilent(j, answering);
  const ready = due.filter((m) => machines.includes(m) && !(leftAlone.get(m.id) > Date.now()));
  const { starts, why: reasons } = place(jobs.filter((j) => j.state === 'waiting'), ready.map(planned));
  for (const [id, list] of reasons) {
    const job = jobs.find((j) => j.id === id);
    job.machines.forEach((target, i) => {
      if (machines.every((m) => m.id !== job.machineIds[i])) list.push({ target, reason: 'it does not answer, or the operator took it out of the pool' });
      else if (ready.every((m) => m.id !== job.machineIds[i])) list.push({ target, reason: 'a job could not be started there a moment ago' });
    });
  }
  why = reasons;
  for (const { job, machine } of starts) start(job, due.find((m) => m.id === machine.id));
  save();
  set.publish();
}

// A job whose machine was not read this round. It goes on there without us, unless the
// machine is gone for good.
function markSilent(job, answering) {
  if (!isActive(job) || sending.has(job.id) || (readings.has(job.machineId) && answering.some((m) => m.id === job.machineId))) return;
  job.silentSince ??= new Date().toISOString();
  if (Date.now() - Date.parse(job.silentSince) < JOB_KEEP_MS) return;
  over(job, 'lost', `${job.target} did not answer for ${span(JOB_KEEP_MS / 60000)}`);
  job.fetchedTo = null;
}

// A machine as schedule.js reads it.
function planned(m) {
  const r = readings.get(m.id);
  const cutoff = Date.now() - OUTSIDE_MS;
  return {
    id: m.id, target: m.target, cores: m.cores, totalMb: totalMb(m),
    reading: r ? { ...r, outside: Math.max(...r.others.filter(([at]) => at >= cutoff).map(([, c]) => c), 0) } : null,
    templates: templatesOf(m.id), changing: changingTemplates(m.id),
    running: jobs.filter((j) => isActive(j) && j.machineId === m.id).map((j) => ({
      id: j.id, cores: j.cores, memoryMb: j.memoryMb, gpu: j.gpu,
      minutesLeft: Math.max(0, (j.limit - (j.run?.used ?? 0)) / 60), usedCores: j.run?.cpu ?? 0, usedMb: j.run?.rssMb ?? 0,
    })),
  };
}

const script = (m, args, opts) => onMachine(m, `sh -s -- ${args}`, { input: JOB_SH, timeout: 60000, ...opts });

// Reads a machine and how its jobs are doing.
async function read(m) {
  const here = jobs.filter((j) => isActive(j) && j.machineId === m.id && !sending.has(j.id));
  const r = await script(m, `poll ${here.map((j) => j.id).join(' ')}`);
  const [machine, ...parts] = blocks(r.stdout);
  const now = Date.now();
  if (!machine) {
    // What it was doing when last seen says nothing about now.
    readings.delete(m.id);
    return;
  }
  for (const s of parts) {
    const j = here.find((x) => x.id === s.job);
    if (j) { delete j.silentSince; await apply(j, s, m, Number(machine.now)); }
  }
  const load1 = machine.load1 ? Number(machine.load1) : null;
  // A second's peak is not the minute's use, which is never above the load.
  const busy = Math.min(Number(machine.busy), load1 ?? Infinity);
  const own = jobs.filter((j) => isActive(j) && j.machineId === m.id).map((j) => ({ ...j, used: Math.max(j.run?.cpu ?? 0, j.run?.nowCpu ?? 0) }));
  // What a `vm` job does not use itself, its container or virtual machine may.
  const inVm = Number(machine.vm) || 0;
  const oursInVm = Math.min(inVm, own.filter((j) => j.vm).reduce((n, j) => n + Math.max(0, j.cores - j.used), 0));
  const ours = own.reduce((n, j) => n + j.used, oursInVm);
  const [, most, program] = /^([\d.]+) (.+)$/.exec(machine.busiest ?? '') ?? [];
  const busiest = [{ name: program, cores: Number(most ?? 0) }, { name: 'containers and virtual machines', cores: inVm - oursInVm }]
    .reduce((a, b) => (b.cores > a.cores ? b : a));
  const others = (readings.get(m.id)?.others ?? []).filter(([at]) => at >= now - OUTSIDE_MS);
  readings.set(m.id, {
    at: now, busy, load1, loadWaits: machine.load_waits === '1', availableMb: Number(machine.available_mb), freeMb: Number(machine.free_mb),
    critical: machine.pressure === '4', busiest, others: [...others, [now, Math.max(0, busy - ours)]],
  });
}

/// job.sh's output as one {key: value} per block: the machine's, then each job's.
function blocks(text) {
  const all = fields(text);
  if (!all) return [];
  const out = [{}];
  for (const [k, v] of all) {
    if (k === 'job') out.push({});
    out.at(-1)[k] = v;
  }
  return out;
}

const KILLED = {
  time: (j) => `it ran out of its ${span(j.limit / 60)}`,
  memory: (j, d) => d,
  cores: (j, d) => `${d}, and asked for ${j.cores}`,
  disk: (j, d) => d,
};

async function apply(job, s, m, now) {
  if (s.state === 'absent') {
    if (job.state === 'starting' && !job.arrived) {
      // Without its folder, a start that is merely late comes to nothing.
      if ((await forget(job, m)).code !== 0) return;
      requeue(job);
    } else {
      over(job, 'lost', `its folder on ${job.target} is gone`);
      job.fetchedTo = null;
    }
    return;
  }
  const n = (k) => (s[k] === undefined || s[k] === '' ? null : Number(s[k]));
  const was = job.run;
  job.run = {
    preparing: s.state === 'preparing', used: n('used') ?? 0, cpu: n('cpu') ?? 0, nowCpu: n('now_cpu') ?? 0, rssMb: n('rss_mb') ?? 0,
    peakCpu: n('peak_cpu') ?? 0, peakRssMb: n('peak_rss_mb') ?? 0, quiet: n('quiet') ?? 0, logBytes: n('log_bytes') ?? 0,
    value: n('value'), readings: was?.readings ?? [],
  };
  const { used, value } = job.run;
  const last = job.run.readings.at(-1);
  // Every move and, between moves, the latest standstill: all that pace() needs.
  if (value != null && (!last || last[0] !== used)) {
    if (last && last[1] === value && job.run.readings.at(-2)?.[1] === value) job.run.readings.pop();
    job.run.readings.push([used, value]);
  }
  if (job.state === 'starting') { job.state = 'running'; job.startedAt = new Date().toISOString(); }
  if (s.state === 'ended') {
    const code = n('exit');
    job.exitCode = code;
    if (s.reason === 'cancelled') over(job, 'cancelled', 'it was cancelled');
    else if (s.reason === 'prepare') over(job, 'failed', `its folder could not be prepared: ${s.detail}`);
    else if (s.reason) over(job, 'killed', KILLED[s.reason]?.(job, s.detail) ?? s.detail);
    else over(job, code === 0 ? 'done' : 'failed', `exit ${code}`);
  } else if (!s.alive && now - n('beat') > JOB_LOST_S) {
    await script(m, `reap ${job.id}`);
    over(job, 'lost', `${job.target} restarted, or its supervisor was killed`);
  } else if (job.stopping) {
    await onMachine(m, stopCommand(job), { timeout: 30000 });
  }
}

function over(job, outcome, detail) {
  Object.assign(job, { state: 'ended', outcome, detail, endedAt: new Date().toISOString() });
  delete job.silentSince;
  fs.rmSync(folder(job.id), { recursive: true, force: true });
  set.log('job', job.id, outcome, detail, 'on', job.target ?? 'no machine');
}

// ---- starting ---------------------------------------------------------------

async function start(job, m) {
  Object.assign(job, { state: 'starting', machineId: m.id, target: m.target });
  sending.add(job.id);
  let problem;
  try {
    problem = await send(job, m);
    // Nothing of it runs yet.
    if (problem) { await forget(job, m); requeue(job); } else {
      // Told that this failed, it may run all the same: the next round reads whether it does,
      // and puts it back in the queue if not.
      const r = await onMachine(m, `sh offload/jobs/${job.id}/job.sh launch ${job.id}`, { timeout: 60000 });
      if (r.code !== 0) problem = r.stderr.trim() || 'it did not start';
    }
  } catch (e) { problem = String(e); } finally { sending.delete(job.id); }
  if (problem) {
    set.log('job', job.id, 'not started on', m.target, problem);
    leftAlone.set(m.id, Date.now() + JOB_RETRY_MS);
  } else {
    job.arrived = true;
    if (job.template) noteTemplateUse(job.template, m.id);
    fs.rmSync(folder(job.id), { recursive: true, force: true });
    set.log('job', job.id, 'started on', m.target);
  }
  tick();
}

function requeue(job) {
  Object.assign(job, { state: 'waiting', machineId: undefined, target: undefined });
  if (job.stopping) cancelWaiting(job);
}

/// Puts the job's files on `m`: null, or what went wrong.
async function send(job, m) {
  const at = `offload/jobs/${job.id}`;
  const inputs = path.join(folder(job.id), 'inputs.tgz');
  if (job.inputs && fs.existsSync(inputs)) {
    const r = await onMachine(m, `mkdir -p ${at} && cat > ${at}/inputs.part && mv ${at}/inputs.part ${at}/inputs.tgz`, { inputFile: inputs, timeout: 30 * 60 * 1000 });
    if (r.code !== 0) return r.stderr.trim() || 'the inputs did not arrive';
  }
  const end = `END_${randomBytes(8).toString('hex')}`;
  const put = (name, text) => `cat > ${name} <<'${end}'\n${text}\n${end}\n`;
  const r = await onMachine(m, 'sh -s', {
    timeout: 60000,
    input: `set -e
mkdir -p "$HOME/${at}"
cd "$HOME/${at}"
${put('job.sh', JOB_SH)}${put('command', job.command)}${put('outputs', job.outputs.join('\n'))}${job.progress ? put('progress.command', job.progress.command) : ''}${put('spec', `cores=${job.cores}\nmemory_mb=${job.memoryMb}\ntemplate=${job.template ?? ''}`)}echo ${job.limit} > limit
`,
  });
  return r.code === 0 ? null : r.stderr.trim() || 'its files did not arrive';
}

// ---- while it runs, and after -----------------------------------------------

const machineOf = (job) => set.answering().find((m) => m.id === job.machineId)
  ?? fail(503, `${job.target} ${set.isExcluded(job.machineId) ? 'was taken out of the pool' : 'does not answer right now'}. ${job.state === 'ended' ? 'What the job left is still there' : 'The job goes on there'}`);

/// More time for a job whose progress, read now, earns it (judge).
export async function extend({ id, minutes }) {
  const job = find(id);
  number(minutes, 'minutes', 1, MAX_MINUTES);
  if (job.state !== 'running') fail(409, job.state === 'ended' ? `${id} has ended: ${job.detail}` : `${id} has not started, so its time has not either`);
  if (!job.progress) {
    fail(409, `${id} declared no progress command, so nothing shows that it still moves. It ends at its ${span(job.limit / 60)}. If it needs longer, cancel it and submit it again with more minutes or with progress`);
  }
  const r = await script(machineOf(job), `check ${id}`, { timeout: 90000 });
  const all = fields(r.stdout) ?? fail(503, `${job.target} did not answer. Nothing was changed`);
  const s = Object.fromEntries(all);
  if (s.state === 'ended') { await shortly(tick()); fail(409, `${id} has ended: ${job.detail ?? 'just now'}`); }
  if (s.unanswered) fail(409, `its progress command did not finish within 30 s, so ${id} was not extended`);
  const moved = all.filter(([k]) => k === 'at').map(([, v]) => v.split(' ').map(Number));
  const verdict = judge({ readings: moved, total: job.progress.total, used: Number(s.used), limit: job.limit, asked: minutes, most: MAX_MINUTES });
  if (!verdict.ok) fail(409, `not extended: ${verdict.text}. ${span((job.limit - s.used) / 60)} left`);
  const limit = Math.round(Number(s.used) + verdict.minutes * 60);
  const w = await onMachine(machineOf(job), `cd ~/offload/jobs/${id} && echo ${limit} > limit.new && mv limit.new limit`, { timeout: 30000 });
  if (w.code !== 0) fail(503, `${job.target} did not take the new limit: ${w.stderr.trim()}`);
  Object.assign(job, { limit, extended: job.extended + 1 });
  save();
  await shortly(tick());
  return { ...view(job), granted: verdict.minutes, because: verdict.text };
}

function cancelWaiting(job) {
  over(job, 'cancelled', 'it was cancelled before it started');
  job.fetchedTo = null;
}

const stopCommand = (job) => `cd ~/offload/jobs/${job.id} && : > stop`;

export async function cancel({ id }) {
  const job = find(id);
  if (job.state === 'ended') fail(409, `${id} has ended already: ${job.detail}`);
  if (job.state === 'waiting') cancelWaiting(job);
  else {
    // Told again in every round until it has ended: a machine may be away, or still be
    // receiving the job.
    job.stopping = true;
    const m = !sending.has(id) && set.answering().find((x) => x.id === job.machineId);
    if (m) await onMachine(m, stopCommand(job), { timeout: 30000 });
  }
  save();
  await shortly(tick());
  return view(job);
}

// Lines as a terminal shows them: of one written over with \r, its end.
const asShown = (text) => text.split('\n').map((l) => l.replace(/\r+$/, '').split('\r').at(-1)).join('\n');

/// A job's state with the end of its log.
export async function status({ id, lines = 40 }) {
  const job = find(id);
  if (!job.machineId || sending.has(id)) return { ...view(job), log: '' };
  const m = set.answering().find((x) => x.id === job.machineId);
  const r = m && await onMachine(m, `tail -c ${TAIL_BYTES} offload/jobs/${id}/log | tail -n ${Math.min(Math.max(1, Math.trunc(Number(lines)) || 40), 1000)}`, { timeout: 30000 });
  return { ...view(job), log: r?.code === 0 ? asShown(r.stdout) : '' };
}

/// Brings an ended job's outputs and its log into `dest`, then deletes the job's folder.
export async function results({ id, dest }) {
  const job = find(id);
  if (job.state !== 'ended') fail(409, `${id} has not ended: it is ${job.state}`);
  if (typeof dest !== 'string' || !path.isAbsolute(dest)) fail(400, 'dest must be the absolute path of a folder on this machine');
  const m = machineOf(job);
  fs.mkdirSync(folder(id), { recursive: true });
  const archive = path.join(folder(id), 'results.tgz');
  const r = await onMachine(m, `cd ~/offload/jobs/${id} && mkdir -p results && touch missing log && tar -czf - results missing log`, { outputFile: archive, timeout: 60 * 60 * 1000 });
  if (r.code !== 0) fail(503, `could not fetch them: ${r.stderr.trim() || `${m.target} did not answer`}`);
  fs.mkdirSync(dest, { recursive: true });
  const open = await collect('tar', ['-xzf', archive, '-C', dest, '--strip-components=1', 'results']);
  if (open.code !== 0) fail(500, `could not unpack them into ${dest}: ${open.stderr.trim().split('\n').pop()}`);
  const rest = await collect('tar', ['-xzf', archive, '-C', folder(id), 'log', 'missing']);
  if (rest.code !== 0) fail(500, `could not unpack its log: ${rest.stderr.trim().split('\n').pop()}`);
  const log = path.join(folder(id), 'log');
  await fs.promises.copyFile(log, path.join(dest, `${id}.log`));
  const end = await collect('tail', ['-c', String(TAIL_BYTES), log]);
  const listed = (await collect('tar', ['-tzf', archive, 'results'])).stdout.split('\n');
  const files = listed.filter((f) => f && !f.endsWith('/')).map((f) => f.slice('results/'.length));
  const missing = fs.readFileSync(path.join(folder(id), 'missing'), 'utf8').split('\n').filter(Boolean);
  const shown = view(job);
  await forget(job, m);
  Object.assign(job, { fetchedTo: dest, fetchedAt: new Date().toISOString() });
  fs.rmSync(folder(id), { recursive: true, force: true });
  save();
  set.publish();
  return { ...shown, dest, files, missing, log: asShown(end.stdout).split('\n').slice(-41).join('\n') };
}

const forget = (job, m) => onMachine(m, `chmod -R u+w offload/jobs/${job.id}/work 2>/dev/null; rm -rf offload/jobs/${job.id}`, { timeout: 120000 });

// Results nobody fetched go after JOB_KEEP_MS, fetched jobs' records after a day.
function expire() {
  const now = Date.now();
  const gone = jobs.filter((j) => j.state === 'ended' && (j.fetchedTo !== undefined
    ? now - Date.parse(j.fetchedAt ?? j.endedAt) > COLLECTED_MS : now - Date.parse(j.endedAt) > JOB_KEEP_MS));
  if (!gone.length) return;
  for (const j of gone) {
    const m = j.fetchedTo === undefined && set.answering().find((x) => x.id === j.machineId);
    if (m) { set.log('job', j.id, 'results dropped, never fetched'); forget(j, m); }
  }
  jobs = jobs.filter((j) => !gone.includes(j));
}

// ---- what is shown ----------------------------------------------------------

// What may be wrong with a job, or null.
function trouble(j, p) {
  if (j.state === 'waiting') {
    const gone = j.template && j.machineIds.every((id) => !templatesOf(id).has(j.template) && !changingTemplates(id).has(j.template));
    return gone ? `its template ${j.template} is gone: set it up again, or cancel the job` : null;
  }
  if (j.silentSince) return `${j.target} ${set.isExcluded(j.machineId) ? 'is out of the pool and unread' : 'has not answered'} since ${new Date(j.silentSince).toTimeString().slice(0, 5)}`;
  if (j.state !== 'running') return null;
  if (p?.stalled) return p.value == null ? 'no progress read yet' : `stalled: no progress for ${span(p.stalled / 60)}`;
  if (j.run && !j.progress && j.run.quiet >= 300) return `may hang: no CPU use and no output for ${span(j.run.quiet / 60)}`;
  return null;
}

/// A job as agents and the app see it: the command and the readings stay out.
function view(j) {
  const p = j.progress && j.run && j.state !== 'waiting' ? pace(j.run.readings, j.run.used, j.progress.total) : null;
  const queued = jobs.filter((x) => x.state === 'waiting');
  return {
    id: j.id, task: j.task, state: j.state, machines: j.machines, target: j.target ?? null, machineId: j.machineId ?? null,
    template: j.template, cores: j.cores, memoryMb: j.memoryMb, gpu: j.gpu, minutes: j.minutes,
    limitS: j.limit, usedS: j.run?.used ?? 0, extended: j.extended, stopping: j.stopping === true,
    cpu: j.run?.cpu ?? null, rssMb: j.run?.rssMb ?? null, peakCpu: j.run?.peakCpu ?? null, peakRssMb: j.run?.peakRssMb ?? null,
    preparing: j.run?.preparing ?? false,
    progress: p && { value: p.value ?? 0, total: j.progress.total, perMin: p.perMin, etaMin: Number.isFinite(p.etaMin) ? p.etaMin : null },
    canExtend: j.progress != null,
    trouble: trouble(j, p),
    position: j.state === 'waiting' ? queued.indexOf(j) + 1 : null,
    why: j.state === 'waiting' ? why.get(j.id) ?? [] : [],
    outcome: j.outcome ?? null, detail: j.detail ?? null, exitCode: j.exitCode ?? null,
    submittedAt: j.submittedAt, startedAt: j.startedAt ?? null, endedAt: j.endedAt ?? null,
  };
}

/// The jobs not fetched yet: running, then waiting in their order, then ended, newest first.
export function jobViews() {
  const rank = { running: 0, starting: 1, waiting: 2, ended: 3 };
  return jobs.filter((j) => j.fetchedTo === undefined).map(view)
    .sort((a, b) => rank[a.state] - rank[b.state] || (a.state === 'ended' ? Date.parse(b.endedAt) - Date.parse(a.endedAt) : 0));
}

/// What a machine has left for jobs: from the queue's own reading, or while no job needs one
/// from the load the daemon reads anyway.
export function roomOn(m) {
  const own = planned(m);
  const fresh = own.reading && Date.now() - own.reading.at < 3 * JOB_POLL_MS;
  const load = m.load?.last1m;
  const reading = fresh ? own.reading : m.memory?.availableBytes == null ? null : {
    busy: Math.min(m.cores, load ?? 0), load1: load ?? null, availableMb: m.memory.availableBytes / 2 ** 20,
    freeMb: (m.disk?.freeBytes ?? 0) / 2 ** 20, critical: m.memory.pressure === 'critical',
  };
  const most = capacity(own);
  const r = room({ ...own, reading });
  return {
    cores: r.cores, memoryMb: r.memoryMb, blocked: r.blocked, outsideCores: r.outsideCores,
    mostCores: most.cores, mostMemoryMb: most.memoryMb,
    jobCores: own.running.reduce((n, j) => n + j.cores, 0), jobMemoryMb: own.running.reduce((n, j) => n + j.memoryMb, 0),
  };
}