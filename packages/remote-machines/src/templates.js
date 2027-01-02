// Templates: folders on a machine that agents set up once over SSH, with the packages and
// caches their jobs need (~/offload/templates/<name>). Every job starts from a copy of one, so
// what it changes is gone with it. Kept in templates.json.
//
// Setting one up is the only direct SSH use of a machine. It is a manifest (manifests.js):
// open for the minutes the agent asked for, and cleaned up when those run out before it saved.
// A template no job started from for TEMPLATE_KEEP_MS is deleted.

import { atomicWrite, readJson } from '../../daemon-core/src/fsio.js';
import { declare, end, find, openManifests } from './manifests.js';
import { onMachine } from './probe.js';
import { TEMPLATES_PATH, TEMPLATE_KEEP_MS } from './paths.js';

const kept = readJson(TEMPLATES_PATH)?.templates;
// {name, machineId, target, savedAt, usedAt, sizeMb}
let templates = Array.isArray(kept) ? kept : [];

const fail = (statusCode, message) => { throw Object.assign(new Error(message), { statusCode }); };
const folder = (name) => `offload/templates/${name}`;
const same = (name, machineId) => (t) => (t.name ?? t.template) === name && t.machineId === machineId;

function save(next) {
  try { atomicWrite(TEMPLATES_PATH, { version: 1, templates: next }); }
  catch (e) { fail(507, `not recorded: ${e.message}`); }
  templates = next;
}

export const allTemplates = () => templates;
/// The ids of the machines that have it, saved.
export const templatesOn = (name) => templates.filter((t) => t.name === name).map((t) => t.machineId);
/// The names of the templates a machine has, saved.
export const templatesOf = (machineId) => new Set(templates.filter((t) => t.machineId === machineId).map((t) => t.name));
/// The names of those being set up or changed on a machine.
export const changingTemplates = (machineId) => new Set(openManifests().filter((m) => m.machineId === machineId).map((m) => m.template));

export function noteTemplateUse(name, machineId) {
  save(templates.map((t) => (same(name, machineId)(t) ? { ...t, usedAt: new Date().toISOString() } : t)));
}

/// Opens `machine` to direct SSH for `minutes`, to make a template or change one.
export async function setup(machine, { name, minutes }) {
  if (typeof name !== 'string' || !/^[a-z0-9][a-z0-9-]{0,39}$/.test(name)) fail(400, 'name must be up to 40 lowercase letters, digits and dashes, like "argent-node"');
  const open = openManifests().find(same(name, machine.id));
  if (open?.cleanups) fail(409, `the time of an earlier setup of ${name} ran out, and it is being deleted there: use another name`);
  if (open) fail(409, `${name} is being set up on ${machine.target} already, as ${open.id} until ${new Date(open.until).toTimeString().slice(0, 5)}`);
  const m = declare(machine, { template: name, owns: [folder(name)], minutes });
  const r = await onMachine(machine, `mkdir -p ${folder(name)}`, { timeout: 30000 });
  if (r.code !== 0) { end({ id: m.id }); fail(503, `${machine.target}: ${r.stderr.trim() || 'did not answer'}`); }
  return { ...m, hostname: machine.hostname, user: machine.user, folder: folder(name), existed: templates.some(same(name, machine.id)) };
}

/// Closes a setup: jobs can start from the template from now on. With `discard` it is deleted.
export async function saveTemplate(machines, { id, discard }) {
  const m = find(id);
  if (m.cleanups) fail(409, `the time of ${id} ran out and its template is being deleted. Set it up again under another name`);
  const machine = machines.find((x) => x.id === m.machineId) ?? fail(503, `${m.target} does not answer right now`);
  const dir = folder(m.template);
  const r = await onMachine(machine, discard === true ? `chmod -R u+w ${dir} 2>/dev/null; rm -rf ${dir}`
    : `[ -n "$(ls -A ${dir} 2>/dev/null)" ] && du -sk ${dir}`, { timeout: 10 * 60 * 1000 });
  const others = templates.filter((t) => !same(m.template, m.machineId)(t));
  if (discard === true) {
    if (r.code !== 0) fail(503, `${machine.target}: ${r.stderr.trim() || 'did not answer'}`);
    save(others);
  } else {
    if (r.code !== 0) fail(r.stderr.trim() ? 503 : 400, r.stderr.trim() || `${dir} on ${machine.target} is empty: put the packages in it first, or pass discard`);
    const now = new Date().toISOString();
    save([...others, { name: m.template, machineId: m.machineId, target: machine.target, savedAt: now, usedAt: now, sizeMb: Math.ceil(parseInt(r.stdout, 10) / 1024) }]);
  }
  end({ id });
  return { name: m.template, target: machine.target, discarded: discard === true, sizeMb: templates.find(same(m.template, m.machineId))?.sizeMb ?? null };
}

/// A setup whose cleanup started leaves no template behind.
export function dropTemplate(name, machineId) {
  if (templates.some(same(name, machineId))) save(templates.filter((t) => !same(name, machineId)(t)));
}

/// Deletes the templates unused for TEMPLATE_KEEP_MS on the machines that answer. `inUse` says
/// whether a job needs one.
export function dropUnused(machines, inUse, log) {
  for (const t of templates.filter((x) => Date.now() - Date.parse(x.usedAt) > TEMPLATE_KEEP_MS)) {
    const machine = machines.find((m) => m.id === t.machineId);
    if (!machine || inUse(t.name, t.machineId) || changingTemplates(t.machineId).has(t.name)) continue;
    log('template', t.name, 'on', t.target, 'deleted: no job started from it since', t.usedAt);
    dropTemplate(t.name, t.machineId);
    // Out of the way first, so none is ever there by its name with a part of it gone.
    const input = `mkdir -p ~/offload/templates && cd ~/offload/templates || exit 1
[ ! -e ${t.name} ] || mv ${t.name} .gone-${Date.now()} || exit 1
echo dropped
chmod -R u+w .gone-* 2>/dev/null
rm -rf .gone-*`;
    onMachine(machine, 'sh -s', { input, timeout: 10 * 60 * 1000 }).then((r) => {
      if (r.stdout.includes('dropped') || templates.some(same(t.name, t.machineId))) return;
      log('template', t.name, 'on', t.target, 'is still there:', r.stderr.trim());
      save([...templates, t]);
    }).catch((e) => log('template', t.name, 'not put back', String(e)));
  }
}