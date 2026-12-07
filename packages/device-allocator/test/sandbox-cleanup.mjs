// The tests that drive a remote provider through the real daemon (remote-pool.mjs and
// the agfleet example's) leave nothing in the temp dir, however they end: run to the
// end, or stopped by a runner's SIGTERM while one of their daemons holds a remote lease.
// Run: node test/sandbox-cleanup.mjs

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import { daemonsUnder, killDaemonsUnder, onInterrupt } from './lib/interrupt.mjs';

const TESTS = ['remote-pool.mjs', '../../../docs/examples/agfleet/test/provider.test.mjs']
  .map((f) => fileURLToPath(new URL(f, import.meta.url)));
const delay = (ms) => new Promise((r) => setTimeout(r, ms));
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };

const tmps = [];
const children = new Set();
const cleanup = () => {
  for (const c of children) c.kill('SIGKILL');
  for (const t of tmps) {
    for (const f of fs.readdirSync(t)) killDaemonsUnder(path.join(t, f));
    fs.rmSync(t, { recursive: true, force: true });
  }
};
onInterrupt(cleanup);

// A sandbox whose daemon has recorded a remote lease.
function leasing(tmp) {
  for (const f of fs.readdirSync(tmp)) {
    try {
      const { leases } = JSON.parse(fs.readFileSync(path.join(tmp, f, 'leases.json'), 'utf8'));
      if (leases.some((l) => l.remote)) return path.join(tmp, f);
    } catch {}
  }
  return null;
}

// The test under a TMPDIR of its own, so what is left there is its own.
async function run(test, { interrupt }) {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'da-sc-'));
  tmps.push(tmp);
  const child = spawn(process.execPath, [test], { env: { ...process.env, TMPDIR: tmp }, stdio: ['ignore', 'pipe', 'pipe'] });
  children.add(child);
  let out = '';
  child.stdout.on('data', (b) => (out += b));
  child.stderr.on('data', (b) => (out += b));
  const closed = new Promise((r) => child.once('close', (code, signal) => r({ code, signal })));
  let daemons = [];
  if (interrupt) {
    let box;
    for (let i = 0; i < 600 && !(box = leasing(tmp)); i++) await delay(50);
    assert.ok(box, `${test}: no daemon leased a remote device within 30 s:\n${out}`);
    daemons = daemonsUnder(box);
    assert.equal(daemons.length, 1);
    child.kill('SIGTERM');
  }
  const end = await closed;
  children.delete(child);
  // A daemon still stopping could write into its sandbox after the test is gone.
  for (let i = 0; i < 200 && daemons.some(alive); i++) await delay(50);
  return { test: path.basename(test), end, out, daemons: daemons.filter(alive), left: fs.readdirSync(tmp) };
}

try {
  const runs = await Promise.all(TESTS.flatMap((t) => [run(t, { interrupt: false }), run(t, { interrupt: true })]));
  for (let i = 0; i < runs.length; i += 2) {
    const [passed, stopped] = runs.slice(i, i + 2);
    assert.deepEqual(passed.end, { code: 0, signal: null }, passed.out);
    assert.deepEqual(passed.left, [], passed.test);
    console.log(`  PASS ${passed.test} run to the end leaves no sandbox`);

    assert.deepEqual(stopped.end, { code: 1, signal: null }, stopped.out);
    assert.deepEqual(stopped.daemons, [], `${stopped.test} leaves its daemon running`);
    assert.deepEqual(stopped.left, [], stopped.test);
    console.log(`  PASS ${stopped.test} stopped while a daemon holds a remote lease leaves no sandbox and no daemon`);
  }
  console.log(`\nsandbox-cleanup: ${runs.length} checks passed`);
} finally {
  cleanup();
}
