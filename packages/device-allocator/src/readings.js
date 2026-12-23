// This machine's load and memory, for limits.js.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { run } from './devices.js';
import { readConfig } from './state.js';

// Absent when this package stands alone, which leaves memory ungated unless the settings
// name a floor.
const CORE_CONFIG = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', '..', 'diplomat-core', 'assets', 'config.json');

// Test-only: a JSON file standing in for the machine, {loadPerCore, availablePct, pressure}.
function fakeReadings() {
  const p = process.env.DA_FAKE_LOAD;
  return p ? JSON.parse(fs.readFileSync(p, 'utf8')) : null;
}

export async function takeReadings() {
  const fake = fakeReadings();
  const memory = fake ?? await readMemory();
  return {
    loadPerCore: fake ? fake.loadPerCore : os.loadavg()[0] / os.cpus().length,
    memoryShort: memory && memoryShort(memory, memoryFloors()),
  };
}

async function readMemory() {
  if (process.platform === 'darwin') {
    const r = await run('/usr/sbin/sysctl', ['-n', 'kern.memorystatus_level', 'kern.memorystatus_vm_pressure_level'], { timeout: 5000 });
    const [availablePct, pressure] = r.stdout.trim().split('\n').map(Number);
    return r.ok && Number.isInteger(availablePct) ? { availablePct, pressure } : null;
  }
  try {
    const text = fs.readFileSync('/proc/meminfo', 'utf8');
    const kib = (name) => Number(new RegExp(`^${name}:\\s+(\\d+)`, 'm').exec(text)?.[1]);
    const pct = Math.floor((kib('MemAvailable') * 100) / kib('MemTotal'));
    return Number.isFinite(pct) ? { availablePct: pct } : null;
  } catch { return null; }
}

// The rule automatic agents start by: MemoryFloor.swift and memfloor.py are its twins, and
// document it.
export function memoryShort({ availablePct, pressure }, { floor, stop }) {
  const pressed = { 2: 'warning', 4: 'critical' }[pressure];
  const critical = stop > 0 && (availablePct < stop || pressed === 'critical');
  if (!critical && !(floor > 0 && (availablePct < floor || pressed))) return null;
  if (pressed) return `macOS reports ${pressed} memory pressure (${availablePct}% of memory available)`;
  return `${availablePct}% of memory available, under the ${critical ? stop : floor}% floor`;
}

export function memoryFloors(env = process.env, config = readConfig()) {
  let asset = {};
  try { asset = JSON.parse(fs.readFileSync(CORE_CONFIG, 'utf8')); } catch {}
  const pct = (override, key, most) => {
    if (/^\d+$/.test(env[override] ?? '')) return Number(env[override]);
    const set = config[key];
    if (typeof set === 'number' && set >= 0 && set <= most) return Math.ceil(set);
    return typeof asset[key] === 'number' && asset[key] >= 0 ? Math.ceil(asset[key]) : 0;
  };
  const floor = pct('DIPLOMAT_MIN_FREE_MEMORY_PCT', 'minFreeMemoryPct', 90);
  const stop = pct('DIPLOMAT_MEMORY_STOP_PCT', 'memoryStopPct', 50);
  return { floor, stop: floor > 0 ? Math.min(stop, floor) : stop };
}
