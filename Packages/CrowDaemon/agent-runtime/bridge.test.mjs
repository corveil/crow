// node --test — the bridge against a fake `query()`; no network, no CLI.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import {
  createBridge, createInputQueue, toolInputSummary, normalizeQuestions, validateAnswers, contentText,
  sidecarOptions, INHERITED_SESSION_VARS, PROTOCOL_VERSION, helloEvent,
  runProbe, probeOptions, probeEnv, planUsage, managedMcpConfigPath, USAGE_METHOD,
} from './bridge.mjs';
import { createCanonicalBridge } from './bridge.mjs';
import { runnerQueryOptions } from './runner-core.mjs';

const QUESTION_INPUT = {
  questions: [{
    question: 'Which color?',
    header: 'Color',
    multiSelect: false,
    options: [{ label: 'Red', description: 'warm' }, { label: 'Blue', description: 'cool' }],
  }],
};

// A scripted turn: init, streamed text, a Bash call that needs approval, an
// AskUserQuestion, then the result. `seen` records what canUseTool returned.
function fakeQuery(seen) {
  return ({ prompt, options }) => {
    let interrupted = false;
    const gen = (async function* () {
      for await (const userMsg of prompt) {
        seen.prompts.push(userMsg.message.content);
        yield { type: 'system', subtype: 'init', session_id: 'sdk-1', model: 'claude-opus-5-5',
          cwd: options.cwd, permissionMode: options.permissionMode, claude_code_version: '2.1.332' };
        yield { type: 'user', message: { role: 'user', content: userMsg.message.content } }; // echo: ignored
        yield { type: 'stream_event', parent_tool_use_id: null,
          event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Hel' } } };
        yield { type: 'stream_event', parent_tool_use_id: null,
          event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'lo' } } };
        yield { type: 'stream_event', parent_tool_use_id: null,
          event: { type: 'content_block_delta', index: 1, delta: { type: 'thinking_delta', thinking: 'x' } } };
        yield { type: 'assistant', parent_tool_use_id: null, message: { content: [{ type: 'text', text: 'Hello' }] } };

        const bash = { command: 'rm -rf build' };
        yield { type: 'assistant', parent_tool_use_id: null,
          message: { content: [{ type: 'tool_use', id: 'tu1', name: 'Bash', input: bash }] } };
        seen.results.push(await options.canUseTool('Bash', bash, { signal: new AbortController().signal, toolUseID: 'tu1' }));
        yield { type: 'user', parent_tool_use_id: null,
          message: { content: [{ type: 'tool_result', tool_use_id: 'tu1', content: [{ type: 'text', text: 'ok' }] }] } };

        yield { type: 'assistant', parent_tool_use_id: null,
          message: { content: [{ type: 'tool_use', id: 'tu2', name: 'AskUserQuestion', input: QUESTION_INPUT }] } };
        seen.results.push(await options.canUseTool('AskUserQuestion', QUESTION_INPUT,
          { signal: new AbortController().signal, toolUseID: 'tu2' }));

        yield { type: 'result', subtype: 'success', is_error: false, duration_ms: 1234, total_cost_usd: 0.01 };
        if (interrupted) return;
      }
    })();
    gen.interrupt = async () => { interrupted = true; };
    gen.close = () => {};
    return gen;
  };
}

// Wait until `pred(events)` holds (the fake runs on microtasks/ticks).
async function until(events, pred) {
  for (let i = 0; i < 200; i++) {
    if (pred(events)) return;
    await new Promise((r) => setTimeout(r, 1));
  }
  assert.fail('timed out; events: ' + JSON.stringify(events.map((e) => e.kind)));
}

test('a turn streams, asks for approval, asks a question, and ends', async () => {
  const events = [];
  const seen = { prompts: [], results: [] };
  const bridge = createBridge({ query: fakeQuery(seen), emit: (e) => events.push(e), options: { cwd: '/w', permissionMode: 'default' } });

  assert.equal(bridge.handle({ op: 'message', text: 'hi' }), null);
  await until(events, (es) => es.some((e) => e.kind === 'permission'));

  const kinds = events.map((e) => e.kind);
  assert.deepEqual(kinds, ['user', 'ready', 'delta', 'delta', 'assistant', 'tool_call', 'permission']);
  assert.equal(events[1].sdk_session_id, 'sdk-1');
  assert.equal(events[1].permission_mode, 'default');
  assert.deepEqual(events.filter((e) => e.kind === 'delta').map((e) => e.text), ['Hel', 'lo']);
  const perm = events[6];
  assert.equal(perm.tool_name, 'Bash');
  assert.equal(perm.tool_id, 'tu1');
  assert.equal(perm.text, 'rm -rf build');
  assert.equal(bridge.pendingCount, 1);

  assert.equal(bridge.handle({ op: 'respond', request_id: perm.request_id, behavior: 'allow' }), null);
  await until(events, (es) => es.some((e) => e.kind === 'question'));
  assert.deepEqual(seen.results[0], { behavior: 'allow', updatedInput: { command: 'rm -rf build' } });

  const q = events.find((e) => e.kind === 'question');
  assert.equal(q.tool_id, 'tu2');
  assert.deepEqual(q.questions[0].options.map((o) => o.label), ['Red', 'Blue']);
  // The AskUserQuestion tool_call carries the questions too, like the transcript.
  const call = events.find((e) => e.kind === 'tool_call' && e.tool_name === 'AskUserQuestion');
  assert.equal(call.questions[0].question, 'Which color?');

  assert.match(bridge.handle({ op: 'respond', request_id: q.request_id, behavior: 'allow', answers: {} }), /unanswered/);
  assert.equal(bridge.handle({ op: 'respond', request_id: q.request_id, behavior: 'allow',
    answers: { 'Which color?': 'Blue' } }), null);
  await until(events, (es) => es.some((e) => e.kind === 'turn_end'));

  assert.deepEqual(seen.results[1], {
    behavior: 'allow',
    updatedInput: Object.assign({}, QUESTION_INPUT, { answers: { 'Which color?': 'Blue' } }),
  });
  const resolved = events.filter((e) => e.kind === 'resolved');
  assert.deepEqual(resolved.map((e) => e.behavior), ['allow', 'allow']);
  assert.deepEqual(resolved[1].answers, { 'Which color?': 'Blue' });
  const end = events.find((e) => e.kind === 'turn_end');
  assert.equal(end.duration_ms, 1234);
  assert.equal(end.cost_usd, 0.01);
  assert.equal(events.find((e) => e.kind === 'tool_result').text, 'ok');
  assert.equal(bridge.pendingCount, 0);
  bridge.close();
});

test('deny reaches the SDK with a message, and a stale request id is an error', async () => {
  const events = [];
  const seen = { prompts: [], results: [] };
  const bridge = createBridge({ query: fakeQuery(seen), emit: (e) => events.push(e) });
  bridge.handle({ op: 'message', text: 'go' });
  await until(events, (es) => es.some((e) => e.kind === 'permission'));
  const perm = events.find((e) => e.kind === 'permission');
  assert.equal(bridge.handle({ op: 'respond', request_id: perm.request_id, behavior: 'deny', message: 'not that' }), null);
  await until(events, (es) => es.some((e) => e.kind === 'question'));
  assert.deepEqual(seen.results[0], { behavior: 'deny', message: 'not that' });
  assert.match(bridge.handle({ op: 'respond', request_id: perm.request_id, behavior: 'allow' }), /no pending request/);
  const q = events.find((e) => e.kind === 'question');
  bridge.handle({ op: 'respond', request_id: q.request_id, behavior: 'deny' });
  await until(events, (es) => es.some((e) => e.kind === 'turn_end'));
  assert.deepEqual(seen.results[1], { behavior: 'deny', message: 'The user declined to answer.' });
  bridge.close();
});

test('bad commands are refused without starting a turn', () => {
  const bridge = createBridge({ query: () => { throw new Error('must not start'); }, emit: () => {} });
  assert.match(bridge.handle({ op: 'message', text: '   ' }), /text required/);
  assert.match(bridge.handle({ op: 'bogus' }), /unknown op/);
  assert.match(bridge.handle(null), /object/);
  assert.equal(bridge.done, null);
});

test('an aborted call is resolved as cancelled', async () => {
  const events = [];
  const ac = new AbortController();
  let result = null;
  const query = ({ prompt, options }) => (async function* () {
    for await (const _ of prompt) {
      result = await options.canUseTool('Write', { file_path: '/w/a' }, { signal: ac.signal, toolUseID: 't' });
      return;
    }
  })();
  const bridge = createBridge({ query, emit: (e) => events.push(e) });
  bridge.handle({ op: 'message', text: 'x' });
  await until(events, (es) => es.some((e) => e.kind === 'permission'));
  ac.abort();
  await until(events, (es) => es.some((e) => e.kind === 'exit'));
  assert.deepEqual(result, { behavior: 'deny', message: 'Interrupted.' });
  assert.equal(events.find((e) => e.kind === 'resolved').behavior, 'cancelled');
});

test('a query that throws reports an error, and the next message resumes the session', async () => {
  const events = [];
  const starts = [];
  const query = ({ prompt, options }) => {
    starts.push(options.resume || null);
    return (async function* () {
      for await (const _ of prompt) {
        yield { type: 'system', subtype: 'init', session_id: 'sdk-9' };
        throw new Error('overloaded');
      }
    })();
  };
  const bridge = createBridge({ query, emit: (e) => events.push(e) });
  bridge.handle({ op: 'message', text: 'x' });
  await until(events, (es) => es.some((e) => e.kind === 'exit'));
  assert.deepEqual(events.slice(-2), [{ kind: 'error', text: 'overloaded' }, { kind: 'exit', reason: 'error' }]);
  await until(events, () => bridge.done === null);

  bridge.handle({ op: 'message', text: 'again' });
  await until(events, (es) => es.filter((e) => e.kind === 'exit').length === 2);
  assert.deepEqual(starts, [null, 'sdk-9']);
});

test('helpers match the transcript reader', async () => {
  assert.equal(toolInputSummary({ command: 'ls -la', description: 'x' }), 'ls -la');
  assert.equal(toolInputSummary({ file_path: '/a/b' }), '/a/b');
  assert.equal(toolInputSummary({ z: 1, a: 2 }), '{"a":2,"z":1}');
  assert.equal(toolInputSummary('line one\nline two'), 'line one');
  assert.equal(toolInputSummary({ command: 'x'.repeat(400) }).length, 301);
  assert.equal(contentText([{ type: 'text', text: 'a' }, { type: 'image' }]), 'a\n[image]');
  assert.deepEqual(normalizeQuestions(QUESTION_INPUT)[0].multi_select, false);
  assert.equal(validateAnswers(normalizeQuestions(QUESTION_INPUT), { 'Which color?': 'Red, Blue' }), null);
  assert.match(validateAnswers([], []), /object/);

  const q = createInputQueue();
  q.push(1); q.push(2); q.close(); q.push(3);
  const got = [];
  for await (const v of q) got.push(v);
  assert.deepEqual(got, [1, 2]);
});

test('the options match the terminal agent but run no hooks', () => {
  const env = {
    PATH: '/bin', ANTHROPIC_BASE_URL: 'https://gw', CLAUDE_CODE_SESSION_ID: 'parent', CLAUDECODE: '1',
    CLAUDE_CODE_HOST_SESSION_ID: 'h', CLAUDE_EFFORT: 'high', ELECTRON_RUN_AS_NODE: '1',
    CLAUDE_CODE_ENTRYPOINT: 'crow', CLAUDE_CONFIG_DIR: '/Users/op/.claude-work',
  };
  const o = sidecarOptions({ cwd: '/w', claude: '/bin/claude', resume: 'sdk-1', env });
  assert.deepEqual(o.systemPrompt, { type: 'preset', preset: 'claude_code' });
  assert.deepEqual(o.settingSources, ['user', 'project', 'local']);
  // Crow's hooks (in settings.local.json) would repoint the session's
  // harnessConversationID at this conversation: off for the SDK child.
  assert.deepEqual(o.settings, { disableAllHooks: true });
  assert.equal(o.permissionMode, 'default');
  assert.equal(o.pathToClaudeCodeExecutable, '/bin/claude');
  assert.equal(o.resume, 'sdk-1');
  assert.equal(o.env.ANTHROPIC_BASE_URL, 'https://gw');
  for (const k of INHERITED_SESSION_VARS) assert.equal(k in o.env, false);
  // crowd sets the entrypoint and the account's config dir; both pass through.
  assert.equal(o.env.CLAUDE_CODE_ENTRYPOINT, 'crow');
  assert.equal(o.env.CLAUDE_CONFIG_DIR, '/Users/op/.claude-work');
  assert.equal(env.CLAUDECODE, '1'); // the parent env is not mutated
  const bare = sidecarOptions({ cwd: '/w', env: {} });
  assert.equal('pathToClaudeCodeExecutable' in bare, false);
  assert.equal('resume' in bare, false);
});

test('request ids never repeat across sidecars', async () => {
  const ids = [];
  for (let i = 0; i < 2; i++) {
    const events = [];
    const query = ({ prompt, options }) => (async function* () {
      for await (const _ of prompt) {
        options.canUseTool('Write', { file_path: '/a' }, { signal: new AbortController().signal, toolUseID: 't' });
        yield { type: 'system', subtype: 'init', session_id: 's' };
        await new Promise(() => {}); // park, like a turn waiting on the operator
      }
    })();
    const bridge = createBridge({ query, emit: (e) => events.push(e) });
    bridge.handle({ op: 'message', text: 'x' });
    await until(events, (es) => es.some((e) => e.kind === 'permission'));
    ids.push(events.find((e) => e.kind === 'permission').request_id);
  }
  assert.notEqual(ids[0], ids[1]);
  assert.match(ids[0], /^[0-9a-f]{8}-1$/);
});

// crowd reads the first stdout line before it sends a command, and refuses a
// sidecar whose protocol differs from versions.json (AgentRuntimeHandshake).
// Runs the real sidecar.mjs; it makes no API call until a `message`, and
// stdin EOF ends it.
test('the first stdout line is hello', async () => {
  const child = spawn(process.execPath, ['sidecar.mjs', '--cwd', process.cwd(), '--claude', '/nonexistent/claude'], {
    cwd: new URL('.', import.meta.url),
    stdio: ['pipe', 'pipe', 'inherit'],
  });
  const lines = createInterface({ input: child.stdout });
  const first = await new Promise((resolve, reject) => {
    lines.once('line', resolve);
    child.once('error', reject);
  });
  child.stdin.end();
  const code = await new Promise((resolve) => child.once('exit', resolve));
  const sdk = JSON.parse(readFileSync(
    new URL('./node_modules/@anthropic-ai/claude-agent-sdk/package.json', import.meta.url), 'utf8'));
  assert.deepEqual(JSON.parse(first), {
    type: 'hello', protocol: PROTOCOL_VERSION, sdk_version: sdk.version, node_version: process.version,
  });
  assert.equal(code, 0);
});

test('hello is written even before the arguments are checked', async () => {
  const child = spawn(process.execPath, ['sidecar.mjs'], {
    cwd: new URL('.', import.meta.url), stdio: ['pipe', 'pipe', 'pipe'],
  });
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  const code = await new Promise((resolve) => child.once('exit', resolve));
  assert.equal(code, 2);
  assert.equal(JSON.parse(out.split('\n')[0]).type, 'hello');
  assert.deepEqual(helloEvent({ sdkVersion: null, nodeVersion: 'v1' }),
    { type: 'hello', protocol: PROTOCOL_VERSION, sdk_version: null, node_version: 'v1' });
});

// ---------------------------------------------------------------------------
// Probe mode (crow#1616).

const ACCOUNT = {
  email: 'op@example.test', organization: 'Example', subscriptionType: 'max',
  tokenSource: 'claude.ai', apiKeySource: 'none', apiProvider: 'firstParty',
};

// A fake query that records its arguments, never reads a prompt message, and
// answers initializationResult (and the usage method when `usage` is given).
function probeQuery(seen, { usage, init = { account: ACCOUNT }, hang = false } = {}) {
  return ({ prompt, options }) => {
    seen.options = options;
    seen.prompt = prompt;
    const q = {
      initializationResult: () => (hang ? new Promise(() => {}) : Promise.resolve(init)),
      close: () => { seen.closed = true; },
    };
    if (usage !== undefined) {
      q[USAGE_METHOD] = (opts) => { seen.usageOpts = opts; return typeof usage === 'function' ? usage() : Promise.resolve(usage); };
    }
    return q;
  };
}

test('probe mode builds exactly the isolated options and probe env', async () => {
  const seen = {};
  const env = {
    PATH: '/bin', HOME: '/Users/op', CLAUDE_CONFIG_DIR: '/Users/op/.claude-work', CLAUDE_CODE_ENTRYPOINT: 'crow',
    CLAUDECODE: '1', CLAUDE_CODE_SESSION_ID: 'parent', ELECTRON_RUN_AS_NODE: '1',
  };
  const result = await runProbe({ query: probeQuery(seen), claude: '/opt/claude', env });
  const { abortController, stderr, env: childEnv, ...rest } = seen.options;
  assert.deepEqual(rest, {
    pathToClaudeCodeExecutable: '/opt/claude',
    persistSession: false,
    settingSources: ['user', 'project', 'local'],
    settings: { disableAllHooks: true },
    allowedTools: [],
    mcpServers: {},
    strictMcpConfig: true,
  });
  assert.ok(abortController instanceof AbortController);
  assert.equal(typeof stderr, 'function'); // the child's stderr is ignored
  assert.deepEqual(childEnv, {
    PATH: '/bin', HOME: '/Users/op', CLAUDE_CONFIG_DIR: '/Users/op/.claude-work', CLAUDE_CODE_ENTRYPOINT: 'crow',
    ENABLE_CLAUDEAI_MCP_SERVERS: 'false', CLAUDE_CODE_AUTO_CONNECT_IDE: '0',
    CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL: '1', MISE_OFFLINE: '1',
  });
  assert.equal(env.CLAUDECODE, '1'); // the caller's env is not mutated
  assert.deepEqual(result, {
    type: 'probe', ok: true,
    account: {
      email: 'op@example.test', organization: 'Example', subscription_type: 'max',
      token_source: 'claude.ai', api_key_source: 'none', api_provider: 'firstParty',
    },
    usage: null,
  });
  assert.equal(seen.closed, true);
  assert.equal(abortController.signal.aborted, true); // the silent prompt ends with the probe
});

test('a managed MCP config forbids strictMcpConfig', () => {
  const o = probeOptions({ claude: '/c', env: {}, hasManagedMcp: true });
  assert.equal('strictMcpConfig' in o, false);
  assert.equal(probeOptions({ claude: '/c', env: {}, hasManagedMcp: false }).strictMcpConfig, true);
  assert.equal(managedMcpConfigPath('darwin'), '/Library/Application Support/ClaudeCode/managed-mcp.json');
  assert.equal(managedMcpConfigPath('linux'), '/etc/claude-code/managed-mcp.json');
  assert.equal(probeEnv({ MISE_OFFLINE: '0' }).MISE_OFFLINE, '1');
});

test('the probe prompt never yields a message', async () => {
  const seen = {};
  await runProbe({ query: probeQuery(seen), claude: '/c', env: {} });
  const got = [];
  for await (const m of seen.prompt) got.push(m); // returns once the probe aborted it
  assert.deepEqual(got, []);
});

test('usage is skipped when the method is absent, and only plan rate limits are kept', async () => {
  const absent = await runProbe({ query: probeQuery({}), claude: '/c', env: {} });
  assert.equal(absent.usage, null);

  const seen = {};
  const limits = { five_hour: { utilization: 42, resets_at: '2026-12-08T20:00:00Z' }, seven_day: null };
  const present = await runProbe({
    query: probeQuery(seen, { usage: { rate_limits_available: true, rate_limits: limits, session: { total_cost_usd: 1 }, behaviors: null } }),
    claude: '/c', env: {},
  });
  assert.deepEqual(seen.usageOpts, { skipBehaviors: true });
  assert.deepEqual(present.usage, { rate_limits_available: true, rate_limits: limits });

  // A usage call that fails or hangs past its own timeout reads as unavailable.
  const failing = await runProbe({
    query: probeQuery({}, { usage: () => Promise.reject(new Error('nope')) }), claude: '/c', env: {},
  });
  assert.equal(failing.ok, true);
  assert.equal(failing.usage, null);
  const slow = await runProbe({
    query: probeQuery({}, { usage: () => new Promise(() => {}) }), claude: '/c', env: {}, usageTimeoutMs: 20,
  });
  assert.equal(slow.ok, true);
  assert.equal(slow.usage, null);
  assert.equal(planUsage({ rate_limits: {} }), null);
});

test('a probe past its deadline reports a failure instead of hanging', async () => {
  const seen = {};
  const result = await runProbe({ query: probeQuery(seen, { hang: true }), claude: '/c', env: {}, deadlineMs: 20 });
  assert.deepEqual(result, { type: 'probe', ok: false, error: 'probe timed out' });
  assert.equal(seen.closed, true);
});

test('--probe without --claude exits 2 after hello', async () => {
  const child = spawn(process.execPath, ['sidecar.mjs', '--probe'], {
    cwd: new URL('.', import.meta.url), stdio: ['pipe', 'pipe', 'pipe'],
  });
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  const code = await new Promise((resolve) => child.once('exit', resolve));
  assert.equal(code, 2);
  assert.equal(JSON.parse(out.split('\n')[0]).type, 'hello');
});

// Restart recovery (#1625) resumes a conversation through `start` with its
// id: the query gets `resume`, and never a `continue` key, which would pick
// whichever conversation ran last in the directory.
test('a start with resume reaches the query as resume, with no continue key', async () => {
  const seen = [];
  const query = ({ prompt, options }) => {
    seen.push(options);
    const gen = (async function* () { for await (const _ of prompt) return; })();
    gen.interrupt = async () => {};
    gen.close = () => {};
    return gen;
  };
  const options = runnerQueryOptions({ cwd: '/w', claude: '/c', resume: 'conv-9', env: {} });
  assert.equal('continue' in options, false);
  const bridge = createCanonicalBridge({ query, emit: () => {}, sessionId: '5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21', options });
  assert.equal(bridge.handle({ op: 'message', command_id: '0a1b2c3d-1625-4a6b-8c7d-000000000001', text: 'Continue where you left off.' }), null);
  for (let i = 0; i < 5 && !seen.length; i++) await new Promise((r) => setImmediate(r));
  assert.equal(seen.length, 1);
  assert.equal(seen[0].resume, 'conv-9');
  assert.equal('continue' in seen[0], false);
  await bridge.shutdown?.();
});
