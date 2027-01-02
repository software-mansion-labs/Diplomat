#!/usr/bin/env node
// Stands in for `ssh` (RM_SSH), so no test reaches a real host. FAKE_SSH_HOSTS is a
// JSON file of {target: {hostname, user?, port?, extra?, behavior?, overrides?, inject?}}:
//   - `ssh -G <target>` prints what that entry resolves to (an unknown target resolves
//     to itself), after `resolveDelayMs` if set, with FAKE_KNOWN_HOSTS as the known_hosts
//     file and `extra` lines ('proxyjump j', 'hostkeyalias a') appended;
//   - a probe of a target fails to resolve while FAKE_SSH_FAILS/<target> counts down;
//   - a probe of a target with behavior 'auth' or 'refused' fails the way ssh does, and
//     'hang' never answers while a grandchild holds its stderr (as a ProxyCommand does);
//     otherwise probe.sh runs on this machine, after `delayMs` if set, with each
//     `key=value` line whose key is in `overrides` replaced (machine_id, loadavg,
//     disk_kb, ...) and `inject` lines added to its output.
// Every probe appends its arguments, as one JSON line, to FAKE_SSH_LOG. Any other command
// runs in FAKE_SSH_HOMES/<target>.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

const hosts = JSON.parse(fs.readFileSync(process.env.FAKE_SSH_HOSTS, 'utf8'));
const args = process.argv.slice(2);
const g = args.indexOf('-G');
if (g !== -1) {
  const target = args[g + 1] === '--' ? args[g + 2] : args[g + 1];
  const h = hosts[target] ?? {};
  const uri = /^ssh:\/\/(.+):(\d+)$/.exec(target); // how real ssh reads an ssh:// target
  if (h.resolveDelayMs) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, h.resolveDelayMs);
  process.stdout.write([
    `hostname ${h.hostname ?? uri?.[1] ?? target}`,
    `user ${h.user ?? os.userInfo().username}`,
    `port ${h.port ?? uri?.[2] ?? 22}`,
    `userknownhostsfile ${process.env.FAKE_KNOWN_HOSTS}`,
    'globalknownhostsfile /nonexistent/ssh_known_hosts',
    ...(h.extra ?? []),
    '',
  ].join('\n'));
  process.exit(0);
}

// The target is the word before the remote command, which is the last argument.
const target = args[args.length - 2];
const command = args[args.length - 1];
const isProbe = /^sh -s -- (full|load) ssh$/.test(command);
if (isProbe) fs.appendFileSync(process.env.FAKE_SSH_LOG, `${JSON.stringify(args)}\n`);
const h = hosts[target] ?? {};
// FAKE_SSH_FAILS/<target> holds how many more probes of it fail to resolve its name.
const failsFile = path.join(process.env.FAKE_SSH_FAILS ?? '/nonexistent', target);
const fails = Number(fs.existsSync(failsFile) && fs.readFileSync(failsFile, 'utf8'));
if (fails > 0) {
  fs.writeFileSync(failsFile, String(fails - 1));
  process.stderr.write(`ssh: Could not resolve hostname ${h.hostname ?? target}: nodename nor servname provided, or not known\n`);
  process.exit(255);
}
if (h.behavior === 'auth') {
  process.stderr.write(`${h.user ?? 'me'}@${h.hostname ?? target}: Permission denied (publickey).\n`);
  process.exit(255);
}
if (h.behavior === 'refused') {
  process.stderr.write(`ssh: connect to host ${h.hostname ?? target} port 22: Connection refused\n`);
  process.exit(255);
}
if (h.behavior === 'hang') {
  spawnSync('sh', ['-c', `sleep ${h.sleep ?? 60} & wait`], { stdio: ['ignore', 'ignore', 'inherit'] });
  process.exit(255);
}
// What the daemon runs for jobs and templates runs here too, in a home of the target's own.
// Its loginctl says that nothing lingers, so job.sh keeps the limits itself and leaves this
// user's systemd alone. `poll` replaces readings of job.sh's poll (busy, load1, free_mb, ...),
// the connection breaks for a command that matches `drop`, each start of a job takes
// `slowStartMs`, and with `cdpath` the home is in CDPATH.
if (!isProbe) {
  const home = path.join(process.env.FAKE_SSH_HOMES, h.home ?? target);
  const bin = path.join(process.env.FAKE_SSH_HOMES, 'bin');
  fs.mkdirSync(home, { recursive: true });
  fs.mkdirSync(bin, { recursive: true });
  fs.writeFileSync(path.join(bin, 'loginctl'), '#!/bin/sh\nexit 1\n', { mode: 0o755 });
  if (h.drop && new RegExp(h.drop).test(command)) process.exit(255);
  if (h.slowStartMs && / launch /.test(command)) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, h.slowStartMs);
  const polling = command.startsWith('sh -s -- poll');
  const j = spawnSync('sh', ['-c', command], {
    cwd: home, stdio: ['inherit', polling ? 'pipe' : 'inherit', 'inherit'], encoding: 'utf8',
    env: { ...process.env, ...(h.cdpath ? { CDPATH: home } : {}), HOME: home, SHELL: '/bin/sh', PATH: `${bin}:${process.env.PATH}` },
  });
  if (polling) {
    const [machine, ...jobs] = j.stdout.split(/^(?=job=)/m);
    const said = { busy: '0.10', load1: '0.10', load_waits: '0', available_mb: '6000', free_mb: '100000', vm: '0', busiest: '0.10 node', ...h.poll };
    process.stdout.write(machine.replace(/^(\w+)=.*$/gm, (line, k) => (k in said ? `${k}=${said[k]}` : line)) + jobs.join(''));
  }
  process.exit(j.status ?? 1);
}
if (h.delayMs) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, h.delayMs);
const r = spawnSync('sh', ['-s', '--', ...command.split(' ').slice(3)], { input: fs.readFileSync(0), encoding: 'utf8' });
const overrides = h.overrides ?? {};
process.stdout.write(r.stdout.split('\n').map((line) => {
  const k = line.slice(0, line.indexOf('='));
  if (line === '__RM_BEGIN__') return [line, ...(h.inject ?? [])].join('\n');
  return k in overrides ? `${k}=${overrides[k]}` : line;
}).join('\n'));
process.exit(r.status ?? 1);
