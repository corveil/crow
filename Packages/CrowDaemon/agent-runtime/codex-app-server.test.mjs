// node --test — the Codex app-server client (crow#1869): framing, deadlines,
// initialize and the version floor, server requests, tolerant decoding and
// exit detection, over in-memory streams on a fake clock and over a real
// stdio mock peer; every transcript in fixtures/codex/transcripts/ replayed
// and checked against the vendored schema; and the recorder, round-tripped
// through the replay peer. No network, no Codex.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, mkdtempSync, readdirSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { PassThrough } from 'node:stream';
import { fileURLToPath } from 'node:url';
import {
  CODEX_VERSION_FLOOR, CodexRpcError, EXIT_STATUS_GRACE_MS, INITIALIZE_TIMEOUT_MS, KILL_GRACE_MS, KNOWN_ENUMS,
  KNOWN_SERVER_NOTIFICATIONS, KNOWN_SERVER_REQUESTS, MAX_ACTIVE_SERVER_REQUESTS, MAX_CONSECUTIVE_STRAY_LINES,
  NOTIFICATION_SHAPES, PROTOCOL_TAG, REQUEST_DEADLINE_MS, RPC_ERRORS, STDERR_TAIL_MAX_CHARS, STDOUT_DRAIN_AFTER_EXIT_MS,
  compareVersions, createCodexAppServerClient, createStderrTail, notificationFindings, parseCodexVersion,
  rateCodexVersion, spawnCodexAppServer, stderrExcerpt,
} from './codex-app-server.mjs';
import { fakeClock } from './fixtures/harness.mjs';
import {
  TRANSCRIPTS, createReplayPeer, normalizeOutbound, readTranscript, sameFrame,
} from './fixtures/codex/replay.mjs';
import { codexSchema, transcriptSchemaErrors } from './fixtures/codex/schema.mjs';
import { DEFAULT_TAG, RUNNER_METHODS, pruneBundle } from './scripts/refresh-codex-schemas.mjs';
import { SCENARIOS, record, sanitizeFrame, sanitizeFrames } from './scripts/record-codex-app-server.mjs';

const MOCK_PEER = fileURLToPath(new URL('./fixtures/codex/mock-peer.mjs', import.meta.url));
const REPLAY_PEER = fileURLToPath(new URL('./fixtures/codex/replay-peer.mjs', import.meta.url));

const PANIC = [
  "thread 'tokio-runtime-worker' panicked at app-server/src/codex_message_processor.rs:2048:14:",
  'failed to open the rollout file: Permission denied (os error 13)',
  'note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace',
  '',
].join('\n');
const PANIC_EXCERPT = "thread 'tokio-runtime-worker' panicked at app-server/src/codex_message_processor.rs:2048:14: | failed to open the rollout file: Permission denied (os error 13)";

// --- Helpers -----------------------------------------------------------------

const tick = () => new Promise((resolve) => setImmediate(resolve));
async function settle(n = 4) {
  for (let i = 0; i < n; i += 1) await tick();
}
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const caught = (promise) => promise.then(() => null, (error) => error);
const userAgent = (version) => `crow/${version} (Mac OS 26.4.0; arm64) dumb (crow; 0.0.0)`;
const initResult = (version = '0.171.0') => ({
  userAgent: userAgent(version), codexHome: '/home/u/.codex', platformFamily: 'unix', platformOs: 'macos',
});

/** Streams standing in for a process: what the client sent, and levers for what it reads. */
function memoryPeer() {
  const stdin = new PassThrough();
  const stdout = new PassThrough();
  const sent = [];
  let buffer = '';
  stdin.setEncoding('utf8');
  stdin.on('data', (chunk) => {
    buffer += chunk;
    const lines = buffer.split('\n');
    buffer = lines.pop();
    for (const line of lines) if (line) sent.push(JSON.parse(line));
  });
  let stdinEnded = false;
  stdin.on('end', () => { stdinEnded = true; });
  let resolveExited;
  const exited = new Promise((resolve) => { resolveExited = resolve; });
  const kills = [];
  return {
    stdin, stdout, exited, sent, kills,
    stderrTail: createStderrTail(),
    kill: (signal) => kills.push(signal),
    get stdinEnded() { return stdinEnded; },
    emit(frame) { stdout.write(typeof frame === 'string' ? frame : `${JSON.stringify(frame)}\n`); },
    exit(code = 0, signal = null) { resolveExited({ code, signal }); },
    end() { stdout.end(); },
    requests(method) { return sent.filter((f) => f.method === method && 'id' in f); },
  };
}

function memoryClient(peer, options = {}) {
  const logs = [];
  const client = createCodexAppServerClient({
    stdin: peer.stdin, stdout: peer.stdout, exited: peer.exited, kill: peer.kill, stderrTail: peer.stderrTail,
    log: (level, message, fields) => logs.push({ level, message, fields }),
    ...options,
  });
  return { client, logs, warnings: () => logs.filter((l) => l.level === 'warn').map((l) => l.message) };
}

async function initialized(peer, client, version = '0.171.0') {
  const done = client.initialize();
  await settle();
  peer.emit({ id: peer.requests('initialize')[0].id, result: initResult(version) });
  await done;
  await settle();
  return done;
}

function mockClient(options = {}, env = {}) {
  const logs = [];
  const client = spawnCodexAppServer({
    codexPath: process.execPath,
    args: [MOCK_PEER],
    cwd: os.tmpdir(),
    env: { ...process.env, ...env },
    log: (level, message) => logs.push({ level, message }),
    ...options,
  });
  return { client, logs };
}

function childExit(child) {
  if (child.exitCode !== null || child.signalCode !== null) {
    return Promise.resolve({ code: child.exitCode, signal: child.signalCode });
  }
  return new Promise((resolve) => child.once('exit', (code, signal) => resolve({ code, signal })));
}

const transcriptFiles = () => readdirSync(TRANSCRIPTS).filter((f) => f.endsWith('.ndjson')).sort();
const transcript = (name) => readTranscript(new URL(name, TRANSCRIPTS));

// --- Versions and stderr -------------------------------------------------------

test('versions: read from the userAgent, ordered as semver, rated against the floor', () => {
  assert.equal(parseCodexVersion('crow/0.171.0 (Mac OS 26.4.0; arm64) dumb (crow; 0.0.0)'), '0.171.0');
  assert.equal(parseCodexVersion('t3code_desktop/0.156.1 (Debian 13.0.0; x86_64) unknown (t3code_desktop; 0.1.0)'), '0.156.1');
  assert.equal(parseCodexVersion('crow/0.180.0-alpha.16 (Mac OS 26.4.0; arm64)'), '0.180.0-alpha.16');
  assert.equal(parseCodexVersion('codex app server'), null);
  assert.equal(parseCodexVersion('crow/unknown (x)'), null);
  assert.equal(parseCodexVersion(undefined), null);

  assert.ok(compareVersions('0.165.9', '0.166.0') < 0);
  assert.ok(compareVersions('0.166.0-alpha.3', '0.166.0') < 0);
  assert.ok(compareVersions('0.166.0-alpha.10', '0.166.0-alpha.9') > 0);
  assert.ok(compareVersions('1.0.0', '0.999.999') > 0);
  assert.equal(compareVersions('0.166.0', '0.166.0+build.7'), 0);

  assert.equal(rateCodexVersion('0.171.0'), 'ok');
  assert.equal(rateCodexVersion('0.179.0'), 'ok');
  assert.equal(rateCodexVersion('0.170.2'), 'below_floor');
  assert.equal(rateCodexVersion('0.171.0-alpha.1'), 'below_floor');
  assert.equal(rateCodexVersion(null), 'unknown');
});

test('stderr: the tail keeps the last 8 KB, and the excerpt finds what went wrong', () => {
  const tail = createStderrTail();
  tail.append('x'.repeat(STDERR_TAIL_MAX_CHARS));
  tail.append('END');
  assert.equal(tail.read().length, STDERR_TAIL_MAX_CHARS);
  assert.ok(tail.read().endsWith('xEND'));

  // A Rust panic: its location and its message, without the RUST_BACKTRACE note.
  assert.equal(stderrExcerpt(PANIC), PANIC_EXCERPT);
  // A Node launcher (the npm `codex` whose platform binary is missing): the error line, not the stack.
  assert.equal(stderrExcerpt([
    'node:internal/modules/run_main:123',
    "Error: spawn /usr/local/lib/node_modules/@openai/codex/vendor/aarch64-apple-darwin/codex/codex ENOENT",
    '    at ChildProcess._handle.onexit (node:internal/child_process:285:19)',
    '    at onErrorNT (node:internal/child_process:483:16)',
    '',
    'Node.js v22.17.1',
  ].join('\n')), 'Error: spawn /usr/local/lib/node_modules/@openai/codex/vendor/aarch64-apple-darwin/codex/codex ENOENT');
  // A wrapper's exit summary after the real failure.
  assert.equal(stderrExcerpt('starting\nfatal: no config\nlauncher: exited with code 2'),
    'starting | fatal: no config | launcher: exited with code 2');
  assert.equal(stderrExcerpt('\u001b[31mError: red\u001b[0m\n'), 'Error: red');
  assert.equal(stderrExcerpt(''), undefined);
  assert.equal(stderrExcerpt(`Error: ${'y'.repeat(2000)}`).length, 512);
});

test('shapes: missing fields and values outside a known enum are findings, never a reason to drop', () => {
  assert.deepEqual(notificationFindings('turn/completed', {
    threadId: 't', turn: { id: 'u', status: 'completed', error: null },
  }), []);
  assert.deepEqual(notificationFindings('turn/completed', {
    threadId: 't', turn: { status: 'paused', error: { message: 'm', codexErrorInfo: { quantumFailure: {} } } },
  }), [
    { kind: 'missing', path: 'turn.id' },
    { kind: 'enum', path: 'turn.status', value: 'paused', enum: 'TurnStatus' },
    { kind: 'enum', path: 'turn.error.codexErrorInfo', value: 'quantumFailure', enum: 'CodexErrorInfo' },
  ]);
  assert.deepEqual(notificationFindings('item/started', {
    threadId: 't', turnId: 'u', item: { id: 'i', type: 'commandExecution' },
  }), []);
  assert.deepEqual(notificationFindings('error', {
    threadId: 't', turnId: 'u', error: { message: 'm', codexErrorInfo: { httpConnectionFailed: { httpStatusCode: 502 } } },
  }), []);
  assert.deepEqual(notificationFindings('thread/hologram/updated', {}), []);
});

// --- The protocol lists against the vendored schema ------------------------------

test('vendored schema: from the floor\'s tag, holding exactly the runner\'s methods', () => {
  const { index } = codexSchema();
  assert.equal(index.source.tag, DEFAULT_TAG);
  assert.equal(PROTOCOL_TAG, DEFAULT_TAG);
  // The schema is vendored at the floor: whatever the runner sends, every Codex it accepts knows.
  assert.equal(PROTOCOL_TAG, `rust-v${CODEX_VERSION_FLOOR}`);
  for (const [direction, methods] of Object.entries(RUNNER_METHODS)) {
    assert.deepEqual(Object.keys(index.methods[direction]), methods, `${direction}: run scripts/refresh-codex-schemas.mjs`);
  }
  for (const method of Object.keys(NOTIFICATION_SHAPES)) {
    assert.ok(index.methods.serverNotifications[method], `${method} is read, so it must be vendored`);
  }
});

test('vendored schema: the client\'s method and enum lists are the schema\'s', () => {
  const { schema, index } = codexSchema();
  assert.deepEqual([...KNOWN_SERVER_REQUESTS], index.allMethods.serverRequests);
  assert.deepEqual([...KNOWN_SERVER_NOTIFICATIONS], index.allMethods.serverNotifications);
  const v2 = schema.definitions.v2;
  const tags = (def) => def.oneOf.map((variant) => variant.properties.type.enum[0]);
  assert.deepEqual([...KNOWN_ENUMS.TurnStatus], v2.TurnStatus.enum);
  assert.deepEqual([...KNOWN_ENUMS.ThreadStatus], tags(v2.ThreadStatus));
  assert.deepEqual([...KNOWN_ENUMS.ThreadItem], tags(v2.ThreadItem));
  const info = v2.CodexErrorInfo.anyOf;
  assert.deepEqual([...KNOWN_ENUMS.CodexErrorInfo], [
    ...info.filter((variant) => Array.isArray(variant.enum)).flatMap((variant) => variant.enum),
    ...info.filter((variant) => variant.properties && variant.required).map((variant) => variant.required[0]),
  ]);
});

test('vendored schema: the validator catches a frame that breaks it', () => {
  const broken = {
    header: { scenario: 'broken' },
    entries: [
      { type: 'expect_outbound', frame: { id: 1, method: 'turn/start', params: { input: [] } } },
      { type: 'emit_inbound', frame: { id: 1, result: { turn: { id: 't', items: [], status: 'running' } } } },
      { type: 'emit_inbound', frame: { method: 'remoteControl/status/changed', params: { anything: true } } },
      { type: 'expect_outbound', frame: { id: 2, method: 'thread/fork', params: {} } },
      { type: 'expect_outbound', frame: { id: 9, result: {} } },
    ],
  };
  const problems = transcriptSchemaErrors(broken);
  assert.deepEqual(problems.map((p) => p.cursor), [0, 1, 3, 4]);
  assert.match(problems[0].error, /threadId/);
  assert.match(problems[1].error, /turn\/start result/);
  assert.match(problems[2].error, /isn't vendored/);
  assert.match(problems[3].error, /no server request used/);
});

test('refresh script: prunes a bundle to the methods asked and the definitions they reach', () => {
  const variant = (method, ref) => ({ properties: { method: { enum: [method] }, ...(ref ? { params: { $ref: ref } } : {}) } });
  const bundle = {
    definitions: {
      ClientRequest: { oneOf: [
        variant('initialize', '#/definitions/InitializeParams'),
        variant('thread/start', '#/definitions/v2/ThreadStartParams'),
        variant('account/rateLimits/read', null),
        variant('thread/fork', '#/definitions/v2/ThreadForkParams'),
      ] },
      ClientNotification: { oneOf: [variant('initialized', null)] },
      ServerRequest: { oneOf: [] },
      ServerNotification: { oneOf: [
        variant('turn/completed', '#/definitions/v2/TurnCompletedNotification'),
        variant('fs/changed', '#/definitions/v2/FsChangedNotification'),
      ] },
      InitializeParams: { type: 'object', properties: { clientInfo: { $ref: '#/definitions/ClientInfo' } } },
      InitializeResponse: { type: 'object' },
      ClientInfo: { type: 'object' },
      Unused: { type: 'string' },
      v2: {
        ThreadStartParams: { type: 'object', properties: { s: { $ref: '#/definitions/v2/Shared' } } },
        ThreadStartResponse: { type: 'object' },
        ThreadForkParams: { type: 'object' },
        Shared: { type: 'string' },
        TurnCompletedNotification: { type: 'object', properties: { s: { $ref: '#/definitions/v2/Shared' } } },
        FsChangedNotification: { type: 'object' },
        GetAccountRateLimitsResponse: { type: 'object' },
      },
    },
  };
  const methods = {
    clientRequests: ['initialize', 'thread/start', 'account/rateLimits/read'],
    clientNotifications: ['initialized'],
    serverRequests: [],
    serverNotifications: ['turn/completed'],
  };
  const pruned = pruneBundle(bundle, { tag: 'rust-v9.9.9' }, methods);
  assert.deepEqual(Object.keys(pruned.definitions), ['InitializeParams', 'InitializeResponse', 'ClientInfo', 'v2']);
  assert.deepEqual(Object.keys(pruned.definitions.v2),
    ['ThreadStartParams', 'ThreadStartResponse', 'Shared', 'TurnCompletedNotification', 'GetAccountRateLimitsResponse']);
  assert.deepEqual(pruned['x-crow'].methods.clientRequests, {
    initialize: { params: '#/definitions/InitializeParams', result: '#/definitions/InitializeResponse' },
    'thread/start': { params: '#/definitions/v2/ThreadStartParams', result: '#/definitions/v2/ThreadStartResponse' },
    'account/rateLimits/read': { result: '#/definitions/v2/GetAccountRateLimitsResponse' },
  });
  assert.deepEqual(pruned['x-crow'].methods.serverNotifications,
    { 'turn/completed': { params: '#/definitions/v2/TurnCompletedNotification' } });
  assert.deepEqual(pruned['x-crow'].allMethods.serverNotifications, ['fs/changed', 'turn/completed']);
  assert.throws(() => pruneBundle(bundle, { tag: 't' }, { ...methods, clientRequests: ['thread/archive'] }), /has no thread\/archive/);
  assert.throws(() => pruneBundle(bundle, { tag: 't' }, { ...methods, clientRequests: ['thread/fork'] }), /RESULT_OVERRIDES/);
});

// --- In-memory transport ---------------------------------------------------------

test('framing: lines split across chunks, several in a chunk, CRLF, and UTF-8 split mid-character', async () => {
  const peer = memoryPeer();
  const { client } = memoryClient(peer);
  await initialized(peer, client);
  const first = client.request('model/list', {});
  const second = client.request('config/read', {});
  await settle();
  const [a, b] = peer.sent.filter((f) => 'id' in f).slice(-2).map((f) => f.id);
  const text = 'héllo — ✓';
  const lineB = Buffer.from(`${JSON.stringify({ id: b, result: { text } })}\r\n`);
  const lineA = Buffer.from(`${JSON.stringify({ id: a, result: 1 })}\n`);
  const cut = lineB.indexOf(Buffer.from('é')) + 1; // inside the two bytes of é
  peer.stdout.write(lineB.subarray(0, cut));
  await settle();
  peer.stdout.write(Buffer.concat([lineB.subarray(cut), lineA]));
  assert.deepEqual(await second, { text });
  assert.equal(await first, 1);
});

test('requests: answers match by id in any order; an error answer is kind rpc and the process lives on', async () => {
  const peer = memoryPeer();
  const { client } = memoryClient(peer);
  await initialized(peer, client);
  const one = client.request('thread/read', { threadId: 'a' });
  const two = client.request('thread/read', { threadId: 'b' });
  await settle();
  const [r1, r2] = peer.requests('thread/read');
  assert.deepEqual(r1, { id: 2, method: 'thread/read', params: { threadId: 'a' } });
  peer.emit({ id: r2.id, error: { code: -32600, message: 'thread b not found', data: { threadId: 'b' } } });
  peer.emit({ id: r1.id, result: { thread: { id: 'a' } } });
  const error = await caught(two);
  assert.equal(error.kind, 'rpc');
  assert.equal(error.code, -32600);
  assert.equal(error.method, 'thread/read');
  assert.deepEqual(error.data, { threadId: 'b' });
  assert.match(error.message, /thread b not found/);
  assert.deepEqual(await one, { thread: { id: 'a' } });
  assert.equal(client.terminationError, null);
  // A request with no params sends none.
  const bare = client.request('account/rateLimits/read');
  await settle();
  assert.deepEqual(peer.requests('account/rateLimits/read')[0], { id: 4, method: 'account/rateLimits/read' });
  peer.emit({ id: 4, result: {} });
  await bare;
  await assert.rejects(client.request('x', { n: 10n }), { kind: 'encode' });
});

test('initialize: one for every caller, then initialized; requests wait for it, and fail before it', async () => {
  const peer = memoryPeer();
  const { client } = memoryClient(peer);
  await assert.rejects(client.request('model/list', {}), { kind: 'not_initialized' });
  const first = client.initialize();
  const second = client.initialize({ clientInfo: { name: 'other', version: '1' } });
  assert.equal(first, second);
  const listed = client.request('model/list', {});
  await settle();
  assert.deepEqual(peer.sent, [{
    id: 1, method: 'initialize',
    params: { clientInfo: { name: 'crow', title: 'Crow', version: '0.0.0' }, capabilities: { experimentalApi: true } },
  }]);
  peer.emit({ id: 1, result: initResult('0.178.1') });
  const result = await first;
  assert.equal(result.codexVersion, '0.178.1');
  assert.equal(client.codexVersion, '0.178.1');
  assert.equal(client.initialized, true);
  await settle();
  assert.deepEqual(peer.sent.map((f) => f.method), ['initialize', 'initialized', 'model/list']);
  peer.emit({ id: 2, result: { data: [] } });
  assert.deepEqual(await listed, { data: [] });
  assert.equal(client.initialize(), first);
});

test('initialize: a Codex below the floor is refused with what to install, and the process is retired', async () => {
  const peer = memoryPeer();
  const { client } = memoryClient(peer);
  const waiting = client.initialize();
  const queued = client.request('model/list', {});
  await settle();
  peer.emit({ id: 1, result: initResult('0.165.4') });
  const error = await caught(waiting);
  assert.equal(error.kind, 'version');
  assert.equal(error.version, '0.165.4');
  assert.equal(error.floor, CODEX_VERSION_FLOOR);
  assert.equal(error.message, `Codex 0.165.4 is older than ${CODEX_VERSION_FLOOR}, the oldest version Crow runs on the SDK runtime. Update Codex to ${CODEX_VERSION_FLOOR} or newer.`);
  assert.equal((await caught(queued)).kind, 'retired');
  await settle();
  assert.deepEqual(peer.sent.map((f) => f.method), ['initialize']); // never `initialized`
  assert.deepEqual(peer.kills, ['SIGTERM']);
  assert.equal(peer.stdinEnded, true);
  assert.equal(await client.closed, error);
});

test('initialize: no answer within 30 s retires the process', async () => {
  const clock = fakeClock();
  const peer = memoryPeer();
  const { client } = memoryClient(peer, { clock });
  const waiting = client.initialize();
  await settle();
  clock.advance(INITIALIZE_TIMEOUT_MS - 1);
  await settle();
  assert.equal(client.terminationError, null);
  clock.advance(1);
  const error = await caught(waiting);
  assert.equal(error.kind, 'timeout');
  assert.equal(error.method, 'initialize');
  assert.match(error.message, /did not answer initialize within 30 s/);
  assert.deepEqual(peer.kills, ['SIGTERM']);
  // A late answer changes nothing.
  peer.emit({ id: 1, result: initResult() });
  await settle();
  assert.equal(client.initialized, false);
  await assert.rejects(client.initialize(), { kind: 'timeout' });
});

test('initialize: a userAgent with no version is logged once and accepted; an error answer retires', async () => {
  const peer = memoryPeer();
  const { client, warnings } = memoryClient(peer);
  const waiting = client.initialize();
  await settle();
  peer.emit({ id: 1, result: { ...initResult(), userAgent: 'codex (dev build)' } });
  assert.equal((await waiting).codexVersion, null);
  assert.deepEqual(warnings(), [`Codex app-server's userAgent names no version to check against ${CODEX_VERSION_FLOOR}; continuing`]);

  const other = memoryPeer();
  const { client: refused } = memoryClient(other);
  const failing = refused.initialize();
  await settle();
  other.emit({ id: 1, error: { code: -32600, message: 'Invalid clientInfo' } });
  const error = await caught(failing);
  assert.equal(error.kind, 'rpc');
  assert.equal(refused.terminationError.kind, 'retired');
  assert.equal(refused.terminationError.cause, error);
  assert.deepEqual(other.kills, ['SIGTERM']);
});

test('deadline: an unanswered request fails after 2 minutes and retires the process; the others fail as retired', async () => {
  const clock = fakeClock();
  const peer = memoryPeer();
  const { client } = memoryClient(peer, { clock });
  await initialized(peer, client);
  const slow = client.request('thread/start', {});
  const open = client.request('turn/start', { threadId: 't', input: [] }, { timeoutMs: null });
  const quick = client.request('model/list', {}, { timeoutMs: 5000 });
  await settle();
  peer.emit({ id: peer.requests('model/list')[0].id, result: { data: [] } });
  await quick;
  clock.advance(REQUEST_DEADLINE_MS - 1);
  await settle();
  assert.equal(client.terminationError, null);
  clock.advance(1);
  const timedOut = await caught(slow);
  assert.equal(timedOut.kind, 'timeout');
  assert.equal(timedOut.method, 'thread/start');
  assert.equal(timedOut.timeoutMs, REQUEST_DEADLINE_MS);
  assert.match(timedOut.message, /did not answer thread\/start within 120 s; retiring it/);
  const retired = await caught(open);
  assert.equal(retired.kind, 'retired');
  assert.equal(retired.cause, timedOut);
  assert.deepEqual(peer.kills, ['SIGTERM']);
  clock.advance(KILL_GRACE_MS);
  assert.deepEqual(peer.kills, ['SIGTERM', 'SIGKILL']);
  await assert.rejects(client.request('model/list', {}), { kind: 'retired' });
  assert.equal(client.notify('initialized'), false);
  assert.equal(await client.closed, timedOut);
});

test('message cap: a line over the cap ends the connection; one at the cap is read', async () => {
  const peer = memoryPeer();
  const { client, warnings } = memoryClient(peer, { maxMessageBytes: 64 });
  peer.emit(`"${'a'.repeat(62)}"\n`); // 64 bytes: read, and skipped as not JSON-RPC
  await settle();
  assert.equal(client.terminationError, null);
  assert.equal(warnings().length, 1);
  peer.emit('b'.repeat(40));
  peer.emit('c'.repeat(25)); // 65 bytes, no newline yet
  const error = await client.closed;
  assert.equal(error.kind, 'transport');
  assert.match(error.message, /exceeded 64 bytes/);
  assert.deepEqual(peer.kills, ['SIGTERM']);
});

test('message cap: with only dropOversized requests pending, a line over the cap fails them and is skipped; Codex lives on (crow#1874)', async () => {
  const peer = memoryPeer();
  const { client, warnings } = memoryClient(peer, { maxMessageBytes: 256 }); // over initialize's answer
  await initialized(peer, client);
  const page = client.request('thread/turns/list', { threadId: 't' }, { timeoutMs: null, dropOversized: true });
  await settle();
  // The answer is over the cap, in two chunks: the line is dropped up to its newline.
  peer.emit(`{"id":${peer.requests('thread/turns/list')[0].id},"result":{"data":["${'x'.repeat(200)}`);
  peer.emit(`${'y'.repeat(200)}"]}}\n`);
  const error = await caught(page);
  assert.equal(error.kind, 'transport');
  assert.match(error.message, /exceeded 256 bytes/);
  await settle();
  assert.equal(client.terminationError, null);
  assert.deepEqual(peer.kills, []);
  assert.ok(warnings().some((w) => /skipped it, and failed thread\/turns\/list/.test(w)), warnings().join('\n'));
  // What follows the skipped line is read as before.
  const next = client.request('model/list', {});
  await settle();
  peer.emit({ id: peer.requests('model/list')[0].id, result: { data: [] } });
  assert.deepEqual(await next, { data: [] });

  // With any other request pending, the line could be its answer: the connection ends as before.
  const listed = caught(client.request('thread/turns/list', { threadId: 't' }, { timeoutMs: null, dropOversized: true }));
  const other = caught(client.request('model/list', {}));
  await settle();
  peer.emit('z'.repeat(257));
  const ended = await client.closed;
  assert.equal(ended.kind, 'transport');
  assert.deepEqual(peer.kills, ['SIGTERM']);
  assert.equal((await listed).kind, 'transport');
  assert.equal((await other).kind, 'transport');
});

test('stray lines: each costs only itself; 101 in a row end the connection, and a real frame resets the count', async () => {
  const peer = memoryPeer();
  const { client, warnings } = memoryClient(peer);
  const seen = [];
  client.onNotification('warning', (params) => seen.push(params.message));
  peer.emit('WARNING: proxy settings ignored\n');
  peer.emit('[1,2]\n');
  peer.emit('{"hello":"world"}\n');
  peer.emit('\n'); // blank lines are not even stray
  peer.emit({ method: 'warning', params: { message: 'real' } });
  await settle();
  assert.deepEqual(seen, ['real']);
  assert.deepEqual(warnings(), [
    'Skipped a Codex app-server stdout line that is not JSON',
    'Skipped a Codex app-server stdout line that is not a JSON-RPC message',
    'Skipped a Codex app-server stdout line that is not a JSON-RPC message',
  ]);
  peer.emit('junk\n'.repeat(MAX_CONSECUTIVE_STRAY_LINES));
  peer.emit({ method: 'warning', params: { message: 'still here' } });
  peer.emit('junk\n'.repeat(MAX_CONSECUTIVE_STRAY_LINES));
  await settle();
  assert.equal(client.terminationError, null);
  assert.deepEqual(seen, ['real', 'still here']);
  peer.emit('junk\n');
  const error = await client.closed;
  assert.equal(error.kind, 'transport');
  assert.match(error.message, /101 lines in a row that are not JSON-RPC; the last: junk/);
});

test('server requests: a result answers, a CodexRpcError its code, a throw -32603, none -32601, a duplicate id -32600', async () => {
  const peer = memoryPeer();
  const { client, warnings } = memoryClient(peer);
  const calls = [];
  let release;
  client.handleRequest('item/commandExecution/requestApproval', (params, ctx) => {
    calls.push({ params, id: ctx.id, method: ctx.method, aborted: ctx.signal.aborted });
    return { decision: 'accept' };
  });
  client.handleRequest('item/fileChange/requestApproval', () => { throw new CodexRpcError(-32602, 'bad diff', { why: 'x' }); });
  client.handleRequest('item/permissions/requestApproval', async () => { throw new Error('boom'); });
  client.handleRequest('item/tool/requestUserInput', () => new Promise((resolve) => { release = resolve; }));
  client.handleRequest('item/tool/call', () => undefined);
  peer.emit({ id: 0, method: 'item/commandExecution/requestApproval', params: { itemId: 'i' } });
  peer.emit({ id: 'f', method: 'item/fileChange/requestApproval', params: {} });
  peer.emit({ id: 2, method: 'item/permissions/requestApproval', params: {} });
  peer.emit({ id: 3, method: 'mcpServer/elicitation/request', params: {} });
  peer.emit({ id: 4, method: 'item/tool/requestUserInput', params: {} });
  peer.emit({ id: 4, method: 'item/tool/requestUserInput', params: {} });
  peer.emit({ id: 5, method: 'item/tool/call', params: {} });
  await settle();
  release({ answers: {} });
  await settle();
  assert.deepEqual(calls, [{ params: { itemId: 'i' }, id: 0, method: 'item/commandExecution/requestApproval', aborted: false }]);
  const byId = new Map(peer.sent.map((f) => [JSON.stringify(f.id), f]));
  assert.deepEqual(byId.get('0'), { id: 0, result: { decision: 'accept' } });
  assert.deepEqual(byId.get('"f"'), { id: 'f', error: { code: -32602, message: 'bad diff', data: { why: 'x' } } });
  assert.deepEqual(byId.get('2'), { id: 2, error: { code: RPC_ERRORS.INTERNAL_ERROR, message: 'Crow failed to handle item/permissions/requestApproval' } });
  assert.deepEqual(byId.get('3'), { id: 3, error: { code: RPC_ERRORS.METHOD_NOT_FOUND, message: 'Crow does not handle mcpServer/elicitation/request' } });
  assert.deepEqual(byId.get('5'), { id: 5, result: null });
  const four = peer.sent.filter((f) => f.id === 4);
  assert.deepEqual(four, [
    { id: 4, error: { code: RPC_ERRORS.INVALID_REQUEST, message: 'Request id 4 is already active' } },
    { id: 4, result: { answers: {} } },
  ]);
  assert.equal(client.activeServerRequests, 0);
  assert.deepEqual(warnings().sort(), [
    'A Codex item/permissions/requestApproval request handler failed: boom',
    "Codex app-server asked for mcpServer/elicitation/request, which Crow doesn't handle",
  ]);
  // '*' answers what nothing else does, including a method Codex 0.171.0 doesn't list.
  client.handleRequest('*', (params, { method }) => ({ handledBy: '*', method }));
  peer.emit({ id: 6, method: 'item/hologram/requestApproval', params: {} });
  await settle();
  assert.deepEqual(peer.sent.at(-1), { id: 6, result: { handledBy: '*', method: 'item/hologram/requestApproval' } });
  assert.ok(warnings().includes("Codex app-server sent a request Codex 0.171.0 doesn't list: item/hologram/requestApproval"));
});

test('server requests: 32 at a time; the 33rd gets -32001, and a finished one frees its slot', async () => {
  const peer = memoryPeer();
  const { client } = memoryClient(peer);
  const waiting = new Map();
  client.handleRequest('item/tool/requestUserInput', (params, { id }) => new Promise((resolve) => waiting.set(id, resolve)));
  for (let id = 0; id <= MAX_ACTIVE_SERVER_REQUESTS; id += 1) {
    peer.emit({ id, method: 'item/tool/requestUserInput', params: {} });
  }
  await settle();
  assert.equal(client.activeServerRequests, MAX_ACTIVE_SERVER_REQUESTS);
  assert.deepEqual(peer.sent, [{ id: 32, error: { code: RPC_ERRORS.OVERLOADED, message: 'Too many Codex requests are already active.' } }]);
  waiting.get(0)({ answers: { q: { answers: ['yes'] } } });
  await settle();
  peer.emit({ id: 33, method: 'item/tool/requestUserInput', params: {} });
  await settle();
  assert.equal(client.activeServerRequests, MAX_ACTIVE_SERVER_REQUESTS);
  assert.ok(waiting.has(33));
  assert.deepEqual(peer.sent.at(-1), { id: 0, result: { answers: { q: { answers: ['yes'] } } } });
});

test('serverRequest/resolved: the handler\'s signal aborts, its slot frees, and its late answer is dropped', async () => {
  const peer = memoryPeer();
  const { client } = memoryClient(peer);
  let answer;
  let signal;
  client.handleRequest('item/commandExecution/requestApproval', (params, ctx) => {
    signal = ctx.signal;
    return new Promise((resolve) => { answer = resolve; });
  });
  const resolvedSeen = [];
  client.onNotification('serverRequest/resolved', (params) => resolvedSeen.push(params.requestId));
  peer.emit({ id: 7, method: 'item/commandExecution/requestApproval', params: {} });
  await settle();
  assert.equal(client.activeServerRequests, 1);
  peer.emit({ method: 'serverRequest/resolved', params: { threadId: 't', requestId: 7 } });
  await settle();
  assert.equal(signal.aborted, true);
  assert.match(signal.reason.message, /resolved item\/commandExecution\/requestApproval itself/);
  assert.equal(signal.reason.kind, 'resolved'); // not an rpc failure
  assert.equal(signal.reason.requestId, 7);
  assert.equal(client.activeServerRequests, 0);
  assert.deepEqual(resolvedSeen, [7]); // still delivered
  answer({ decision: 'accept' });
  await settle();
  assert.deepEqual(peer.sent, []);
  // A resolved id that isn't active, or a string id that only looks like it, changes nothing.
  peer.emit({ id: 8, method: 'item/commandExecution/requestApproval', params: {} });
  peer.emit({ method: 'serverRequest/resolved', params: { threadId: 't', requestId: '8' } });
  await settle();
  assert.equal(client.activeServerRequests, 1);
});

test('tolerant decoding: an unknown method or enum value is delivered, and logged once per shape', async () => {
  const peer = memoryPeer();
  const { client, warnings } = memoryClient(peer);
  const all = [];
  const completed = [];
  client.onNotification('*', (params, message) => all.push(message.method));
  client.onNotification('turn/completed', (params) => completed.push(params.turn.status));
  const turnCompleted = (status, codexErrorInfo) => ({
    method: 'turn/completed',
    params: { threadId: 't', turn: { id: 'u', items: [], status, error: codexErrorInfo ? { message: 'm', codexErrorInfo } : null } },
  });
  peer.emit({ method: 'thread/hologram/updated', params: { opacity: 1 } });
  peer.emit({ method: 'thread/hologram/updated', params: { opacity: 2 } });
  peer.emit(turnCompleted('paused'));
  peer.emit(turnCompleted('paused'));
  peer.emit(turnCompleted('failed', 'hologramOverheated'));
  peer.emit(turnCompleted('failed', { hologramOverheated: { celsius: 900 } }));
  peer.emit(turnCompleted('failed', 'usageLimitExceeded'));
  peer.emit({ method: 'turn/completed', params: { threadId: 't', turn: { status: 'completed' } } });
  await settle();
  assert.deepEqual(completed, ['paused', 'paused', 'failed', 'failed', 'failed', 'completed']);
  assert.equal(all.length, 8);
  assert.deepEqual(warnings(), [
    "Codex app-server sent a notification Codex 0.171.0 doesn't list: thread/hologram/updated",
    'Codex app-server sent turn/completed with turn.status "paused", which isn\'t a TurnStatus Crow knows; passing it on',
    'Codex app-server sent turn/completed with turn.error.codexErrorInfo "hologramOverheated", which isn\'t a CodexErrorInfo Crow knows; passing it on',
    'Codex app-server sent turn/completed without turn.id',
  ]);
});

test('notification handlers: one that throws, or rejects, never stops the next notification', async () => {
  const peer = memoryPeer();
  const { client, warnings } = memoryClient(peer);
  const completed = [];
  client.onNotification('item/completed', () => { throw new Error('translator bug'); });
  client.onNotification('item/started', async () => { throw new Error('async bug'); });
  client.onNotification('turn/completed', (params) => completed.push(params.turn.id));
  const off = client.onNotification('turn/completed', () => completed.push('removed'));
  off();
  const item = { id: 'i', type: 'agentMessage', text: '' };
  for (let i = 0; i < 2; i += 1) {
    peer.emit({ method: 'item/started', params: { threadId: 't', turnId: 'u', startedAtMs: 0, item } });
    peer.emit({ method: 'item/completed', params: { threadId: 't', turnId: 'u', completedAtMs: 0, item } });
  }
  peer.emit({ method: 'turn/completed', params: { threadId: 't', turn: { id: 'u', items: [], status: 'completed' } } });
  await settle();
  assert.deepEqual(completed, ['u']);
  assert.deepEqual(warnings().sort(), [
    'A Codex item/completed notification handler failed: translator bug',
    'A Codex item/started notification handler failed: async bug',
  ]);
});

test('exit: stdout\'s end waits up to 250 ms for the exit status, and the error names the code and stderr', async () => {
  const clock = fakeClock();
  const peer = memoryPeer();
  const { client } = memoryClient(peer, { clock });
  await initialized(peer, client);
  const waiting = client.request('thread/start', {});
  peer.stderrTail.append(PANIC);
  peer.end();
  await settle();
  clock.advance(EXIT_STATUS_GRACE_MS - 1);
  assert.equal(client.terminationError, null);
  peer.exit(101);
  const error = await caught(waiting);
  assert.equal(error.kind, 'exited');
  assert.equal(error.exitCode, 101);
  assert.equal(error.stderr, PANIC_EXCERPT);
  assert.equal(error.message, `Codex app-server exited with code 101: ${PANIC_EXCERPT}`);
  assert.equal(await client.closed, error);
  assert.deepEqual(peer.kills, []);
});

test('exit: with no exit status 250 ms after stdout ends, the process is retired', async () => {
  const clock = fakeClock();
  const peer = memoryPeer();
  const { client } = memoryClient(peer, { clock });
  await initialized(peer, client);
  const waiting = client.request('thread/start', {});
  peer.end();
  await settle();
  clock.advance(EXIT_STATUS_GRACE_MS);
  const error = await caught(waiting);
  assert.equal(error.kind, 'transport');
  assert.match(error.message, /closed its stdout/);
  assert.deepEqual(peer.kills, ['SIGTERM']);
});

test('exit: lines still in stdout when the process exits are read first; a pipe held open is not waited on forever', async () => {
  const clock = fakeClock();
  const peer = memoryPeer();
  const { client } = memoryClient(peer, { clock });
  await initialized(peer, client);
  const answered = client.request('model/list', {});
  const unanswered = client.request('thread/start', {});
  await settle();
  peer.emit({ id: peer.requests('model/list')[0].id, result: { data: ['late'] } });
  peer.exit(0);
  assert.deepEqual(await answered, { data: ['late'] });
  assert.equal(client.terminationError, null);
  clock.advance(STDOUT_DRAIN_AFTER_EXIT_MS);
  const error = await caught(unanswered);
  assert.equal(error.kind, 'exited');
  assert.equal(error.exitCode, 0);
});

test('exited: retire() doesn\'t wait for the process, and `exited` says when it is gone', async () => {
  const clock = fakeClock();
  const peer = memoryPeer();
  const { client } = memoryClient(peer, { clock });
  await initialized(peer, client);
  let status = 'alive';
  client.exited.then((s) => { status = s; });
  await client.retire('force stopped');
  await settle();
  assert.equal(status, 'alive', 'retired, not yet exited');
  assert.deepEqual(peer.kills, ['SIGTERM']);
  clock.advance(KILL_GRACE_MS);
  assert.deepEqual(peer.kills, ['SIGTERM', 'SIGKILL']);
  peer.exit(null, 'SIGKILL');
  await settle();
  assert.deepEqual(status, { code: null, signal: 'SIGKILL' });
  // A client with no process has nothing to wait for.
  const bare = createCodexAppServerClient({ stdin: new PassThrough(), stdout: new PassThrough() });
  assert.equal(await bare.exited, null);
});

test('close(): pending requests fail as closed, stdin ends, and SIGTERM comes only if Codex outlives the grace', async () => {
  const clock = fakeClock();
  const peer = memoryPeer();
  const { client } = memoryClient(peer, { clock });
  await initialized(peer, client);
  const waiting = client.request('thread/start', {});
  const ended = [];
  client.onTerminated((error) => ended.push(error.kind));
  const closing = client.close({ graceMs: 1000 });
  assert.equal((await caught(waiting)).kind, 'closed');
  await settle();
  assert.equal(peer.stdinEnded, true);
  clock.advance(999);
  assert.deepEqual(peer.kills, []);
  clock.advance(1);
  assert.deepEqual(peer.kills, ['SIGTERM']);
  peer.exit(null, 'SIGTERM');
  assert.deepEqual(await closing, { code: null, signal: 'SIGTERM' });
  clock.advance(KILL_GRACE_MS);
  assert.deepEqual(peer.kills, ['SIGTERM']);
  assert.deepEqual(ended, ['closed']);
  await assert.rejects(client.request('model/list', {}), { kind: 'closed' });
});

test('tap: sees every frame sent, and every JSON-RPC frame read', async () => {
  const peer = memoryPeer();
  const tapped = [];
  const { client } = memoryClient(peer, { tap: (direction, frame) => tapped.push([direction, frame.method || frame.id]) });
  await initialized(peer, client);
  peer.emit('stray\n');
  peer.emit({ method: 'warning', params: { message: 'w' } });
  await settle();
  assert.deepEqual(tapped, [['outbound', 'initialize'], ['inbound', 1], ['outbound', 'initialized'], ['inbound', 'warning']]);
});

// --- Over a stdio mock peer --------------------------------------------------------

test('mock peer: initialize over a real process group, and requests answered', async (t) => {
  const { client } = mockClient();
  t.after(() => client.close({ graceMs: 500 }));
  assert.ok(Number.isInteger(client.pid));
  assert.ok(client.marker);
  const init = await client.initialize();
  assert.equal(init.codexVersion, '0.171.0');
  assert.equal(init.platformFamily, 'unix');
  assert.deepEqual(await client.request('mock/echo', { a: 1 }), { params: { a: 1 } });
  const error = await caught(client.request('mock/nothing', {}));
  assert.equal(error.kind, 'rpc');
  assert.equal(error.code, -32601);
  await client.close({ graceMs: 2000 });
  assert.deepEqual(await childExit(client.child), { code: 0, signal: null });
});

test('mock peer: stray stdout lines are skipped, and the frames around them still arrive', async (t) => {
  const { client, logs } = mockClient();
  t.after(() => client.close({ graceMs: 500 }));
  await client.initialize();
  const warnings = [];
  client.onNotification('warning', (params) => warnings.push(params.message));
  const answer = await client.request('mock/lines', { lines: [
    'Warning: a wrapper printed this',
    '{"not":"rpc"}',
    JSON.stringify({ method: 'warning', params: { threadId: null, message: 'after the noise' } }),
    'not json {',
  ] });
  assert.deepEqual(answer, { written: 4 });
  assert.deepEqual(warnings, ['after the noise']);
  assert.equal(logs.filter((l) => l.message.startsWith('Skipped a Codex app-server stdout line')).length, 3);
  assert.equal(client.terminationError, null);
});

test('mock peer: requests pending when Codex exits fail with the exit code and the stderr excerpt', async (t) => {
  const { client } = mockClient();
  t.after(() => client.close({ graceMs: 500 }));
  await client.initialize();
  const pending = client.request('mock/never', {}, { timeoutMs: null });
  const exiting = client.request('mock/exit', { code: 101, stderr: PANIC });
  const [first, second] = await Promise.all([caught(pending), caught(exiting)]);
  for (const error of [first, second]) {
    assert.equal(error.kind, 'exited');
    assert.equal(error.exitCode, 101);
    assert.equal(error.stderr, PANIC_EXCERPT);
  }
  assert.equal(first, second);
  assert.equal(await client.closed, first);
  assert.deepEqual(await childExit(client.child), { code: 101, signal: null });
});

test('mock peer: a write to a closed stdin (EPIPE) fails, waits for an exit that never comes, and retires the process', async (t) => {
  const { client } = mockClient();
  t.after(() => client.close({ graceMs: 500 }));
  await client.initialize();
  await client.request('mock/closeStdin', {});
  await delay(50);
  const error = await caught(client.request('mock/echo', {}));
  assert.equal(error.kind, 'transport');
  assert.equal(error.cause.code, 'EPIPE');
  assert.match(error.message, /stdin failed: EPIPE/);
  assert.deepEqual(await childExit(client.child), { code: null, signal: 'SIGTERM' });
});

test('mock peer: a missed deadline retires the process: the group gets SIGTERM', async (t) => {
  const { client } = mockClient({ requestTimeoutMs: 150 });
  t.after(() => client.close({ graceMs: 500 }));
  await client.initialize();
  const other = client.request('mock/never', {}, { timeoutMs: null });
  const error = await caught(client.request('mock/never', {}));
  assert.equal(error.kind, 'timeout');
  assert.match(error.message, /did not answer mock\/never within 150 ms/);
  assert.equal((await caught(other)).kind, 'retired');
  assert.deepEqual(await childExit(client.child), { code: null, signal: 'SIGTERM' });
});

test('mock peer: serverRequest/resolved aborts the waiting handler, and no answer reaches Codex', async (t) => {
  const { client } = mockClient();
  t.after(() => client.close({ graceMs: 500 }));
  await client.initialize();
  const question = { threadId: 'thread-1', turnId: 'turn-1', itemId: 'item-1', questions: [] };
  let aborted;
  const abortedOnce = new Promise((resolve) => { aborted = resolve; });
  client.handleRequest('item/tool/requestUserInput', (params, { signal }) => new Promise((_, reject) => {
    signal.addEventListener('abort', () => { aborted(signal.reason); reject(signal.reason); }, { once: true });
  }));
  assert.deepEqual(await client.request('mock/serverRequest', {
    id: 'srv-1', method: 'item/tool/requestUserInput', params: question, resolveAfterMs: 20,
  }), { resolved: true });
  const reason = await abortedOnce;
  assert.match(reason.message, /resolved item\/tool\/requestUserInput itself/);
  assert.equal(reason.kind, 'resolved');
  assert.equal(client.activeServerRequests, 0);
  // And an answered one reaches it.
  client.handleRequest('item/commandExecution/requestApproval', () => ({ decision: 'decline' }));
  assert.deepEqual(await client.request('mock/serverRequest', {
    id: 0, method: 'item/commandExecution/requestApproval', params: { threadId: 'thread-1', turnId: 'turn-1', itemId: 'i', startedAtMs: 0 },
  }), { answer: { id: 0, result: { decision: 'decline' } } });
  const { frames } = await client.request('mock/received', {});
  assert.deepEqual(frames.filter((f) => f.id === 'srv-1'), []);
});

test('mock peer: a binary that isn\'t there fails initialize with the shell\'s exit and message', async (t) => {
  const client = spawnCodexAppServer({ codexPath: '/nonexistent/crow-test/codex', cwd: os.tmpdir() });
  t.after(() => client.close({ graceMs: 500 }));
  const error = await caught(client.initialize());
  assert.equal(error.kind, 'exited');
  assert.ok([126, 127].includes(error.exitCode), `exit ${error.exitCode}`); // the shell's not-found
  assert.match(error.stderr, /\/nonexistent\/crow-test\/codex/);
});

// --- Replayed transcripts -----------------------------------------------------------

test('transcripts: every frame matches the vendored schema, except those labelled drift on purpose', () => {
  const files = transcriptFiles();
  assert.deepEqual(files, [
    'command-approval.ndjson', 'crash.ndjson', 'drift.ndjson', 'initialize.ndjson', 'resolved-by-codex.ndjson', 'simple-turn.ndjson',
  ]);
  for (const file of files) {
    const t = transcript(file);
    assert.ok(['hand-written', 'record-codex-app-server'].includes(t.header.metadata.source), `${file}: metadata.source`);
    const problems = transcriptSchemaErrors(t);
    const failing = new Set(problems.map((p) => p.cursor));
    t.entries.forEach((entry, cursor) => {
      const drift = typeof entry.label === 'string' && entry.label.startsWith('drift:');
      assert.equal(failing.has(cursor), drift,
        `${file} entry ${cursor} (${entry.label}): ${problems.find((p) => p.cursor === cursor)?.error || 'expected to fail the schema'}`);
    });
  }
});

/** A client over a replayed transcript, with its warnings. */
function replayClient(name, options = {}) {
  const peer = createReplayPeer(transcript(name));
  const { client, logs, warnings } = memoryClient(peer, options);
  return { peer, client, logs, warnings };
}

function waitForNotification(client, method) {
  return new Promise((resolve, reject) => {
    const off = client.onNotification(method, (params) => { off(); resolve(params); });
    client.onTerminated(reject);
  });
}

async function finish(peer, client) {
  await client.close({ graceMs: 1000 });
  assert.equal(peer.player.failure, null);
  assert.equal(peer.player.done, true);
}

test('replay initialize: the handshake, the account and the models', async () => {
  const { peer, client, warnings } = replayClient('initialize.ndjson');
  // A replay ignores the client's version.
  const init = await client.initialize({ clientInfo: { name: 'crow', title: 'Crow', version: '9.9.9' } });
  assert.equal(init.codexVersion, '0.171.0');
  const account = await client.request('account/read', { refreshToken: false });
  assert.equal(account.account.type, 'chatgpt');
  const models = await client.request('model/list', {});
  assert.deepEqual(models.data.map((m) => m.id), ['gpt-replay-codex']);
  await finish(peer, client);
  assert.deepEqual(warnings(), []);
});

async function startTurn(client, policy, prompt, { cwd = '/somewhere/else', model } = {}) {
  await client.initialize();
  const started = await client.request('thread/start', { cwd, ...(model ? { model } : {}), ...policy });
  const threadId = started.thread.id;
  const completed = waitForNotification(client, 'turn/completed');
  const turn = await client.request('turn/start', { threadId, input: [{ type: 'text', text: prompt, text_elements: [] }] });
  return { threadId, turnId: turn.turn.id, completed };
}

test('replay simple-turn: a thread and a streamed answer, with cwd and model ignored', async () => {
  const { peer, client, warnings } = replayClient('simple-turn.ndjson');
  const deltas = [];
  client.onNotification('item/agentMessage/delta', (params) => deltas.push(params.delta));
  const { turnId, completed } = await startTurn(client, SCENARIOS['simple-turn'].thread, SCENARIOS['simple-turn'].prompt, { model: 'any-model' });
  const done = await completed;
  assert.equal(done.turn.id, turnId);
  assert.equal(done.turn.status, 'completed');
  assert.deepEqual(deltas, ['Hello from the ', 'replayed Codex.']);
  await finish(peer, client);
  assert.deepEqual(warnings(), []);
});

test('replay command-approval: the approval is answered, and Codex resolves it', async () => {
  const { peer, client, warnings } = replayClient('command-approval.ndjson');
  const asked = [];
  client.handleRequest('item/commandExecution/requestApproval', (params) => {
    asked.push(params.command);
    return { decision: 'accept' };
  });
  const plan = SCENARIOS['command-approval'];
  const { completed } = await startTurn(client, plan.thread, plan.prompt);
  assert.equal((await completed).turn.status, 'completed');
  assert.deepEqual(asked, ['touch crow-replay.txt']);
  assert.equal(client.activeServerRequests, 0);
  await finish(peer, client);
  assert.deepEqual(warnings(), []);
});

test('replay resolved-by-codex: an interrupted turn\'s approval is resolved by Codex and never answered', async () => {
  const { peer, client, warnings } = replayClient('resolved-by-codex.ndjson');
  let reason;
  const plan = SCENARIOS['resolved-by-codex'];
  client.handleRequest('item/commandExecution/requestApproval', (params, { signal }) => {
    // Listen before acting: the interrupt's answer, and Codex's resolution, can arrive at once.
    const waiting = new Promise((_, reject) => signal.addEventListener('abort', () => { reason = signal.reason; reject(reason); }));
    client.request('turn/interrupt', { threadId: params.threadId, turnId: params.turnId });
    return waiting;
  });
  const { completed } = await startTurn(client, plan.thread, plan.prompt);
  assert.equal((await completed).turn.status, 'interrupted');
  await settle();
  assert.match(reason.message, /resolved/);
  assert.equal(client.activeServerRequests, 0);
  await finish(peer, client); // a late answer would have failed the replay
  assert.deepEqual(warnings(), []);
});

test('replay drift: what 0.171.0 doesn\'t list is logged once each, and the failed turn still closes', async () => {
  const { peer, client, warnings } = replayClient('drift.ndjson');
  const items = [];
  client.onNotification('item/started', (params) => items.push(params.item.type));
  const { completed } = await startTurn(client, SCENARIOS['simple-turn'].thread, 'Say hello.');
  const done = await completed;
  assert.equal(done.turn.status, 'failed');
  assert.equal(done.turn.error.codexErrorInfo, 'hologramOverheated');
  assert.deepEqual(items, ['userMessage', 'hologram']);
  await finish(peer, client);
  assert.deepEqual(warnings(), [
    "Codex app-server sent a notification Codex 0.171.0 doesn't list: thread/hologram/updated",
    'Codex app-server sent item/started with item.type "hologram", which isn\'t a ThreadItem Crow knows; passing it on',
    'Codex app-server sent item/completed with item.type "hologram", which isn\'t a ThreadItem Crow knows; passing it on',
    'Codex app-server sent error with error.codexErrorInfo "hologramOverheated", which isn\'t a CodexErrorInfo Crow knows; passing it on',
    'Codex app-server sent turn/completed with turn.error.codexErrorInfo "hologramOverheated", which isn\'t a CodexErrorInfo Crow knows; passing it on',
  ]);
});

test('replay crash: the pending request fails with the exit code and the panic', async () => {
  const { peer, client } = replayClient('crash.ndjson');
  await client.initialize();
  const error = await caught(client.request('thread/start', { cwd: '/w', approvalPolicy: 'on-request', approvalsReviewer: 'user', sandbox: 'workspace-write' }));
  assert.equal(error.kind, 'exited');
  assert.equal(error.exitCode, 101);
  assert.equal(error.stderr, PANIC_EXCERPT);
  assert.equal(peer.player.failure, null);
  assert.equal(peer.player.done, true);
});

test('replay: a frame that differs fails the replay, and the client sees why', async () => {
  assert.ok(sameFrame(
    { id: 1, method: 'thread/start', params: { cwd: '<workspace>', model: 'a', sandbox: 'read-only' } },
    { id: 1, method: 'thread/start', params: { sandbox: 'read-only', cwd: '/x', model: 'b' } },
  ));
  assert.ok(!sameFrame({ id: 1, method: 'thread/start', params: { sandbox: 'read-only' } }, { id: 2, method: 'thread/start', params: { sandbox: 'read-only' } }));
  assert.deepEqual(normalizeOutbound({ method: 'initialized' }), { method: 'initialized' });

  const { peer, client } = replayClient('initialize.ndjson');
  const error = await caught(client.initialize({ capabilities: { experimentalApi: false } }));
  assert.equal(error.kind, 'exited');
  assert.equal(error.exitCode, 3);
  assert.equal(error.stderr, 'Error: replay initialize: entry 0 (initialize) differs.');
  assert.match(peer.player.failure.message, /"experimentalApi":false/);
});

test('replay peer as a process: the transcript plays over stdio in Codex\'s place', async (t) => {
  const file = fileURLToPath(new URL('initialize.ndjson', TRANSCRIPTS));
  const client = spawnCodexAppServer({ codexPath: process.execPath, args: [REPLAY_PEER, file, 'app-server'], cwd: os.tmpdir() });
  t.after(() => client.close({ graceMs: 500 }));
  assert.equal((await client.initialize()).codexVersion, '0.171.0');
  await client.request('account/read', { refreshToken: false });
  await client.request('model/list', {});
  await client.close({ graceMs: 2000 });
  assert.deepEqual(await childExit(client.child), { code: 0, signal: null });
});

// --- The recorder ------------------------------------------------------------------

test('recorder: scrubs the workspace, home, host name and account', () => {
  const machine = { workspaces: ['/tmp/rec-1', '/private/tmp/rec-1'], home: '/Users/someone', hostname: 'someones-mac' };
  assert.deepEqual(sanitizeFrame({ id: 2, method: 'thread/start', params: { cwd: '/tmp/rec-1', note: 'in /tmp/rec-1/a' } }, machine, { outbound: true }),
    { id: 2, method: 'thread/start', params: { cwd: '<workspace>', note: 'in /home/replay-user/work/a' } });
  assert.deepEqual(sanitizeFrame({
    id: 2,
    result: {
      thread: { cwd: '/private/tmp/rec-1', path: '/Users/someone/.codex/sessions/r.jsonl' },
      account: { type: 'chatgpt', email: 'someone@example.org', planType: 'pro', workspaceName: 'Acme' },
      status: { serverName: 'someones-mac', installationId: 'f1c3a6e0-1111-4222-8333-944444444444' },
    },
  }, machine), {
    id: 2,
    result: {
      thread: { cwd: '/home/replay-user/work', path: '/home/replay-user/.codex/sessions/r.jsonl' },
      account: { type: 'chatgpt', email: 'replay@example.com', planType: 'unknown', workspaceName: null },
      status: { serverName: 'replay-host', installationId: '00000000-0000-4000-8000-000000000000' },
    },
  });
});

test('recorder: scrubs the ChatGPT account and its routing, account ids and git remotes', () => {
  const machine = { workspaces: ['/tmp/rec-1'], home: '/Users/someone', hostname: 'someones-mac' };
  // account/read under the experimental API (rust-v0.166.0's "Selected workspace routing").
  assert.deepEqual(sanitizeFrame({
    id: 3,
    result: {
      account: { type: 'chatgpt', email: 'someone@example.org', planType: 'team' },
      workspaceRouting: {
        chatgptAccountId: 'acct-REAL-1234', backendOrigin: 'https://chatgpt.acme-tenant.example', accountRoutingOverride: 'us_cr',
      },
    },
  }, machine).result.workspaceRouting, {
    chatgptAccountId: 'replay-chatgpt-account', backendOrigin: 'https://chatgpt.example.com', accountRoutingOverride: 'NO_CONSTRAINT',
  });
  // A shape this table doesn't expect goes whole; null stays null.
  assert.deepEqual(sanitizeFrame({ params: { chatgptAccountId: { id: 'acct-REAL-1234' }, backendOrigin: null } }, machine),
    { params: { chatgptAccountId: 'replay-chatgpt-account', backendOrigin: null } });
  // account/rateLimits/read, config/read and a thread's git remote (all in the vendored schema).
  assert.equal(sanitizeFrame({ id: 4, result: { accountId: 'acct-REAL-1234' } }, machine).result.accountId, 'replay-chatgpt-account');
  assert.equal(sanitizeFrame({ id: 5, result: { config: { forced_chatgpt_workspace_id: 'ws-REAL-99' } } }, machine)
    .result.config.forced_chatgpt_workspace_id, 'replay-chatgpt-account');
  assert.equal(sanitizeFrame({ id: 6, result: { thread: { gitInfo: { originUrl: 'git@github.com:acme/secret.git', branch: 'main' } } } }, machine)
    .result.thread.gitInfo.originUrl, 'https://example.com/replay/work.git');
});

test('recorder: an account value left under a key it does not list fails the recording, without printing it', () => {
  const machine = { workspaces: ['/tmp/rec-1'], home: '/Users/someone', hostname: 'someones-mac' };
  const frames = [
    { direction: 'outbound', frame: { id: 3, method: 'account/read', params: { refreshToken: false } } },
    { direction: 'inbound', frame: { method: 'thread/started', params: { note: 'routed via acct-REAL-1234' } } },
    { direction: 'inbound', frame: { id: 3, result: { workspaceRouting: { chatgptAccountId: 'acct-REAL-1234' } } } },
  ];
  assert.throws(() => sanitizeFrames(frames, machine), (error) => {
    assert.match(error.message, /frame 2 \(thread\/started\) still holds the account's chatgptAccountId/);
    assert.doesNotMatch(error.message, /acct-REAL-1234/);
    return true;
  });
  // The replacement itself, and short values like a plan, aren't leaks.
  const clean = sanitizeFrames([
    { direction: 'inbound', frame: { id: 3, result: { account: { email: 'replay@example.com', planType: 'pro' }, note: 'a pro plan' } } },
  ], machine);
  assert.deepEqual(clean[0].frame.result, { account: { email: 'replay@example.com', planType: 'unknown' }, note: 'a pro plan' });
});

test('recorder: recording a replayed Codex writes back the transcript it played', async () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'crow-codex-recorder-test-'));
  for (const scenario of Object.keys(SCENARIOS)) {
    const file = fileURLToPath(new URL(`${scenario}.ndjson`, TRANSCRIPTS));
    const fakeCodex = path.join(dir, `codex-${scenario}`);
    writeFileSync(fakeCodex, `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(REPLAY_PEER)} ${JSON.stringify(file)} "$@"\n`);
    chmodSync(fakeCodex, 0o755);
    const workspace = mkdtempSync(path.join(dir, 'work-'));
    const records = await record({ codexPath: fakeCodex, scenario, workspace });
    const [header, ...entries] = records;
    assert.equal(header.version, '0.171.0', scenario);
    assert.equal(header.metadata.source, 'record-codex-app-server');
    // Each direction in order. How the two interleave depends on how stdout is chunked.
    const played = transcript(`${scenario}.ndjson`).entries;
    for (const type of ['expect_outbound', 'emit_inbound']) {
      assert.deepEqual(
        entries.filter((e) => e.type === type).map((e) => e.frame),
        played.filter((e) => e.type === type).map((e) => e.frame),
        `${scenario} ${type}`,
      );
    }
    assert.equal(entries.length, played.length);
    assert.ok(entries.every((e) => typeof e.label === 'string' && e.label && e.label !== 'response'), scenario);
  }
});
