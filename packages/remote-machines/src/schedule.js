// What the queue decides, without doing it: how much of a machine is free, which waiting job
// starts where, and whether a job may run longer than it declared (jobs.js does the rest).
//
// A machine is never planned past 100%. Jobs count at what they declared, whether they use it
// yet or not; everything else running there counts at what it was last measured to use. A
// share is kept free, so the machine still answers with every job at its limit.

const GB = 1024; // in MB
export const DISK_FLOOR_MB = 10 * GB;

/// The most that jobs can have of a machine: {cores, memoryMb}.
export function capacity({ cores, totalMb }) {
  return {
    cores: Math.max(1, cores - Math.max(1, Math.round(cores * 0.15))),
    memoryMb: Math.max(0, Math.floor(totalMb - Math.max(GB, totalMb * 0.1))),
  };
}

const sum = (list, of) => list.reduce((n, x) => n + of(x), 0);
const one = (n) => String(Math.round(n * 10) / 10);
const gb = (mb) => `${one(mb / GB)} GB`;

/// What is left of `machine` for another job: {cores, memoryMb, outsideCores, blocked}, where
/// `blocked` is why it takes no job at all, or null. `machine` is {cores, totalMb, running,
/// reading}: `running` its jobs as {cores, memoryMb, usedCores, usedMb}, `reading` the last
/// {busy, load1, availableMb, freeMb, critical, outside, busiest}, or null, `load1` null where
/// it cannot be read. `outside` is the most cores other work used over the last minute; without
/// it, what `busy` leaves after the jobs. `loadWaits`: the load counts threads that only wait,
/// so it does not tell an overload. `busiest` is {name, cores} of what uses most of them.
export function room({ cores, totalMb, running, reading }) {
  const most = capacity({ cores, totalMb });
  if (!reading) return { cores: 0, memoryMb: 0, outsideCores: null, blocked: 'it has not answered yet' };
  const outsideCores = reading.outside ?? Math.max(0, reading.busy - sum(running, (j) => j.usedCores ?? 0));
  const outsideMb = Math.max(0, totalMb - reading.availableMb - sum(running, (j) => j.usedMb ?? 0));
  const free = {
    cores: Math.max(0, Math.round((Math.min(most.cores, cores - outsideCores) - sum(running, (j) => j.cores)) * 10) / 10),
    memoryMb: Math.max(0, Math.floor(Math.min(most.memoryMb, totalMb - outsideMb - GB / 2) - sum(running, (j) => j.memoryMb))),
    outsideCores: Math.round(outsideCores * 10) / 10,
  };
  const blocked = reading.load1 == null ? 'its load cannot be read'
    : reading.load1 > cores && !reading.loadWaits ? `it is overloaded: load ${one(reading.load1)} on ${cores} cores${named(reading)}`
      : reading.critical ? 'its memory pressure is critical'
        : reading.freeMb < DISK_FLOOR_MB ? `only ${gb(reading.freeMb)} of its disk is free`
          : null;
  return { ...free, blocked };
}

const named = ({ busiest }) => (busiest?.cores >= 1 ? ` (most: ${busiest.name}, ${one(busiest.cores)})` : '');

// Why `job` cannot start on `m` now, or null.
function obstacle(job, m) {
  if (job.template && m.changing.has(job.template)) return `its template ${job.template} is being changed there`;
  if (job.template && !m.templates.has(job.template)) return `its template ${job.template} is gone from there: set it up again, or cancel the job`;
  const r = room(m);
  if (r.blocked) return r.blocked;
  if (job.cores > r.cores) {
    const jobs = sum(m.running, (j) => j.cores);
    return `needs ${job.cores} ${job.cores === 1 ? 'core' : 'cores'}, ${one(r.cores)} free: jobs have ${jobs}, other work uses ${one(r.outsideCores)} of ${m.cores}${named(m.reading)}`;
  }
  if (job.memoryMb > r.memoryMb) return `needs ${gb(job.memoryMb)} of memory, ${gb(r.memoryMb)} free`;
  if (job.gpu && m.running.some((j) => j.gpu)) return 'another job has its GPU';
  return null;
}

// Minutes until enough of `m`'s jobs have run out their time for `job` to fit, if everything
// else there stays as it is. Infinity when that is not what it waits for.
function opensIn(job, m) {
  const r = room(m);
  if (r.blocked || (job.template && (m.changing.has(job.template) || !m.templates.has(job.template)))) return Infinity;
  let { cores, memoryMb } = r;
  let gpu = m.running.filter((j) => j.gpu).length;
  for (const j of [...m.running].sort((a, b) => a.minutesLeft - b.minutesLeft)) {
    cores += j.cores;
    memoryMb += j.memoryMb;
    gpu -= j.gpu ? 1 : 0;
    if (job.cores <= cores && job.memoryMb <= memoryMb && !(job.gpu && gpu)) return j.minutesLeft;
  }
  return Infinity;
}

/// Which of `waiting` (first come first) start now, and why the rest do not:
/// {starts: [{job, machine}], why: Map of job id -> [{target, reason}]}. `machines` are the
/// ones that can take jobs, best first, as `room` reads them, with {id, target}, each running
/// job's `minutesLeft`, and the names of its `templates` and of those being set up (`changing`).
///
/// The queue is strict: a job is passed only by one that will be done before it could start
/// anyway. The machine where the passed one gets room first is kept for it. A machine takes one
/// job per round, so the next round sees what the last one does to it.
export function place(waiting, machines) {
  const starts = [];
  const why = new Map();
  const kept = new Map(); // machine id -> {job, opens}
  const taken = new Set();
  for (const job of waiting) {
    const reasons = [];
    const options = machines.filter((m) => job.machineIds.includes(m.id));
    const machine = options.find((m) => {
      const ahead = kept.get(m.id);
      const reason = obstacle(job, m)
        ?? (taken.has(m.id) ? 'another job is starting there' : null)
        ?? (ahead && job.minutes > ahead.opens ? `${ahead.job.id} is ahead of it, and this one would hold it up` : null);
      if (reason) reasons.push({ target: m.target, reason });
      return !reason;
    });
    if (machine) {
      starts.push({ job, machine });
      taken.add(machine.id);
      continue;
    }
    why.set(job.id, reasons);
    const [first] = options.filter((m) => !kept.has(m.id)).map((m) => ({ m, opens: opensIn(job, m) })).sort((a, b) => a.opens - b.opens);
    if (first && first.opens < Infinity) kept.set(first.m.id, { job, opens: first.opens });
  }
  return { starts, why };
}

// ---- progress ---------------------------------------------------------------

/// How a job's progress goes, from its readings [[seconds run, value], ...] and the `used`
/// seconds it has run: {value, movedAt, stalled, perMin, overallPerMin, etaMin}. `stalled` is
/// how many seconds it has not moved for, once that is twice what a step takes it (3 minutes at
/// least), else null. `perMin` is the recent pace: the last 10 minutes, or 4 steps if longer.
export function pace(readings, used, total) {
  if (!readings.length) return { value: null, movedAt: 0, stalled: used > 600 ? used : null, perMin: 0, overallPerMin: 0, etaMin: Infinity, steps: 0 };
  const [[t0, v0]] = readings;
  let top = v0;
  let movedAt = null;
  let steps = 0;
  for (const [t, v] of readings) if (v > top) { top = v; movedAt = t; steps++; }
  const step = steps ? (movedAt - t0) / steps : 300;
  const still = used - (movedAt ?? t0);
  const window = Math.max(600, 4 * step);
  const from = readings.findLast(([t]) => t <= used - window) ?? readings[0];
  const rate = ([t, v], to) => (to > t ? Math.max(0, ((top - v) / (to - t)) * 60) : 0);
  const perMin = rate(from, used);
  return {
    value: top, movedAt: movedAt ?? t0, steps, perMin,
    stalled: still > Math.max(180, 2 * step) ? still : null,
    overallPerMin: rate([t0, v0], used),
    etaMin: top >= total ? 0 : perMin ? (total - top) / perMin : Infinity,
  };
}

export const span = (minutes) => {
  const m = Math.max(0, Math.round(minutes));
  return m < 60 ? `${m} min` : `${Math.floor(m / 60)} h${m % 60 ? ` ${m % 60} min` : ''}`;
};
const per = (perMin) => (perMin >= 1 ? `${one(perMin)} a minute` : `${one(perMin * 60)} an hour`);

/// Whether a job may run `asked` more minutes, counted from now: {ok, minutes, text}. Only one
/// whose progress moves, at about the pace it had, and will reach its total within `most`
/// minutes may, and only for about as long as that takes.
export function judge({ readings, total, used, limit, asked, most }) {
  const p = pace(readings, used, total);
  const at = `${p.value ?? 0} of ${total}`;
  const no = (text) => ({ ok: false, text });
  if (p.value == null) return no('its progress command has printed no number yet');
  if (p.stalled) return no(`it is stalled: at ${at} for ${span(p.stalled / 60)}`);
  if (!p.steps) return no(`it has not moved yet: at ${at}`);
  if (p.steps >= 8 && p.perMin < p.overallPerMin / 4) return no(`it slowed down to ${per(p.perMin)} from ${per(p.overallPerMin)}, at ${at}`);
  if (p.etaMin > most) return no(`at ${per(p.perMin)} it needs ${span(p.etaMin)} more, at ${at}`);
  const needed = Math.ceil(p.etaMin * 1.25) + 2;
  const left = (limit - used) / 60;
  const going = `at ${at}, ${per(p.perMin)}, so about ${span(p.etaMin)} to go`;
  if (left >= needed) return no(`it needs no more time: ${going}, and it has ${span(left)} left`);
  const minutes = Math.min(asked, needed);
  if (minutes <= left) return no(`it already has ${span(left)} left: ${going}`);
  return { ok: true, minutes, text: `${going}${minutes < p.etaMin ? '. That is more than it now has, so extend it again before then' : ''}` };
}