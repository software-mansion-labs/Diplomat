// Drives the real stdio MCP server (src/mcp.js) over JSON-RPC, the way Claude Code does,
// against fake hosts: the handshake carries the offloading instructions, the tools
// are advertised with alwaysLoad, a call answers with the table from the daemon,
// a refresh rescans, a template is set up and a job submitted, looked at and fetched, and
// closing stdin ends the server.
// Run: node test/mcp-protocol.mjs

import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { sandbox } from './lib/sandbox.mjs';

const MCP = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'src', 'mcp.js');
const sb = sandbox({
  hosts: {
    buildbox: { hostname: 'buildbox.local', user: 'ci', overrides: { machine_id: 'M-BUILD', ncpu: '16', loadavg: '1.00 1.00 1.00' } },
    locked: { hostname: 'locked.local', behavior: 'auth' },
  },
  sshConfig: 'Host buildbox locked\n',
  known: ['buildbox.local', 'locked.local'],
});

const child = spawn(process.execPath, [MCP], { stdio: ['pipe', 'pipe', 'inherit'], env: sb.env });
const pending = new Map();
let buf = '';
child.stdout.on('data', (chunk) => {
  buf += chunk;
  let nl;
  while ((nl = buf.indexOf('\n')) >= 0) {
    const line = buf.slice(0, nl).trim();
    buf = buf.slice(nl + 1);
    let msg;
    try { msg = JSON.parse(line); } catch { continue; }
    pending.get(msg.id)?.(msg);
    pending.delete(msg.id);
  }
});
let nextId = 1;
const rpc = (method, params) => new Promise((resolve, reject) => {
  const id = nextId++;
  const timer = setTimeout(() => reject(new Error(`timeout: ${method}`)), 30000);
  pending.set(id, (m) => { clearTimeout(timer); (m.error ? reject(new Error(JSON.stringify(m.error))) : resolve(m.result)); });
  child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
});

let checks = 0;
const check = async (name, fn) => { await fn(); checks++; console.log(`  PASS ${name}`); };

try {
  const init = await rpc('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'test', version: '0' } });
  child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' })}\n`);

  await check('the handshake steers artifact-producing work to remote machines', () => {
    assert.equal(init.serverInfo.name, 'diplomat-remote-machines');
    assert.match(init.instructions, /For ANY task that produces an artifact/);
    assert.match(init.instructions, /Call list-machines/);
    for (const step of ['setup-template', 'save-template', 'submit-job', 'extend-job', 'get-job-results']) assert.ok(init.instructions.includes(step), step);
    const cli = init.instructions.match(/`node '(.*)' wait <job id>`/)?.[1];
    assert.ok(fs.existsSync(cli), cli);
  });

  await check('every tool is always loaded', async () => {
    const { tools } = await rpc('tools/list', {});
    assert.deepEqual(tools.map((t) => t.name), [
      'list-machines', 'setup-template', 'extend-setup', 'save-template', 'submit-job', 'job-status', 'extend-job', 'get-job-results', 'cancel-job',
    ]);
    for (const t of tools) assert.equal(t._meta['anthropic/alwaysLoad'], true, t.name);
  });

  await check('a call answers with this machine, the usable ones and the rest', async () => {
    const r = await rpc('tools/call', { name: 'list-machines', arguments: {} });
    const text = r.content[0].text;
    assert.equal(r.isError, undefined, text);
    assert.match(text, /^This machine \(/);
    assert.match(text, /\n1\. buildbox \(also buildbox\.local\) - ci@buildbox\.local\n/);
    assert.match(text, /load 1 now, 1 over 5 min/);
    assert.match(text, /15 spare cores/);
    assert.match(text, /Not usable \(1\) - SSH refused our keys: locked\./);
  });

  await check('refresh: true rescans', async () => {
    const before = sb.probed().length;
    const r = await rpc('tools/call', { name: 'list-machines', arguments: { refresh: true } });
    assert.match(r.content[0].text, /buildbox/);
    assert.ok(sb.probed().length > before, 'a refresh probes again');
  });

  const call = async (name, args = {}) => {
    const r = await rpc('tools/call', { name, arguments: args });
    return { error: r.isError === true, text: r.content[0].text };
  };

  await check('a template is set up with the commands it answers, and saved', async () => {
    const opened = await call('setup-template', { machine: 'buildbox', name: 'argent', minutes: 30 });
    const id = opened.text.match(/^buildbox is open to you until \d\d:\d\d, as (m-\w+)\. The template is empty\.\n/)?.[1];
    assert.ok(id, opened.text);
    assert.match(opened.text, /\n {2}ssh buildbox '\$SHELL -l -s' <<'EOF'\n {2}cd offload\/templates\/argent && /);
    assert.match(opened.text, /\n {2}rsync -az --exclude .+ <dir>\/ buildbox:offload\/templates\/argent\/\n/);
    assert.match((await call('extend-setup', { id, minutes: 60 })).text, /^Open until \d\d:\d\d\.$/);
    assert.match((await call('list-machines')).text, /being set up: argent \(until/);
    fs.writeFileSync(path.join(sb.home('buildbox'), 'offload', 'templates', 'argent', 'x'), 'from the template\n');
    assert.match((await call('save-template', { id })).text, /^Saved argent on buildbox, 1 MB\. Jobs can start from it: pass template: "argent" to submit-job\.$/);
  });

  await check('a job is submitted, looked at and fetched', async () => {
    const submitted = await call('submit-job', { task: 'read x', command: 'cat x; echo made > y', template: 'argent', outputs: ['y'], cores: 2, memoryGb: 1, minutes: 5 });
    const id = submitted.text.match(/^(j-\w+) \(read x\) starting on buildbox\n/)?.[1];
    assert.ok(id, submitted.text);
    assert.match(submitted.text, new RegExp(`\\n {2}node '.*/cli\\.js' wait ${id}$`));
    for (const end = Date.now() + 30000; !(await call('job-status')).text.includes(`${id} (read x) done on buildbox`);) assert.ok(Date.now() < end, 'it ends');
    assert.match((await call('job-status', { id })).text, /done on buildbox after \d s: exit 0\. It used up to .* of 2 cores .*\n\nThe end of its log:\nfrom the template\n$/);
    assert.deepEqual(await call('extend-job', { id, minutes: 5 }), { error: true, text: `remote-machines error: ${id} has ended: exit 0` });
    const dest = path.join(sb.dir, 'results');
    const got = (await call('get-job-results', { id, dest })).text;
    assert.ok(got.includes(`\nIn ${dest}: y.\nIts whole log is ${dest}/${id}.log. The end of it:\nfrom the template\n`), got);
    assert.equal((await call('job-status')).text, 'No jobs.');
    assert.equal((await call('cancel-job', { id })).error, true);
    assert.deepEqual(await call('toString'), { error: true, text: 'remote-machines error: unknown tool toString' });
  });

  await check('closing stdin ends the server', async () => {
    const exited = new Promise((resolve) => child.once('exit', resolve));
    child.stdin.end();
    assert.equal(await exited, 0);
  });

  console.log(`MCP PROTOCOL OK — ${checks} checks passed`);
} finally {
  child.kill('SIGKILL');
  sb.cleanup();
}
