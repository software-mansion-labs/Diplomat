// How many devices may be booted at once. Simulators and emulators run on the same cores and
// memory, so they share one ceiling. Pure: the daemon passes in the pool, its leases and the
// readings (readings.js). Only a boot is ever refused; a device that is already booted can be
// handed out at any load.

const MAX_DEFAULT = 5;

// A vega device is outside the limits: the daemon neither boots it nor sees it run.
const counts = (platform) => platform !== 'vega';

// From Diplomat's config.json; a ceiling that is not a whole number from 1 to 10 is the
// default, as both front-ends read it.
export function limitSettings(config) {
  const max = config.deviceMaxRunning;
  return {
    followLoad: config.deviceLimitsFollowLoad === true,
    max: Number.isInteger(max) && max >= 1 && max <= 10 ? max : MAX_DEFAULT,
  };
}

// What runs here and what may hold the next boot.
//   booted       pool devices that are booted and not being shut down, held by anyone or no one
//   allocations  the daemon's lease table
//   lastBootAt   when a boot last ended, in ms, or 0
//   readings     {loadPerCore, memoryShort: why memory is short, or null}
export function survey({ settings, booted, allocations, lastBootAt, now, readings, settleMs, maxLoad }) {
  const up = new Set(booted.map((d) => d.key));
  let booting = false;
  for (const a of allocations) {
    // One in repair counts while the pool lists it as booted: the repair may have it off.
    if (a.source === 'remote' || a.status === 'repairing' || !counts(a.platform)) continue;
    up.add(a.key);
    if (a.status === 'booting' && a.bootedByUs) booting = true;
  }
  let held = null;
  if (settings.followLoad) {
    if (booting) held = { limit: 'boot', reason: 'another device is booting, and they boot one at a time' };
    else if (now - lastBootAt < settleMs) {
      held = { limit: 'settle', reason: `a device booted less than ${Math.ceil(settleMs / 1000)} s ago, so its load does not show yet` };
    } else if (readings.loadPerCore > maxLoad) {
      held = { limit: 'load', reason: `load is ${readings.loadPerCore.toFixed(1)} per core, above ${maxLoad.toFixed(1)}` };
    } else if (readings.memoryShort) held = { limit: 'memory', reason: readings.memoryShort };
  }
  return { settings, up, held, loadPerCore: readings.loadPerCore };
}

// Why a device of `platform` may not be booted now, as {limit, reason}, or null. `leaving`
// is the key of a device that is shut down once this one is up: it takes no place under the
// ceiling, but its load is there.
export function bootRefusal(s, platform, leaving = null) {
  if (!counts(platform)) return null;
  const { max } = s.settings;
  const running = s.up.size - (s.up.has(leaving) ? 1 : 0);
  if (running >= max) {
    return {
      limit: 'running',
      reason: running === max ? `${running} of ${max} devices are running`
        : `${running} devices are running, above the limit of ${max}`,
    };
  }
  // With nothing booted, waiting could be forever: the load is not the devices'.
  return s.up.size ? s.held : null;
}

// The snapshot's `limits`.
export function publicLimits(s) {
  const { followLoad, max } = s.settings;
  const running = s.up.size;
  return {
    followLoad,
    max,
    effective: s.held ? Math.min(max, running || 1) : max,
    running,
    held: s.held?.reason ?? null,
    loadPerCore: s.loadPerCore == null ? null : Math.round(s.loadPerCore * 10) / 10,
  };
}
