// What agents declare on machines, against a real daemon with fake hosts: a manifest is
// checked, shown to other agents, updated and ended; once its time is up its cleanup is
// offered, handed to one caller only and offered again later if nothing came of it; a machine
// that does not answer is left until it does; manifests survive a restart and keep the
// daemon alive.
// Run: node test/manifests.mjs

import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { sandbox } from './lib/sandbox.mjs';

const host = (hostname, id) => ({ hostname, overrides: { machine_id: id } });
const HOSTS = {
  tower: host('tower.local', 'M-TOWER'),
  'tower-ip': host('192.168.1.9', 'M-TOWER'),
  mini: host('mini.local', 'M-MINI'),
};
const sb = sandbox({
  hosts: { ...HOSTS, down: { hostname: 'down.local', behavior: 'refused' } },
  sshConfig: 'Host tower tower-ip mini down\n',
  known: ['tower.local', '192.168.1.9', 'mini.local', 'down.local'],
});
const RETRY_MS = 1500;
Object.assign(process.env, sb.env, {
  RM_PROBE_INTERVAL_MS: '200', RM_RETRY_DELAY_MS: '10', RM_CONFIG_POLL_MS: '50',
  RM_CLIENT_CHECK_MS: '100', RM_IDLE_EXIT_MS: '600', RM_CLEANUP_RETRY_MS: String(RETRY_MS),
});
const { callDaemon, daemonHealth, spawnDaemon } = await import('../src/ipc.js');
const { formatSnapshot } = await import('../src/format.js');
const FILE = path.join(sb.env.RM_BASE_DIR, 'manifests.json');

let checks = 0;
const check = async (name, fn) => { await fn(); checks++; console.log(`  PASS ${name}`); };
let session = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });

const post = (route, body) => callDaemon('POST', `/manifest/${route}`, body);
const declare = (over = {}) => post('declare', { machine: 'tower', task: 'build argent', owns: ['offload/argent'], minutes: 30, ...over });
const refused = (promise, statusCode, message) => assert.rejects(promise, (e) => {
  assert.deepEqual([e.statusCode, message.test(e.message)], [statusCode, true], e.message);
  return true;
});
const state = () => callDaemon('GET', '/state');
const minutesLeft = (m) => (Date.parse(m.until) - Date.now()) / 60000;
async function until(ok, what, ms = 8000) {
  for (const end = Date.now() + ms; Date.now() < end; await delay(30)) {
    const got = await ok();
    if (got) return got;
  }
  return assert.fail(`never happened: ${what}`);
}
const offered = async () => (await state()).cleanups.map((c) => c.id);
/// Rewrites the stored manifests as `change` leaves each, with the daemon down for it: time
/// that passed while it was not running.
async function meanwhile(change) {
  const { pid } = await daemonHealth();
  process.kill(pid, 'SIGTERM');
  await until(async () => !(await daemonHealth(300)), 'the daemon stops');
  const kept = JSON.parse(fs.readFileSync(FILE, 'utf8'));
  fs.writeFileSync(FILE, JSON.stringify({ ...kept, manifests: kept.manifests.map((m) => ({ ...m, ...change(m) })) }));
  await spawnDaemon(12000);
  await callDaemon('POST', '/attach', { ownerPid: session.pid });
}
const past = (minutes) => new Date(Date.now() - minutes * 60000).toISOString();

try {
  await spawnDaemon(12000);
  await callDaemon('POST', '/attach', { ownerPid: session.pid });

  await check('a declared use is recorded under its machine, whichever name the agent gave', async () => {
    const m = await declare({ machine: ' TOWER-IP ', task: ' build\n argent ', owns: ['offload/argent', 'container  pg', 'offload/argent'] });
    assert.match(m.id, /^m-[0-9a-f]{8}$/);
    assert.deepEqual([m.machineId, m.target, m.task, m.owns], ['M-TOWER', 'tower', 'build argent', ['offload/argent', 'container pg']]);
    assert.ok(Math.abs(minutesLeft(m) - 30) < 0.2, m.until);
    const st = await state();
    assert.deepEqual(st.manifests, [{ ...m, overdue: false }]);
    assert.deepEqual(st.cleanups, []);
    const blocks = formatSnapshot(st).split(/^\d\. /m);
    const [mini, tower] = ['mini', 'tower'].map((t) => blocks.find((b) => b.startsWith(t)));
    const at = new Date(m.until).toTimeString().slice(0, 5);
    assert.ok(tower.includes(`   in use by an agent: ${m.id} until ${at}, build argent: offload/argent; container pg\n`), tower);
    assert.ok(!mini.includes('in use'), mini);
    await post('end', { id: m.id });
  });

  await check('a use that could not be cleaned up is refused, and nothing is recorded', async () => {
    await refused(declare({ machine: 'down' }), 404, /no usable machine is called "down"; usable: (mini, tower|tower, mini)$/);
    await refused(declare({ machine: undefined }), 404, /no usable machine/);
    await refused(declare({ task: ' ' }), 400, /task is required/);
    for (const owns of [undefined, [], 'offload/argent', ['offload/argent', ' '], [7]]) await refused(declare({ owns }), 400, /owns must list/);
    for (const minutes of [undefined, 0, -5, 1441, '30', null]) await refused(declare({ minutes }), 400, /minutes must be a number from 1 to 1440/);
    assert.deepEqual((await state()).manifests, []);
  });

  await check('an update moves the end, adds to the list, or both', async () => {
    const { id } = await declare();
    assert.ok(Math.abs(minutesLeft(await post('update', { id, minutes: 90 })) - 90) < 0.2);
    const added = await post('update', { id, owns: ['container pg', 'offload/argent'] });
    assert.deepEqual(added.owns, ['offload/argent', 'container pg']);
    assert.ok(Math.abs(minutesLeft(added) - 90) < 0.2);
    await refused(post('update', { id }), 400, /give minutes, owns, or both/);
    await refused(post('update', { id: 'm-nope', minutes: 5 }), 404, /no open manifest m-nope/);
    await post('end', { id });
    await refused(post('update', { id, minutes: 5 }), 404, /no open manifest/);
    await refused(post('end', { id }), 404, /no open manifest/);
  });

  let left;
  await check('a cleanup is offered once the time is up, not before, and withdrawn by an update', async () => {
    left = await declare({ owns: ['offload/argent', 'container pg'] });
    await refused(post('clean', { id: left.id }), 409, /not due a cleanup/);
    await meanwhile(() => ({ until: past(1) }));
    assert.deepEqual(await offered(), [left.id]);
    assert.equal((await state()).manifests[0].overdue, true);
    await post('update', { id: left.id, minutes: 5 });
    assert.deepEqual(await offered(), []);
    await meanwhile(() => ({ until: past(1) }));
    assert.deepEqual(await offered(), [left.id]);
  });

  await check('it goes to one caller, told what to remove and what others there still use', async () => {
    const other = await declare({ machine: 'tower-ip', task: 'render', owns: ['offload/render'] });
    const elsewhere = await declare({ machine: 'mini', task: 'lint', owns: ['offload/lint'] });
    assert.deepEqual((await state()).cleanups, [{ id: left.id, label: 'Cleanup · build argent on tower', attempt: 1 }]);
    const taken = await Promise.allSettled([1, 2, 3].map(() => post('clean', { id: left.id })));
    assert.deepEqual(taken.map((r) => r.status).sort(), ['fulfilled', 'rejected', 'rejected'], 'one caller gets it');
    const { prompt, cleanups } = taken.find((r) => r.status === 'fulfilled').value;
    assert.equal(cleanups, 1);
    const [remove, leave] = prompt.split('Other agents are using these');
    assert.match(remove, /`ssh tower`/);
    assert.match(remove, /\n- offload\/argent\n- container pg\n/);
    assert.match(leave, /\n- offload\/render\n/);
    assert.ok(!prompt.includes('offload/lint'));
    for (const m of [other, elsewhere]) await post('end', { id: m.id });
  });

  await check('a started cleanup shuts out updates, and is offered again when nothing came of it', async () => {
    assert.deepEqual(await offered(), []);
    await refused(post('update', { id: left.id, minutes: 5 }), 409, /a cleanup agent is removing/);
    await until(async () => (await offered()).length, 'the second offer');
    assert.equal((await state()).cleanups[0].attempt, 2);
    // Each further one waits twice as long.
    assert.ok(!(await post('clean', { id: left.id })).prompt.includes('Other agents'));
    await delay(RETRY_MS * 1.3);
    assert.deepEqual(await offered(), []);
    await until(async () => (await offered()).length, 'the third offer');
  });

  await check('a machine that is down or out of the pool is cleaned up once it is back', async () => {
    sb.setHosts({ mini: HOSTS.mini });
    await until(async () => !(await offered()).length, 'the offer goes with the machine');
    await refused(post('clean', { id: left.id }), 409, /not due a cleanup/);
    assert.equal((await state()).manifests.length, 1);
    sb.setHosts(HOSTS);
    await until(async () => (await offered()).length, 'the offer comes back');
    fs.writeFileSync(sb.env.DIPLOMAT_CONFIG, JSON.stringify({ remoteMachineExclude: ['tower'] }));
    await until(async () => !(await offered()).length, 'the offer goes with the exclusion');
    fs.writeFileSync(sb.env.DIPLOMAT_CONFIG, '{}');
    await until(async () => (await offered()).length, 'the offer comes back');
  });

  await check('the command in the prompt ends the manifest', async () => {
    const command = (await post('clean', { id: left.id })).prompt.split('\n').find((l) => l.startsWith('curl '));
    assert.equal(JSON.parse(execFileSync('sh', ['-c', command], { encoding: 'utf8' })).id, left.id);
    const st = await state();
    assert.deepEqual([st.manifests, st.cleanups], [[], []]);
  });

  await check('one no cleanup ends is dropped a week past its time', async () => {
    const old = await declare({ task: 'old' });
    const recent = await declare({ task: 'recent' });
    await meanwhile((m) => ({ until: past((m.id === old.id ? 7.01 : 6.99) * 24 * 60) }));
    assert.deepEqual((await state()).manifests.map((m) => m.id), [recent.id]);
    assert.deepEqual(JSON.parse(fs.readFileSync(FILE, 'utf8')).manifests.map((m) => m.id), [recent.id]);
  });

  await check('an open manifest keeps the daemon alive without a session, and the last one lets it go', async () => {
    session.kill('SIGKILL');
    session = null;
    await delay(1500);
    const [{ id }] = (await state()).manifests;
    await post('end', { id });
    await until(async () => !(await daemonHealth(300)), 'the daemon exits');
  });

  console.log(`MANIFESTS OK — ${checks} checks passed`);
} finally {
  session?.kill('SIGKILL');
  sb.cleanup();
}
