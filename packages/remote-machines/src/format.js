// What agents read: the snapshot, one block per machine, best first, and jobs, a line each.

import { span } from './schedule.js';

const GB = 2 ** 30;
const gb = (b) => (b == null ? '?' : `${(b / GB).toFixed(b < 10 * GB ? 1 : 0)} GB`);

function ago(iso, now) {
  if (!iso) return 'never';
  const s = Math.max(0, Math.round((now - Date.parse(iso)) / 1000));
  return s < 120 ? `${s} s ago` : `${span(s / 60)} ago`;
}

/// The local time of day.
export const clock = (iso) => new Date(iso).toTimeString().slice(0, 5);

function hardware(m) {
  const cpu = m.cpu?.model ? `${m.cpu.model}, ${m.cores} cores${m.cpu.perfCores ? ` (${m.cpu.perfCores} performance)` : ''}` : `${m.cores} cores`;
  const gpu = m.gpus?.length ? ` · GPU ${m.gpus.map((g) => g.name + (g.vramBytes ? `, ${gb(g.vramBytes)} VRAM` : '')).join('; ')}` : '';
  return `${m.os?.name ?? '?'} ${m.os?.arch ?? ''} · ${cpu}${gpu} · ${gb(m.memory?.totalBytes)} RAM`;
}

function loadLine(m) {
  const l = m.load ?? {};
  const since = l.sinceLastScan != null ? `, ${l.sinceLastScan} since the last scan` : '';
  const perCore = m.cores && l.last5m != null ? ` (${(l.last5m / m.cores).toFixed(2)} per core over 5 min)` : '';
  const mem = m.memory?.availableBytes != null ? `${gb(m.memory.availableBytes)} RAM available` : 'RAM ?';
  const swap = m.swap?.totalBytes ? ` · swap ${gb(m.swap.usedBytes)} of ${gb(m.swap.totalBytes)} used` : '';
  const disk = m.disk ? ` · ${gb(m.disk.freeBytes)} disk free` : '';
  const gpuUse = (m.gpus ?? []).filter((g) => g.utilizationPct != null).map((g) => ` · GPU ${g.utilizationPct}% busy`).join('');
  return `load ${l.last1m} now, ${l.last5m} over 5 min${since}${perCore} · ${m.spareCores} spare cores · ${mem}${swap}${disk}${gpuUse}`;
}

function tools(m) {
  const names = Object.keys(m.tools ?? {}).map((t) => (t === 'node' && m.versions?.node ? `node ${m.versions.node}` : t));
  if (m.versions?.xcode) names.push(m.versions.xcode);
  return names.length ? names.join(', ') : 'none found';
}

// ---- jobs and templates -----------------------------------------------------

const one = (n) => String(Math.round(n * 10) / 10);
const mins = (s) => (s < 60 ? `${s} s` : span(s / 60));
const cores = (n) => `${n} ${n === 1 ? 'core' : 'cores'}`;
/// A size in MB.
export const size = (mb) => (mb < 1024 ? `${Math.round(mb)} MB` : `${one(mb / 1024)} GB`);

function jobState(j) {
  const quota = `${cores(j.cores)}, ${size(j.memoryMb)}${j.gpu ? ', the GPU' : ''}`;
  const time = `${mins(j.usedS)} of ${mins(j.limitS)}`;
  const look = j.trouble ? `LOOK: ${j.trouble}` : null;
  if (j.state === 'waiting') {
    const why = look ?? (j.why.map((w) => `${w.target}: ${w.reason}`).join('; ') || 'its machines are being read');
    return `waiting, number ${j.position} in the queue, for ${quota} and ${mins(j.limitS)}. ${why}`;
  }
  if (j.state === 'starting') return `${j.stopping ? 'being stopped' : 'starting'} on ${j.target}${look ? `, ${look}` : ''}`;
  if (j.state === 'ended') {
    const peak = j.peakCpu == null ? '' : ` It used up to ${one(j.peakCpu)} of ${cores(j.cores)} and ${size(j.peakRssMb)} of ${size(j.memoryMb)}.`;
    return `${j.outcome}${j.target ? ` on ${j.target} after ${mins(j.usedS)}` : ''}: ${j.detail}.${peak}`;
  }
  if (j.preparing) return `copying its template and inputs on ${j.target}${look ? `, ${look}` : ''}`;
  const p = j.progress;
  return [
    `${j.stopping ? 'being stopped' : 'running'} on ${j.target}, ${time}`,
    `${one(j.cpu ?? 0)} of ${cores(j.cores)}`,
    `${size(j.rssMb ?? 0)} of ${size(j.memoryMb)}`,
    ...(p ? [`at ${p.value} of ${p.total}${p.etaMin == null ? '' : `, about ${span(p.etaMin)} to go`}`] : []),
    ...(look ? [look] : []),
  ].join(', ');
}

/// One job on a line: "j-1a2b3c4d (render intro) running on mac, 12 min of 30 min, ...".
export const formatJob = (j) => `${j.id} (${j.task}) ${jobState(j)}`;

// What must not go along: secrets, and packages built for another machine.
const LEAVE = "--exclude .git --exclude node_modules --exclude .env --exclude '.env.*'";

export function formatSetup(m) {
  const { ssh, rsync } = reach(m);
  const where = m.target === 'local'
    ? `Work only in ~/${m.folder}, on this machine.`
    : `Work only in ~/${m.folder} there, through a login shell (a plain \`ssh <target> <command>\` lacks Homebrew and the other toolchains):
  ${ssh} '$SHELL -l -s' <<'EOF'
  cd ${m.folder} && ...
  EOF
  ${rsync(m.folder)}`;
  return `${m.target} is open to you until ${clock(m.until)}, as ${m.id}. ${m.existed ? 'The template is there already: change what you need.' : 'The template is empty.'}
${where}
A job gets a copy of it as its folder, at another path. What cannot be moved, like a Python venv, it can use from the template itself, as $DIPLOMAT_TEMPLATE. Leave the project's own files out: a job's inputs bring them, and only add to what is here. Install and download only: builds, tests and renders are jobs.
When it is ready, call save-template with id ${m.id}. Past ${clock(m.until)} it is deleted; extend-setup moves that.`;
}

export function formatResults(r) {
  const many = r.files.length > 20 ? ` and ${r.files.length - 20} more` : '';
  return `${formatJob(r)}
${r.files.length ? `In ${r.dest}: ${r.files.slice(0, 20).join(', ')}${many}.` : 'It left no outputs.'}${r.missing.length ? ` Nothing was kept for ${r.missing.map((p) => `"${p}"`).join(', ')}.` : ''}
Its whole log is ${r.dest}/${r.id}.log. The end of it:
${r.log}`;
}

// What a machine has for jobs, and what has it.
function roomLines(m, s, now) {
  const { room } = m;
  if (!room) return [];
  const here = s.jobs.filter((j) => j.machineId === m.id && (j.state === 'running' || j.state === 'starting'));
  const waiting = s.jobs.filter((j) => j.state === 'waiting' && j.machines.includes(m.target)).length;
  const taken = [
    ...(here.length ? [`${here.length} running (${cores(room.jobCores)}, ${size(room.jobMemoryMb)})`] : []),
    ...(waiting ? [`${waiting} waiting`] : []),
  ].join(', ');
  const now_ = room.blocked ? `none, ${room.blocked}` : `${one(room.cores)} of ${cores(room.mostCores)}, ${size(room.memoryMb)} of ${size(room.mostMemoryMb)}`;
  const templates = s.templates.filter((t) => t.machineId === m.id).map((t) => `${t.name} (${size(t.sizeMb)}, used ${ago(t.usedAt, now)})`);
  const open = s.manifests.filter((x) => x.machineId === m.id)
    .map((x) => `${x.template ?? x.task} (${Date.parse(x.until) > now ? `until ${clock(x.until)}` : 'its time ran out, due a cleanup'})`);
  return [
    `   room for jobs now: ${now_}${taken ? ` · jobs: ${taken}` : ''}`,
    `   templates: ${templates.join(', ') || 'none'}${open.length ? ` · being set up: ${open.join(', ')}` : ''}`,
  ];
}
// How to reach a machine with ssh and rsync, which reads `ssh://host:port:path` as host "ssh".
function reach(m) {
  const port = /^ssh:\/\/(.+):(\d+)$/.exec(m.target);
  const at = port ? `${m.user}@${m.hostname}` : m.target;
  return port
    ? { ssh: `ssh -p ${port[2]} ${at}`, rsync: (to) => `rsync -az ${LEAVE} -e 'ssh -p ${port[2]}' <dir>/ ${at}:${to}/` }
    : { ssh: `ssh ${at}`, rsync: (to) => `rsync -az ${LEAVE} <dir>/ ${at}:${to}/` };
}

function machine(m, now, s) {
  const lines = [
    `   ${hardware(m)}`,
    ...(m.note ? [`   NOTE from the operator: ${m.note.text}`] : []),
    `   ${loadLine(m)}`,
  ];
  if (m.target) lines.push(`   tools on the login PATH: ${tools(m)} · home ${m.home}`);
  if (m.warnings?.length) lines.push(`   WARNING: ${m.warnings.join('; ')}`);
  if (s) lines.push(...roomLines(m, s, now));
  lines.push(`   load read ${ago(m.probedAt, now)}`);
  return lines.join('\n');
}

const STATUS = {
  'auth-failed': 'SSH refused our keys',
  unreachable: 'not answering',
  untrusted: 'host key never accepted',
  'key-changed': 'host key changed since it was accepted (ask its owner before trusting it again)',
  proxied: 'behind a ProxyJump or ProxyCommand (not probed)',
  error: 'probe failed',
};

export function formatSnapshot(s, now = Date.now()) {
  if (!s?.machines) return 'The remote-machines daemon has not finished its first scan yet; call list-machines again in a few seconds.';
  const out = [];
  const local = s.local;
  out.push(local?.status === 'ok'
    ? `This machine (${local.machineName})${local.room ? ', which runs jobs too, as "local"' : ''}:\n${machine(local.room ? { ...local, target: 'local' } : local, now, local.room ? s : undefined)}`
    : `This machine: could not be read (${local?.error ?? 'not probed yet'}).`);
  out.push('');
  if (s.machines.length) {
    out.push('Machines that run jobs (submit-job), best first:');
    s.machines.forEach((m, i) => {
      const aka = m.aliases?.length ? ` (also ${m.aliases.join(', ')})` : '';
      out.push(`${i + 1}. ${m.target}${aka} - ${m.user}@${m.hostname}`);
      out.push(machine(m, now, s));
    });
  } else {
    out.push(`No remote machine is reachable right now, so run the work on this machine${local?.room ? ', as a job on "local"' : ''}.`);
  }
  const groups = {};
  let stale = 0;
  let strangers = 0;
  for (const u of s.unavailable) {
    const only = (src) => u.sources.length === 1 && u.sources[0] === src;
    // An address known_hosts alone remembers is usually a lease long since handed on.
    if (u.status === 'unreachable' && only('known-hosts')) stale++;
    // Any peer on the network picks its own mDNS name, so those are counted, never quoted.
    else if (u.status === 'untrusted' && only('mdns')) strangers++;
    else (groups[u.status] ??= []).push(u.target);
  }
  const MAX_NAMES = 8;
  const parts = Object.entries(groups).map(([status, targets]) => {
    const more = targets.length > MAX_NAMES ? ` and ${targets.length - MAX_NAMES} more` : '';
    return `${STATUS[status] ?? status}: ${targets.slice(0, MAX_NAMES).join(', ')}${more}`;
  });
  if (stale) parts.push(`${stale} old known_hosts addresses not answering`);
  if (strangers) parts.push(`${strangers} other machines advertising SSH on the network, never vetted`);
  const excluded = (s.excluded ?? []).map((m) => (m.excluded?.until ? `${m.target} (until ${clock(m.excluded.until)})` : m.target));
  if (excluded.length) parts.unshift(`taken out of the pool by the operator: ${excluded.join(', ')}`);
  const count = s.unavailable.length + excluded.length;
  if (parts.length) out.push('', `Not usable (${count}) - ${parts.join('; ')}.`);
  out.push('', `Load is re-read every ${Math.round(s.probeIntervalMs / 1000)} s; machines were last discovered ${ago(s.discoveredAt, now)}. Pass refresh: true for a fresh scan.`);
  return out.join('\n');
}
