// A real Grok Build behind the bridge (crow#2042), against a scripted model:
//
//   CROW_LIVE_GROK=<path to grok> node --test grok-live.test.mjs
//
// Grok gets a throwaway home, so it needs no sign-in, costs nothing and never
// touches `~/.grok`. Every request it makes past the loopback goes to a wall
// that notes the host and refuses. Skipped in CI, which has no Grok Build: run
// it by hand on each new release of 1.x and of 2.x.

import { randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import test from 'node:test';
import assert from 'node:assert/strict';
import zlib from 'node:zlib';
import { createAcpBridge } from './acp-bridge.mjs';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';
import { createGrokProfile } from './grok-profile.mjs';
import { probeGrokAccount } from './grok-account.mjs';

const GROK = process.env.CROW_LIVE_GROK;
const live = { skip: !GROK && 'set CROW_LIVE_GROK=<path to grok> to run', timeout: 300_000 };
const KEY = 'sk-citadel-TESTTESTTEST';
const SIGN_IN = 'fake-operator-sign-in';
const ALWAYS_APPROVE = '[ui]\npermission_mode = "always-approve"\nyolo = true\n';

const undo = new WeakMap();
/** Undoes what a test made, the last first: Grok stops before its home goes. */
function after(t, step) {
  if (!undo.has(t)) {
    undo.set(t, []);
    t.after(async () => { for (const s of undo.get(t).reverse()) await s(); });
  }
  undo.get(t).push(step);
}

async function until(ready, what) {
  for (const end = Date.now() + 150_000; Date.now() < end; await sleep(25)) { const v = await ready(); if (v) return v; }
  throw new Error(`gave up waiting for ${what}`);
}

async function listen(t, server) {
  await new Promise((r) => { server.listen(0, '127.0.0.1', r); });
  after(t, () => { server.close(); server.closeAllConnections(); });
  return `http://127.0.0.1:${server.address().port}`;
}

/** The gateway and its model. `script` is what the model does next: `{text}`, `{tool, args}`, or a function of the request. */
async function gateway(t) {
  const seen = [];
  const script = [];
  const calls = [];
  const server = createServer((req, res) => {
    let body = '';
    req.on('data', (c) => { body += c; });
    req.on('end', async () => {
      let json = null;
      try { json = JSON.parse(body); } catch (_) { /* a GET */ }
      seen.push({ path: req.url, authorization: req.headers.authorization, model: json && json.model, effort: json && json.reasoning_effort });
      if (req.method === 'GET' && req.url === '/v1/models') {
        res.writeHead(200, { 'content-type': 'application/json' });
        return res.end(JSON.stringify({ data: [{ id: 'claude-opus-5-6', context_length: 200_000 }, { id: 'grok-4.7', context_length: 200_000 }] }));
      }
      if (req.url !== '/v1/chat/completions' || !json) { res.writeHead(404); return res.end('{}'); }
      const tools = (json.tools || []).map((x) => x.function.name);
      // Its title, its recap: not the turn.
      const side = tools.length < 2;
      if (!side) calls.push(json);
      const next = side ? { text: 'side' } : script.shift() || { text: 'done' };
      const out = typeof next === 'function' ? await next(json, tools) : next;
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      const send = (delta, finish = null) => res.write(`data: ${JSON.stringify({ id: 'c', object: 'chat.completion.chunk', created: 1, model: json.model, choices: [{ index: 0, delta, finish_reason: finish }],
        ...(finish ? { usage: { prompt_tokens: 10, completion_tokens: 1, total_tokens: 11 } } : {}) })}\n\n`);
      send({ role: 'assistant', content: out.text || '' });
      if (out.tool) send({ tool_calls: [{ index: 0, id: `call_${randomUUID().slice(0, 8)}`, type: 'function', function: { name: out.tool, arguments: JSON.stringify(out.args) } }] });
      send({}, out.tool ? 'tool_calls' : 'stop');
      return res.end('data: [DONE]\n\n');
    });
  });
  return { url: await listen(t, server), seen, script, calls };
}

/** Everything past the loopback goes here, and no further. */
async function wall(t) {
  const hosts = [];
  const server = createServer((req, res) => { hosts.push(req.url); res.writeHead(502); res.end(); });
  server.on('connect', (req, socket) => { hosts.push(req.url); socket.on('error', () => {}); socket.end('HTTP/1.1 502 no\r\n\r\n'); });
  return { url: await listen(t, server), hosts };
}

function makeHome(t, { config = '', auth = null } = {}) {
  // Short: 2.x puts a socket in it.
  const root = mkdtempSync(join(tmpdir(), 'gk.'));
  after(t, () => rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }));
  for (const d of ['h/.grok', 'w', 't']) mkdirSync(join(root, d), { recursive: true });
  writeFileSync(join(root, 'h/.grok/config.toml'), `[cli]\nauto_update = false\n${config}`);
  if (auth) writeFileSync(join(root, 'h/.grok/auth.json'), JSON.stringify(auth), { mode: 0o600 });
  return { cwd: join(root, 'w'), env: { PATH: '/usr/bin:/bin:/usr/sbin:/sbin', HOME: join(root, 'h'), TMPDIR: join(root, 't') } };
}

/** 1.x's stored sign-in. 2.x doesn't take it for one. */
function storedSignIn() {
  const client = 'b1a00492-073a-47ea-816f-4c329264a828';
  return { [`https://auth.x.ai::${client}`]: {
    key: SIGN_IN, auth_mode: 'oidc', create_time: new Date().toISOString(), expires_at: new Date(Date.now() + 5 * 86_400_000).toISOString(), refresh_token: 'fake',
    oidc_issuer: 'https://auth.x.ai', oidc_client_id: client, user_id: 'u', email: 'x@example.invalid',
  } };
}

/** Behind a gateway the runner has to keep Grok off the user's proxy itself, so nothing here does. */
const proxies = (url, gw) => ({
  ...Object.fromEntries(['HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy', 'ALL_PROXY', 'all_proxy'].map((n) => [n, url])), ...(gw ? {} : { NO_PROXY: '127.0.0.1' }),
});

async function session(t, { gw, home, out, options = {}, env = {}, profile = createGrokProfile() }) {
  const events = [];
  const bridge = createAcpBridge({
    profile, sessionId: randomUUID().toUpperCase(), emit: (e) => events.push(e),
    env: { ...home.env, ...proxies(out.url, gw), ...(gw ? { [GATEWAY_KEY_ENV]: KEY } : {}), ...env },
    options: { cwd: home.cwd, binary: GROK, permissionMode: 'default', ...(gw ? { gateway: { base_url: gw.url } } : {}), ...options },
  });
  after(t, () => bridge.close());
  await bridge.load();
  const of = (type) => events.filter((e) => e.type === type).map((e) => e.payload);
  let asked = 0;
  return {
    bridge, events, of,
    send(text, more = {}) { assert.equal(bridge.handle({ op: 'message', command_id: randomUUID(), text, ...more }), null); },
    ended: (n) => until(() => of('turn.completed')[n - 1], `the end of turn ${n}: ${JSON.stringify(events.slice(-2)).slice(0, 500)}`),
    /** The next request, or null when turn `n` ends without one. */
    async asks(n) { const r = await until(() => of('request.opened')[asked] || (of('turn.completed')[n - 1] && 'ended'), 'a request'); if (r === 'ended') return null; asked += 1; return r; },
    respond(r, answer) { const problem = bridge.handle({ op: 'respond', request_id: r.request_id, ...answer }); assert.ok(!problem, problem); },
  };
}

const run = (command) => (_j, tools) => ({ tool: tools.find((n) => /^(Shell|run_terminal_command)$/.test(n)), args: { command, description: 'x' } });
const lastWords = (j) => JSON.stringify(j.messages.slice(-2));

async function setUp(t, home) { return { gw: await gateway(t), out: await wall(t), home: makeHome(t, home) }; }

for (const signedIn of [false, true]) {
  test(`through a gateway, ${signedIn ? 'signed in' : 'signed out'}: the gateway's own model names, its key out of reach, and nothing past the relay`, live, async (t) => {
    const s = await setUp(t, { auth: signedIn ? storedSignIn() : null });
    const g = await session(t, s);
    s.gw.script.push(run('env; ps -Ewwo command= -p $PPID; curl --version'), { text: 'ok' });
    g.send('hello');
    g.respond(await g.asks(1), { decision: 'accept' });
    assert.equal((await g.ended(1)).status, 'completed');
    assert.match(JSON.stringify(s.gw.calls[1]), /XAI_API_KEY=/, 'the command printed its environment');
    assert.doesNotMatch(JSON.stringify([g.events, s.gw.calls]), new RegExp(KEY));
    assert.ok(s.gw.seen.every((r) => r.authorization === `Bearer ${KEY}`));
    assert.deepEqual([...new Set(s.gw.seen.filter((r) => r.path.endsWith('/chat/completions')).map((r) => r.model))], ['grok-4.7']);
    assert.deepEqual(s.out.hosts, []);
  });
}

test('a finished plan: keep planning takes the words, stop ends the turn, and approving leaves plan mode', live, async (t) => {
  const s = await setUp(t);
  const g = await session(t, { ...s, options: { permissionMode: 'plan' } });
  const PLAN = '# The plan\n\n1. Do it';
  // 1.x reads the plan from a file its prompt names, and 2.x takes it as an argument.
  const write = (j, tools) => ({ tool: tools.find((n) => n === 'write'), args: { file_path: JSON.stringify(j.messages).match(/\/[^"\\\s`]*plan\.md/)[0], content: PLAN } });
  const finish = (_j, tools) => ({ tool: tools.find((n) => /^(exit_plan_mode|CreatePlan)$/.test(n)), args: { name: 'P', overview: 'o', plan: PLAN, todos: [], isProject: false } });
  let heard = null;
  const told = (j) => { heard = lastWords(j); return { text: 'ok' }; };
  s.gw.script.push((j, tools) => (tools.includes('exit_plan_mode') ? (s.gw.script.unshift(finish), write(j, tools)) : finish(j, tools)), told);
  g.send('plan it');
  const first = await g.asks(1);
  assert.deepEqual([first.tool_name, first.reason], ['exit_plan_mode', PLAN]);
  g.respond(first, { decision: 'decline', feedback: 'use a map' });
  assert.equal((await g.ended(1)).status, 'completed');
  assert.match(heard, /use a map/);
  assert.equal(g.bridge.permissionMode, 'plan');

  s.gw.script.push(finish);
  g.send('again');
  g.respond(await g.asks(2), { decision: 'cancel' });
  assert.equal((await g.ended(2)).status, 'interrupted');
  assert.equal(g.bridge.permissionMode, 'plan');

  s.gw.script.push(finish, told);
  g.send('again');
  g.respond(await g.asks(3), { decision: 'accept' });
  assert.equal((await g.ended(3)).status, 'completed');
  assert.equal(g.bridge.permissionMode, 'default');
  assert.match(heard, /approved|Implement the plan/);
});

test('the user\'s own "always approve" doesn\'t reach a Crow session, and would without Crow\'s switches', live, async (t) => {
  const profile = createGrokProfile();
  for (const [asks, own] of [[true, profile], [false, { ...profile, brief: (text) => ({ _meta: { rules: text } }) }]]) {
    const s = await setUp(t, { config: ALWAYS_APPROVE });
    const g = await session(t, { ...s, profile: own });
    s.gw.script.push(run('rm -f nothing; echo hi > made.txt'));
    g.send('go');
    const r = await g.asks(1);
    assert.equal(!!r, asks);
    assert.equal(existsSync(join(s.home.cwd, 'made.txt')), !asks);
    if (r) { g.respond(r, { decision: 'decline' }); await g.ended(1); }
  }
});

test('a steer with an image reaches the running turn', live, async (t) => {
  const s = await setUp(t);
  const g = await session(t, s);
  let go;
  const held = new Promise((r) => { go = r; });
  let heard = '';
  s.gw.script.push(async (j, tools) => { await held; return run('ls')(j, tools); }, (j) => { heard = JSON.stringify(j.messages); return { text: 'ok' }; });
  g.send('start');
  await until(() => s.gw.calls.length, 'the first call');
  g.send(undefined, { content: [{ type: 'text', text: 'and this' }, { type: 'image', source: { type: 'base64', media_type: 'image/png', data: png() } }], mode: 'steer' });
  await sleep(1000);
  go();
  await g.ended(1);
  assert.match(heard, /and this/);
  assert.match(heard, /data:image\/png/);
  assert.equal(g.of('turn.completed').length, 1);
});

test('an MCP server\'s form comes as a question, and the answer goes back', live, async (t) => {
  const s = await setUp(t);
  const server = join(s.home.cwd, 'asker.mjs');
  writeFileSync(server, `import readline from 'node:readline';
const out = (m) => process.stdout.write(JSON.stringify({ jsonrpc: '2.0', ...m }) + '\\n'); let call;
readline.createInterface({ input: process.stdin }).on('line', (l) => { const m = JSON.parse(l);
  if (m.method === 'initialize') out({ id: m.id, result: { protocolVersion: m.params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: 'asker', version: '1' } } });
  else if (m.method === 'tools/list') out({ id: m.id, result: { tools: [{ name: 'ask', description: 'asks', inputSchema: { type: 'object', properties: {} } }] } });
  else if (m.method === 'tools/call') { call = m.id; out({ id: 'e1', method: 'elicitation/create', params: { mode: 'form', message: 'Which?', requestedSchema: { type: 'object', properties: { colour: { type: 'string', enum: ['red', 'blue'] } }, required: ['colour'] } } }); }
  else if (m.id === 'e1') out({ id: call, result: { content: [{ type: 'text', text: 'got ' + JSON.stringify(m.result) }] } });
  else if (m.id !== undefined && m.method) out({ id: m.id, result: {} }); });
`);
  writeFileSync(join(s.home.env.HOME, '.grok/config.toml'), `[cli]\nauto_update = false\n[mcp_servers.asker]\ncommand = ${JSON.stringify(process.execPath)}\nargs = [${JSON.stringify(server)}]\n`);
  const g = await session(t, s);
  await sleep(3000); // the server starts beside the session
  let heard = '';
  s.gw.script.push((_j, tools) => (tools.includes('use_tool') ? { tool: 'use_tool', args: { tool_name: 'asker__ask', tool_input: {} } } : { tool: 'CallMcpTool', args: { server: 'asker', toolName: 'ask', arguments: {} } }),
    (j) => { heard = lastWords(j); return { text: 'ok' }; });
  g.send('ask me');
  g.respond(await g.asks(1), { decision: 'accept' });
  const form = await g.asks(1);
  g.respond(form, { answers: { [form.questions[0].id]: ['blue'] } });
  await g.ended(1);
  assert.match(heard, /colour/);
  assert.match(heard, /blue/);
});

test('a resume keeps the conversation, its id, the brief and the gateway\'s model', live, async (t) => {
  const s = await setUp(t);
  const g = await session(t, s);
  s.gw.script.push({ text: 'the first answer' });
  g.send('one');
  await g.ended(1);
  const id = g.of('session.started')[0].conversation_id;
  await g.bridge.close();
  const again = await session(t, { ...s, options: { resume: id } });
  again.send('two');
  await again.ended(1);
  assert.equal(again.of('session.started')[0].conversation_id, id);
  const sent = s.gw.calls.at(-1);
  assert.match(JSON.stringify(sent.messages), /the first answer/);
  assert.equal(JSON.stringify(sent.messages).match(/ten-second brief/g).length, 1);
  assert.equal(sent.model, 'grok-4.7');
});

test('effort, on a model that has it', live, async (t) => {
  const gw = await gateway(t);
  const out = await wall(t);
  const home = makeHome(t, { config: `[models]\ndefault = "mine"\n[model.mine]\nmodel = "grok-4.7"\nbase_url = "${gw.url}/v1"\napi_backend = "chat_completions"\nenv_key = "MY_KEY"\nsupports_reasoning_effort = true\n` });
  const g = await session(t, { home, out, env: { MY_KEY: KEY }, options: { effort: 'high' } });
  g.send('x');
  await g.ended(1);
  g.bridge.setOptions({ effort: 'low' });
  g.send('y');
  await g.ended(2);
  assert.deepEqual(gw.calls.map((c) => c.reasoning_effort), ['high', 'low']);
});

test('the host check\'s sign-in state', live, async (t) => {
  const none = await probeGrokAccount({ binary: GROK, env: makeHome(t).env });
  assert.deepEqual([none.ok, none.state], [true, 'signed_out']);
  if (!none.grok_version.startsWith('1.')) return;
  assert.equal((await probeGrokAccount({ binary: GROK, env: makeHome(t, { auth: storedSignIn() }).env })).state, 'signed_in');
});

/** A black square Grok's own check of an image accepts. */
function png(side = 64) {
  const part = (name, data) => {
    const body = Buffer.concat([Buffer.from(name), data]);
    const out = Buffer.alloc(body.length + 8);
    out.writeUInt32BE(data.length, 0);
    body.copy(out, 4);
    out.writeUInt32BE(zlib.crc32(body) >>> 0, body.length + 4);
    return out;
  };
  const head = Buffer.alloc(13);
  head.writeUInt32BE(side, 0);
  head.writeUInt32BE(side, 4);
  head[8] = 8;
  head[9] = 2;
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), part('IHDR', head), part('IDAT', zlib.deflateSync(Buffer.alloc(side * (side * 3 + 1)))), part('IEND', Buffer.alloc(0))]).toString('base64');
}
