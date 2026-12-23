// Drives the real stdio MCP server (src/mcp.js) over JSON-RPC, the same way
// Claude Code does, against a fake device pool. Proves: the handshake carries
// the coercive `instructions`, request-device is advertised with the alwaysLoad
// meta, a tools/call actually allocates a device through the daemon, starting
// that daemon leaves the server holding none of its fds, a broken report says whether it
// was taken even with no replacement, and a daemon that cannot start fails the call at
// once with its reason.
// Run: node test/mcp-protocol.mjs

import { spawn, execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import { killDaemonsUnder, onInterrupt } from './lib/interrupt.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const MCP = path.join(__dirname, '..', 'src', 'mcp.js');

const BASE = fs.mkdtempSync(path.join(os.tmpdir(), 'da-mtest-'));
const FAKE = path.join(BASE, 'fake.json');
fs.writeFileSync(FAKE, JSON.stringify([
  { key: 'ios:UDID-1', platform: 'ios', handle: 'UDID-1', udid: 'UDID-1', name: 'iPhone 16', version: '18.5', apiVersion: '18', format: 'phone', state: 'booted' },
]));

// A stdio MCP server on its own BASE_DIR, driven over JSON-RPC.
function connect(base, env = {}) {
  const child = spawn(process.execPath, [MCP], {
    stdio: ['pipe', 'pipe', 'inherit'],
    env: { ...process.env, DA_BASE_DIR: base, DA_FAKE_DEVICES: FAKE, DA_NO_SPAWN: '1', ...env },
  });
  onInterrupt(() => { child.kill('SIGKILL'); killDaemonsUnder(base); });
  const pending = new Map();
  let buf = '';
  child.stdout.on('data', (chunk) => {
    buf += chunk.toString();
    let nl;
    while ((nl = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (!line) continue;
      let msg; try { msg = JSON.parse(line); } catch { continue; }
      if (msg.id != null && pending.has(msg.id)) { pending.get(msg.id)(msg); pending.delete(msg.id); }
    }
  });
  let nextId = 1;
  const rpc = (method, params) => {
    const id = nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { if (pending.has(id)) { pending.delete(id); reject(new Error(`timeout: ${method}`)); } }, 15000);
      pending.set(id, (m) => { clearTimeout(timer); (m.error ? reject(new Error(JSON.stringify(m.error))) : resolve(m.result)); });
      child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
    });
  };
  const notify = (method, params) => { child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', method, params })}\n`); };
  return { child, rpc, notify };
}
const INIT = { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'test', version: '0' } };

const { child, rpc, notify } = connect(BASE);

// Paths a process holds open.
function openFiles(pid) {
  if (process.platform === 'linux') {
    const dir = `/proc/${pid}/fd`;
    return fs.readdirSync(dir).map((fd) => { try { return fs.readlinkSync(path.join(dir, fd)); } catch { return ''; } });
  }
  return execFileSync('lsof', ['-p', String(pid), '-Fn'], { encoding: 'utf8' })
    .split('\n').filter((l) => l.startsWith('n')).map((l) => l.slice(1));
}

let ok = 0;
const pass = (m) => { ok++; console.log(`  PASS ${m}`); };

try {
  const init = await rpc('initialize', INIT);
  assert.ok(/MANDATORY|MUST/.test(init.instructions || ''), 'handshake instructions missing the coercion');
  pass('initialize handshake carries the coercive instructions');

  // The handshake is the one place a wrong version is invisible from inside the
  // package — nothing here reads it back — so pin it against package.json rather
  // than against a literal, which would just be the same stale copy twice.
  const pkgVersion = JSON.parse(
    fs.readFileSync(path.join(__dirname, '..', 'package.json'), 'utf8')).version;
  assert.equal(init.serverInfo?.version, pkgVersion,
    `handshake announced ${init.serverInfo?.version}, package.json says ${pkgVersion}`);
  pass(`initialize handshake announces the package version (${pkgVersion})`);
  notify('notifications/initialized');

  const list = await rpc('tools/list', {});
  const names = list.tools.map((t) => t.name);
  for (const n of ['request-device', 'await-device', 'free-device', 'change-device', 'report-device-broken', 'report-prompt-injection']) {
    assert.ok(names.includes(n), `tool ${n} missing`);
  }
  pass(`tools/list advertises all 6 tools: ${names.join(', ')}`);

  const reqTool = list.tools.find((t) => t.name === 'request-device');
  assert.equal(reqTool._meta?.['anthropic/alwaysLoad'], true, 'request-device must be alwaysLoad');
  const awaitTool = list.tools.find((t) => t.name === 'await-device');
  assert.equal(awaitTool._meta?.['anthropic/alwaysLoad'], true, 'await-device must be alwaysLoad');
  pass('request-device and await-device are alwaysLoad (always in the tool list)');

  // request-device advertises platform (incl. tv/vega), format, optional version.
  const platforms = reqTool.inputSchema.properties.platform.enum;
  assert.ok(platforms.includes('apple-tv') && platforms.includes('vega'), 'platform enum should include tv/vega');
  assert.ok(reqTool.inputSchema.properties.format, 'request-device should offer a format param');
  pass('request-device schema: expanded platforms + format + optional version');

  const called = await rpc('tools/call', { name: 'request-device', arguments: { platform: 'ios', agentName: 'mtest' } });
  const text = called.content?.[0]?.text || '';
  assert.ok(/UDID-1/.test(text) && /Allocated/.test(text), `unexpected allocation result: ${text}`);
  pass('tools/call request-device allocates a device end-to-end through the daemon');

  // That call started the daemon with daemon.log as its stdout/stderr.
  const log = fs.realpathSync(path.join(BASE, 'daemon.log'));
  assert.ok(!openFiles(child.pid).includes(log), 'the MCP server kept its copy of the daemon log fd');
  pass('the MCP server holds no fd of the daemon it started');

  const freed = await rpc('tools/call', { name: 'free-device', arguments: { deviceId: 'UDID-1' } });
  assert.ok(/Released/.test(freed.content?.[0]?.text || ''), 'free-device did not release');
  pass('tools/call free-device releases the device');

  // While Xcode's first launch is pending the pool lists no Apple simulator, and an Apple
  // request is told to have the user run it rather than to create one.
  const pendingBase = path.join(BASE, 'first-launch');
  const pending = connect(pendingBase, { DA_FAKE_FIRST_LAUNCH_PENDING: '1' });
  try {
    await pending.rpc('initialize', INIT);
    pending.notify('notifications/initialized');
    const text = async (platform) => (await pending.rpc('tools/call',
      { name: 'request-device', arguments: { platform } })).content?.[0]?.text || '';
    assert.match(await text('apple-tv'), /Ask the user to run `sudo xcodebuild -runFirstLaunch`/);
    assert.match(await text('android-tv'), /Create a device to that spec yourself/);
    pass('first launch pending: an Apple request is sent to the user, an Android one to create');
  } finally {
    pending.child.kill('SIGKILL');
    killDaemonsUnder(pendingBase);
  }

  // The repair holds the only slot, so there is no replacement: the agent is told both, or
  // it would take the report for failed and make it again.
  const fullBase = path.join(BASE, 'full');
  const full = connect(fullBase, { DA_QUOTA: '1' });
  try {
    await full.rpc('initialize', INIT);
    full.notify('notifications/initialized');
    await full.rpc('tools/call', { name: 'request-device', arguments: { platform: 'ios' } });
    const report = await full.rpc('tools/call', { name: 'report-device-broken', arguments: { deviceId: 'UDID-1' } });
    assert.match(report.content?.[0]?.text || '',
      /^Reported broken; a repair was dispatched\. The device pool is EXHAUSTED: .*\(1\/1 in use\).* Call await-device/);
    pass('report-device-broken at the quota: the report is confirmed and the agent sent to await-device');
    const again = await full.rpc('tools/call', { name: 'report-device-broken', arguments: { deviceId: 'UDID-1' } });
    assert.match(again.content?.[0]?.text || '', /^Nothing was reported: .* no repair was dispatched\. The device pool is EXHAUSTED: /);
    pass('report-device-broken for a device the agent does not hold: no repair is claimed');
  } finally {
    full.child.kill('SIGKILL');
    killDaemonsUnder(fullBase);
  }

  // The same when the replacement fails to boot: the real bootIOS, through a fake `xcrun`.
  const failBase = path.join(BASE, 'replacement-fails');
  const bin = path.join(failBase, 'bin');
  fs.mkdirSync(bin, { recursive: true });
  const sims = [['UP', 'Booted'], ['DOWN', 'Shutdown']].map(([udid, state]) => ({ udid, name: `iPhone ${udid}`, isAvailable: true, state }));
  fs.writeFileSync(path.join(failBase, 'devices.json'), JSON.stringify({ devices: { 'com.apple.CoreSimulator.SimRuntime.iOS-18-5': sims } }));
  fs.writeFileSync(path.join(bin, 'xcrun'), `#!/bin/sh
case "$2 $3" in
  "list "*) cat "${failBase}/devices.json" ;;
  "bootstatus DOWN"|"io "*) exit 1 ;;
esac
`, { mode: 0o755 });
  for (const tool of ['adb', 'emulator']) fs.writeFileSync(path.join(bin, tool), '#!/bin/sh\n', { mode: 0o755 });
  const failing = connect(failBase, { DA_FAKE_DEVICES: undefined, PATH: `${bin}${path.delimiter}${process.env.PATH}`,
    ADB_PATH: path.join(bin, 'adb'), EMULATOR_PATH: path.join(bin, 'emulator'), DIPLOMAT_CONFIG: path.join(failBase, 'config.json') });
  try {
    await failing.rpc('initialize', INIT);
    failing.notify('notifications/initialized');
    await failing.rpc('tools/call', { name: 'request-device', arguments: { platform: 'ios' } });
    const report = await failing.rpc('tools/call', { name: 'report-device-broken', arguments: { deviceId: 'UP' } });
    assert.match(report.content?.[0]?.text || '',
      /^Reported broken; a repair was dispatched\. No replacement device was available: device iPhone DOWN failed to boot\. Call request-device/);
    pass('report-device-broken whose replacement fails to boot: the report is confirmed');
  } finally {
    failing.child.kill('SIGKILL');
    killDaemonsUnder(failBase);
  }

  // A daemon that cannot start (its socket path is over 253 bytes, past what macOS or
  // Linux binds, so listen fails) exits at once: the call says how and why, without
  // waiting out the start budget.
  const doomedBase = path.join(BASE, 'x'.repeat(250));
  const doomed = connect(doomedBase);
  try {
    await doomed.rpc('initialize', INIT);
    doomed.notify('notifications/initialized');
    const t0 = Date.now();
    const failed = await doomed.rpc('tools/call', { name: 'free-device', arguments: {} });
    const ms = Date.now() - t0;
    assert.ok(failed.isError, `free-device succeeded with no daemon: ${failed.content?.[0]?.text}`);
    assert.match(failed.content?.[0]?.text || '', /daemon failed to start \(exit 1\): server error Error: listen E[A-Z]+/);
    assert.ok(ms < 6000, `the failed start took ${ms} ms to report`);
    pass(`a daemon that cannot start fails the call in ${ms} ms, with its exit code and reason`);
  } finally {
    doomed.child.kill('SIGKILL');
    killDaemonsUnder(doomedBase);
  }

  console.log(`\nMCP PROTOCOL OK — ${ok} assertions passed`);
} catch (e) {
  console.error('\nMCP PROTOCOL FAILED:', e.message);
  process.exitCode = 1;
} finally {
  try { child.stdin.end(); } catch {}
  try { child.kill('SIGTERM'); } catch {}
  // stop the daemon this test spawned
  try {
    const disc = JSON.parse(fs.readFileSync(path.join(BASE, 'daemon.json'), 'utf8'));
    if (disc.pid) process.kill(disc.pid, 'SIGTERM');
  } catch {}
  try { fs.rmSync(BASE, { recursive: true, force: true }); } catch {}
}
