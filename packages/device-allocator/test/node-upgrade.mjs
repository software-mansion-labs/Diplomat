// `brew upgrade node` deletes the version that was running: the MCP registration still
// names a node that exists, and a server started before the upgrade can still start the
// daemon.
//
// The node here is a copy of the one running this test, in a throwaway Homebrew prefix
// laid out as brew does: the version's own directory under Cellar/, opt/node linking to it.
// Run: node test/node-upgrade.mjs

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import { killDaemonsUnder, onInterrupt } from './lib/interrupt.mjs';

const SRC = fileURLToPath(new URL('../src/', import.meta.url));
// Real, as process.execPath is: macOS's temp directory is behind a link.
const ROOT = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'da-node-')));
const BASE = path.join(ROOT, 'da');
const CLAUDE_JSON = path.join(ROOT, '.claude.json');
const FAKE = path.join(ROOT, 'fake.json');
fs.writeFileSync(FAKE, '[]');
onInterrupt(() => killDaemonsUnder(BASE));

const OPT = path.join(ROOT, 'brew', 'opt', 'node');
const LINKED = path.join(OPT, 'bin', 'node');
const keg = (version) => path.join(ROOT, 'brew', 'Cellar', 'node', version);
const kegNode = (version) => path.join(keg(version), 'bin', 'node');
function link(version) {
  fs.rmSync(OPT, { force: true });
  fs.symlinkSync(keg(version), OPT);
}
function upgrade(from, to) {
  fs.renameSync(keg(from), keg(to));
  link(to);
}

const env = { ...process.env, HOME: ROOT, DA_BASE_DIR: BASE, DA_FAKE_DEVICES: FAKE };
const run = (arg) => JSON.parse(execFileSync(LINKED, [path.join(SRC, 'install.js'), arg], { encoding: 'utf8', env }));
const registration = () => JSON.parse(fs.readFileSync(CLAUDE_JSON, 'utf8')).mcpServers['diplomat-device-allocator'];

let passed = 0;
const eq = (name, a, b) => { assert.deepEqual(a, b, name); console.log('  PASS', name); passed++; };

try {
  fs.mkdirSync(path.join(keg('1.0.0'), 'bin'), { recursive: true });
  fs.mkdirSync(path.dirname(OPT), { recursive: true });
  fs.copyFileSync(process.execPath, kegNode('1.0.0'), fs.constants.COPYFILE_FICLONE);
  // Homebrew's node loads its libnode from ../lib.
  fs.symlinkSync(path.join(path.dirname(process.execPath), '..', 'lib'), path.join(keg('1.0.0'), 'lib'));
  link('1.0.0');

  console.log('a registration, across an upgrade');
  run('--install');
  eq('--install registers the link that follows upgrades', registration().command, LINKED);
  upgrade('1.0.0', '1.0.1');
  eq('the registered node starts once its version is gone',
    execFileSync(registration().command, ['-p', 'process.execPath'], { encoding: 'utf8' }).trim(), kegNode('1.0.1'));
  eq('and is no drift', run('--check').drift, []);

  console.log('a registration under one version\'s own path');
  const j = JSON.parse(fs.readFileSync(CLAUDE_JSON, 'utf8'));
  j.mcpServers['diplomat-device-allocator'].command = kegNode('1.0.1');
  fs.writeFileSync(CLAUDE_JSON, JSON.stringify(j));
  eq('is drift while that version is still installed', run('--check').drift, ['mcp']);
  eq('which --install clears', run('--install').drift, []);
  eq('by registering the link', registration().command, LINKED);

  console.log('a server started before an upgrade');
  killDaemonsUnder(BASE);
  const served = execFileSync(LINKED, ['--input-type=module', '-e', `
    import fs from 'node:fs';
    const { spawnDaemon, daemonHealth } = await import(${JSON.stringify(new URL('../src/ipc.js', import.meta.url).href)});
    fs.renameSync(${JSON.stringify(keg('1.0.1'))}, ${JSON.stringify(keg('1.0.2'))});
    fs.rmSync(${JSON.stringify(OPT)});
    fs.symlinkSync(${JSON.stringify(keg('1.0.2'))}, ${JSON.stringify(OPT)});
    let error = null;
    try { await spawnDaemon(12000); } catch (e) { error = e.message; }
    console.log(JSON.stringify({ before: process.execPath, error, ok: (await daemonHealth())?.ok ?? false }));
  `], { encoding: 'utf8', env });
  eq('starts the daemon after it', JSON.parse(served), { before: kegNode('1.0.1'), error: null, ok: true });

  console.log(`\nnode-upgrade: ${passed} checks passed`);
} finally {
  killDaemonsUnder(BASE);
  fs.rmSync(ROOT, { recursive: true, force: true });
}
