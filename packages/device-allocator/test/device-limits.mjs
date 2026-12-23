// The ceiling simulators and emulators share on how many are booted, and the holds of
// deviceLimitsFollowLoad, driven through the real request/await/change/broken handlers
// (DA_EXPOSE_TEST seam, no socket bound) over a fake pool and fake load readings. A fake
// boot leaves the pool file alone, so a test flips a device to 'booted' itself.
// Run: node test/device-limits.mjs

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';

const BASE = fs.mkdtempSync(path.join(os.tmpdir(), 'da-limits-'));
const FAKE = path.join(BASE, 'fake.json');
const LOAD = path.join(BASE, 'load.json');
const CONFIG = path.join(BASE, 'config.json');
const SETTLE_MS = 400;
Object.assign(process.env, {
  DA_EXPOSE_TEST: '1', DA_BASE_DIR: BASE, DA_FAKE_DEVICES: FAKE, DA_FAKE_LOAD: LOAD, DIPLOMAT_CONFIG: CONFIG,
  DA_NO_SPAWN: '1', DA_QUOTA: '50', DA_BOOT_SETTLE_MS: String(SETTLE_MS), DA_AWAIT_TIMEOUT_MS: '15000',
});
for (const k of ['DA_MAX_LOAD_PER_CORE', 'DIPLOMAT_MIN_FREE_MEMORY_PCT', 'DIPLOMAT_MEMORY_STOP_PCT']) delete process.env[k];

const { ensureDirs } = await import('../src/state.js');
ensureDirs();
const { allocations, handleAwait, handleBroken, handleChange, handleRelease, handleRequest, refreshPool } = await import('../src/daemon.js');
const { limitSettings } = await import('../src/limits.js');
const { memoryFloors, memoryShort, takeReadings } = await import('../src/readings.js');

const ME = process.pid;
const delay = (ms) => new Promise((r) => setTimeout(r, ms));
const settled = () => delay(SETTLE_MS + 50);
const pending = (p) => Promise.race([p.then(() => false), delay(2300).then(() => true)]); // past one await poll
const limits = () => JSON.parse(fs.readFileSync(path.join(BASE, 'state.json'), 'utf8')).limits;
const ok = (m) => console.log(`ok  ${m}`);

let pool;
const writePool = () => fs.writeFileSync(FAKE, JSON.stringify(Object.values(pool)));
const setState = (id, s) => { pool[id].state = s; writePool(); };
const setConfig = (c) => fs.writeFileSync(CONFIG, JSON.stringify(c));
const setLoad = (r = {}) => fs.writeFileSync(LOAD, JSON.stringify({ loadPerCore: 0.5, availablePct: 80, pressure: 1, ...r }));
const device = (id) => {
  const [, kind, version] = /^([a-z]+)(\d+)/.exec(id);
  const platform = { ios: 'ios', tv: 'apple-tv', droid: 'android', dtv: 'android-tv' }[kind];
  const apple = kind === 'ios' || kind === 'tv';
  return {
    key: `${platform}:${id}`, platform, name: id, version, apiVersion: version, format: null, state: 'shutdown',
    ...(apple ? { handle: id, udid: id } : { avd: id, serial: null, handle: null }),
  };
};
// An empty machine with the devices `ids` (<kind><version><letter>), those in `up` booted.
async function scene(config, ids, up = [], load = {}) {
  await settled(); // past the last scene's boots
  allocations.clear();
  pool = Object.fromEntries(ids.map((id) => [id, { ...device(id), state: up.includes(id) ? 'booted' : 'shutdown' }]));
  writePool();
  setConfig(config);
  setLoad(load);
}
const ask = (platform, extra = {}) => handleRequest({ ownerPid: ME, platform, ...extra });
const got = (r) => (r.outcome === 'allocated' ? r.key.split(':')[1] : `${r.outcome}/${r.limit}: ${r.reason}`);

// 1. One ceiling over simulators and emulators, phones and TVs alike.
await scene({ deviceMaxRunning: 4 }, ['ios18a', 'ios18b', 'tv18a', 'droid34a', 'droid34b', 'dtv34a']);
assert.equal(got(await ask('ios')), 'ios18a');
assert.equal(got(await ask('android')), 'droid34a');
assert.equal(got(await ask('apple-tv')), 'tv18a');
assert.equal(got(await ask('android-tv')), 'dtv34a');
assert.deepEqual(await ask('ios'), {
  outcome: 'exhausted', quota: 50, active: 4, limit: 'running', reason: '4 of 4 devices are running',
  requirements: { platform: 'ios', format: undefined, version: 'any', source: 'any' },
});
assert.equal(got(await ask('android')), 'exhausted/running: 4 of 4 devices are running');
assert.equal(got(await ask('ios', { deviceId: 'ios18b' })), 'exhausted/running: 4 of 4 devices are running',
  'nor is a device claimed by id booted past it');
for (const [full, other] of [['android', 'ios'], ['ios', 'android']]) {
  const ids = { ios: ['ios18a', 'ios18b'], android: ['droid34a', 'droid34b'] };
  await scene({ deviceMaxRunning: 2 }, [...ids.ios, ...ids.android]);
  await ask(full);
  await ask(full);
  assert.equal(got(await ask(other)), 'exhausted/running: 2 of 2 devices are running', `BUG: ${full} left room for ${other}`);
}
ok('simulators and emulators share one ceiling');

// 2. Leasing what is booted adds no load; a device booted by hand still takes a place.
await scene({ deviceMaxRunning: 1 }, ['ios17a', 'droid34a', 'ios18a'], ['ios17a', 'droid34a']);
assert.equal(got(await ask('ios', { version: '18' })), 'exhausted/running: 2 devices are running, above the limit of 1');
assert.equal(got(await ask('ios')), 'ios17a');
assert.equal(got(await ask('android', { deviceId: 'droid34a' })), 'droid34a');
ok('a booted device is handed out past the ceiling, and one booted by hand counts toward it');

// 3. For any platform, what is booted is taken before the ceiling is asked.
await scene({ deviceMaxRunning: 1 }, ['ios18a', 'ios18b', 'droid34a'], ['droid34a']);
assert.equal(got(await ask('any')), 'droid34a');
assert.equal(got(await ask('any')), 'exhausted/running: 1 of 1 devices are running');
ok('a request for any platform takes a booted device, and boots none past the ceiling');

// 4. No agent is sent off to create a device that could not be booted.
await scene({ deviceMaxRunning: 1 }, ['ios18a'], ['ios18a']);
for (const [platform, version] of [['ios', '26'], ['android', 'any'], ['any', '26']]) {
  assert.equal(got(await ask(platform, { version })), 'exhausted/running: 1 of 1 devices are running', platform);
}
setConfig({ deviceMaxRunning: 2 });
assert.equal((await ask('android')).outcome, 'needs-create');
ok('needs-create waits for room too');

// 5. A device in repair counts while it is booted, and await-device waits on what the
//    replacement was refused on: the quota has room throughout.
await scene({ deviceMaxRunning: 1 }, ['ios18a', 'ios18b'], ['ios18a']);
assert.equal(got(await ask('ios')), 'ios18a');
assert.equal(got(await handleBroken({ ownerPid: ME, deviceId: 'ios18a', reason: 'black screen' })),
  'exhausted/running: 1 of 1 devices are running');
assert.equal(allocations.get('ios:ios18a').status, 'repairing');
{
  const waited = handleAwait({ ownerPid: ME });
  assert.equal(await pending(waited), true, 'BUG: await-device returned while the ceiling was still reached');
  setState('ios18a', 'shutdown'); // the repair has it off
  await refreshPool();
  const { outcome, retry } = await waited;
  assert.deepEqual({ outcome, retry }, { outcome: 'slot-available', retry: 'request-device' });
}
assert.equal(got(await ask('ios')), 'ios18b');
ok('a booted device in repair counts, and await-device waits on the ceiling');

// 6. change-device at the ceiling: a device that is shut down leaves its place to the new one.
for (const [to, id] of [[{ version: '18' }, 'ios18a'], [{ platform: 'android', version: 'any' }, 'droid34a']]) {
  await scene({ deviceMaxRunning: 1 }, ['ios17a', 'ios18a', 'droid34a']);
  assert.equal(got(await ask('ios', { version: '17' })), 'ios17a');
  setState('ios17a', 'booted');
  assert.equal(got(await handleChange({ ownerPid: ME, ...to })), id);
  assert.deepEqual([...allocations.values()].map((a) => a.name), [id]);
}
await scene({ deviceMaxRunning: 1 }, ['ios17b', 'ios18a'], ['ios17b']); // booted by hand: it stays up
assert.equal(got(await ask('ios', { version: '17' })), 'ios17b');
assert.equal(got(await handleChange({ ownerPid: ME, version: '18' })), 'exhausted/running: 1 of 1 devices are running');
setConfig({});
assert.equal(got(await handleChange({ ownerPid: ME, version: '18' })), 'ios18a');
assert.equal(got(await Promise.race([ask('ios', { version: '17' }), delay(3000).then(() => ({ outcome: 'stopping' }))])), 'ios17b',
  'BUG: a device booted by hand was shut down by the change');
ok('change-device works at the ceiling, unless the old device stays up');

// 7. deviceLimitsFollowLoad: one boot at a time on the whole machine, then a settle window.
const FOLLOW = { deviceLimitsFollowLoad: true };
await scene(FOLLOW, ['ios18a', 'droid34a', 'droid34b'], ['droid34b']);
assert.equal(got(await ask('ios')), 'ios18a');
allocations.get('ios:ios18a').status = 'booting';
assert.equal(got(await ask('android', { deviceId: 'droid34a' })),
  'exhausted/boot: another device is booting, and they boot one at a time');
allocations.get('ios:ios18a').status = 'ready';
assert.equal(got(await ask('android', { deviceId: 'droid34a' })),
  'exhausted/settle: a device booted less than 1 s ago, so its load does not show yet');
await settled();
assert.equal(got(await ask('android')), 'droid34b');
assert.equal(got(await ask('android')), 'droid34a', 'handing out a booted device is no boot to wait out');
await scene(FOLLOW, ['ios18a', 'ios18b', 'droid34a']);
const three = await Promise.all([ask('ios'), ask('ios'), ask('android')]);
assert.deepEqual(three.map((r) => r.outcome), ['allocated', 'exhausted', 'exhausted'], 'BUG: requests at once boot at once');
ok('one boot at a time, simulator or emulator, and the next only once the last has settled');

// 8. Load holds a boot, and await-device wakes when it drops.
await scene(FOLLOW, ['ios18a', 'ios18b'], ['ios18a'], { loadPerCore: 12.34 });
assert.equal(got(await ask('ios')), 'ios18a', 'a booted device is handed out at any load');
assert.equal(got(await ask('ios')), 'exhausted/load: load is 12.3 per core, above 2.0');
{
  const waited = handleAwait({ ownerPid: ME });
  assert.equal(await pending(waited), true, 'BUG: await-device returned under the load');
  assert.ok(allocations.has('ios:ios18a'), 'what runs keeps running');
  setLoad({ loadPerCore: 2 });
  await refreshPool();
  assert.equal((await waited).outcome, 'slot-available');
}
assert.equal(got(await ask('ios')), 'ios18b');
ok('load above the threshold holds the next boot, and await-device wakes once it is over');

// 9. So does short memory, by the rule automatic agents start by.
await scene(FOLLOW, ['ios18a', 'ios18b'], ['ios18a'], { pressure: 2 });
const boot18b = async () => got(await ask('ios', { deviceId: 'ios18b' }));
assert.equal(await boot18b(), 'exhausted/memory: macOS reports warning memory pressure (80% of memory available)');
setLoad({ availablePct: 19 });
assert.equal(await boot18b(), 'exhausted/memory: 19% of memory available, under the 20% floor');
setConfig({ ...FOLLOW, minFreeMemoryPct: 15 });
assert.equal(await boot18b(), 'ios18b', "the operator's own floor replaces the default");
assert.deepEqual(memoryFloors({}, {}), { floor: 20, stop: 5 }, "the defaults are diplomat-core's");
assert.deepEqual(memoryFloors({}, { minFreeMemoryPct: 91, memoryStopPct: true }), { floor: 20, stop: 5 });
assert.deepEqual(memoryFloors({}, { minFreeMemoryPct: 12.5, memoryStopPct: 50 }), { floor: 13, stop: 13 });
assert.deepEqual(memoryFloors({ DIPLOMAT_MIN_FREE_MEMORY_PCT: '0' }, { minFreeMemoryPct: 30 }), { floor: 0, stop: 5 });
assert.equal(memoryShort({ availablePct: 1, pressure: 4 }, { floor: 0, stop: 0 }), null, 'floors of 0 hold nothing');
assert.equal(memoryShort({ availablePct: 4 }, { floor: 0, stop: 5 }), '4% of memory available, under the 5% floor');
assert.equal(memoryShort({ availablePct: 50, pressure: 4 }, { floor: 0, stop: 5 }),
  'macOS reports critical memory pressure (50% of memory available)');
delete process.env.DA_FAKE_LOAD;
process.env.DIPLOMAT_MIN_FREE_MEMORY_PCT = '101';
const live = await takeReadings();
assert.ok(live.loadPerCore >= 0 && live.loadPerCore < 1000, `this machine's load: ${live.loadPerCore}`);
assert.match(live.memoryShort, /\d+% of memory available/, 'this machine reads as short of a 101% floor');
delete process.env.DIPLOMAT_MIN_FREE_MEMORY_PCT;
process.env.DA_FAKE_LOAD = LOAD;
ok('short memory holds the next boot');

// 10. With nothing booted a boot is allowed at any load, and only one.
await scene(FOLLOW, ['ios18a', 'droid34a'], [], { loadPerCore: 50, pressure: 4 });
await refreshPool();
assert.deepEqual(limits(), {
  followLoad: true, max: 5, effective: 1, running: 0, held: 'load is 50.0 per core, above 2.0', loadPerCore: 50,
});
assert.equal(got(await ask('ios')), 'ios18a');
await settled();
assert.equal(got(await ask('android')), 'exhausted/load: load is 50.0 per core, above 2.0');
ok('with nothing booted, one boot is always allowed');

// 11. A change the load holds keeps the old device, which nobody else is handed meanwhile.
await scene(FOLLOW, ['ios17a', 'ios18a']);
assert.equal(got(await ask('ios', { version: '17' })), 'ios17a');
setState('ios17a', 'booted');
await settled();
setLoad({ loadPerCore: 3 });
{
  const [changed, other] = await Promise.all([
    handleChange({ ownerPid: ME, version: '18' }),
    handleRequest({ ownerPid: process.ppid, platform: 'ios' }),
  ]);
  assert.equal(got(changed), 'exhausted/load: load is 3.0 per core, above 2.0');
  assert.equal(got(other), 'exhausted/load: load is 3.0 per core, above 2.0', 'BUG: handed the device being changed');
  assert.equal(changed.keptDevice, 'ios17a');
  assert.equal(allocations.get('ios:ios17a').ownerPid, ME);
  setLoad();
  await refreshPool();
  assert.equal((await handleAwait({ ownerPid: ME })).retry, 'change-device');
}
assert.equal(got(await handleChange({ ownerPid: ME, version: '18' })), 'ios18a');
ok('a refused change-device keeps the old device, and await-device sends the agent back to it');

// 12. Vega and remote devices are neither counted nor held.
await scene({ ...FOLLOW, deviceMaxRunning: 2 }, ['droid34a', 'ios18a'], ['ios18a'], { loadPerCore: 9 });
assert.equal((await ask('vega')).outcome, 'needs-create', 'a vega device is created at any load');
assert.equal(got(await ask('vega', { deviceId: 'stick' })), 'stick');
setState('ios18a', 'shutdown');
assert.equal(got(await ask('ios')), 'ios18a', 'a vega device alone is nothing booted');
allocations.delete('ios:ios18a');
setState('ios18a', 'booted');
await settled();
allocations.set('remote:pixel', { key: 'remote:pixel', platform: 'android', source: 'remote', status: 'ready', ownerPid: ME });
await refreshPool();
assert.deepEqual(limits(), {
  followLoad: true, max: 2, effective: 1, running: 1, held: 'load is 9.0 per core, above 2.0', loadPerCore: 9,
});
setLoad();
assert.equal(got(await ask('android')), 'droid34a');
ok('vega and remote devices are outside the limits');

// 13. Off, the default: five in all at any load, all at once.
const six = [1, 2, 3].flatMap((n) => [`ios18${n}`, `droid34${n}`]);
await scene({}, six, [], { loadPerCore: 99, availablePct: 1, pressure: 4 });
const burst = await Promise.all(six.map((id) => ask(id.startsWith('ios') ? 'ios' : 'android')));
assert.deepEqual(burst.map((r) => r.outcome), [...Array(5).fill('allocated'), 'exhausted']);
await refreshPool();
assert.deepEqual(limits(), { followLoad: false, max: 5, effective: 5, running: 5, held: null, loadPerCore: 99 });
ok('switched off, load and memory hold nothing');

// 14. Anything but a whole number from 1 to 10, or true, is the default.
for (const junk of [0, 11, -1, 2.5, '3', true, null, [2]]) {
  assert.deepEqual(
    limitSettings({ deviceMaxRunning: junk, deviceLimitsFollowLoad: junk === true ? 1 : junk }),
    { followLoad: false, max: 5 }, `junk: ${JSON.stringify(junk)}`);
}
for (const max of [1, 10]) {
  assert.deepEqual(limitSettings({ deviceMaxRunning: max, deviceLimitsFollowLoad: true }), { followLoad: true, max });
}
ok('a malformed setting reads as its default');

// 15. A device being shut down gives up its place at once.
await scene({ deviceMaxRunning: 1 }, ['ios17a', 'ios18a']);
assert.equal(got(await ask('ios', { version: '17' })), 'ios17a');
setState('ios17a', 'booted');
await handleRelease({ ownerPid: ME });
assert.equal(got(await ask('ios', { version: '18' })), 'ios18a');
ok('a device on its way down takes no place');

fs.rmSync(BASE, { recursive: true, force: true });
process.exit(0);