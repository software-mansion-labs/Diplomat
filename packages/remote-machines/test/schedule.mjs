// What the queue decides, on made-up machines: the room left on one, which waiting job starts
// where and what may pass it, and when a job's progress earns it more time.
// Run: node test/schedule.mjs

import assert from 'node:assert/strict';
import { capacity, judge, pace, place, room } from '../src/schedule.js';

let checks = 0;
const check = (name, fn) => { fn(); checks++; console.log(`  PASS ${name}`); };

const GB = 1024;
const idle = { busy: 0.5, load1: 0.5, availableMb: 44 * GB, freeMb: 100 * GB, critical: false };
const mac = (over = {}) => ({ id: 'MAC', target: 'mac', cores: 15, totalMb: 48 * GB, running: [], reading: idle, templates: new Set(), changing: new Set(), ...over });
const mini = (over = {}) => ({ id: 'MINI', target: 'mini', cores: 4, totalMb: 8 * GB, running: [], reading: { ...idle, availableMb: 7 * GB }, templates: new Set(), changing: new Set(), ...over });
const job = (id, over = {}) => ({ id, machineIds: ['MAC'], cores: 4, memoryMb: 4 * GB, minutes: 30, gpu: false, ...over });
const on = (id, over = {}) => ({ ...job(id), minutesLeft: 30, usedCores: 0, usedMb: 0, ranS: 0, ...over });
const ids = ({ starts }) => starts.map(({ job: j, machine }) => `${j.id}@${machine.target}`);

check('a share of every machine is out of reach of a single job, and a small one still takes one', () => {
  assert.deepEqual(capacity({ cores: 15, totalMb: 48 * GB }), { cores: 13, memoryMb: 44236 });
  assert.deepEqual(capacity({ cores: 4, totalMb: 4 * GB }), { cores: 3, memoryMb: 3 * GB });
  assert.equal(capacity({ cores: 1, totalMb: 4 * GB }).cores, 1);
});

check('a job counts at what it declared until its use shows, then at that', () => {
  const at = (busy, ...running) => room(mac({ running, reading: { ...idle, busy, load1: busy } }));
  assert.equal(room(mac()).cores, 13);
  assert.equal(at(0.5, on('a', { cores: 8 })).cores, 10.3);
  // What it uses already is not kept a second time.
  assert.equal(at(8, on('a', { cores: 8, usedCores: 7.5 })).cores, 10.3);
  const settled = at(6, on('a', { cores: 8, usedCores: 1, ranS: 90 }));
  assert.deepEqual([settled.cores, settled.outsideCores, settled.kept], [12.8, 5, 0]);
  // Work of a container shows only in what the whole machine uses.
  assert.equal(at(8, on('a', { cores: 4, ranS: 600 })).cores, 10.8);
});

check('jobs are added until 90% is in use, and never so many that they could ask for over 3 times the cores', () => {
  const quiet = (n) => Array.from({ length: n }, (_, i) => on(`r${i}`, { cores: 4, memoryMb: GB, ranS: 600 }));
  const starts = (busy, n) => ids(place([job('a', { cores: 1 })], [mac({ running: quiet(n), reading: { ...idle, busy, load1: busy } })])).length;
  assert.deepEqual([13.4, 13.6].map((busy) => starts(busy, 1)), [1, 0]);
  assert.deepEqual([11, 12].map((n) => starts(1, n)), [1, 0]);
  // One that declares a little more than is left starts too, as most use less.
  const three = (busy) => ids(place([job('a', { machineIds: ['MINI'], cores: 3, memoryMb: GB })], [mini({ reading: { ...idle, busy, load1: busy, availableMb: 7 * GB } })])).length;
  assert.deepEqual([2, 2.1].map(three), [1, 0]);
});

check('memory counts at the peak of a job and a quarter more, between half of what it declared and all of it', () => {
  const left = (over) => room(mac({ running: [on('a', { memoryMb: 20 * GB, usedMb: 5 * GB, ranS: 600, ...over })], reading: { ...idle, availableMb: 30 * GB } })).memoryMb;
  const before = 48 * GB - 13 * GB - GB / 2;
  assert.equal(left({ peakMb: 5 * GB }), before - 10 * GB);
  assert.equal(left({ peakMb: 12 * GB }), before - 15 * GB);
  assert.equal(left({ peakMb: 19 * GB }), before - 20 * GB);
  assert.equal(left({ peakMb: 5 * GB, ranS: 100 }), before - 20 * GB);
});

check('jobs use no more of a machine than their share of it', () => {
  const half = (over) => room(mini({ share: 0.5, ...over }));
  assert.deepEqual(capacity({ cores: 4, totalMb: 8 * GB, share: 0.5 }), { cores: 2, memoryMb: 4 * GB });
  assert.deepEqual([half().cores, half().memoryMb], [2, 4 * GB]);
  const one = half({ running: [on('a', { cores: 2, memoryMb: GB, usedCores: 1.5, ranS: 600 })], reading: { ...idle, busy: 2, load1: 2, availableMb: 6 * GB } });
  assert.equal(one.cores, 1);
  // The rest is not theirs even while nobody uses it, and what is used elsewhere comes off it too.
  assert.equal(half({ reading: { ...idle, busy: 3.5, load1: 3.5, availableMb: 6 * GB } }).cores, 1.5);
});

check('a busy, critical or full machine takes nothing, and one not read neither', () => {
  for (const [reading, reason] of [
    [{ ...idle, busy: 15, load1: 40 }, /^needs 1 core, 0 free: 15 of 15 in use$/], [{ ...idle, critical: true }, /memory pressure is critical/],
    [{ ...idle, freeMb: 9 * GB }, /only 9 GB of its disk/], [null, /has not answered/], [{ ...idle, load1: null }, /its load cannot be read/]]) {
    const { starts, why } = place([job('a', { cores: 1 })], [mac({ reading })]);
    assert.deepEqual(starts, []);
    assert.match(why.get('a')[0].reason, reason);
  }
  // A load of threads that wait, or that a quota holds back.
  assert.deepEqual(ids(place([job('a')], [mac({ reading: { ...idle, load1: 40 } })])), ['a@mac']);
});

check('the program that uses most outside the queue is named, if it uses much', () => {
  const why = (reading, over) => place([job('a', { cores: 12 })], [mac({ reading: { ...idle, ...reading }, ...over })]).why.get('a')[0].reason;
  assert.equal(why({ busy: 9, busiest: { name: 'rustc', cores: 9 } }), 'needs 12 cores, 9.8 free: 9 of 15 in use (most: rustc, 9)');
  assert.equal(why({ busy: 9, busiest: { name: 'rustc', cores: 0.9 } }), 'needs 12 cores, 9.8 free: 9 of 15 in use');
});

check('a job starts on the best of its machines with room, and only on one it listed', () => {
  const both = { machineIds: ['MINI', 'MAC'], cores: 3, memoryMb: GB };
  assert.deepEqual(ids(place([job('a', both)], [mac(), mini()])), ['a@mac']);
  assert.deepEqual(ids(place([job('a', both)], [mac({ reading: { ...idle, busy: 15 } }), mini()])), ['a@mini']);
  assert.deepEqual(ids(place([job('a', { cores: 3 })], [mac({ reading: { ...idle, busy: 15 } }), mini()])), []);
});

check('as many start in a round as there is room for, each at what it declared', () => {
  const { starts, why } = place([job('a'), job('b'), job('c'), job('d'), job('e')], [mac()]);
  assert.deepEqual(starts.map((s) => s.job.id), ['a', 'b', 'c', 'd']);
  assert.deepEqual(why.get('e'), [{ target: 'mac', reason: 'needs 4 cores, 0 free: 0.5 of 15 in use, 16 more kept for jobs that just started' }]);
});

check('a waiting job is passed only by one that is done before it could start', () => {
  const m = mac({ running: [on('r', { cores: 8, minutesLeft: 20, usedCores: 8 })], reading: { ...idle, busy: 8, load1: 8 } });
  const big = job('big', { cores: 12 });
  assert.deepEqual(ids(place([big, job('long', { minutes: 21 }), job('short', { minutes: 20 })], [m])), ['short@mac']);
  const { why } = place([big, job('long', { minutes: 21 })], [m]);
  assert.match(why.get('big')[0].reason, /^needs 12 cores, 10.8 free: 8 of 15 in use$/);
  assert.match(why.get('long')[0].reason, /^big is ahead of it/);
  // In the order they came, the long one is first.
  assert.deepEqual(ids(place([job('long', { minutes: 21 }), big], [m])), ['long@mac']);
});

check('the machine that opens first is kept for it, the others are not', () => {
  const either = { machineIds: ['MAC', 'MINI'], memoryMb: GB };
  const both = (macLeft, miniLeft) => [mac({ running: [on('r', { cores: 12, minutesLeft: macLeft }), ...[11, 10, 10].map((cores, i) => on(`q${i}`, { cores, minutesLeft: 300, ranS: 600 }))] }), mini({ running: [on('s', { cores: 2, memoryMb: GB, minutesLeft: miniLeft })] })];
  const waiting = [job('big', { ...either, cores: 3 }), job('long', { ...either, cores: 1, minutes: 300 })];
  assert.deepEqual(ids(place(waiting, both(10, 60))), ['long@mini']);
  assert.deepEqual(ids(place(waiting, both(60, 10))), ['long@mac']);
});

check('it opens once enough of the jobs there are over, the soonest first', () => {
  const m = mac({ running: [on('late', { cores: 6, minutesLeft: 90 }), on('soon', { cores: 6, minutesLeft: 10 })] });
  const big = job('big', { cores: 7 });
  assert.deepEqual(ids(place([big, job('a', { cores: 1, minutes: 10 })], [m])), ['a@mac']);
  assert.deepEqual(ids(place([big, job('a', { cores: 1, minutes: 11 })], [m])), []);
  assert.deepEqual(ids(place([{ ...big, cores: 13 }, job('a', { cores: 1, minutes: 90 })], [m])), ['a@mac']);
});

check('work from outside the queue holds a job up, but nothing is kept idle behind it', () => {
  const m = mac({ reading: { ...idle, busy: 9, load1: 9 } });
  assert.deepEqual(ids(place([job('big', { cores: 12 }), job('small', { minutes: 600 })], [m])), ['small@mac']);
});

check('one held up by other work keeps no machine from the one after it', () => {
  const m = mac({ running: [on('r', { cores: 4, minutesLeft: 20, usedCores: 4 })], reading: { ...idle, busy: 10, load1: 10 } });
  const waiting = [job('huge', { cores: 13 }), job('big', { cores: 9 }), job('long', { cores: 1, minutes: 300 })];
  const { starts, why } = place(waiting, [m]);
  assert.deepEqual(starts, []);
  assert.match(why.get('long')[0].reason, /^big is ahead of it/);
});

check('one waiting for something else than a job keeps no machine', () => {
  const m = mac({ running: [on('r', { cores: 10, minutesLeft: 20 })], templates: new Set(['node']), changing: new Set(['node']) });
  const after = job('b', { cores: 2, minutes: 300 });
  for (const template of ['gone', 'node']) assert.deepEqual(ids(place([job('a', { template }), after], [m])), ['b@mac']);
  // Nor is a machine that takes no job the one where it starts first.
  const full = mac({ running: [on('r', { cores: 10, minutesLeft: 5 })], reading: { ...idle, freeMb: 0 } });
  const other = mini({ running: [on('s', { cores: 2, memoryMb: GB, minutesLeft: 60 })] });
  const either = { machineIds: ['MAC', 'MINI'], memoryMb: GB };
  assert.deepEqual(ids(place([job('a', { ...either, cores: 3 }), job('b', { ...either, cores: 1, minutes: 300 })], [full, other])), []);
});

check('each one that waits has a machine kept for it', () => {
  const m = mac({ running: [on('r', { cores: 11, minutesLeft: 10 })] });
  const n = mini({ running: [on('s', { cores: 2, memoryMb: GB, minutesLeft: 60 })] });
  const either = { machineIds: ['MAC', 'MINI'], memoryMb: GB };
  const waiting = [job('a', { cores: 12 }), job('b', { ...either, cores: 3 }), job('c', { ...either, cores: 1, minutes: 300 })];
  const { starts, why } = place(waiting, [m, n]);
  assert.deepEqual(starts, []);
  assert.deepEqual(why.get('c').map((w) => w.reason.slice(0, 1)), ['a', 'b']);
});

check('one job at a time has the GPU', () => {
  const render = { gpu: true, cores: 2, memoryMb: GB };
  const m = mac({ running: [on('r', { ...render, minutesLeft: 5 })] });
  const { starts, why } = place([job('a', render), job('b', { cores: 2, minutes: 5 })], [m]);
  assert.equal(why.get('a')[0].reason, 'another job has its GPU');
  assert.deepEqual(starts.map((s) => s.job.id), ['b']);
  // It opens when that one ends, not when there are cores.
  const two = mac({ running: [on('x', { cores: 1, minutesLeft: 2 }), on('r', { ...render, minutesLeft: 5 })] });
  assert.deepEqual(ids(place([job('a', render), job('b', { cores: 2, minutes: 5 })], [two])), ['b@mac']);
});

check('a template being changed, or gone, holds the jobs that start from it', () => {
  const m = mac({ templates: new Set(['node', 'rust']), changing: new Set(['node']) });
  const { starts, why } = place([job('a', { template: 'node' }), job('b', { template: 'rust' })], [m]);
  assert.deepEqual(starts.map((s) => s.job.id), ['b']);
  assert.match(why.get('a')[0].reason, /template node is being changed/);
  assert.match(place([job('c', { template: 'go' })], [m]).why.get('c')[0].reason, /template go is gone/);
});

// ---- progress ----

// One step every `every` seconds, read every minute up to `to`.
const steady = (every, to, { from = 0, value = 0 } = {}) => {
  const out = [];
  for (let t = from; t <= to; t += 60) out.push([t, value + Math.floor((t - from) / every)]);
  return out;
};
const ask = (readings, over = {}) => judge({ readings, total: 240, used: readings.at(-1)[0], limit: readings.at(-1)[0] + 300, asked: 120, most: 1440, ...over });

check('a render that moves gets about the time it still needs, not what it asks for', () => {
  const r = ask(steady(30, 3600)); // 120 of 240 after an hour
  assert.equal(r.ok, true);
  assert.equal(r.minutes, 77); // an hour to go, a quarter more and two minutes
  assert.match(r.text, /^at 120 of 240, 2 a minute, so about 1 h to go$/);
  const short = ask(steady(30, 3600), { asked: 30 });
  assert.equal(short.minutes, 30);
  assert.match(short.text, /extend it again before then$/);
  // Never less than it has.
  assert.match(ask(steady(30, 3600), { asked: 3 }).text, /^it already has 5 min left: at 120 of 240/);
});

check('one that stopped moving gets none, however well it went before', () => {
  const stuck = [...steady(30, 3600), ...[1, 2, 3, 4].map((n) => [3600 + n * 60, 120])];
  assert.deepEqual(ask(stuck), { ok: false, text: 'it is stalled: at 120 of 240 for 4 min' });
});

check('slow steps are not a stall, until two of them are overdue', () => {
  const slow = steady(1200, 7200); // one in 20 minutes
  assert.equal(pace(slow, 7200 + 2340, 240).stalled, null);
  assert.equal(pace(slow, 7200 + 2460, 240).stalled, 2460);
});

check('one that never moved, prints nothing or crawls gets none', () => {
  assert.match(ask(steady(1e9, 120)).text, /has not moved yet: at 0 of 240/);
  assert.match(judge({ readings: [], total: 5, used: 60, limit: 90, asked: 5, most: 1440 }).text, /printed no number/);
  const crawl = [...steady(30, 3600), ...steady(600, 3000, { value: 120 }).map(([t, v]) => [3660 + t, v])];
  assert.match(ask(crawl).text, /^it slowed down to 6 an hour from /);
  assert.match(ask(steady(300, 3600), { total: 100000 }).text, /^at 12 an hour it needs 8332 h 20 min more/);
});

check('one that has the time it needs gets no more', () => {
  assert.match(ask(steady(30, 3600), { limit: 3600 + 90 * 60 }).text, /^it needs no more time: .* and it has 1 h 30 min left$/);
});

console.log(`SCHEDULE OK — ${checks} checks passed`);