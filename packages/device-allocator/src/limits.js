// How many simulators and emulators may be booted at once. Pure: the daemon passes in the
// pool, its leases and the readings (readings.js). Only a boot is ever refused; a device
// that is already booted can be handed out at any load.

import { isAndroidPlatform, isApplePlatform } from './devices.js';

export const FAMILIES = ['simulators', 'emulators'];
const CEILING_KEYS = { simulators: 'deviceMaxSimulators', emulators: 'deviceMaxEmulators' };
export const CEILING_DEFAULT = 5;

// null: no limit here covers it (vega).
export function familyOf(platform) {
  if (isApplePlatform(platform)) return 'simulators';
  if (isAndroidPlatform(platform)) return 'emulators';
  return null;
}

// From Diplomat's config.json; a ceiling that is not a whole number from 1 to 10 is the
// default, as both front-ends read it.
export function limitSettings(config) {
  const ceiling = (v) => (Number.isInteger(v) && v >= 1 && v <= 10 ? v : CEILING_DEFAULT);
  return {
    followLoad: config.deviceLimitsFollowLoad === true,
    max: Object.fromEntries(FAMILIES.map((f) => [f, ceiling(config[CEILING_KEYS[f]])])),
  };
}

// What runs here and what may hold the next boot.
//   booted       pool devices that are booted and not being shut down, held by anyone or no one
//   allocations  the daemon's lease table
//   lastBootAt   when a boot last ended, in ms, or 0
//   readings     {loadPerCore, memoryShort: why memory is short, or null}
export function survey({ settings, booted, allocations, lastBootAt, now, readings, settleMs, maxLoad }) {
  const up = new Map(booted.map((d) => [d.key, familyOf(d.platform)]));
  let booting = false;
  for (const a of allocations) {
    // One in repair counts while the pool lists it as booted: the repair may have it off.
    if (a.source === 'remote' || a.status === 'repairing') continue;
    up.set(a.key, familyOf(a.platform));
    if (a.status === 'booting' && a.bootedByUs) booting = true;
  }
  for (const [key, family] of up) if (!family) up.delete(key);
  const running = Object.fromEntries(FAMILIES.map((f) => [f, [...up.values()].filter((x) => x === f).length]));
  let held = null;
  if (settings.followLoad) {
    if (booting) held = { limit: 'boot', reason: 'another device is booting, and they boot one at a time' };
    else if (now - lastBootAt < settleMs) {
      held = { limit: 'settle', reason: `a device booted less than ${Math.ceil(settleMs / 1000)} s ago, so its load does not show yet` };
    } else if (readings.loadPerCore > maxLoad) {
      held = { limit: 'load', reason: `load is ${readings.loadPerCore.toFixed(1)} per core, above ${maxLoad.toFixed(1)}` };
    } else if (readings.memoryShort) held = { limit: 'memory', reason: readings.memoryShort };
  }
  return { settings, up, running, held, loadPerCore: readings.loadPerCore };
}

// Why a device of `platform` may not be booted now, as {limit, reason}, or null. `leaving`
// is the key of a device that is shut down once this one is up: it takes no place under the
// ceiling, but its load is there.
export function bootRefusal(s, platform, leaving = null) {
  const family = familyOf(platform);
  if (!family) return null;
  const max = s.settings.max[family];
  const running = s.running[family] - (s.up.get(leaving) === family ? 1 : 0);
  if (running >= max) {
    return {
      limit: family,
      reason: running === max ? `${running} of ${max} ${family} are running`
        : `${running} ${family} are running, above the limit of ${max}`,
    };
  }
  // With nothing booted, waiting could be forever: the load is not the devices'.
  return s.up.size ? s.held : null;
}

// The snapshot's `limits`.
export function publicLimits(s) {
  const family = (f) => {
    const max = s.settings.max[f];
    const effective = s.held ? Math.min(max, s.up.size ? s.running[f] : 1) : max;
    return { max, effective, running: s.running[f] };
  };
  return {
    followLoad: s.settings.followLoad,
    simulators: family('simulators'),
    emulators: family('emulators'),
    held: s.held?.reason ?? null,
    loadPerCore: s.loadPerCore == null ? null : Math.round(s.loadPerCore * 10) / 10,
  };
}
