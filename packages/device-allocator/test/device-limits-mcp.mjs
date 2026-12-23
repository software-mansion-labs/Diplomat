// What an agent reads when a boot is held, over the real stdio MCP server and a real
// daemon on a fake pool: the refusal and its reason, await-device waiting on it, and the
// old device after a refused change-device or report-device-broken. The daemon starts over a
// lease its predecessor left mid-boot.
// Run: node test/device-limits-mcp.mjs

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import { killDaemonsUnder, onInterrupt } from './lib/interrupt.mjs';

const MCP = fileURLToPath(new URL('../src/mcp.js', import.meta.url));
const BASE = fs.mkdtempSync(path.join(os.tmpdir(), 'da-limits-mcp-'));
const file = (name) => path.join(BASE, name);
// Renamed into place: the daemon reads these while they are rewritten.
const write = (name, v) => { fs.writeFileSync(file(`${name}.tmp`), JSON.stringify(v)); fs.renameSync(file(`${name}.tmp`), file(name)); };
const ios = (id, version, state) => ({ key: `ios:${id}`, platform: 'ios', handle: id, udid: id, name: id, version, apiVersion: version, format: 'phone', state });
const load = (loadPerCore) => write('load.json', { loadPerCore, availablePct: 80, pressure: 1 });
write('fake.json', [ios('OLD', '17', 'booted'), ios('NEW', '18', 'shutdown')]);
write('config.json', { deviceLimitsFollowLoad: true });
load(0.5);
write('leases.json', { version: 1, leases: [{ ...ios('LEFT', '16', null), status: 'booting', bootedByUs: true, ownerPid: process.pid, allocatedAt: Date.now() }] });

const child = spawn(process.execPath, [MCP], {
  stdio: ['pipe', 'pipe', 'inherit'],
  env: {
    ...process.env, DA_BASE_DIR: BASE, DA_FAKE_DEVICES: file('fake.json'), DA_FAKE_LOAD: file('load.json'),
    DIPLOMAT_CONFIG: file('config.json'), DA_NO_SPAWN: '1', DA_POOL_INTERVAL_MS: '200', DA_BOOT_SETTLE_MS: '4000', DA_QUOTA: '2',
    DA_AWAIT_TIMEOUT_MS: '30000',
  },
});
onInterrupt(() => { child.kill('SIGKILL'); killDaemonsUnder(BASE); });
const pending = new Map();
readline.createInterface({ input: child.stdout }).on('line', (l) => { const m = JSON.parse(l); pending.get(m.id)?.(m); });
let id = 0;
const rpc = (method, params) => new Promise((resolve) => {
  pending.set(++id, (m) => resolve(m.result ?? m.error));
  child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
});
const call = async (name, args = {}) => (await rpc('tools/call', { name, arguments: args })).content[0].text.split('\n\n')[0];
const held = (why) => `The device pool is EXHAUSTED: this machine may not boot another device now, as ${why}. `
  + 'Do NOT create, boot or squat your own device to get around this. Call await-device to wait, then call ';
const LOADED = held('load is 12.3 per core, above 2.0');

let code = 1;
try {
  await rpc('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'test', version: '0' } });

  assert.equal(await call('request-device', { platform: 'ios', version: '18' }),
    `${held('a device booted less than 4 s ago, so its load does not show yet')}request-device again.`);
  assert.equal(await call('await-device'), 'Your request can be met now (1/2 slots in use). Call request-device again to claim one.');
  console.log('  PASS a boot the last daemon left unfinished is waited out');

  load(12.34);
  assert.equal(await call('request-device', { platform: 'ios', version: '18' }), `${LOADED}request-device again.`);
  let woke = false;
  const waited = call('await-device').then((t) => { woke = true; return t; });
  await new Promise((r) => setTimeout(r, 2500)); // past one await poll
  assert.equal(woke, false, 'BUG: await-device returned at once, which would have the agent loop');
  load(0.5);
  assert.equal(await waited, 'Your request can be met now (1/2 slots in use). Call request-device again to claim one.');
  console.log('  PASS a held request says why, and await-device blocks until the load is over');

  assert.match(await call('request-device', { platform: 'ios', version: '17' }), /^Allocated OLD /);
  load(12.34);
  assert.equal(await call('change-device', { version: '18' }), `You still hold OLD. ${LOADED}change-device again.`);
  load(0.5);
  assert.equal(await call('await-device'), 'Your request can be met now (2/2 slots in use). Call change-device again to claim one.',
    'the slot the change gives up is its own');
  load(12.34);
  assert.match(await call('report-device-broken', { reason: 'black screen' }),
    /^Reported broken; a repair was dispatched\. .*EXHAUSTED: .* then call request-device again\.$/);
  const state = JSON.parse(fs.readFileSync(file('state.json'), 'utf8'));
  assert.equal(state.devices.find((d) => d.key === 'ios:OLD').status, 'repairing');
  console.log('  PASS a refused change-device or report-device-broken says what became of the old device');
  code = 0;
} catch (e) { console.error(e); } finally {
  child.stdin.end();
  await new Promise((r) => child.once('exit', r));
  killDaemonsUnder(BASE);
  fs.rmSync(BASE, { recursive: true, force: true });
}
process.exit(code);