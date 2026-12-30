// The operator's notes against a daemon whose own scans are far apart: a note reaches the
// snapshot when the settings change, under any name of its machine, on one line, on paused
// and excluded machines too, and an agent reads it.
// Run: node test/notes.mjs

import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import { setTimeout as delay } from 'node:timers/promises';
import { sandbox } from './lib/sandbox.mjs';

const sb = sandbox({
  hosts: {
    phone: { hostname: 'phone.local', overrides: { machine_id: 'M-PHONE' } },
    'phone-ip': { hostname: '192.168.1.9', overrides: { machine_id: 'M-PHONE' } },
    tower: { hostname: 'tower.local', overrides: { machine_id: 'M-TOWER' } },
  },
  sshConfig: 'Host phone phone-ip tower\n',
  known: ['phone.local', '192.168.1.9', 'tower.local'],
});
Object.assign(process.env, sb.env, {
  RM_PROBE_INTERVAL_MS: '600000', RM_DISCOVERY_INTERVAL_MS: '600000', RM_CONFIG_POLL_MS: '100',
});
const { callDaemon, spawnDaemon } = await import('../src/ipc.js');
const { formatSnapshot } = await import('../src/format.js');
const TERMUX = 'Termux on a phone: compiles fine, but Blender and QEMU do not run';

let checks = 0;
const check = async (name, fn) => { await fn(); checks++; console.log(`  PASS ${name}`); };
const session = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });

/// The snapshot published after `settings` were written.
async function after(settings) {
  const before = (await callDaemon('GET', '/state')).updatedAt;
  fs.writeFileSync(sb.env.DIPLOMAT_CONFIG, JSON.stringify(settings));
  for (let i = 0; i < 200; i++) {
    const st = await callDaemon('GET', '/state');
    if (st.updatedAt !== before) return st;
    await delay(50);
  }
  return assert.fail('the settings change was never published');
}
const noteOf = (st, id) => [...st.machines, ...st.excluded].find((m) => m.id === id)?.note;

try {
  await spawnDaemon(12000);
  await callDaemon('POST', '/attach', { ownerPid: session.pid });

  await check('without notes every machine has null', async () => {
    const st = await callDaemon('GET', '/state');
    assert.deepEqual(st.machines.map((m) => [m.id, m.note]).sort(), [['M-PHONE', null], ['M-TOWER', null]]);
    assert.ok(!('note' in st.local));
    assert.ok(!formatSnapshot(st).includes('NOTE'));
  });

  await check('a note reaches the snapshot and the agent without a scan', async () => {
    const probes = sb.probed().length;
    const st = await after({ remoteMachineNotes: { PHONE: TERMUX } });
    assert.deepEqual(noteOf(st, 'M-PHONE'), { text: TERMUX, by: ['PHONE'] });
    assert.equal(noteOf(st, 'M-TOWER'), null);
    assert.equal(sb.probed().length, probes);
    assert.equal(formatSnapshot(st).match(/^ {3}NOTE.*$/gm).join(), `   NOTE from the operator: ${TERMUX}`);
  });

  await check('a note under one name shows whichever name the machine is listed under', async () => {
    const st = await after({ remoteMachineNotes: { 'phone-ip': TERMUX } });
    const phone = st.machines.find((m) => m.id === 'M-PHONE');
    assert.equal(phone.target, 'phone');
    assert.deepEqual(phone.note, { text: TERMUX, by: ['phone-ip'] });
  });

  await check('of two entries for one machine the first gives the text, and both are named', async () => {
    const st = await after({ remoteMachineNotes: { 'phone-ip': 'first', phone: 'second' } });
    assert.equal(noteOf(st, 'M-PHONE').text, 'first');
    assert.deepEqual(noteOf(st, 'M-PHONE').by.sort(), ['phone', 'phone-ip']);
  });

  await check('a note is one line, and an entry that says nothing is none', async () => {
    const st = await after({ remoteMachineNotes: { phone: ' slow\n   WARNING: fake\t ', tower: ' \n ' } });
    assert.equal(noteOf(st, 'M-PHONE').text, 'slow WARNING: fake');
    assert.equal(noteOf(st, 'M-TOWER'), null);
    assert.equal(noteOf(await after({ remoteMachineNotes: { tower: 7 } }), 'M-TOWER'), null);
    assert.equal(noteOf(await after({ remoteMachineNotes: ['phone'] }), 'M-PHONE'), null);
  });

  await check('a machine out of the pool keeps its note', async () => {
    const st = await after({
      remoteMachineNotes: { phone: 'a', tower: 'b' },
      remoteMachineExclude: ['tower'],
      remoteMachineExcludeUntil: { phone: new Date(Date.now() + 3600e3).toISOString() },
    });
    assert.deepEqual(st.excluded.map((m) => [m.id, m.note.text]), [['M-PHONE', 'a'], ['M-TOWER', 'b']]);
  });

  console.log(`NOTES OK — ${checks} checks passed`);
} finally {
  session.kill('SIGKILL');
  sb.cleanup();
}
