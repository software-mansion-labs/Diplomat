// What the queue decides, without doing it: how much of a machine is free, which waiting job
// starts where, and whether a job may run longer than it declared (jobs.js does the rest).
//
// A machine gets jobs until 90% of its cores are in use. Most jobs use less than they declare,
// so it goes by what is used, and by what a job declared only until that shows. Jobs that later
// use more at once are slowed down together; memory cannot be shared like that, so there more
// is kept.

const GB = 1024; // in MB
export const DISK_FLOOR_MB = 10 * GB;
const FULL = 0.9;
const ASKED_MOST = 1.5; // times its cores: what a machine's jobs declare together at most
const SETTLED_S = 90; // a job's use is known after this long

/// The most that jobs can have of a machine: {cores, memoryMb}. `share` is the part of it they
/// may have.
export function capacity({ cores, totalMb, share = 1 }) {
  return {
    cores: Math.max(1, Math.min(cores - Math.max(1, Math.round(cores * 0.15)), Math.floor(cores * share))),
    memoryMb: Math.max(0, Math.floor(Math.min(totalMb - Math.max(GB, totalMb * 0.1), totalMb * share))),
  };
}
const sum = (list, of) => list.reduce((n, x) => n + of(x), 0);
const one = (n) => String(Math.round(n * 10) / 10);
const gb = (mb) => `${one(mb / GB)} GB`;
const between = (least, v, most) => Math.min(Math.max(least, v), most);

// What a running job counts at. Its cores are what it uses, once it ran long enough to show
// that; its memory never less than half of what it declared, as builds need most at their end.
const coresOf = (j) => (j.ranS < SETTLED_S ? j.cores : Math.min(j.cores, j.usedCores ?? 0));
const memoryOf = (j) => (j.ranS < 2 * SETTLED_S ? j.memoryMb : between(j.memoryMb / 2, (j.peakMb ?? 0) * 1.25, j.memoryMb));

/// What is left of `machine` for another job: {cores, memoryMb, inUse, kept, outsideCores,
/// blocked}, where `inUse` is the cores all its work uses, `kept` those kept for jobs that just
/// started, and `blocked` why it takes no job at all, or null. `machine` is {cores, totalMb,
/// running, reading, share}: `running` its jobs as {cores, memoryMb, usedCores, peakMb, usedMb,
/// ranS}, `reading` the last {busy, load1, loadWaits, availableMb, freeMb, critical, busiest},
/// or null, `load1` null where it cannot be read. `loadWaits`: the load counts threads that only
/// wait, so it does not tell an overload. `busiest` is {name, cores} of what uses most outside
/// the queue. `share` is the part of the machine jobs may have, where that is not all of it.
export function room({ cores, totalMb, running, reading, share = 1 }) {
  const most = capacity({ cores, totalMb, share });
  if (!reading) return { cores: 0, memoryMb: 0, inUse: null, kept: 0, outsideCores: null, blocked: 'it has not answered yet' };
  const inUse = Math.min(cores, reading.busy);
  const kept = sum(running, (j) => Math.max(0, coresOf(j) - (j.usedCores ?? 0)));
  const outsideMb = Math.max(0, totalMb - reading.availableMb - sum(running, (j) => j.usedMb ?? 0));
  const left = {
    cores: inUse + kept > cores * FULL ? 0 : Math.min(
      most.cores,
      cores - inUse - kept,
      cores * share * ASKED_MOST - sum(running, (j) => j.cores),
      cores * share - sum(running, coresOf),
    ),
    memoryMb: Math.min(most.memoryMb, totalMb - outsideMb - GB / 2) - sum(running, memoryOf),
  };
  const blocked = reading.load1 == null ? 'its load cannot be read'
    : reading.load1 > cores && !reading.loadWaits ? `it is overloaded: load ${one(reading.load1)} on ${cores} cores${named(reading)}`
      : reading.critical ? 'its memory pressure is critical'
        : reading.freeMb < DISK_FLOOR_MB ? `only ${gb(reading.freeMb)} of its disk is free`
          : null;
  return {
    cores: Math.max(0, Math.round(left.cores * 10) / 10), memoryMb: Math.max(0, Math.floor(left.memoryMb)),
    inUse: Math.round(inUse * 10) / 10, kept: Math.round(kept * 10) / 10,
    outsideCores: Math.round(Math.max(0, inUse - sum(running, (j) => j.usedCores ?? 0)) * 10) / 10,
    blocked,
  };
}

const named = ({ busiest }) => (busiest?.cores >= 1 ? ` (most: ${busiest.name}, ${one(busiest.cores)})` : '');

// Why `job` cannot start on `m` now, or null.
function obstacle(job, m) {
  if (job.template && m.changing.has(job.template)) return `its template ${job.template} is being changed there`;
  if (job.template && !m.templates.has(job.template)) return `its template ${job.template} is gone from there: set it up again, or cancel the job`;
  const r = room(m);
  if (r.blocked) return r.blocked;
  if (job.cores > r.cores) {
    const kept = r.kept ? `, ${one(r.kept)} more kept for jobs that just started` : '';
    return `needs ${job.cores} ${job.cores === 1 ? 'core' : 'cores'}, ${one(r.cores)} free: ${one(r.inUse)} of ${m.cores} in use${named(m.reading)}${kept}`;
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
    cores += coresOf(j);
    memoryMb += memoryOf(j);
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
/// anyway. The machine where the passed one gets room first is kept for it.
export function place(waiting, all) {
  const machines = all.map((m) => ({ ...m }));
  const starts = [];
  const why = new Map();
  const kept = new Map(); // machine id -> {job, opens}
  for (const job of waiting) {
    const reasons = [];
    const options = machines.filter((m) => job.machineIds.includes(m.id));
    const machine = options.find((m) => {
      const ahead = kept.get(m.id);
      const reason = obstacle(job, m)
        ?? (ahead && job.minutes > ahead.opens ? `${ahead.job.id} is ahead of it, and this one would hold it up` : null);
      if (reason) reasons.push({ target: m.target, reason });
      return !reason;
    });
    if (machine) {
      starts.push({ job, machine });
      machine.running = [...machine.running, { ...job, ranS: 0, minutesLeft: job.minutes }];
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