// The repair agent opens in the terminal Diplomat published (`spawnTerminal` in
// ~/.diplomat/config.json), and the command it stages actually runs the agent.
//
// Drives the REAL spawnRepairAgent through dispatchRepair (DA_EXPOSE_TEST seam) with a
// fake `osascript` on PATH that records its argv, then runs the staged launcher with a
// fake `claude` and checks the agent ran and its output reached the repair log. That
// `claude` is off the daemon's PATH, as it is for a daemon the applet started under
// launchd: only the rc of the operator's interactive shell (a stub $SHELL) puts it on,
// and that rc execs tmux unless $TMUX is set, as the common "every terminal in tmux"
// snippet does. It also exports a Linear key, in a window holding a Slack token.
// Run: node test/repair-terminal.mjs

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';

const BASE = fs.mkdtempSync(path.join(os.tmpdir(), 'da-repair-term-'));
const BIN = path.join(BASE, 'bin');
const CONFIG = path.join(BASE, 'config.json');
const RECORD = path.join(BASE, 'osascript-argv');
const RC_BIN = path.join(BASE, 'rc-bin');
const SYS = path.join(BASE, 'sys-bin');
const USER_SHELL = path.join(BASE, 'user-shell');
const TMUX = path.join(BASE, 'tmux');
const TMUX_RECORD = path.join(BASE, 'tmux-argv');
const DEFAULT_SHELL = path.join(BASE, 'default-shell');
const TMUX_SECRETS = path.join(BASE, 'tmux-secrets');
const secrets = '"${DIPLOMAT_SLACK_TOKEN-unset}" "${DIPLOMAT_LINEAR_TOKEN-unset}"';
fs.mkdirSync(BIN);
fs.mkdirSync(RC_BIN);
fs.mkdirSync(SYS);
// The system PATH this test hands its daemon and windows: the host tools the scripts
// below call, from wherever the host keeps them (not /usr/bin on NixOS), and no real
// `claude` or terminal.
for (const tool of ['bash', 'mv', 'printenv', 'tee']) {
  fs.symlinkSync(execFileSync('/bin/sh', ['-c', `command -v ${tool}`], { encoding: 'utf8' }).trim(), path.join(SYS, tool));
}
fs.writeFileSync(path.join(BASE, 'fake.json'), '[]');
const script = (file, body) => fs.writeFileSync(file, `#!/bin/sh\n${body}\n`, { mode: 0o755 });
const fake = (name, body) => script(path.join(BIN, name), body);
script(path.join(RC_BIN, 'claude'), `for a; do :; done; printf "claude-ran %s\\n" "$a"; printf 'secrets %s %s\\n' ${secrets}`);
// Only an interactive shell reads its "rc", which hands off to tmux outside one.
script(USER_SHELL, `[ "$1" = -i ] && { [ -n "$TMUX" ] || exit 0; PATH='${RC_BIN}':$PATH; export DIPLOMAT_LINEAR_TOKEN=lin_api_from_rc; }
[ "$2" = -c ] || exit 97; exec /bin/sh -c "$3"`);
// As real tmux: the pane's $SHELL is its default-shell, a shell without that rc, which
// runs a lone command string; more than one argument is run as an argv.
script(DEFAULT_SHELL, `[ "$1" = -i ] && shift; [ "$1" = -c ] || exit 97; exec /bin/sh -c "$2"`);
script(TMUX, `printf '%s\\n' "$@" > '${TMUX_RECORD}'; printf '%s %s' ${secrets} > '${TMUX_SECRETS}'
[ "$3" = new-session ] || exit 98
shift 5; n=$#; for a; do [ "$a" = ';' ] && break; set -- "$@" "$a"; done; shift $n
export TMUX=fake SHELL='${DEFAULT_SHELL}'
[ $# -gt 1 ] || set -- "$SHELL" -c "$1"; exec "$@"`);

process.env.DA_EXPOSE_TEST = '1';
process.env.DA_BASE_DIR = BASE;
process.env.DA_FAKE_DEVICES = path.join(BASE, 'fake.json');
process.env.DIPLOMAT_CONFIG = CONFIG;
process.env.DIPLOMAT_TMUX = TMUX;
const REAL_PATH = process.env.PATH;
process.env.PATH = `${BIN}:${SYS}`;

const { ensureDirs } = await import('../src/state.js');
ensureDirs();
const { allocations, dispatchRepair } = await import('../src/daemon.js');
const { resolveTerminal, openArgv, launcherScript, shq, tmuxBinary } = await import('../src/terminal.js');
const { REPAIRS_DIR } = await import('../src/paths.js');

const delay = (ms) => new Promise((r) => setTimeout(r, ms));
const setTerminal = (v) => fs.writeFileSync(CONFIG, JSON.stringify(v === undefined ? {} : { spawnTerminal: v }));
async function waitFor(file) {
  for (let i = 0; i < 50 && !fs.existsSync(file); i++) await delay(100);
  return fs.existsSync(file);
}

function repair(key) {
  const rec = {
    key, platform: 'ios', udid: key.slice(4), handle: key.slice(4), name: 'iPhone X',
    status: 'repairing', ownerPid: null, agentName: 'repair', bootedByUs: true,
    brokenReason: 'line one\nline "two"', requirements: { platform: 'ios' },
  };
  allocations.set(key, rec);
  dispatchRepair(rec);
  return rec;
}

// ---- resolution -----------------------------------------------------------
setTerminal(undefined);
assert.equal(resolveTerminal('darwin'), 'terminal', 'nothing published: Terminal.app');
setTerminal('ghostty');
assert.equal(resolveTerminal('darwin'), 'ghostty');
setTerminal('iterm');
assert.equal(resolveTerminal('darwin'), 'iterm');
setTerminal('konsole');
assert.equal(resolveTerminal('darwin'), 'terminal', 'a Linux key is not a Mac terminal');
assert.equal(resolveTerminal('linux'), 'konsole');
fs.writeFileSync(CONFIG, '{not json');
assert.equal(resolveTerminal('darwin'), 'terminal', 'corrupt config degrades to the fallback');
setTerminal(undefined);
fake('gnome-terminal', 'exit 0');
fake('kitty', 'exit 0');
assert.equal(resolveTerminal('linux'), 'gnome-terminal', 'unpublished on Linux: first installed');
assert.deepEqual(openArgv('gnome-terminal', '/x/l.sh'), ['gnome-terminal', ['--', '/bin/sh', '/x/l.sh']]);
assert.deepEqual(openArgv('kitty', '/x/l.sh'), ['kitty', ['/bin/sh', '/x/l.sh']]);
console.log('ok   resolution + Linux argv');

// ---- the published terminal opens the window, end to end -------------------
// macOS drives Ghostty through osascript; Linux runs the terminal's own argv.
const MAC = process.platform === 'darwin';
const OPENER = MAC ? 'osascript' : 'konsole';
const OPENER_TMUX = path.join(BASE, 'opener-tmux');
// Renamed into place, as the record is read the moment it exists.
fake(OPENER, `printf '%s\\n' "\${TMUX-unset}" "\${TMUX_PANE-unset}" > '${OPENER_TMUX}'
printf '%s\\n' "$@" > '${RECORD}.tmp' && mv '${RECORD}.tmp' '${RECORD}'`);
setTerminal(MAC ? 'ghostty' : 'konsole');
// A daemon started from the operator's tmux pane.
process.env.TMUX = '/tmp/tmux-1000/default,4321,7';
process.env.TMUX_PANE = '%7';
const r = repair('ios:FIRST');
assert.ok(await waitFor(RECORD), `${OPENER} was never invoked`);
delete process.env.TMUX;
delete process.env.TMUX_PANE;
// Linux only: a macOS window takes its env from the terminal app, not osascript.
if (!MAC) assert.equal(fs.readFileSync(OPENER_TMUX, 'utf8'), 'unset\nunset\n', 'the window inherited the daemon\'s $TMUX');
const argv = fs.readFileSync(RECORD, 'utf8');
let launcher;
if (MAC) {
  assert.match(argv, /tell application "Ghostty" to new window with configuration \{command:"\/bin\/sh '[^']+\.sh'"\}/);
  assert.doesNotMatch(argv, /"Terminal"/);
  launcher = argv.match(/\/bin\/sh '([^']+)'/)[1];
} else {
  const lines = argv.trim().split('\n');
  assert.deepEqual(lines.slice(0, 2), ['-e', '/bin/sh']);
  launcher = lines[2];
}
assert.equal(path.dirname(launcher), REPAIRS_DIR);

// The staged command really runs the agent, in tmux under the operator's interactive
// $SHELL and with the multi-line reason intact, and tees into the log the record
// points at.
const TERM_ENV = { PATH: SYS, SHELL: USER_SHELL, DIPLOMAT_SLACK_TOKEN: 'xoxp-from-window' };
const ran = spawnSync('/bin/sh', [launcher], { input: '\n', encoding: 'utf8', env: TERM_ENV });
assert.equal(ran.status, 0, ran.stderr);
// Closing the window only detaches tmux: the session has to end with it, agent and all.
// Its own server, so the agent's `tmux kill-server` reaches nobody else's sessions.
const session = `diplomat-repair-${path.basename(launcher, '.sh')}`;
assert.equal(fs.readFileSync(TMUX_RECORD, 'utf8'), [
  '-L', session, 'new-session', '-s', session, '/bin/sh', launcher, USER_SHELL,
  ';', 'set-option', 'destroy-unattached', 'on', ''].join('\n'));
assert.match(ran.stdout, /claude-ran A device managed/);
assert.match(ran.stdout, /press Enter to close/);
assert.match(fs.readFileSync(r.repairLog, 'utf8'), /^claude-ran A device managed/);
assert.match(fs.readFileSync(launcher, 'utf8'), /line one\nline "two"/);
// Neither the agent nor its tmux server holds the window's token or the rc's.
assert.equal(ran.stdout.match(/^secrets .*$/m)?.[0], 'secrets unset unset');
assert.equal(fs.readFileSync(TMUX_SECRETS, 'utf8'), 'unset unset');

// Already in tmux (Terminal/iTerm type into the operator's tmux pane): no second one.
fs.rmSync(TMUX_RECORD);
const inTmux = spawnSync('/bin/sh', [launcher], { input: '\n', encoding: 'utf8', env: { ...TERM_ENV, TMUX: 'outer' } });
assert.match(inTmux.stdout, /claude-ran A device managed/);
assert.equal(fs.existsSync(TMUX_RECORD), false, 'nested a tmux session');

// The window holds its output until someone has read it.
const held = spawn('/bin/sh', [launcher], { stdio: ['pipe', 'ignore', 'ignore'], env: TERM_ENV });
await delay(500);
assert.equal(held.exitCode, null, 'the launcher exited without waiting for Enter');
held.stdin.end('\n');
await new Promise((res) => held.on('exit', res));
console.log(`ok   ${MAC ? 'Ghostty' : 'konsole'} window runs the agent`);

// No $SHELL (a Linux terminal inheriting the daemon's env): bash, with the window's own
// PATH ahead of the daemon's. HOME keeps the real rc files out of it.
const runs = (file, env) => {
  const out = spawnSync('/bin/sh', [file], { input: '\n', encoding: 'utf8', env: { HOME: BASE, ...env } });
  assert.equal(out.status, 0, out.stderr);
  assert.match(out.stdout, /claude-ran x/);
};
let nStaged = 0;
const staged = (daemonPath, tmux = '/nonexistent-tmux') => {
  const file = path.join(BASE, `fallback-${nStaged++}.sh`);
  const saved = process.env.PATH;
  process.env.PATH = daemonPath;
  process.env.DIPLOMAT_TMUX = tmux;
  try { fs.writeFileSync(file, launcherScript('claude x', file)); } finally {
    process.env.PATH = saved;
    process.env.DIPLOMAT_TMUX = TMUX;
  }
  return file;
};
fs.writeFileSync(path.join(BASE, '.bashrc'), `PATH='${RC_BIN}':$PATH\n`);
runs(staged(SYS), { PATH: SYS });
fs.rmSync(path.join(BASE, '.bashrc'));
runs(staged(SYS), { PATH: `${RC_BIN}:${SYS}` });
// A bash /bin/sh's $SHELL, on any /bin/sh: filled in from passwd, not exported.
const FILLED = path.join(BASE, 'filled.sh');
fs.writeFileSync(FILLED, `SHELL=/nonexistent-login-shell; . ${shq(staged(SYS))}\n`);
runs(FILLED, { PATH: `${RC_BIN}:${SYS}` });
runs(staged(`${RC_BIN}:${SYS}`), { PATH: SYS });
const DAEMON_BIN = path.join(BASE, 'daemon-bin');
fs.mkdirSync(DAEMON_BIN);
script(path.join(DAEMON_BIN, 'claude'), 'echo claude-ran daemon');
const order = spawnSync('/bin/sh', [staged(`${DAEMON_BIN}:${SYS}`)],
  { input: '\n', encoding: 'utf8', env: { HOME: BASE, PATH: `${RC_BIN}:${SYS}` } });
assert.match(order.stdout, /claude-ran x/, 'the daemon\'s PATH shadowed the window\'s');
// The fallback is exported and handed to the run inside tmux: bash from PATH (NixOS
// keeps it off /bin), sh without one.
const TMUX_SHELL = path.join(BASE, 'tmux-shell');
script(path.join(BASE, 'env-tmux'), `printf '%s\\n' "$(printenv SHELL)" "$8" > '${TMUX_SHELL}'`);
const NO_BASH = path.join(BASE, 'no-bash');
const SW = path.join(BASE, 'sw');
fs.mkdirSync(NO_BASH);
fs.mkdirSync(SW);
fs.symlinkSync(execFileSync('/bin/sh', ['-c', 'command -v printenv'], { encoding: 'utf8' }).trim(), path.join(NO_BASH, 'printenv'));
script(path.join(SW, 'bash'), 'exit 0');
const fallback = (daemonPath) => {
  spawnSync('/bin/sh', [staged(daemonPath, path.join(BASE, 'env-tmux'))], { env: { HOME: BASE, PATH: NO_BASH } });
  return fs.readFileSync(TMUX_SHELL, 'utf8');
};
assert.equal(fallback(SW), `${SW}/bash\n${SW}/bash\n`);
assert.equal(fallback(NO_BASH), '/bin/sh\n/bin/sh\n');
console.log('ok   no $SHELL: bash, window PATH, then the daemon\'s');

// tmux: Linux takes it from PATH, as review.terminal_argv does; macOS keeps
// TerminalFocus.binary's fixed list, an app started by launchd or Finder having no shell PATH.
fake('tmux', 'exit 0');
delete process.env.DIPLOMAT_TMUX;
assert.equal(tmuxBinary('linux'), path.join(BIN, 'tmux'));
assert.notEqual(tmuxBinary('darwin'), path.join(BIN, 'tmux'));
process.env.DIPLOMAT_TMUX = TMUX;
assert.equal(tmuxBinary('linux'), TMUX, 'DIPLOMAT_TMUX wins');
fs.rmSync(path.join(BIN, 'tmux'));
console.log('ok   tmux lookup');

// ---- Terminal.app and iTerm keep the input settle ---------------------------
if (MAC) {
  for (const [term, app] of [['terminal', 'Terminal'], ['iterm', 'iTerm']]) {
    fs.rmSync(RECORD, { force: true });
    setTerminal(term);
    repair(`ios:${term.toUpperCase()}`);
    assert.ok(await waitFor(RECORD), `${term}: osascript was never invoked`);
    const s = fs.readFileSync(RECORD, 'utf8');
    assert.match(s, new RegExp(`tell application "${app}"`));
    assert.match(s, /delay 5/);
    // Typed into the window the script just opened, not a second one.
    assert.match(s, term === 'terminal' ? /do script "[^"]+" in t$/m : /tell current session of w to write text/);
  }
  console.log('ok   Terminal / iTerm');
}

// ---- a terminal that cannot be launched does not take the daemon down -------
fs.rmSync(path.join(BIN, OPENER));
process.env.PATH = BIN;
repair('ios:MISSING');
await delay(500);
const logText = fs.readFileSync(path.join(BASE, 'daemon.log'), 'utf8');
assert.match(logText, /repair: terminal failed ios:MISSING/);
assert.doesNotMatch(logText, /repair: agent dispatched ios:MISSING/);
assert.match(logText, /repair: agent dispatched ios:FIRST/);
process.env.PATH = REAL_PATH;
console.log(`ok   missing ${OPENER} is logged, daemon survives`);

fs.rmSync(BASE, { recursive: true, force: true });
console.log('PASS repair-terminal');
process.exit(0);
