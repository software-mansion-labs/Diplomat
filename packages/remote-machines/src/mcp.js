#!/usr/bin/env node
// The per-agent stdio MCP server. Claude Code launches one per session; it is a thin
// forwarder to the shared remote-machines daemon, which it starts. Its pid tells the
// daemon a session is still around.
//
// The steering lives in three places an agent cannot miss: the `instructions` on the
// handshake (injected whenever the server is connected), `list-machines` marked
// alwaysLoad, and the tool description itself.

import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { ListToolsRequestSchema, CallToolRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { callDaemon, daemonHealth, spawnDaemon } from './ipc.js';
import { MAX_MINUTES } from './paths.js';
import { clock, formatJob, formatResults, formatSetup, formatSnapshot, size } from './format.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OWNER_PID = process.pid;

const CLI = path.join(__dirname, 'cli.js');

const INSTRUCTIONS =
  'Other machines on this network run jobs for the agents here, and this machine is shared by many agents at ' +
  'once. For ANY task that produces an artifact - a build, a compiled binary or app bundle, a test or lint run, ' +
  'a package, a container image, a render or video, generated docs, a dataset, a benchmark - PREFER submitting ' +
  'it as a job instead of running it here. Jobs wait in one queue, and each starts once a machine has room for ' +
  'it, so nothing there is ever overloaded.\n' +
  '1. Call list-machines: what each machine can do, its operator\'s note, its templates and the room it has.\n' +
  '2. If no template there has what your job needs, call setup-template. It opens the machine to you over SSH for ' +
  'the minutes you ask, ONLY to put packages, checkouts and caches into one folder, which every job then starts ' +
  'from a fresh copy of. Close it with save-template. SSH is for nothing else: no build, test, render or other ' +
  'work ever runs over it.\n' +
  '3. Call submit-job with the command, the machines it can run on and its quota: cores, memory, minutes. Over its ' +
  'memory or time a job is killed, over its cores it is slowed down to them or killed. Declare what it needs with ' +
  'some margin, but no more: a smaller job starts sooner.\n' +
  `4. Run \`node '${CLI}' wait <job id>\` in the background. It exits when the job has ended or needs a look. ` +
  'extend-job gives more time only to a job that declared progress and still makes it.\n' +
  '5. Call get-job-results, which brings back its outputs and log, and deletes the job there.\n' +
  'Run it here instead when list-machines shows no machine that can do it, or when the work needs something only ' +
  'this machine has (its simulators and devices, its GUI, its local services, credentials that must not leave ' +
  'it). Never send secrets (.env files, keys, tokens) to a remote.';

const JOB_ID = { type: 'string', description: 'The id submit-job returned.' };
const SETUP_ID = { type: 'string', description: 'The id setup-template returned.' };
const MINUTES = { type: 'number', minimum: 1, maximum: MAX_MINUTES };

const TOOLS = [
  {
    name: 'list-machines',
    description:
      'List the machines that run jobs, best first: what each can do (OS, CPU, GPU, RAM, the common tools on ' +
      'its PATH), its operator\'s note, its templates, and the room it has for jobs right now, plus this machine for ' +
      'comparison. Call it BEFORE any build, test run or other work that produces an artifact, and submit that ' +
      'work with submit-job. Load is re-read every minute; pass refresh: true to rediscover machines and ' +
      're-read everything now (takes a few seconds).',
    inputSchema: {
      type: 'object',
      properties: {
        refresh: { type: 'boolean', description: 'Rediscover machines and re-read their capabilities and load before answering.' },
      },
      required: [],
    },
  },
  {
    name: 'setup-template',
    description:
      'Open a machine to direct SSH for a limited time, to make a template or change one: a folder with the ' +
      'packages, checkouts and caches your jobs need, which each job starts from a copy of. Reuse one that ' +
      'list-machines shows when it fits. Install and download only; builds, tests and renders are jobs. Jobs ' +
      'that start from a template wait while it is being changed. If the time runs out first, the folder is deleted.',
    inputSchema: {
      type: 'object',
      properties: {
        machine: { type: 'string', description: 'The machine, as list-machines names it.' },
        name: { type: 'string', description: 'Up to 40 lowercase letters, digits and dashes, after the project and what it is for: "argent-node".' },
        minutes: { ...MINUTES, description: `How long you need, up to ${MAX_MINUTES}.` },
      },
      required: ['machine', 'name', 'minutes'],
    },
  },
  {
    name: 'extend-setup',
    description: 'Keep a template\'s setup open for longer.',
    inputSchema: {
      type: 'object',
      properties: { id: SETUP_ID, minutes: { ...MINUTES, description: 'How long you still need, counted from now.' } },
      required: ['id', 'minutes'],
    },
  },
  {
    name: 'save-template',
    description:
      'Close a template\'s setup. Jobs can start from the template from now on, and your SSH use of the machine ' +
      'is over. Stop whatever you started there first. A template no job starts from for two weeks is deleted.',
    inputSchema: {
      type: 'object',
      properties: { id: SETUP_ID, discard: { type: 'boolean', description: 'Delete the template instead.' } },
      required: ['id'],
    },
  },
  {
    name: 'submit-job',
    description:
      'Queue a command to run on one of the machines you list, once one of them has room for the quota you ' +
      'declare. It runs in a folder of its own: a copy of the template with your inputs over it. That folder is ' +
      'deleted when the command ends, except for what outputs names. Jobs start in the order they came; a later ' +
      'one goes first only where that holds nobody up.',
    inputSchema: {
      type: 'object',
      properties: {
        task: { type: 'string', description: 'A few words on what it does, for the people and agents who see the queue.' },
        command: {
          type: 'string',
          description:
            'Shell commands, run with the login PATH and stopped at the first that fails. $DIPLOMAT_CORES is the ' +
            'cores you declared: pass it to tools that would take all there are. $DIPLOMAT_CACHE is a folder kept ' +
            'with the template and not copied, for build caches that can take several jobs at once. ' +
            '$DIPLOMAT_TEMPLATE is the template itself, only to be read. A container is outside the quota and ' +
            'outlives the job: give docker run --rm, --cpus and --memory.',
        },
        machines: {
          type: 'array', items: { type: 'string' }, minItems: 1,
          description: 'Every machine it can run on, as list-machines names them: the more, the sooner it starts. Left out: all that have the template.',
        },
        template: { type: 'string', description: 'The template to start from.' },
        inputs: {
          type: 'string',
          description:
            'The absolute path of a folder here, packed as it is now: in a git checkout the files git tracks or ' +
            'would (no .git, nothing ignored), else all but .git, node_modules and .env files. They only add to ' +
            'the template: a file deleted here is still there if the template has it.',
        },
        outputs: {
          type: 'array', items: { type: 'string' },
          description: 'What to keep of the job\'s folder: folders, kept whole, or files, like "dist" or "out/*.png". No ** or {a,b}. Its log is always kept.',
        },
        cores: { type: 'integer', minimum: 1, description: 'The most cores it uses. Over them it is slowed down, or killed where the machine cannot do that.' },
        memoryGb: { type: 'number', minimum: 0.1, description: 'The most memory all its processes use together, in GB. Over it the job is killed.' },
        minutes: { ...MINUTES, description: 'The longest it runs, on the slowest machine you listed. Past it the job is killed.' },
        gpu: { type: 'boolean', description: 'Whether it keeps the GPU busy. One such job at a time runs on a machine.' },
        vm: { type: 'boolean', description: 'Whether its work runs in a container or virtual machine there, whose CPU use then counts toward its quota and not as other work.' },
        progress: {
          type: 'object',
          description: 'For a long task, like a render: how to read how far it is. Without it, extend-job is refused.',
          properties: {
            command: { type: 'string', description: 'Prints one growing number, like "ls frames/*.png | wc -l". Run every minute in the job\'s folder.' },
            total: { type: 'number', exclusiveMinimum: 0, description: 'The number it prints when the job is done.' },
          },
          required: ['command', 'total'],
        },
      },
      required: ['task', 'command', 'cores', 'memoryGb', 'minutes'],
    },
  },
  {
    name: 'job-status',
    description:
      'How a job is doing, with the end of its log: why it still waits, what it uses of its quota, how far it is ' +
      'and whether it stalled. Without an id, every job in the queue. To be told when a job ends, run the wait ' +
      'command in the background instead of calling this again and again.',
    inputSchema: {
      type: 'object',
      properties: { id: JOB_ID, lines: { type: 'integer', minimum: 1, maximum: 1000, description: 'Lines of the log, 40 if left out.' } },
      required: [],
    },
  },
  {
    name: 'extend-job',
    description:
      'Ask for more time for a running job. Its progress is read at that moment: a job that stalled, slowed to a ' +
      'crawl or declared no progress gets none. One that moves gets up to about what it still needs.',
    inputSchema: {
      type: 'object',
      properties: { id: JOB_ID, minutes: { ...MINUTES, description: 'How long it still needs, counted from now.' } },
      required: ['id', 'minutes'],
    },
  },
  {
    name: 'get-job-results',
    description:
      'Bring the outputs and the log of a job that has ended into a folder here, and delete the job there. Works ' +
      'for a failed or killed job too. Results not fetched are deleted after three days.',
    inputSchema: {
      type: 'object',
      properties: { id: JOB_ID, dest: { type: 'string', description: 'The absolute path of a folder here, made if missing. Files of the same name are replaced.' } },
      required: ['id', 'dest'],
    },
  },
  {
    name: 'cancel-job',
    description: 'Take a job out of the queue, or stop it if it runs. What it had made can still be fetched.',
    inputSchema: { type: 'object', properties: { id: JOB_ID }, required: ['id'] },
  },
].map((t) => ({ ...t, _meta: { 'anthropic/alwaysLoad': true } }));

const HOUR = 60 * 60 * 1000;
const withLog = (j) => (j.log ? `${formatJob(j)}\n\nThe end of its log:\n${j.log}` : formatJob(j));
const waitFor = (j) => `To be told when it ends, run this in the background:\n  node '${CLI}' wait ${j.id}`;
/// tool -> [route, its answer as text, how long it may take]
const CALLS = {
  'setup-template': ['/setup/open', formatSetup],
  'extend-setup': ['/setup/extend', (m) => `Open until ${clock(m.until)}.`],
  'save-template': ['/setup/save', (t) => (t.discarded ? `Deleted the template ${t.name} on ${t.target}.`
    : `Saved ${t.name} on ${t.target}, ${size(t.sizeMb)}. Jobs can start from it: pass template: "${t.name}" to submit-job.`)],
  'submit-job': ['/job/submit', (j) => `${formatJob(j)}\n${waitFor(j)}`, HOUR],
  'job-status': ['/job/status', (r) => (r.jobs ? r.jobs.map((j) => formatJob(j)).join('\n') || 'No jobs.' : withLog(r))],
  'extend-job': ['/job/extend', (j) => `Extended by ${j.granted} min from now: ${j.because}.\n${formatJob(j)}`],
  'get-job-results': ['/job/results', formatResults, 2 * HOUR],
  'cancel-job': ['/job/cancel', formatJob],
};

async function ensureDaemon() {
  if (!(await daemonHealth())) await spawnDaemon(12000);
}

const VERSION = JSON.parse(fs.readFileSync(path.join(__dirname, '..', 'package.json'), 'utf8')).version;

const server = new Server(
  { name: 'diplomat-remote-machines', version: VERSION },
  { capabilities: { tools: {} }, instructions: INSTRUCTIONS },
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const name = req.params.name;
  const args = req.params.arguments || {};
  try {
    if (!TOOLS.some((t) => t.name === name)) throw new Error(`unknown tool ${name}`);
    await ensureDaemon();
    if (name in CALLS) {
      const [route, answer, timeout] = CALLS[name];
      await callDaemon('POST', '/attach', { ownerPid: OWNER_PID });
      return { content: [{ type: 'text', text: answer(await callDaemon('POST', route, args, { timeout })) }] };
    }
    const snapshot = args.refresh
      ? await callDaemon('POST', '/scan', { ownerPid: OWNER_PID, full: true }, { timeout: 120000 })
      : (await callDaemon('POST', '/attach', { ownerPid: OWNER_PID }), await callDaemon('GET', '/state', null, { timeout: 120000 }));
    return { content: [{ type: 'text', text: formatSnapshot(snapshot) }] };
  } catch (e) {
    return { content: [{ type: 'text', text: `remote-machines error: ${e.message || e}` }], isError: true };
  }
});

const transport = new StdioServerTransport();
transport.onclose = () => process.exit(0); // stdin closed ⇒ agent gone
await server.connect(transport);

// Start scanning as the session starts, so the table is warm by the first call.
ensureDaemon()
  .then(() => callDaemon('POST', '/attach', { ownerPid: OWNER_PID }, { timeout: 5000 }))
  .catch(() => {});
