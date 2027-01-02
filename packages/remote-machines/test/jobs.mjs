// The job queue against a real daemon, with job.sh running for real in a fake host's home:
// templates are set up, saved, copied and dropped; a job waits for room, runs, is held to its
// quota and brings its outputs back; more time goes only to one that makes progress; and what
// breaks on the way (a start that fails, a machine that goes away, a daemon that restarts, a
// supervisor that dies) leaves each job run once or told as lost.
// Run: node test/jobs.mjs

import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { sandbox } from './lib/sandbox.mjs';

const host = (name, over = {}) => ({
  hostname: `${name}.local`,
  overrides: { machine_id: `M-${name}`, ncpu: '4', loadavg: '0.10 0.10 0.10', mem_bytes: String(8 * 2 ** 30), meminfo_MemTotal: String(8 * 2 ** 20) },
  ...over,
});
const HOSTS = { tower: host('tower'), mini: host('mini') };
const sb = sandbox({
  hosts: HOSTS, sshConfig: 'Host tower mini\n', known: ['tower.local', 'mini.local'],
});
Object.assign(process.env, sb.env, {
  RM_PROBE_INTERVAL_MS: '1000', RM_RETRY_DELAY_MS: '10', RM_CONFIG_POLL_MS: '50', RM_JOB_POLL_MS: '300', RM_BUSY_MS: '500',
  RM_CLIENT_CHECK_MS: '100', RM_WAIT_MS: '200', RM_JOB_LOST_S: '3', RM_JOB_RETRY_MS: '8000', RM_INPUTS_MAX_BYTES: '200000',
  DIPLOMAT_TICK: '1', DIPLOMAT_SAMPLE: '0.1', DIPLOMAT_PROGRESS_EVERY: '1', DIPLOMAT_WINDOW: '4',
});
const { callDaemon, daemonHealth, spawnDaemon } = await import('../src/ipc.js');
const { formatJob, formatSnapshot } = await import('../src/format.js');
const CLI = new URL('../src/cli.js', import.meta.url).pathname;

let checks = 0;
const check = async (name, fn) => { await fn(); checks++; console.log(`  PASS ${name}`); };
const session = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });
const attach = () => callDaemon('POST', '/attach', { ownerPid: session.pid });

const setup = (what, body) => callDaemon('POST', `/setup/${what}`, body);
const job = (what, body) => callDaemon('POST', `/job/${what}`, body);
const submit = (command, over = {}) => job('submit', { task: 'test', command, machines: ['tower'], cores: 1, memoryGb: 0.5, minutes: 5, ...over });
const refused = (promise, statusCode, message) => assert.rejects(promise, (e) => {
  assert.deepEqual([e.statusCode, message.test(e.message)], [statusCode, true], `${e.statusCode} ${e.message}`);
  return true;
});
const state = () => callDaemon('GET', '/state');
async function until(ok, what, ms = 180000) {
  let last;
  for (const end = Date.now() + ms; Date.now() < end; await delay(50)) {
    last = await ok();
    if (last) return last;
  }
  return assert.fail(`never happened: ${typeof what === 'function' ? what() : what}`);
}
let seen;
const reaches = (id, wanted, ms) => until(async () => {
  const j = seen = await job('status', { id });
  assert.ok(j.state !== 'ended' || wanted === 'ended', formatJob(j));
  return j.state === wanted && !(wanted === 'running' && j.preparing) && j;
}, () => `${id} is ${wanted}, but ${formatJob(seen)}\n${seen.log}`, ms);
const at = (target, ...rest) => path.join(sb.home(target), 'offload', ...rest);
const fetched = async (id) => {
  const dest = path.join(sb.dir, 'results', id);
  return { ...(await job('results', { id, dest })), read: (f) => fs.readFileSync(path.join(dest, f), 'utf8') };
};
const discard = async (id) => { await reaches(id, 'ended'); await fetched(id); };
const write = (file, text) => { fs.mkdirSync(path.dirname(file), { recursive: true }); fs.writeFileSync(file, text); };
// The limit of a job on its machine, as if most of its time had passed.
const shorten = (id, seconds) => fs.writeFileSync(at('tower', 'jobs', id, 'limit'), `${seconds}\n`);

try {
  await spawnDaemon(12000);
  await attach();
  await until(async () => (await state()).machines.length === 2, 'both answer');

  await check('a template is made in a limited time, and is there for jobs once saved', async () => {
    for (const name of ['Node', '../x', '', undefined]) await refused(setup('open', { machine: 'tower', name, minutes: 5 }), 400, /name must be up to 40 lowercase/);
    const s = await setup('open', { machine: 'tower', name: 'node', minutes: 5 });
    assert.deepEqual([s.folder, s.existed, s.target], ['offload/templates/node', false, 'tower']);
    await refused(setup('open', { machine: 'tower', name: 'node', minutes: 5 }), 409, new RegExp(`already, as ${s.id} until`));
    await refused(setup('save', { id: s.id }), 400, /is empty: put the packages in it/);
    await refused(submit('true', { template: 'node' }), 404, /no template is called node/);
    assert.match(formatSnapshot(await state()), /templates: none · being set up: node \(until \d\d:\d\d\)/);
    write(at('tower', 'templates', 'node', 'pkg', 'lib.txt'), 'from the template\n');
    const longer = await setup('extend', { id: s.id, minutes: 60 });
    assert.ok(Date.parse(longer.until) > Date.now() + 59 * 60000);
    assert.equal((await setup('save', { id: s.id })).name, 'node');
    await refused(setup('extend', { id: s.id, minutes: 5 }), 404, /no setup/);
    const st = await state();
    assert.deepEqual([st.manifests, st.templates.map((t) => [t.name, t.machineId])], [[], [['node', 'M-tower']]]);
    assert.match(formatSnapshot(st), /templates: node \(\d+ MB, used \d+ s ago\)\n/);
  });

  await check('a job that could never run, or names what is not there, is refused', async () => {
    for (const [over, code, message] of [
      [{ cores: 4 }, 400, /tower can never run it: jobs there can have up to 3 cores and 7 GB/],
      [{ memoryGb: 7.5 }, 400, /tower can never run it/], [{ cores: 1.5 }, 400, /cores must be a whole number/],
      [{ minutes: 1441 }, 400, /minutes must be a number from 1 to 1440/], [{ minutes: undefined }, 400, /minutes must be/],
      [{ task: ' ' }, 400, /task is required/], [{ machines: [] }, 400, /machines must list/], [{ machines: ['nope'] }, 404, /no usable machine is called "nope"/],
      [{ machines: ['tower', 'mini'], template: 'node' }, 404, /node is not set up on mini/], [{ template: 'nope' }, 404, /no template is called nope/],
      [{ outputs: ['../secrets'] }, 400, /outputs must list/], [{ outputs: ['/etc/passwd'] }, 400, /outputs must list/], [{ outputs: ['$(id)'] }, 400, /outputs must list/],
      [{ outputs: ['frames/**/*.png'] }, 400, /no \*\* and no/], [{ outputs: ['a.{js,css}'] }, 400, /no \*\* and no/], [{ outputs: ['./'] }, 400, /outputs must list/],
      [{ inputs: 'src' }, 400, /inputs must be the absolute path/], [{ progress: { command: 'echo 1' } }, 400, /progress needs/]]) {
      await refused(submit('true', over), code, message);
    }
    await refused(submit(' '), 400, /command is required/);
    assert.deepEqual((await state()).jobs, []);
  });

  await check('a job gets the template with its inputs over it, and its outputs come back', async () => {
    const src = path.join(sb.dir, 'src');
    write(path.join(src, 'main.txt'), 'committed\n');
    write(path.join(src, 'my file.txt'), 'not added\n');
    write(path.join(src, '.gitignore'), 'build\n');
    write(path.join(src, 'build', 'x'), 'ignored\n');
    write(path.join(src, 'app', '.env.local'), 'SECRET=1\n');
    execFileSync('sh', ['-c', 'git init -q && git add main.txt .gitignore'], { cwd: src });
    write(path.join(src, 'main.txt'), 'edited\n');
    // A submodule, and a repository git was not told of.
    for (const repo of ['sub', 'wt']) {
      write(path.join(src, repo, `${repo}.txt`), 'a repository in it\n');
      write(path.join(src, repo, '.env'), 'SECRET=1\n');
      execFileSync('sh', ['-c', `git init -q && git add ${repo}.txt && git -c user.name=t -c user.email=t@t commit -qm t`], { cwd: path.join(src, repo) });
    }
    execFileSync('sh', ['-c', 'git -c protocol.file.allow=always submodule --quiet add ./sub sub 2>/dev/null'], { cwd: src });
    write(at('tower', 'templates', 'node', '.shared', 'cache'), 'from a job before\n');
    const { id } = await submit(`find . -type f | sort; cat pkg/lib.txt main.txt; mkdir -p "out dir"
echo made > "out dir/a.txt"; echo made > "out dir/b.log"; echo changed > pkg/lib.txt
echo "cores $DIPLOMAT_CORES $MAKEFLAGS"; cat "$DIPLOMAT_TEMPLATE/pkg/lib.txt" "$DIPLOMAT_CACHE/cache"; echo problem >&2`, {
      template: 'node', inputs: src, outputs: ['out dir/*.txt', 'pkg/lib.txt', 'nothing/*'], cores: 2,
    });
    const ended = await reaches(id, 'ended');
    assert.deepEqual([ended.outcome, ended.exitCode, ended.target], ['done', 0, 'tower'], formatJob(ended));
    assert.ok(!fs.existsSync(at('tower', 'jobs', id, 'work')), 'its folder goes at once');
    const r = await fetched(id);
    assert.deepEqual([r.files.sort(), r.missing], [['out dir/a.txt', 'pkg/lib.txt'], ['nothing/*']]);
    assert.deepEqual([r.read('out dir/a.txt'), r.read('pkg/lib.txt')], ['made\n', 'changed\n']);
    assert.equal(r.read(`${id}.log`), './.gitignore\n./.gitmodules\n./main.txt\n./my file.txt\n./pkg/lib.txt\n./sub/sub.txt\nfrom the template\nedited\ncores 2 -j2\nfrom the template\nfrom a job before\nproblem\n');
    assert.ok(!fs.existsSync(at('tower', 'jobs', id)), 'nothing is left there');
    assert.equal(fs.readFileSync(at('tower', 'templates', 'node', 'pkg', 'lib.txt'), 'utf8'), 'from the template\n');
    assert.deepEqual((await state()).jobs, []);
    await refused(job('status', { id }), 410, /is over: its results are in/);
  });

  await check('inputs that are too big are refused, with a way out', async () => {
    const big = path.join(sb.dir, 'big');
    write(path.join(big, 'x'), execFileSync('head', ['-c', '400000', '/dev/urandom']));
    await refused(submit('true', { inputs: big }), 413, /Put what does not change in the template/);
    await refused(submit('true', { inputs: path.join(sb.dir, 'nothing') }), 400, /must be the absolute path/);
    fs.mkdirSync(path.join(sb.dir, 'empty'));
    await refused(submit('true', { inputs: path.join(sb.dir, 'empty') }), 400, /empty is empty$/);
    assert.deepEqual(fs.readdirSync(path.join(sb.env.RM_BASE_DIR, 'jobs')), []);
  });

  await check('a folder that git ignores is brought all the same', async () => {
    const { id } = await submit('cat x', { inputs: path.join(sb.dir, 'src', 'build') });
    assert.equal((await reaches(id, 'ended')).log, 'ignored\n');
    await fetched(id);
  });

  await check('all that outputs names is kept, or said not to be, and nothing else is touched', async () => {
    // A folder of the user's that a `cd work` would find first.
    write(path.join(sb.home('tower'), 'work', 'thesis'), 'theirs\n');
    sb.setHosts({ ...HOSTS, tower: host('tower', { cdpath: true }) });
    const { id } = await submit(`mkdir -p dist/sub shut; echo a > dist/a; echo b > dist/sub/b; echo c > shut/c; echo d > ./-d.txt; echo e > e.txt; echo f > .f
printf 'frame 1\\rframe 2\\rframe 3\\n'; chmod 500 shut; chmod 644 dist`, { outputs: ['dist/a', 'dist', 'shut', 'shut/c', '*.txt', '.*', 'none'] });
    const j = await reaches(id, 'ended');
    assert.deepEqual([j.outcome, j.log], ['done', 'frame 3\n'], formatJob(j));
    const r = await fetched(id);
    sb.setHosts(HOSTS);
    assert.deepEqual(r.files.sort(), ['-d.txt', '.f', 'dist/a', 'dist/sub/b', 'e.txt', 'shut/c']);
    assert.deepEqual([r.missing, r.log], [['none'], 'frame 3\n']);
    assert.equal(r.read(`${id}.log`), 'frame 1\rframe 2\rframe 3\n');
    assert.equal(fs.readFileSync(path.join(sb.home('tower'), 'work', 'thesis'), 'utf8'), 'theirs\n');
  });

  await check('a command that fails stops there, and is told from one that was killed', async () => {
    const { id } = await submit('echo one; (exit 7); echo two');
    const j = await reaches(id, 'ended');
    assert.deepEqual([j.outcome, j.exitCode, j.detail, j.log], ['failed', 7, 'exit 7', 'one\n']);
    await fetched(id);
  });

  await check('jobs start in turn, when the quota of the ones before leaves room', async () => {
    const go = path.join(sb.dir, 'go');
    const held = `while [ ! -f ${go} ]; do sleep 0.2; done`;
    const first = await submit(held, { cores: 3 });
    const second = await submit('sleep 1', { cores: 3 });
    const third = await submit(held, { cores: 2, machines: ['mini', 'tower'] });
    await reaches(third.id, 'running');
    const waiting = await until(async () => { const j = await job('status', { id: second.id }); return j.why[0]?.reason.startsWith('needs') && j; }, 'the reason');
    assert.equal(waiting.state, 'waiting');
    assert.match(formatJob(waiting), /waiting, number 1 in the queue, for 3 cores, 512 MB and 5 min\. tower: needs 3 cores, 1\.\d free: 0\.?\d* of 4 in use, [23]\.?\d* more kept for jobs that just started$/);
    assert.match(formatSnapshot(await state()), /room for jobs now: 1\.\d of 3 cores, .* · jobs: 1 running \(3 cores, 512 MB\), 1 waiting\n/);
    write(go, '');
    const [a, b] = [await reaches(first.id, 'ended'), await reaches(second.id, 'ended')];
    assert.ok(Date.parse(b.startedAt) >= Date.parse(a.endedAt), 'one after the other');
    for (const { id } of [first, second, third]) await discard(id);
  });

  await check('a busy machine gets no job until it is not', async () => {
    sb.setHosts({ ...HOSTS, tower: host('tower', { poll: { busy: '4.00', load1: '4.10', busiest: '3.00 node' } }) });
    const { id } = await submit('true');
    await until(async () => /^needs 1 core, 0 free: [34]\.?\d* of 4 in use \(most: node, 3\)$/.test((await job('status', { id })).why[0]?.reason), 'the reason');
    await delay(1500);
    assert.equal((await job('status', { id })).state, 'waiting');
    sb.setHosts(HOSTS);
    assert.equal((await reaches(id, 'ended')).outcome, 'done');
    await fetched(id);
  });

  await check('a peak of a second counts no more than the load of the minute', async () => {
    sb.setHosts({ ...HOSTS, tower: host('tower', { poll: { busy: '4.00', load1: '1.00' } }) });
    const { id } = await submit('sleep 3', { cores: 2 });
    await until(async () => (await state()).machines.find((m) => m.target === 'tower').room.inUseCores >= 0.9, 'the reading');
    const { inUseCores } = (await state()).machines.find((m) => m.target === 'tower').room;
    assert.ok(inUseCores <= 1, `${inUseCores} cores`);
    sb.setHosts(HOSTS);
    await discard(id);
  });

  await check('this machine runs jobs too, held to the share its user set', async () => {
    const config = (share) => fs.writeFileSync(sb.env.DIPLOMAT_CONFIG, JSON.stringify({ remoteMachineLocalShare: share }));
    // Or it would wait for the machine the tests run on to have room.
    const [reads, says] = process.platform === 'darwin' ? ['sysctl', '{ 0.10 0.10 0.10 }'] : ['cut', '0.10'];
    const fake = path.join(sb.env.RM_LOCAL_HOME, 'bin', reads);
    fs.writeFileSync(fake, `#!/bin/sh\ncase "$*" in *loadavg) echo '${says}' ;; *) PATH=/usr/bin:/bin:/usr/sbin:/sbin exec ${reads} "$@" ;; esac\n`, { mode: 0o755 });
    const { cores } = (await state()).local;
    config(0);
    await until(async () => !(await state()).local.room, 'it takes none');
    await refused(submit('true', { machines: ['local'] }), 404, /no usable machine is called "local"/);
    config(100);
    await until(async () => (await state()).local.room?.mostCores === Math.max(1, cores - Math.max(1, Math.round(cores * 0.15))), 'all of it');
    config(50);
    await until(async () => (await state()).local.room?.mostCores === Math.max(1, Math.floor(cores / 2)), 'half of it');
    await refused(submit('true', { machines: ['local'], cores }), 400, /^local can never run it: jobs there can have up to/);
    const { id } = await submit('echo "$PWD ${OPENCODE_SESSION_ID:-none} ${DISPLAY:-none}"', { machines: ['local'] });
    const j = await reaches(id, 'ended');
    assert.equal(j.outcome, 'done', formatJob(j));
    assert.equal(j.log, `${path.join(sb.env.RM_LOCAL_HOME, 'offload', 'jobs', id, 'work')} none none\n`);
    if (process.platform === 'linux') {
      assert.ok(fs.readFileSync(path.join(sb.dir, 'systemctl.log'), 'utf8').includes(`--user set-property --runtime agents.slice CPUQuota=${Math.max(100, cores * 50)}% CPUWeight=10\n`));
    }
    await discard(id);
    fs.rmSync(fake);
  });

  await check('a job over its time, memory or cores is killed, with everything it started', async () => {
    const mark = `${process.pid}.${Date.now() % 1e6}`;
    const time = await submit(`perl -e 'use POSIX; POSIX::setsid(); exec @ARGV' sleep 9${mark} & sleep 9${mark}`);
    await reaches(time.id, 'running');
    shorten(time.id, 2);
    let j = await reaches(time.id, 'ended');
    assert.deepEqual([j.outcome, /^it ran out of its/.test(j.detail)], ['killed', true], formatJob(j));
    assert.throws(() => execFileSync('pgrep', ['-f', `sleep 9${mark}`]), 'nothing of it runs on');
    const memory = await submit(`exec ${process.execPath} -e 'const b = []; setInterval(() => b.push(Buffer.alloc(3e7, 1)), 50)'`, { memoryGb: 0.3 });
    j = await reaches(memory.id, 'ended');
    assert.deepEqual([j.outcome, j.detail], ['killed', 'it reached the 307 MB it asked for']);
    // Enough of them to get over its one core on a busy machine too.
    const cores = await submit('for i in $(seq 24); do (while :; do :; done) & done; wait');
    j = await reaches(cores.id, 'ended', 90000);
    assert.deepEqual([j.outcome, /^it used [\d.]+ cores over a minute, and asked for 1$/.test(j.detail)], ['killed', true], formatJob(j));
    for (const { id } of [time, memory, cores]) await fetched(id);
  });

  await check('a process whose end goes unnoticed for a while does not count as many at once', async () => {
    const { id } = await submit(`exec perl -e 'pipe(R, W); if (!fork) { close R; while ((times)[0] + (times)[1] < 7) { $x++ for 1 .. 1e6 } exit } close W; <R>; sleep 2; wait; sleep 5'`);
    const j = await reaches(id, 'ended', 280000);
    assert.equal(j.outcome, 'done', formatJob(j));
    assert.ok(j.peakCpu < 1.5, formatJob(j));
    await fetched(id);
  });

  await check('more time goes to a job that makes progress, and to no other', async () => {
    const blind = await submit('sleep 250');
    const render = await submit('for i in $(seq 1 200); do touch "f$i.png"; sleep 0.5; done', { progress: { command: 'ls f*.png | wc -l', total: 200 } });
    const stuck = await submit('touch f1.png; sleep 250', { machines: ['mini'], progress: { command: 'ls f*.png | wc -l', total: 200 } });
    await refused(job('extend', { id: 'j-nope', minutes: 5 }), 404, /no job j-nope/);
    await reaches(blind.id, 'running');
    await refused(job('extend', { id: blind.id, minutes: 5 }), 409, /declared no progress command/);
    await until(async () => (await job('status', { id: render.id })).progress?.value > 5, 'progress is read');
    await refused(job('extend', { id: render.id, minutes: 5 }), 409, /^not extended: it needs no more time: at \d+ of 200/);
    // As if it had been given too little.
    const soon = (await job('status', { id: render.id })).usedS + 30;
    await meanwhile((x) => (x.id === render.id ? { ...x, limit: soon } : x), () => shorten(render.id, soon));
    const longer = await job('extend', { id: render.id, minutes: 60 });
    assert.ok(longer.granted >= 2 && longer.granted <= 15, `${longer.granted} min`);
    assert.equal(Number(fs.readFileSync(at('tower', 'jobs', render.id, 'limit'), 'utf8')), longer.limitS);
    await reaches(stuck.id, 'running');
    await delay(2000);
    await refused(job('extend', { id: stuck.id, minutes: 60 }), 409, /^not extended: it has not moved yet: at 1 of 200/);
    for (const { id } of [blind, render, stuck]) { await job('cancel', { id }); await discard(id); }
  });

  await check('a job is cancelled in the queue and while it runs, and what it made is kept', async () => {
    const runs = await submit('echo half > half.txt; sleep 30', { outputs: ['half.txt'], cores: 3 });
    const waits = await submit('true', { cores: 3 });
    await reaches(runs.id, 'running');
    assert.equal((await job('cancel', { id: waits.id })).outcome, 'cancelled');
    await refused(job('status', { id: waits.id }), 410, /is over: it was cancelled before it started/);
    await job('cancel', { id: runs.id });
    assert.equal((await reaches(runs.id, 'ended')).outcome, 'cancelled');
    await refused(job('cancel', { id: runs.id }), 409, /has ended already/);
    assert.equal((await fetched(runs.id)).read('half.txt'), 'half\n');
  });

  await check('a job cancelled while it is being sent is stopped once it is there, without waiting for that', async () => {
    sb.setHosts({ ...HOSTS, tower: host('tower', { slowStartMs: 4000 }) });
    const { id, state: at0 } = await submit('sleep 20');
    assert.equal(at0, 'starting');
    const asked = Date.now();
    assert.equal((await job('cancel', { id })).stopping, true);
    assert.ok(Date.now() - asked < 3500, 'it waited for the start');
    sb.setHosts(HOSTS);
    const j = await reaches(id, 'ended');
    assert.equal(j.outcome, 'cancelled');
    assert.ok(j.usedS < 10, formatJob(j));
    await fetched(id);
  });

  await check('a start that fails puts the job back in the queue, and it runs once', async () => {
    const count = path.join(sb.dir, 'count');
    const src = path.join(sb.dir, 'plain');
    write(path.join(src, 'in.txt'), 'brought\n');
    write(path.join(src, 'node_modules', 'x'), 'left\n');
    sb.setHosts({ ...HOSTS, tower: host('tower', { drop: ' launch ' }) });
    const { id } = await submit(`ls; echo ran >> ${count}`, { inputs: src });
    const back = await until(async () => { const j = await job('status', { id }); return j.state === 'waiting' && j.why.length && j; }, 'it is back in the queue');
    assert.deepEqual(back.why, [{ target: 'tower', reason: 'a job could not be started there a moment ago' }]);
    assert.ok(!fs.existsSync(at('tower', 'jobs', id)), 'nothing of it is left there');
    sb.setHosts(HOSTS);
    const j = await reaches(id, 'ended');
    assert.deepEqual([j.outcome, j.log], ['done', 'in.txt\n'], 'its inputs are still there for the second start');
    assert.equal(fs.readFileSync(count, 'utf8'), 'ran\n');
    await fetched(id);
  });

  await check('a job whose machine goes as it is sent there starts on another', async () => {
    sb.setHosts({ ...HOSTS, tower: host('tower', { drop: '^sh -s$' }) });
    const { id } = await submit('echo here', { machines: ['tower', 'mini'] });
    const j = await reaches(id, 'ended');
    assert.deepEqual([j.target, j.log], ['mini', 'here\n']);
    sb.setHosts(HOSTS);
    await fetched(id);
  });

  await check('a job goes on while its machine is away, paused or the daemon is down', async () => {
    const { id } = await submit('sleep 8; echo through');
    await reaches(id, 'running');
    sb.setHosts({ ...HOSTS, tower: { ...HOSTS.tower, behavior: 'refused' } });
    await until(async () => /^tower has not answered since/.test((await job('status', { id })).trouble), 'the trouble');
    sb.setHosts(HOSTS);
    await until(async () => (await job('status', { id })).trouble === null, 'it is over');
    write(sb.env.DIPLOMAT_CONFIG, JSON.stringify({ remoteMachineExcludeUntil: { tower: new Date(Date.now() + 3600000).toISOString() } }));
    await until(async () => !(await state()).machines.some((m) => m.target === 'tower'), 'it is paused');
    const used = (await job('status', { id })).usedS;
    await until(async () => (await job('status', { id })).usedS > used, 'it is still looked after');
    await refused(submit('true'), 404, /no usable machine/);
    write(sb.env.DIPLOMAT_CONFIG, '{}');
    await meanwhile((x) => x);
    const j = await reaches(id, 'ended');
    assert.deepEqual([j.outcome, j.log], ['done', 'through\n']);
    await until(async () => (await state()).machines.some((m) => m.target === 'tower'), 'it is back');
    await fetched(id);
  });

  await check('a job whose supervisor died is ended and told as lost', async () => {
    const mark = `${process.pid}.${Date.now() % 1e6}`;
    const { id } = await submit(`sleep 8${mark}`);
    await reaches(id, 'running');
    process.kill(Number(fs.readFileSync(at('tower', 'jobs', id, 'supervisor'), 'utf8')), 'SIGKILL');
    const j = await reaches(id, 'ended');
    assert.deepEqual([j.outcome, j.detail], ['lost', 'tower restarted, or its supervisor was killed']);
    assert.throws(() => execFileSync('pgrep', ['-f', `sleep 8${mark}`]), 'it runs on without limits');
    await fetched(id);
  });

  await check('the wait command ends with the job, or when it needs a look', async () => {
    const wait = (id) => new Promise((resolve) => {
      const c = spawn(process.execPath, [CLI, 'wait', id], { stdio: ['ignore', 'pipe', 'pipe'] });
      let out = '';
      for (const s of [c.stdout, c.stderr]) s.on('data', (d) => { out += d; });
      c.on('close', (code) => resolve({ code, out }));
    });
    const ok = await submit('echo fine; sleep 1');
    const bad = await submit('exit 3');
    const slow = await submit('for i in $(seq 1 100); do echo $i > n; sleep 0.5; done', { machines: ['mini'], progress: { command: 'cat n', total: 100 } });
    await reaches(slow.id, 'running');
    const late = wait(slow.id);
    const [a, b] = await Promise.all([wait(ok.id), wait(bad.id)]);
    assert.deepEqual([a.code, b.code], [0, 1]);
    assert.match(a.out, new RegExp(`^${ok.id} \\(test\\) done on tower after .*\\n\\nThe end of its log:\\nfine\\n\\n\\nCall get-job-results with id ${ok.id} for its results`));
    await meanwhile((x) => (x.id === slow.id ? { ...x, limit: 12 } : x));
    const c = await late;
    assert.equal(c.code, 3, c.out);
    assert.match(c.out, /Most of its time is gone\. If it needs more, call extend-job/);
    assert.equal((await wait('j-nope')).code, 2);
    await job('cancel', { id: slow.id });
    for (const { id } of [ok, bad, slow]) await discard(id);
    assert.equal((await wait(ok.id)).code, 1);
    // One that waits for a template which is then deleted.
    const s = await setup('open', { machine: 'tower', name: 'brief', minutes: 5 });
    write(at('tower', 'templates', 'brief', 'x'), 'x');
    await setup('save', { id: s.id });
    sb.setHosts({ ...HOSTS, tower: host('tower', { poll: { busy: '4.00', load1: '9' } }) });
    const stuck = await submit('cat x', { template: 'brief' });
    assert.equal(stuck.state, 'waiting');
    const told = wait(stuck.id);
    await delay(1000);
    await setup('save', { id: (await setup('open', { machine: 'tower', name: 'brief', minutes: 5 })).id, discard: true });
    const d = await told;
    assert.deepEqual([d.code, /LOOK: its template brief is gone: set it up again, or cancel the job/.test(d.out)], [3, true], d.out);
    await job('cancel', { id: stuck.id });
    sb.setHosts(HOSTS);
  });

  await check('a template in use is changed between jobs, and goes when its setup runs out', async () => {
    const s = await setup('open', { machine: 'tower', name: 'node', minutes: 5 });
    assert.equal(s.existed, true);
    const { id } = await submit('cat pkg/lib.txt', { template: 'node' });
    await until(async () => /^its template node is being changed there$/.test((await job('status', { id })).why[0]?.reason), 'it waits');
    write(at('tower', 'templates', 'node', 'pkg', 'lib.txt'), 'second version\n');
    await setup('save', { id: s.id });
    assert.equal((await reaches(id, 'ended')).log, 'second version\n');
    await fetched(id);
    const left = await setup('open', { machine: 'tower', name: 'node', minutes: 5 });
    await meanwhile(null, () => edit('manifests.json', (f) => ({ ...f, manifests: f.manifests.map((m) => ({ ...m, until: new Date(Date.now() - 1000).toISOString() })) })));
    const taken = await callDaemon('POST', '/manifest/clean', { id: left.id });
    assert.match(taken.prompt, /\n- offload\/templates\/node\n/);
    assert.match(taken.prompt, /\(template node\) and left without finishing/);
    assert.deepEqual((await state()).templates, []);
    await refused(setup('save', { id: left.id }), 409, /ran out and its template is being deleted/);
    await refused(setup('open', { machine: 'tower', name: 'node', minutes: 5 }), 409, /is being deleted there: use another name/);
    await callDaemon('POST', '/manifest/end', { id: left.id });
  });

  await check('a template nobody uses is deleted, and one a job waits for is not', async () => {
    for (const name of ['old', 'wanted']) {
      const s = await setup('open', { machine: 'tower', name, minutes: 5 });
      write(at('tower', 'templates', name, 'x'), name);
      await setup('save', { id: s.id });
    }
    sb.setHosts({ ...HOSTS, tower: host('tower', { poll: { busy: '4.00', load1: '9' } }) });
    const { id } = await submit('cat x', { template: 'wanted', machines: undefined });
    // One that cannot be reached for it stays known, to be deleted later.
    sb.setHosts({ ...HOSTS, tower: host('tower', { poll: { busy: '4.00', load1: '9' }, drop: '^sh -s$' }) });
    await meanwhile(null, () => edit('templates.json', (f) => ({ ...f, templates: f.templates.map((t) => ({ ...t, usedAt: '2026-01-01T00:00:00Z' })) })));
    await until(() => /template old on tower is still there/.test(fs.readFileSync(path.join(sb.env.RM_BASE_DIR, 'daemon.log'), 'utf8')), 'it tries');
    await until(async () => (await state()).templates.length === 2, 'it is still known');
    sb.setHosts({ ...HOSTS, tower: host('tower', { poll: { busy: '4.00', load1: '9' } }) });
    await callDaemon('POST', '/scan', { ownerPid: session.pid, full: true });
    await until(async () => (await state()).templates.length === 1, 'one goes');
    await until(() => !fs.existsSync(at('tower', 'templates', 'old')), 'and its folder');
    sb.setHosts(HOSTS);
    assert.equal((await reaches(id, 'ended')).log, 'wanted');
    await fetched(id);
  });

  await check('results nobody fetched are deleted after three days', async () => {
    const { id } = await submit('true');
    await reaches(id, 'ended');
    await meanwhile((x) => ({ ...x, endedAt: new Date(Date.now() - 3.01 * 86400000).toISOString() }));
    await until(async () => !(await state()).jobs.length, 'it is forgotten');
    await until(() => !fs.existsSync(at('tower', 'jobs', id)), 'and deleted there');
  });

  console.log(`JOBS OK — ${checks} checks passed`);
} catch (e) {
  console.error(fs.readFileSync(path.join(sb.env.RM_BASE_DIR, 'daemon.log'), 'utf8').split('\n').slice(-25).join('\n'));
  console.error(e); // the cleanup below may fail too, and would hide it
  throw e;
} finally {
  session.kill('SIGKILL');
  sb.cleanup();
}

function edit(name, change) {
  const f = path.join(sb.env.RM_BASE_DIR, name);
  fs.writeFileSync(f, JSON.stringify(change(JSON.parse(fs.readFileSync(f, 'utf8')))));
}

/// Rewrites the stored jobs as `change` leaves each, and does `other`, with the daemon down.
async function meanwhile(change, other = () => {}) {
  process.kill((await daemonHealth()).pid, 'SIGTERM');
  await until(async () => !(await daemonHealth(300)), 'the daemon stops');
  if (change) edit('jobs.json', (f) => ({ ...f, jobs: f.jobs.map(change) }));
  other();
  await spawnDaemon(12000);
  await attach();
}