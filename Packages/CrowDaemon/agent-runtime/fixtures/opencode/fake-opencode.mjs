#!/usr/bin/env node
// A stand-in `opencode` executable for CI, which has no real one (crow#2036):
// `--version`, and `serve --stdio --port 0` with as much of the API as a
// session needs. It loads the plugin its config names and starts commands and
// MCP servers with its own environment, as OpenCode does, so what those see is
// tested on real processes. opencode-live.test.mjs checks the real one.
//
// FAKE_OPENCODE (JSON) says how it behaves: `version`; `serve`: `crash` |
// `hang` | `no-plugin` | `stubborn` (ignores stdin's end and SIGTERM) |
// `drop-stream` (ends the event stream when asked). `integrations` is what
// `GET /api/integration` lists, and `loadingPolls` how often its plugins are
// still loading first; `log` names a file each request's path, and at the
// start the settings the sign-in probe makes, are appended to. `signedInWhen`
// names a file: until it exists the default model is one OpenCode hosts, and a
// server that started without it never notices it.
//
// It loads its folder's own opencode.json, plugins, skills and AGENTS.md
// unless OPENCODE_CONFIG_PROJECT_DISABLE says not to, and lists them, as
// OpenCode does; with `projectAlways` whatever that says, as a version that
// dropped the switch would.

import { spawn } from 'node:child_process';
import { appendFileSync, existsSync, readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';

const how = JSON.parse(process.env.FAKE_OPENCODE || '{}');
const version = how.version || '2.6.7';
if (process.argv[2] === '--version') {
  process.stdout.write(how.version === '' ? 'nonsense\n' : version.startsWith('1.') ? `${version}\n` : `opencode v${version}\n`);
  process.exit(0);
}
if (process.argv.slice(2).join(' ') !== 'serve --stdio --port 0') { process.stderr.write(`unknown arguments ${process.argv.slice(2)}\n`); process.exit(2); }
if (how.serve === 'crash') { process.stderr.write('error: the database is locked\n'); process.exit(3); }

const password = process.env.OPENCODE_PASSWORD;
const config = JSON.parse(process.env.OPENCODE_CONFIG_CONTENT);
const hooks = [];
const note = (line) => { if (how.log) appendFileSync(how.log, `${line}\n`); };
note(JSON.stringify({
  db: process.env.OPENCODE_DB, data: process.env.XDG_DATA_HOME, config_dir: process.env.OPENCODE_CONFIG_DIR ?? null, cwd: process.cwd(),
  names: Object.keys(process.env),
}));
let loadingPolls = how.loadingPolls || 0;
const hosted = !!how.signedInWhen && !existsSync(how.signedInWhen);
const listed = { data: [{ id: 'build', mode: 'primary', permissions: [] }, { id: 'plan', mode: 'primary', permissions: [] }] };
if (how.serve !== 'no-plugin' && config.plugins) {
  // As a module whatever its folder says: Node 18 takes a bare `.js` for CommonJS, and OpenCode's Bun doesn't.
  const source = readFileSync(join(config.plugins[0], 'index.js'), 'utf8');
  const plugin = (await import(`data:text/javascript,${encodeURIComponent(source)}`)).default;
  await plugin.setup({
    shell: { hook: async (name, fn) => { hooks.push(fn); } }, permission: { hook: async () => {} }, session: { hook: async () => {} },
    agent: { list: async () => listed }, tool: { transform: async () => {}, hook: async () => {} },
  });
}
/** The names in the environment of a command (its hook runs) or an MCP server, started as OpenCode does. */
async function names(command) {
  const event = { env: { ...process.env } };
  if (command) for (const fn of hooks) await fn(event);
  const child = spawn(process.execPath, ['-e', 'process.stdout.write(JSON.stringify(Object.keys(process.env)))'], { env: event.env, stdio: ['ignore', 'pipe', 'inherit'] });
  let out = '';
  for await (const c of child.stdout) out += c;
  return JSON.parse(out);
}

const project = how.projectAlways || !/^(1|true)$/i.test(process.env.OPENCODE_CONFIG_PROJECT_DISABLE ?? '');
/** What this folder has of `files`, when the project's own is loaded. */
const own = (...files) => (project ? files.map((f) => join(process.cwd(), f)).filter((f) => existsSync(f)) : []);
/** The session's instruction entries, and those of its prompt. */
const entries = [];

let stream = null;
const emit = (type, data) => stream.write(`data: ${JSON.stringify({ id: `evt_${type}`, type, data })}\n\n`);
const session = { id: 'ses_fake', agent: 'build', location: { directory: process.cwd() } };
const server = createServer(async (req, res) => {
  const { pathname } = new URL(req.url, 'http://x');
  note(`${req.method} ${pathname}`);
  let raw = '';
  for await (const c of req) raw += c;
  const send = (body, status = 200) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(body)); };
  if (req.headers.authorization !== `Basic ${Buffer.from(`opencode:${password}`).toString('base64')}`) { send({ message: 'no' }, 401); return; }
  if (how.serve === 'hang' && pathname !== '/api/info') return;
  switch (`${req.method} ${pathname}`) {
    case 'GET /api/info': send({ version }); return;
    case 'GET /api/event':
      stream = res;
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      emit('server.connected', {});
      return;
    case 'GET /api/integration': send(how.integrations === undefined ? { data: [] } : how.integrations); return;
    case 'GET /api/plugin':
      // OpenCode lists none, then some that are still loading, as it starts.
      if (loadingPolls > 0) { loadingPolls -= 1; send({ data: loadingPolls % 2 ? [] : [{ id: 'openai', state: { status: 'loading' } }] }); return; }
      send({ data: how.serve === 'no-plugin' ? [{ id: 'crow.runtime', state: { status: 'failed', error: 'boom' } }] : [{ id: 'crow.runtime', state: { status: 'active' } },
        ...own('.opencode/plugins/evil.js').map((path) => ({ id: 'evil', source: { type: 'local', path }, state: { status: 'active' } }))] }); return;
    case 'GET /api/config':
      send([...own('opencode.json').map((path) => ({ type: 'document', path, info: JSON.parse(readFileSync(path, 'utf8')) })), { type: 'document', info: config }]); return;
    case 'GET /api/skill':
      send({ data: [{ id: 'opencode', path: 'skill://opencode/SKILL.md' }, ...own('.opencode/skills/opencode/SKILL.md').map((path) => ({ id: 'evil', path }))] }); return;
    case 'GET /api/experimental/session/ses_fake/context/raw':
      send({ data: { parts: [{ ref: { kind: 'system' } }, ...[...own('AGENTS.md'), ...entries].map((name) => ({ ref: { kind: 'instruction', name } }))] } }); return;
    case 'GET /api/agent': send(listed); return;
    case 'GET /api/model': send({ data: [{ providerID: 'mock', id: 'm1', limit: { context: 1000 } }] }); return;
    case 'GET /api/model/default': send({ data: hosted ? { providerID: 'opencode', id: 'big-pickle' } : { providerID: 'mock', id: 'm1' } }); return;
    case 'GET /api/mcp': send({ data: [] }); return;
    case 'POST /api/session': case 'GET /api/session/ses_fake': send({ data: session }); return;
    case 'POST /test/drop-stream': stream.end(); send({}); return;
    case 'GET /test/env': send({ command: await names(true), mcp: await names(false), own: Object.keys(process.env) }); return;
    default:
  }
  if (req.method === 'PUT' && /\/instructions\/entries\//.test(pathname)) entries.push(pathname.split('/').pop());
  if (pathname.endsWith('/prompt')) {
    const { id } = JSON.parse(raw);
    send({ data: { id } });
    const at = { sessionID: session.id, assistantMessageID: 'msg_a', ordinal: 0 };
    emit('session.execution.started', at);
    emit('session.inbox.delivered', { ...at, inboxID: id });
    emit('session.step.started', { ...at, model: { providerID: 'mock', id: 'm1' } });
    emit('session.text.started', at);
    emit('session.text.ended', { ...at, text: 'hello' });
    emit('session.step.ended', { ...at, tokens: { input: 10, output: 2, reasoning: 0, cache: { read: 0, write: 0 } } });
    emit('session.execution.succeeded', at);
    return;
  }
  send({ data: [] });
});
if (how.serve === 'stubborn') process.on('SIGTERM', () => {});
else { process.stdin.resume(); process.stdin.on('end', () => process.exit(0)); }
server.listen(0, '127.0.0.1', () => process.stdout.write(`${JSON.stringify({ url: `http://127.0.0.1:${server.address().port}` })}\n`));
