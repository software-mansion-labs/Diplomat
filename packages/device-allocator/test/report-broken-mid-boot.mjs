// Regression: a device reported broken while it is still booting stays in repair, holding
// its quota slot, however that boot ends.
//
// bootAlloc wrote its result over the 'repairing' /broken had set. A boot that completed
// left the lease 'ready' with no owner: /repaired answered 404, the repair TTL and the
// reaper skipped it, and its slot was gone for good. One that failed dropped the lease,
// and with it the slot, while the repair was still running.
//
// Drives the REAL handlers (DA_EXPOSE_TEST seam, no socket bound) and the REAL bootIOS,
// through a fake `xcrun` whose bootstatus blocks until the test says how the boot ends.
// Run: node test/report-broken-mid-boot.mjs

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';

const BASE = fs.mkdtempSync(path.join(os.tmpdir(), 'da-midboot-'));
const BIN = path.join(BASE, 'bin');
fs.mkdirSync(BIN);
process.on('exit', () => fs.rmSync(BASE, { recursive: true, force: true }));

const UDIDS = ['BOOTS', 'FAILS'];
fs.writeFileSync(path.join(BASE, 'devices.json'), JSON.stringify({ devices: {
  'com.apple.CoreSimulator.SimRuntime.iOS-18-5': UDIDS.map((udid) => ({ udid, name: 'iPhone 16', isAvailable: true, state: 'Shutdown' })),
} }));
// `simctl bootstatus <udid>` exits with the code the test writes to <udid>.exit.
fs.writeFileSync(path.join(BIN, 'xcrun'), `#!/bin/sh
case "$1 $2" in
  "simctl list") cat "${BASE}/devices.json" ;;
  "simctl bootstatus")
    while [ -d "${BASE}" ] && [ ! -s "${BASE}/$3.exit" ]; do sleep 0.05; done
    exit "$(cat "${BASE}/$3.exit")" ;;
  "--find simctl") exit 1 ;;
esac
`, { mode: 0o755 });
for (const tool of ['adb', 'emulator']) fs.writeFileSync(path.join(BIN, tool), '#!/bin/sh\n', { mode: 0o755 });

process.env.PATH = `${BIN}${path.delimiter}${process.env.PATH}`;
process.env.ADB_PATH = path.join(BIN, 'adb');
process.env.EMULATOR_PATH = path.join(BIN, 'emulator');
process.env.DIPLOMAT_CONFIG = path.join(BASE, 'config.json');
process.env.DA_BASE_DIR = BASE;
process.env.DA_EXPOSE_TEST = '1';
process.env.DA_NO_SPAWN = '1';
process.env.DA_QUOTA = '1';
delete process.env.DA_FAKE_DEVICES; // exercise the REAL bootIOS
delete process.env.DA_AUTO_REPAIR;

const { ensureDirs } = await import('../src/state.js');
ensureDirs();
const { allocations, handleBroken, handleRequest } = await import('../src/daemon.js');

const ME = { ownerPid: process.pid, source: 'local' };
for (const [udid, exit] of [['BOOTS', '0'], ['FAILS', '1']]) {
  const key = `ios:${udid}`;
  const request = handleRequest({ ...ME, deviceId: udid }).then((r) => r, (e) => e);
  for (let i = 0; !allocations.has(key); i++) {
    assert.ok(i < 200, `${key} was never reserved`);
    await delay(50);
  }
  assert.equal(allocations.get(key).status, 'booting');

  // No deviceId: the agent has not been given one yet.
  const report = await handleBroken({ ...ME, reason: 'will not boot' });
  assert.equal(report.outcome, 'exhausted');

  fs.writeFileSync(path.join(BASE, `${udid}.exit`), exit);
  const answer = await request;
  assert.equal(answer.statusCode, 409, `the request was answered ${JSON.stringify(answer)}`);
  assert.match(answer.message, /reported broken during boot/);
  assert.equal(allocations.get(key)?.status, 'repairing', `a boot that exits ${exit} took ${key} out of repair`);
  assert.equal((await handleRequest({ ...ME, platform: 'ios' })).outcome, 'exhausted', 'the repair lost its slot');
  console.log(`ok  reported mid-boot, bootstatus exits ${exit}: still in repair, still holding its slot`);
  allocations.clear();
}
process.exit(0);
