#!/usr/bin/env node
// For an agent to run in the background, so that its own session is told when a job ends:
//   node cli.js wait <job id>
// It prints the job and exits: 0 when the job is done, 1 when it ended any other way, 3 when it
// still runs but needs a look (it stalled, or most of its time is gone), 2 on a wrong call.
// Run again, it waits past what it has just told.

import { setTimeout as delay } from 'node:timers/promises';
import { callDaemon, daemonHealth, spawnDaemon } from './ipc.js';
import { formatJob } from './format.js';

const [, , verb, id] = process.argv;
if (verb !== 'wait' || !id) {
  console.error('usage: node cli.js wait <job id>');
  process.exit(2);
}

const NEARLY_OVER = 0.8;
// What a look would find now: a stall, or time running out on a job that can be extended.
const needs = (j) => [
  ...(j.state === 'running' && j.trouble ? ['trouble'] : []),
  ...(j.state === 'running' && j.canExtend && j.usedS >= NEARLY_OVER * j.limitS ? [`time of ${j.limitS}`] : []),
];

let told = null;
for (let misses = 0; ;) {
  let job;
  try {
    if (!(await daemonHealth())) await spawnDaemon(12000);
    job = await callDaemon('POST', '/job/status', { id, lines: 20 });
    misses = 0;
  } catch (e) {
    // Anything but a wrong id or a job fetched already may pass: a daemon restarting.
    if (e.statusCode === 404 || e.statusCode === 410 || ++misses > 20) { console.error(e.message); process.exit(e.statusCode === 410 ? 1 : 2); }
    await delay(5000);
    continue;
  }
  const now = needs(job);
  told ??= now;
  told = told.filter((n) => now.includes(n));
  const fresh = now.filter((n) => !told.includes(n));
  if (job.state === 'ended' || fresh.length) {
    console.log(formatJob(job));
    if (job.log) console.log(`\nThe end of its log:\n${job.log}`);
    if (job.state === 'ended') {
      console.log(`\nCall get-job-results with id ${id} for its ${job.outcome === 'done' ? 'results' : 'log and whatever it made'}.`);
      process.exit(job.outcome === 'done' ? 0 : 1);
    }
    console.log(fresh.some((n) => n !== 'trouble')
      ? '\nMost of its time is gone. If it needs more, call extend-job, which checks that it still makes progress.'
      : '\nLook at it: cancel-job ends one that hangs. Run this again to keep waiting.');
    process.exit(3);
  }
  await delay(Number(process.env.RM_WAIT_MS) || 5000);
}