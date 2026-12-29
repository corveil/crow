// The ACP client (crow#2041) over real processes and over streams: the
// handshake, what it does with an agent that breaks, and that Crow, not the
// agent, ends the process.

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { PassThrough } from 'node:stream';
import { fileURLToPath } from 'node:url';
import { ACP_VERSION, KNOWN_UPDATES, RequestError, createAcpClient, rpcErrorText, spawnAcpAgent } from './acp-client.mjs';
import { recordings, readRecording, until } from './fixtures/acp/harness.mjs';
import { fakeClock } from './fixtures/harness.mjs';

const MOCK = fileURLToPath(new URL('./fixtures/acp/mock-agent.mjs', import.meta.url));
// The client's own timers don't keep a process running. With no agent process, the test's have to.
const clock = { setTimeout, clearTimeout };
const HELLO = { clientInfo: { name: 'crow', version: '0' }, clientCapabilities: {} };

function start(t, config = {}, more = {}) {
  const logs = [];
  const seen = [];
  const c = spawnAcpAgent({
    name: 'Mock', command: process.execPath, args: [MOCK, JSON.stringify(config)], cwd: process.cwd(), env: { PATH: process.env.PATH },
    log: (l) => logs.push(l), onNotification: (method, params) => seen.push([method, params]), ...more,
  });
  t.after(() => c.close({ graceMs: 0 }));
  return Object.assign(c, { logs, seen });
}

/** A client over two streams, with no process. */
function overStreams(more = {}) {
  const stdin = new PassThrough();
  const stdout = new PassThrough();
  const sent = [];
  const logs = [];
  const seen = [];
  stdin.on('data', (d) => sent.push(...String(d).trim().split('\n').map((l) => JSON.parse(l))));
  const client = createAcpClient({ name: 'Mock', stdin, stdout, clock, log: (l) => logs.push(l), onNotification: (m, p) => seen.push([m, p]), ...more });
  return { client, sent, logs, seen, stdin, stdout, say: (message) => stdout.write(`${typeof message === 'string' ? message : JSON.stringify(message)}\n`) };
}

const text = (s) => ({ jsonrpc: '2.0', method: 'session/update', params: { sessionId: 's1', update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: s } } } });

test('it asks for version 1, and gets the agent\'s answer', async (t) => {
  const c = start(t);
  const answer = await c.initialize(HELLO);
  assert.equal(answer.protocolVersion, ACP_VERSION);
  assert.equal(ACP_VERSION, 1);
  assert.equal(answer.agentInfo.version, '1.2.3');
});

test('an agent that answers with another version is refused by name, and stopped', async (t) => {
  for (const protocolVersion of [2, 0, 'v1', null]) {
    const c = start(t, { protocolVersion });
    await assert.rejects(c.initialize(HELLO), (e) => e.kind === 'version'
      && e.message === `Mock speaks version ${JSON.stringify(protocolVersion)} of the Agent Client Protocol. Crow speaks version 1.`);
    assert.ok(await c.exited);
  }
});

test('an exit fails what is pending, with its code and what stderr said', async (t) => {
  const c = start(t);
  await c.initialize(HELLO);
  const { sessionId } = await c.request('session/new', { cwd: '/w', mcpServers: [] });
  await assert.rejects(c.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'die' }] }, { timeoutMs: null }),
    (e) => e.kind === 'exited' && e.exitCode === 7 && /exited with code 7: agent: out of memory/.test(e.message));
  // What it said before it died arrived first.
  assert.ok(c.seen.some(([, p]) => p.update.sessionUpdate === 'tool_call'));
  await assert.rejects(c.request('session/new', {}), { kind: 'exited' });
});

test('a command that can\'t be started says so', async () => {
  const c = createAcpClient({ name: 'Mock', clock, stdin: new PassThrough(), stdout: new PassThrough(), exited: Promise.resolve({ code: null, signal: null, error: new Error('spawn nope ENOENT') }) });
  await assert.rejects(c.initialize(HELLO), /Mock failed to start \(spawn nope ENOENT\)/);
});

test('an agent that never answers is stopped at the deadline', async (t) => {
  const c = start(t, { ignore: ['session/new'] });
  await c.initialize(HELLO);
  const other = c.request('_mock/other', {}, { timeoutMs: null }).catch((e) => e);
  await other;
  await assert.rejects(c.request('session/new', {}, { timeoutMs: 200 }), { kind: 'timeout', message: 'Mock didn\'t answer session/new in 0.2 s' });
  const status = await c.exited;
  assert.equal(status.signal, 'SIGTERM');
  await assert.rejects(c.request('session/new', {}), { kind: 'timeout' });
});

test('close ends an agent that goes on when stdin closes and ignores SIGTERM', async (t) => {
  const c = start(t, { outlivesStdin: true, ignoresSigterm: true });
  await c.initialize(HELLO);
  const status = await c.close({ graceMs: 50 });
  assert.equal(status.signal, 'SIGKILL');
});

test('an agent that ends with stdin gets no signal', async (t) => {
  const c = start(t);
  await c.initialize(HELLO);
  // The mock ends by itself once stdin does.
  assert.deepEqual(await c.close({ graceMs: 30_000 }), { code: 0, signal: null });
});

test('stray lines cost only themselves; a hundred in a row end it', async (t) => {
  const c = start(t, { firstLines: ['Welcome!', '{"not":"a message"}', '[1]', ''] });
  await c.initialize(HELLO);
  assert.equal(c.logs.filter((l) => /isn't an ACP message/.test(l)).length, 3);

  const s = overStreams();
  const pending = s.client.initialize(HELLO).catch((e) => e);
  for (let i = 0; i <= 100; i += 1) s.say(`noise ${i}`);
  assert.match((await pending).message, /wrote 101 lines in a row that are not ACP messages; the last: noise 100/);
});

test('a message over the limit ends it', async () => {
  const s = overStreams({ maxMessageBytes: 100 });
  const pending = s.client.initialize(HELLO).catch((e) => e);
  s.say('x'.repeat(101));
  assert.equal((await pending).kind, 'transport');
});

test('messages arrive in order, whole however they were cut, and a damaged one doesn\'t stop the next', async () => {
  const s = overStreams();
  const all = Buffer.from([text('é1'), { ...text('bad'), params: { sessionId: 's1', update: { sessionUpdate: 'agent_message_chunk' } } }, text('é2')].map((m) => `${JSON.stringify(m)}\n`).join(''));
  for (const byte of all) s.stdout.write(Buffer.from([byte]));
  await until(() => s.seen.length === 2);
  assert.deepEqual(s.seen.map(([, p]) => p.update.content.text), ['é1', 'é2']);
});

test('an unknown update is said once and skipped', async () => {
  const s = overStreams();
  const odd = { jsonrpc: '2.0', method: 'session/update', params: { sessionId: 's1', update: { sessionUpdate: 'telepathy' } } };
  s.say(odd); s.say(odd); s.say(text('next'));
  await until(() => s.seen.length === 1);
  assert.deepEqual(s.logs, ['acp: Mock sent a session update Crow doesn\'t know, and skips: telepathy']);
});

test('the known updates are the ones in version 1\'s schema', () => {
  const schema = JSON.parse(readFileSync(new URL('./node_modules/@agentclientprotocol/sdk/schema/v1/schema.json', import.meta.url), 'utf8'));
  const named = schema.$defs.SessionUpdate.oneOf || schema.$defs.SessionUpdate.anyOf;
  assert.deepEqual([...KNOWN_UPDATES].sort(), named.map((v) => v.properties && v.properties.sessionUpdate && v.properties.sessionUpdate.const).filter(Boolean).sort());
});

test('a request nobody handles is answered with an error, and a handler\'s answer goes back', async () => {
  const none = overStreams();
  none.say({ jsonrpc: '2.0', id: 4, method: '_vendor/ask', params: {} });
  await until(() => none.sent.length);
  assert.equal(none.sent[0].id, 4);
  assert.equal(none.sent[0].error.code, -32601);

  const some = overStreams({ onRequest: (method, params, { id }) => { if (params.no) throw RequestError.invalidParams(); return { method, id }; } });
  some.say({ jsonrpc: '2.0', id: 'a', method: '_vendor/ask', params: {} });
  some.say({ jsonrpc: '2.0', id: 'b', method: '_vendor/ask', params: { no: true } });
  await until(() => some.sent.length === 2);
  assert.deepEqual(some.sent[0].result, { method: '_vendor/ask', id: 'a' });
  assert.equal(some.sent[1].error.code, -32602);
});

test('an error answer keeps the process, and says what the agent put in data', async (t) => {
  const c = start(t, { errors: { 'session/new': { code: -32603, message: 'Internal error', data: { details: 'disk full' } } } });
  await c.initialize(HELLO);
  await assert.rejects(c.request('session/new', {}), { kind: 'rpc', code: -32603, rpcText: 'disk full' });
  assert.equal(c.terminationError, null);
  assert.equal(rpcErrorText({ message: 'Nope', data: 'because' }), 'Nope: because');
  assert.equal(rpcErrorText({ message: 'Nope: because', data: { message: 'because' } }), 'Nope: because');
  assert.equal(rpcErrorText(null), 'no message');
});

test('a prompt has no deadline', async () => {
  const fake = fakeClock();
  const s = overStreams({ clock: fake });
  let failed = null;
  s.client.request('session/prompt', {}, { timeoutMs: null }).catch((e) => { failed = e; });
  fake.advance(24 * 60 * 60 * 1000);
  await until(() => s.sent.length);
  assert.equal(failed, null);
  assert.equal(s.client.pendingRequests, 1);
});

test('every recorded message of a real agent passes the client without an error', async (t) => {
  const errors = t.mock.method(console, 'error', () => {});
  for (const { file } of recordings()) {
    const inbound = readRecording(file).filter((l) => l.type === 'emit_inbound' && l.frame.method).map((l) => l.frame);
    const asked = [];
    const s = overStreams({ onRequest: (method) => { asked.push(method); return {}; } });
    for (const frame of inbound) s.say(frame);
    await until(() => s.seen.length + asked.length === inbound.length, `${file}: ${s.seen.length + asked.length} of ${inbound.length}`);
    assert.deepEqual(s.logs, [], file);
  }
  assert.equal(errors.mock.callCount(), 0);
});
