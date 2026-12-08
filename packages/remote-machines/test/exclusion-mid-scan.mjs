// Exclusions that land while a scan is under way, against a daemon whose own scans are
// far apart: a scan reads the settings when its turn to apply them comes, and a machine
// excluded for good is not contacted by a quick failure's retry or by a probe queued
// behind the sixteen a scan has out at once.
// Run: node test/exclusion-mid-scan.mjs

import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import { setTimeout as delay } from 'node:timers/promises';
import { sandbox } from './lib/sandbox.mjs';

const names = ['box', ...Array.from({ length: 16 }, (_, i) => `m${i}`)]; // box among a scan's first sixteen probes
const host = (n) => ({ hostname: `${n}.local`, overrides: { machine_id: `M-${n}` } });
const hosts = () => ({
  // Under its known_hosts name too, which a machine is listed under when its alias did not
  // resolve in time.
  ...Object.fromEntries(names.flatMap((n) => [[n, host(n)], [`${n}.local`, host(n)]])),
  // An exclusion entry that takes this long to resolve, and so to apply.
  lag: { resolveDelayMs: 1500 },
});
const sb = sandbox({ hosts: hosts(), sshConfig: `Host ${names.join(' ')}\n`, known: names.map((n) => `${n}.local`) });
Object.assign(process.env, sb.env, {
  RM_PROBE_INTERVAL_MS: '600000', RM_DISCOVERY_INTERVAL_MS: '600000', RM_CONFIG_POLL_MS: '100', RM_RETRY_DELAY_MS: '3000',
});
const { callDaemon, spawnDaemon } = await import('../src/ipc.js');
const settings = (obj) => fs.writeFileSync(sb.env.DIPLOMAT_CONFIG, JSON.stringify(obj));
const named = (n) => (t) => t === n || t === `${n}.local`;
const probesOf = (n) => sb.probed().filter(named(n)).length;
async function until(ok, what) {
  const deadline = Date.now() + 20000;
  while (!(await ok())) {
    assert.ok(Date.now() < deadline, what);
    await delay(20);
  }
}
const state = () => callDaemon('GET', '/state');
const excluded = (n) => async () => (await state()).excluded.some((m) => named(n)(m.target) && m.status === 'excluded');
async function letBackIn(n) {
  settings({});
  await until(async () => (await state()).machines.some((m) => named(n)(m.target)), `${n} back`);
}

let checks = 0;
const check = async (name, fn) => { await fn(); checks++; console.log(`  PASS ${name}`); };
const session = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });

try {
  await spawnDaemon(12000);
  await callDaemon('POST', '/attach', { ownerPid: session.pid });
  await state();

  await check('a scan waiting behind a slow read of the settings applies them as they stand at its turn', async () => {
    const [box, m0] = [probesOf('box'), probesOf('m0')];
    settings({ remoteMachineExclude: ['lag'] });
    await delay(800); // the watcher is resolving `lag`
    const scanning = callDaemon('POST', '/scan', {});
    await delay(200); // the scan waits behind it
    settings({ remoteMachineExclude: ['lag', 'box'] });
    await scanning;
    assert.equal(probesOf('m0'), m0 + 1, 'the scan probed the others');
    assert.equal(probesOf('box'), box);
    await letBackIn('box');
  });

  await check('a quick failure is not retried once its machine is excluded for good', async () => {
    sb.failNext('box', 1);
    const before = probesOf('box');
    const scanning = callDaemon('POST', '/scan', {});
    await until(() => probesOf('box') > before, 'the failing probe');
    await delay(300); // its failure is back; the retry waits RM_RETRY_DELAY_MS
    settings({ remoteMachineExclude: ['box'] });
    await until(excluded('box'), 'box excluded');
    await scanning;
    assert.equal(probesOf('box'), before + 1);
    await letBackIn('box');
  });

  await check('a probe queued behind the sixteen out at once is not started once its machine is excluded for good', async () => {
    const slow = hosts();
    for (const n of names) slow[n].delayMs = 2000;
    sb.setHosts(slow);
    const before = Object.fromEntries(names.map((n) => [n, probesOf(n)]));
    const scanning = callDaemon('POST', '/scan', {});
    await until(() => names.filter((n) => probesOf(n) > before[n]).length === 16, 'sixteen probes out');
    const queued = names.find((n) => probesOf(n) === before[n]);
    settings({ remoteMachineExclude: [queued] });
    await until(excluded(queued), `${queued} excluded`);
    await scanning;
    assert.equal(probesOf(queued), before[queued]);
  });

  console.log(`EXCLUSION MID-SCAN OK — ${checks} checks passed`);
} finally {
  session.kill('SIGKILL');
  sb.cleanup();
}
