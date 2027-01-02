#!/usr/bin/env node
// The per-agent stdio MCP server. Claude Code launches one per session; it is a thin
// forwarder to the shared remote-machines daemon, which it starts. Its pid tells the
// daemon a session is still around (the daemon exits once none is).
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
import { formatManifest, formatSnapshot } from './format.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OWNER_PID = process.pid;

const INSTRUCTIONS =
  'Other machines on this network are available to you over SSH, and this machine is shared by ' +
  'many agents at once. For ANY task that produces an artifact - a build, a compiled binary or app ' +
  'bundle, a test or lint run, a package, a container image, a render or video, generated docs, a ' +
  'dataset, a benchmark - PREFER running it on a remote machine instead of this one. Before such ' +
  'work, call list-machines and pick a machine without warnings, whose note does not rule the job out, ' +
  'with spare cores, RAM and disk. ' +
  'Call declare-machine-use with what you will put on it and for how long, before you put it there. ' +
  'Then copy the inputs there (`ssh <target> mkdir -p offload/<task>`, then `rsync -az --exclude ' +
  'node_modules --exclude .git <dir>/ <target>:offload/<task>/`, or `git clone`/`git fetch` of pushed ' +
  'work), and run the work through a login shell, which a plain `ssh <target> <command>` is not (its PATH ' +
  'lacks Homebrew and the other toolchains list-machines reports): `ssh <target> \'$SHELL -l -s\' ' +
  '<<\'EOF\'` with `cd offload/<task> && ...` on the lines up to `EOF`. Copy back only the artifacts and ' +
  'results you need, and when you are done delete offload/<task> on the remote and call end-machine-use. If you need the ' +
  'machine for longer, call update-machine-use before the time you declared runs out: past it, a ' +
  'cleanup agent removes everything you declared. Run it here instead when list-machines shows ' +
  'no usable machine, when the work needs something only this machine has (its simulators and ' +
  'devices, its GUI, its local services, credentials that must not leave it), or when the remote lacks ' +
  'the toolchain. Never copy secrets (.env files, keys, tokens) to a remote, and leave nothing running ' +
  'there when you finish.';

const ID = { type: 'string', description: 'The id declare-machine-use returned; list-machines shows it too.' };
const MINUTES = { type: 'number', minimum: 1, maximum: MAX_MINUTES };
const OWNS = {
  type: 'array',
  items: { type: 'string' },
  minItems: 1,
  description:
    'What you leave on the machine, one entry each, exact enough for another agent to find it: directories ' +
    '("offload/my-task"), processes ("vite dev server on port 5173"), containers, images, simulators.',
};

const TOOLS = [
  {
    name: 'list-machines',
    description:
      'List the machines you can offload work to over SSH, best first, with what each can do (OS, CPU, ' +
      'GPU, RAM, toolchains) and how loaded it is right now (load average now, over 5 minutes and since ' +
      'the last scan, free RAM, swap, free disk) and the note its operator left on it, plus this machine ' +
      'for comparison. Call it BEFORE any ' +
      'build, test run or other work that produces an artifact, and run that work on the best machine ' +
      'it lists. Load is re-read every minute; pass refresh: true to rediscover machines and re-read ' +
      'everything now (takes a few seconds).',
    inputSchema: {
      type: 'object',
      properties: {
        refresh: { type: 'boolean', description: 'Rediscover machines and re-read their capabilities and load before answering.' },
      },
      required: [],
    },
    _meta: { 'anthropic/alwaysLoad': true },
  },
  {
    name: 'declare-machine-use',
    description:
      'Declare what you are about to put on a remote machine and for how long. Call it BEFORE you copy or ' +
      'start anything there, once per task and machine. It reserves nothing: other agents keep using the ' +
      'machine, and see your declaration in list-machines. When the time runs out before you call ' +
      'end-machine-use, a cleanup agent stops and deletes everything you listed. Returns the id ' +
      'update-machine-use and end-machine-use take.',
    inputSchema: {
      type: 'object',
      properties: {
        machine: { type: 'string', description: 'The target list-machines printed.' },
        task: { type: 'string', description: 'A few words on what you are doing there.' },
        owns: { ...OWNS, description: `${OWNS.description} List only what is yours alone to delete.` },
        minutes: { ...MINUTES, description: `How long you need it, up to ${MAX_MINUTES}. Leave room for the cleaning up.` },
      },
      required: ['machine', 'task', 'owns', 'minutes'],
    },
    _meta: { 'anthropic/alwaysLoad': true },
  },
  {
    name: 'update-machine-use',
    description:
      'Change what you declared with declare-machine-use: give minutes to extend it when you need the ' +
      'machine for longer, owns to add what else you put there, or both. Refused once a cleanup has started.',
    inputSchema: {
      type: 'object',
      properties: {
        id: ID,
        minutes: { ...MINUTES, description: `How long you still need it, counted from now, up to ${MAX_MINUTES}.` },
        owns: { ...OWNS, description: `${OWNS.description} Added to what you listed before.` },
      },
      required: ['id'],
    },
    _meta: { 'anthropic/alwaysLoad': true },
  },
  {
    name: 'end-machine-use',
    description:
      'End a use you declared, once everything it lists is stopped and deleted. Nothing is cleaned up after ' +
      'this, so clean up first.',
    inputSchema: { type: 'object', properties: { id: ID }, required: ['id'] },
    _meta: { 'anthropic/alwaysLoad': true },
  },
];

const MANIFEST_CALLS = {
  'declare-machine-use': ['/manifest/declare', (m) => `Declared on ${m.target}: ${formatManifest(m)}\n`
    + `Delete all of it and call end-machine-use with id ${m.id} when you are done, or update-machine-use `
    + 'before then if you need longer.'],
  'update-machine-use': ['/manifest/update', (m) => `Updated on ${m.target}: ${formatManifest(m)}`],
  'end-machine-use': ['/manifest/end', (m) => `Ended ${m.id} on ${m.target}. Nothing is cleaned up there after you.`],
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
    if (name in MANIFEST_CALLS) {
      const [route, answer] = MANIFEST_CALLS[name];
      await callDaemon('POST', '/attach', { ownerPid: OWNER_PID });
      return { content: [{ type: 'text', text: answer(await callDaemon('POST', route, args)) }] };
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
