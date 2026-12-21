// After an Xcode update, Xcode's simctl script runs `xcodebuild -runFirstLaunch`, an
// admin-password dialog that waits for an answer, until the CoreSimulator framework is
// updated. The allocator runs no simctl while that is pending, and a simctl call that
// times out leaves nothing it started running.
//
// A fake `xcrun` first on PATH resolves simctl to a script shaped like Xcode 27.3's,
// whose `xcodebuild` records each run.
// Run: node test/simctl-first-launch.mjs

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
import { onInterrupt } from './lib/interrupt.mjs';

const BASE = fs.mkdtempSync(path.join(os.tmpdir(), 'da-first-launch-'));
const BIN = path.join(BASE, 'Developer', 'usr', 'bin');
const PLIST = path.join(BASE, 'CoreSimulator-Info.plist');
const RUNS = path.join(BASE, 'first-launch.pids');
const HANG = path.join(BASE, 'hang');
const CALLS = path.join(BASE, 'xcrun.log');
const pids = () => (fs.existsSync(RUNS) ? fs.readFileSync(RUNS, 'utf8').trim().split('\n').map(Number) : []);
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };
const cleanup = () => {
  for (const pid of pids()) { try { process.kill(pid, 'SIGKILL'); } catch {} }
  fs.rmSync(BASE, { recursive: true, force: true });
};
onInterrupt(cleanup);
fs.mkdirSync(BIN, { recursive: true });

const script = (name, body) => fs.writeFileSync(path.join(BIN, name), body, { mode: 0o755 });
script('xcrun', `#!/bin/sh
echo "$*" >> '${CALLS}'
case "$1" in
  --find) echo "${BIN}/$2" ;;
  *) tool=$1; shift; exec "${BIN}/$tool" "$@" ;;
esac
`);
// Xcode's script, with PlistBuddy's output for each plist below where there is none (Linux).
script('simctl', `#!/usr/bin/env bash
DEVELOPER_DIR=\${0%/usr/bin/*}

PlistBuddy() {
    if [[ -x /usr/libexec/PlistBuddy ]]; then /usr/libexec/PlistBuddy "$@"
    elif [[ ! -f "$3" ]]; then echo "File Doesn't Exist, Will Create: $3"; return 1
    else sed -n 's:.*<string>\\(.*\\)</string>.*:\\1:p' "$3"; fi
}

EXPECTED_VERSION="1215.3"
CURRENT_VERSION="$(PlistBuddy -c "Print :CFBundleVersion" "${PLIST}" 2>/dev/null)"

canonicalize_version() {
    local v="$1"
    while [[ "\${v}" =~ \\.0$ ]]; do
        v="\${v%.0}"
    done
    printf '%s' "\${v}"
}

version_is_older() {
    local v1="$(canonicalize_version "$1")"
    local v2="$(canonicalize_version "$2")"
    [[ "$(printf '%s\\n%s\\n' "\${v1}" "\${v2}" | sort --version-sort | head -n1)" == "\${v1}" ]] && [[ "\${v1}" != "\${v2}" ]]
}

if [[ -z "\${CURRENT_VERSION}" ]] || version_is_older "\${CURRENT_VERSION}" "\${EXPECTED_VERSION}"; then
    "\${DEVELOPER_DIR}/usr/bin/xcodebuild" -runFirstLaunch >&2
fi
exec "\${DEVELOPER_DIR}/usr/bin/simctl-real" "\${@}"
`);
script('xcodebuild', `#!/bin/sh
echo $$ >> '${RUNS}'
[ -f '${HANG}' ] && exec sleep 30
exit 0
`);
script('simctl-real', `#!/bin/sh
echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-18-5":[{"udid":"U1","name":"iPhone 16","state":"Shutdown","isAvailable":true}]}}'
`);

// CoreSimulator's Info.plist at `version`; '' has no CFBundleVersion, null is no file.
const installed = (version) => {
  if (version == null) { fs.rmSync(PLIST, { force: true }); return; }
  const key = version ? `\t<key>CFBundleVersion</key>\n\t<string>${version}</string>\n` : '';
  fs.writeFileSync(PLIST, `<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n<dict>\n${key}</dict>\n</plist>\n`);
};
const label = (version) => (version == null ? 'no Info.plist' : version || 'no CFBundleVersion');
const reset = () => { for (const f of [RUNS, CALLS, HANG]) fs.rmSync(f, { force: true }); };

process.env.PATH = `${BIN}${path.delimiter}${process.env.PATH}`;
delete process.env.DA_FAKE_DEVICES; // the real simctl paths
const dev = await import('../src/devices.js');

let ok = 0;
const pass = (m) => { ok++; console.log(`  PASS ${m}`); };

try {
  for (const version of ['1174.21', '']) {
    installed(version);
    reset();
    assert.deepEqual(await dev.listApple(), []);
    await dev.bootIOS('U1');
    await dev.shutdownIOS('U1');
    await dev.eraseIOS('U1');
    assert.equal(await dev.motionHash({ key: 'ios:U1', platform: 'ios', udid: 'U1' }), null);
    assert.deepEqual(pids(), [], 'a simctl call ran xcodebuild -runFirstLaunch');
    assert.ok(!/^simctl/m.test(fs.readFileSync(CALLS, 'utf8')), 'simctl ran while first launch was pending');
    assert.equal(dev.xcodeFirstLaunchPending, true);
    // The script agrees: run, it would have opened the dialog.
    await dev.run(path.join(BIN, 'simctl'), ['list']);
    assert.equal(pids().length, 1, 'the script did not run first launch, so it was not pending');
    pass(`CoreSimulator ${label(version)}: no simctl call, no first-launch run`);
  }

  for (const version of ['1215.3', '1215.3.0', '1216', '1215.10', null]) {
    installed(version);
    reset();
    assert.deepEqual((await dev.listApple()).map((d) => d.udid), ['U1']);
    assert.deepEqual(pids(), [], 'the script ran first launch, so it was pending');
    assert.equal(dev.xcodeFirstLaunchPending, false);
    pass(`CoreSimulator ${label(version)}: simctl runs, and the script asks for nothing`);
  }

  // The script blocked on first launch past the call's timeout.
  installed('1174.21');
  reset();
  fs.writeFileSync(HANG, '');
  const t0 = Date.now();
  const r = await dev.run('xcrun', ['simctl', 'list'], { timeout: 3000 });
  const ms = Date.now() - t0;
  assert.equal(r.ok, false);
  assert.ok(ms < 10000, `the timed-out simctl returned after ${ms} ms`);
  const [hung] = pids();
  assert.ok(hung, 'xcodebuild never started');
  for (let i = 0; i < 40 && alive(hung); i++) await new Promise((res) => setTimeout(res, 50));
  assert.ok(!alive(hung), `xcodebuild -runFirstLaunch (pid ${hung}) outlived the timed-out simctl`);
  pass('a timed-out simctl leaves no xcodebuild running');

  console.log(`\nSIMCTL FIRST LAUNCH OK — ${ok} assertions passed`);
} catch (e) {
  console.error('\nSIMCTL FIRST LAUNCH FAILED:', e.message);
  process.exitCode = 1;
} finally {
  cleanup();
}
