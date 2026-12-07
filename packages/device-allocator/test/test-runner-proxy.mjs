// daemon-core's runTests runs each test with loopback exempt from the environment's
// proxy, keeping the exemptions already set.
//
// Regression: under NODE_USE_ENV_PROXY=1, node sent the tests' requests for their
// loopback stubs to http_proxy, so on a machine behind a proxy `npm test` failed files
// that pass in CI.
// Run: node test/test-runner-proxy.mjs

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { onInterrupt } from './lib/interrupt.mjs';

const RUNNER = pathToFileURL(path.join(import.meta.dirname, '../../daemon-core/src/test-runner.js')).href;
const ROOT = fs.mkdtempSync(path.join(os.tmpdir(), 'da-runner-proxy-'));
onInterrupt(() => fs.rmSync(ROOT, { recursive: true, force: true }));
const DIR = path.join(ROOT, 'test');
fs.mkdirSync(DIR);
fs.writeFileSync(path.join(DIR, 'run-all.mjs'),
  `import { runTests } from ${JSON.stringify(RUNNER)};\nawait runTests(import.meta.dirname, 'run-all.mjs', 'DA_TEST_JOBS');\n`);
// The test it runs asks a loopback stub through fetch and through http, and says what it got.
fs.writeFileSync(path.join(DIR, 'stub.mjs'), `
import http from 'node:http';
const server = http.createServer((req, res) => res.end('stub')).listen(0, '127.0.0.1');
await new Promise((r) => server.once('listening', r));
const url = 'http://127.0.0.1:' + server.address().port + '/';
const viaFetch = await fetch(url).then((r) => r.text(), (e) => e.cause?.code || e.name);
const viaHttp = await new Promise((resolve) => http.get(url, (res) => {
  let body = '';
  res.on('data', (c) => { body += c; }).on('end', () => resolve(body));
}).on('error', (e) => resolve(e.code)));
server.close();
console.log(JSON.stringify({ viaFetch, viaHttp, no_proxy: process.env.no_proxy, NO_PROXY: process.env.NO_PROXY }));
`);

const PROXIED = { ...process.env, NODE_USE_ENV_PROXY: '1', http_proxy: 'http://127.0.0.1:9', HTTP_PROXY: 'http://127.0.0.1:9' };
delete PROXIED.no_proxy;
delete PROXIED.NO_PROXY;

try {
  for (const [name, set, kept] of [
    ['with no exemption set', {}, 'localhost,127.0.0.1'],
    ['NO_PROXY\'s exemptions are kept', { NO_PROXY: 'corp.example' }, 'corp.example,localhost,127.0.0.1'],
    ['no_proxy\'s are kept over NO_PROXY\'s, as node and curl read them', { no_proxy: 'a.example', NO_PROXY: 'b.example' }, 'a.example,localhost,127.0.0.1'],
  ]) {
    const r = spawnSync(process.execPath, [path.join(DIR, 'run-all.mjs')], { env: { ...PROXIED, ...set }, encoding: 'utf8', timeout: 30000 });
    const line = r.stdout.split('\n').find((l) => l.startsWith('{'));
    assert.deepEqual(line && JSON.parse(line), { viaFetch: 'stub', viaHttp: 'stub', no_proxy: kept, NO_PROXY: kept },
      `${name}\n${r.stdout}${r.stderr}`);
    console.log(`  PASS ${name}: the test reaches its loopback stub past the proxy, exempting ${kept}`);
  }
} finally {
  fs.rmSync(ROOT, { recursive: true, force: true });
}
