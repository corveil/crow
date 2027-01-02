// node --test — the detached runner (crow#1618): its query options, journal,
// protocol core, the `claude` process group, and the real runner.mjs over a
// socket. The core runs the real canonical bridge (bridge.mjs, crow#1617) over
// a scripted query, so what it relays is the runtime event contract. No
// network, no Claude Code.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { createCanonicalBridge, idleReadOptions, INTERRUPT_TIMEOUT_MS, PROTOCOL_VERSION, readIdleOptions } from './bridge.mjs';
import {
  createDescendantTracker, descendantsOf, GROUP_WATCH_SCRIPT, parseProcessTable, spawnClaudeGroup,
} from './claude-process.mjs';
import {
  CONV, SESSION_ID, TRANSCRIPT_FIXTURES, readContractFixture, schemaErrors, scriptedQuery, sdk, uuid,
} from './fixtures/harness.mjs';
import { COMPONENT_PROMPT, COMPONENT_SERVER } from './components.mjs';
import { IMAGE_PROMPT, QUESTION_BRIEF_PROMPT } from './question-brief.mjs';
import { CONTRACT_VERSION } from './runtime-events.mjs';
import { groupTurns, readChain, translateHistory } from './runtime-history.mjs';
import {
  createRunner, DEFAULT_HARNESS, PERMISSION_MODES, RUNNER_PROTOCOL_VERSION, runnerQueryOptions,
} from './runner-core.mjs';
import { createJournal, JOURNAL_CAP_BYTES, readJournal, streamKey } from './runner-journal.mjs';

// --- Helpers ---------------------------------------------------------------

/** A manual clock: timers fire only when the test advances it. */
function manualClock() {
  let t = 1_000_000;
  let timers = [];
  let nextId = 1;
  const clock = {
    now: () => t,
    setTimer(fn, ms) {
      const id = nextId++;
      timers.push({ id, at: t + Math.max(0, ms || 0), fn });
      return id;
    },
    clearTimer(id) { timers = timers.filter((x) => x.id !== id); },
    async advance(ms) {
      const end = t + ms;
      for (;;) {
        await flush();
        const due = timers.filter((x) => x.at <= end).sort((a, b) => a.at - b.at)[0];
        if (!due) break;
        timers = timers.filter((x) => x !== due);
        t = Math.max(t, due.at);
        due.fn();
      }
      t = end;
      await flush();
    },
  };
  return clock;
}

async function flush() {
  for (let i = 0; i < 20; i++) await new Promise((r) => setImmediate(r));
}

function fakeConn() {
  const frames = [];
  return {
    frames, closed: false,
    send(f) { frames.push(JSON.parse(JSON.stringify(f))); },
    close() { this.closed = true; },
    of(type) { return frames.filter((f) => f.type === type); },
    result(id) { return frames.find((f) => f.type === 'result' && f.command_id === id); },
    events() { return frames.filter((f) => f.type === 'event'); },
  };
}

/** The events crowd got, in order, and those of one type. */
const sent = (c) => c.events().map((f) => f.event);
const ofType = (c, type) => sent(c).filter((e) => e.type === type);
const codes = (c) => ofType(c, 'notice').map((e) => e.payload.code);

/** Every event crowd got is the contract's envelope, valid against schema.json. */
function assertContract(c) {
  for (const e of sent(c)) {
    const errors = schemaErrors(e);
    assert.equal(errors, null, `${e.type} fails schema.json: ${JSON.stringify(errors)}\n${JSON.stringify(e)}`);
  }
}

const signal = () => new AbortController().signal;

function setup(overrides = {}) {
  const clock = manualClock();
  const fake = scriptedQuery();
  const bridges = [];
  const journal = createJournal({ path: null, capBytes: overrides.capBytes });
  const kills = [];
  const exits = [];
  const cleaned = [];
  const runner = createRunner({
    sessionId: SESSION_ID, runnerId: 'R1', versions: { bundle: 'b1', node: 'v22', sdk: '0.3.332', claude: '2.1' },
    journal,
    createBridge: (deps) => { const b = createCanonicalBridge(deps); bridges.push(b); return b; },
    query: fake,
    spawnClaude: overrides.spawnClaude || (() => { throw new Error('no claude in this test'); }),
    killGroup: (pid, sig) => { kills.push([pid, sig]); return true; },
    now: clock.now, setTimer: clock.setTimer, clearTimer: clock.clearTimer,
    cleanupFiles: (o) => cleaned.push(o), closeServer: () => {}, exit: (c) => exits.push(c),
    env: { PATH: '/bin', CLAUDECODE: '1' }, pid: 4242,
    // Never the operator's ~/.claude.json (ADR 0012).
    chromeDefault: overrides.chromeDefault || (() => false),
    // Nor a transcript of theirs.
    loadHistory: overrides.loadHistory || (() => { throw new Error('no transcript in this test'); }),
    // Nor a real Claude Code.
    readIdle: overrides.readIdle || (() => { throw new Error('no Claude Code in this test'); }),
    ...overrides.deps,
  });
  return { runner, clock, fake, bridges, journal, kills, exits, cleaned };
}

async function connect(runner, ackThrough = 0) {
  const c = fakeConn();
  runner.handleFrame(c, { type: 'hello', protocol: RUNNER_PROTOCOL_VERSION, crowd_version: 't', ack_through: ackThrough });
  await flush();
  return c;
}

async function command(runner, conn, frame) {
  runner.handleFrame(conn, frame);
  await flush();
  return conn.result(frame.command_id);
}

const START = { type: 'start', command_id: 'c-start', options: { cwd: '/w', claude: '/bin/claude', permission_mode: 'plan' } };

/** Start the runner, send a first message (`uuid(1)`) and let Claude Code start: a turn is open. */
async function started(env, { text = 'go' } = {}) {
  const c = await connect(env.runner);
  assert.equal((await command(env.runner, c, START)).ok, true);
  const r = await command(env.runner, c, { type: 'message', command_id: uuid(1), text });
  assert.equal(r.ok, true, r.error);
  await env.fake.push(sdk.init());
  await flush();
  return c;
}

/** A `claude` the SDK starts through the runner's `spawnClaudeCodeProcess`. */
function fakeClaude(pid = 777) {
  const exits = [];
  const spawnClaude = (opts, hooks) => {
    exits.push(hooks.onExit);
    return { child: { pid }, marker: 'm' };
  };
  return { spawnClaude, exits };
}
function spawnFromSdk(fake) {
  fake.state.options.spawnClaudeCodeProcess({ command: '/bin/claude', args: [], cwd: '/w', env: {} });
}

// --- Query options -----------------------------------------------------------

test('query options keep Crow hooks on, use the session permission mode and never continue', () => {
  const o = runnerQueryOptions({
    cwd: '/w', claude: '/usr/local/bin/claude', resume: 'conv-1', permissionMode: 'plan',
    env: { PATH: '/bin', CLAUDECODE: '1', CLAUDE_CODE_SESSION_ID: 'x' },
  });
  assert.deepEqual(o.settingSources, ['user', 'project', 'local']);
  assert.equal(o.settings, undefined, 'no disableAllHooks: the runner is the only agent');
  assert.equal(o.permissionMode, 'plan');
  assert.equal(o.resume, 'conv-1');
  assert.equal('continue' in o, false);
  assert.equal(o.pathToClaudeCodeExecutable, '/usr/local/bin/claude');
  assert.equal(o.env.CLAUDECODE, undefined);
  assert.equal(o.env.CLAUDE_CODE_SESSION_ID, undefined);
  assert.equal(o.env.PATH, '/bin');
  assert.equal(runnerQueryOptions({ cwd: '/w', env: {} }).permissionMode, 'default');
  assert.equal(PERMISSION_MODES.includes('bypassPermissions'), false);
});

// crow#1989: Crow's own skills for the session. A plugin named here loads
// under any setting sources, a review's ['user'] included.
test('query options load the skills plugin, and none when crowd names none', () => {
  const want = [{ type: 'local', path: '/dev/.claude/session-plugin' }];
  assert.deepEqual(runnerQueryOptions({ cwd: '/w', env: {}, skillsPlugin: want[0].path }).plugins, want);
  assert.deepEqual(runnerQueryOptions({ cwd: '/r', env: {}, settingSources: ['user'], settings: {}, skillsPlugin: want[0].path }).plugins, want);
  assert.equal('plugins' in runnerQueryOptions({ cwd: '/w', env: {} }), false);
});

// crow#1698: the SDK view stops background tasks one by one, so Stop ends
// only the turn and leaves background subagents and workflows running.
test('query options declare the per-task stop affordance', () => {
  assert.equal(runnerQueryOptions({ cwd: '/w', env: {} }).perTaskStopAffordance, true);
  assert.equal(runnerQueryOptions({ cwd: '/r', env: {}, settingSources: ['user'], settings: {} }).perTaskStopAffordance, true);
});

// crow#1714: the operator answers from the Inbox without reading the
// session, so every runner query asks the agent to open a question with a
// ten-second brief.
test('query options append the ten-second brief and the image paragraph to the claude_code prompt, for work and review runners', () => {
  const want = { type: 'preset', preset: 'claude_code', append: `${QUESTION_BRIEF_PROMPT}\n\n${IMAGE_PROMPT}` };
  assert.deepEqual(runnerQueryOptions({ cwd: '/w', env: {} }).systemPrompt, want);
  assert.deepEqual(runnerQueryOptions({ cwd: '/r', env: {}, settingSources: ['user'], settings: {} }).systemPrompt, want);
  // Each call gets its own object: the components paragraph is added to a copy.
  assert.notEqual(runnerQueryOptions({ cwd: '/w', env: {} }).systemPrompt, runnerQueryOptions({ cwd: '/w', env: {} }).systemPrompt);
});

test('the brief asks for context, the options and a recommendation, written for someone who hasn\'t seen the session', () => {
  assert.match(QUESTION_BRIEF_PROMPT, /^# Questions the operator answers from Crow's Inbox\n\n/);
  assert.match(QUESTION_BRIEF_PROMPT, /AskUserQuestion/);
  assert.match(QUESTION_BRIEF_PROMPT, /ten-second brief/);
  assert.match(QUESTION_BRIEF_PROMPT, /hasn't seen this session/);
  assert.match(QUESTION_BRIEF_PROMPT, /what you are working on, what you found/);
  assert.match(QUESTION_BRIEF_PROMPT, /the options and what each one costs, and the option you recommend and why/);
  // Option order and the "(Recommended)" label are Claude Code's own
  // AskUserQuestion instructions; the brief doesn't repeat them.
  assert.doesNotMatch(QUESTION_BRIEF_PROMPT, /Recommended\)/);
  assert.match(QUESTION_BRIEF_PROMPT, /ExitPlanMode/);
  // Short enough to ride every query.
  assert.ok(QUESTION_BRIEF_PROMPT.length < 1500, `${QUESTION_BRIEF_PROMPT.length} characters`);
});

test('a started query carries the brief, and the components paragraph after it', async () => {
  const components = { createServer: () => ({ type: 'sdk', name: COMPONENT_SERVER, instance: {} }) };
  const { runner, fake } = setup({ deps: { components } });
  const c = await connect(runner);
  assert.equal((await command(runner, c, { type: 'start', command_id: 'c1', options: { cwd: '/w', claude: '/c' } })).ok, true);
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
  assert.equal(fake.state.options.systemPrompt.preset, 'claude_code');
  assert.equal(fake.state.options.systemPrompt.append, `${QUESTION_BRIEF_PROMPT}\n\n${IMAGE_PROMPT}\n\n${COMPONENT_PROMPT}`);
});

test('start never passes continue, whatever crowd sends, and the query resumes by id', async () => {
  const { runner, fake } = setup();
  const c = await connect(runner);
  const r = await command(runner, c, {
    type: 'start', command_id: 'c1', options: { cwd: '/w', claude: '/c', continue: true, resume: 'conv-9' },
  });
  assert.equal(r.ok, true);
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
  assert.equal('continue' in fake.state.options, false);
  assert.equal(fake.state.options.resume, 'conv-9');
  assert.deepEqual(fake.state.options.settingSources, ['user', 'project', 'local']);
  assert.equal(c.of('welcome')[0].sdk_session_id, null);
});

test('a Claude start refuses Codex\'s gateway, MCP server, exclude_env, writable_roots and review_isolation options', async () => {
  const { runner } = setup();
  const c = await connect(runner);
  const gateway = await command(runner, c, { type: 'start', command_id: 'c1', options: { cwd: '/w', claude: '/c', gateway: { base_url: 'https://gw.example.test' } } });
  assert.match(gateway.error, /options.gateway is Codex's/);
  const mcp = await command(runner, c, { type: 'start', command_id: 'c2', options: { cwd: '/w', claude: '/c', mcp_servers: { crow: { command: '/bin/crow-mcp' } } } });
  assert.match(mcp.error, /options.mcp_servers is Codex's/);
  const exclude = await command(runner, c, { type: 'start', command_id: 'c3', options: { cwd: '/w', claude: '/c', exclude_env: ['CROW_CORVEIL_GATEWAY_KEY'] } });
  assert.match(exclude.error, /options.exclude_env is Codex's/);
  // crow#1875: a Codex Manager's roots and a Codex review's isolation are Codex's words for Claude's own.
  const roots = await command(runner, c, { type: 'start', command_id: 'c5', options: { cwd: '/w', claude: '/c', writable_roots: ['/dev'] } });
  assert.match(roots.error, /options.writable_roots is Codex's; claude takes options.additional_directories/);
  const isolation = await command(runner, c, { type: 'start', command_id: 'c6', options: { cwd: '/w', claude: '/c', review_isolation: true } });
  assert.match(isolation.error, /options.review_isolation is Codex's; claude takes options.setting_sources/);
  assert.equal((await command(runner, c, { type: 'start', command_id: 'c4', options: { cwd: '/w', claude: '/c' } })).ok, true);
});

// crow#1868: `start` names the harness and its executable. `claude` is still
// read, and a start that names no harness runs Claude, as every crowd before
// it meant.
test('start takes a harness and its binary, and still reads claude', async () => {
  for (const [options, binary] of [
    [{ cwd: '/w', harness: 'claude', binary: '/bin/claude-b' }, '/bin/claude-b'],
    [{ cwd: '/w', binary: '/bin/claude-b' }, '/bin/claude-b'],
    [{ cwd: '/w', claude: '/bin/claude-c' }, '/bin/claude-c'],
    // crowd sends both while a runner older than it may read only `claude`.
    [{ cwd: '/w', harness: 'claude', claude: '/bin/claude-d', binary: '/bin/claude-d' }, '/bin/claude-d'],
  ]) {
    const { runner, fake } = setup();
    const c = await connect(runner);
    const r = await command(runner, c, { type: 'start', command_id: 'c1', options });
    assert.equal(r.ok, true, `${JSON.stringify(options)}: ${r.error}`);
    assert.equal(r.harness, DEFAULT_HARNESS);
    assert.equal(runner.queryOptions.pathToClaudeCodeExecutable, binary);
    await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
    assert.equal(fake.state.options.pathToClaudeCodeExecutable, binary);
  }
  assert.equal(DEFAULT_HARNESS, 'claude');
});

test('start refuses a harness this runner can\'t run, and options that disagree', async () => {
  const bad = [
    [{ cwd: '/w', harness: 'codex', binary: '/bin/codex' }, /can't start codex: it runs claude/],
    [{ cwd: '/w', harness: 'opencode', binary: '/bin/opencode' }, /can't start opencode/],
    [{ cwd: '/w', harness: '', binary: '/bin/claude' }, /options.harness must name a harness/],
    [{ cwd: '/w', harness: 7, binary: '/bin/claude' }, /options.harness must name a harness/],
    [{ cwd: '/w', harness: 'toString', binary: '/bin/claude' }, /can't start toString/],
    [{ cwd: '/w', binary: '/bin/a', claude: '/bin/b' }, /name different executables/],
    [{ cwd: '/w', binary: '' }, /options.binary must be a path/],
    [{ cwd: '/w', claude: 3 }, /options.claude must be a path/],
    [{ cwd: '/w' }, /options.cwd and options.binary are required/],
    [{ binary: '/bin/claude' }, /options.cwd and options.binary are required/],
  ];
  for (const [i, [options, error]] of bad.entries()) {
    const { runner } = setup();
    const c = await connect(runner);
    const r = await command(runner, c, { type: 'start', command_id: 'bad' + i, options });
    assert.equal(r.ok, false, JSON.stringify(options));
    assert.match(r.error, error);
    assert.equal(runner.state.started, false);
  }
  // `claude` is Claude Code's path, never another harness's.
  const loads = [];
  const { runner } = setup({ deps: { harnesses: {
    claude: async () => { loads.push('claude'); return { query: scriptedQuery() }; },
    codex: async () => { loads.push('codex'); return { query: scriptedQuery() }; },
  } } });
  const c = await connect(runner);
  const r = await command(runner, c, { type: 'start', command_id: 'x', options: { cwd: '/w', harness: 'codex', claude: '/c' } });
  assert.match(r.error, /options.claude is Claude Code's path; codex takes options.binary/);
  assert.deepEqual(loads, []);
});

test('a harness is loaded by the start that names it, and only then', async () => {
  const loads = [];
  let release;
  const gate = new Promise((r) => { release = r; });
  const fake = scriptedQuery();
  const { runner } = setup({ deps: { harnesses: {
    claude: async () => { loads.push('claude'); await gate; return { query: fake }; },
    codex: async () => { loads.push('codex'); return { query: fake }; },
  } } });
  const c = await connect(runner);
  assert.deepEqual(c.of('welcome')[0].harnesses, ['claude', 'codex']);
  assert.deepEqual(loads, [], 'nothing loads before a start');
  runner.handleFrame(c, { type: 'start', command_id: 's1', options: { cwd: '/w', claude: '/c' } });
  // A second start while the first loads waits for it, and loads nothing.
  runner.handleFrame(c, { type: 'start', command_id: 's2', options: { cwd: '/w', claude: '/c' } });
  await flush();
  assert.equal(c.result('s1'), undefined);
  assert.equal(runner.state.started, false);
  release();
  await flush();
  assert.equal(c.result('s1').ok, true);
  assert.equal(c.result('s1').harness, 'claude');
  assert.equal(c.result('s2').already_started, true);
  assert.deepEqual(loads, ['claude']);
  assert.equal(runner.state.started, true);
});

test('a harness that fails to load fails the start, and the next start tries again', async () => {
  let attempts = 0;
  const fake = scriptedQuery();
  const { runner } = setup({ deps: { harnesses: {
    claude: async () => {
      attempts += 1;
      if (attempts === 1) throw new Error('Cannot find package @anthropic-ai/claude-agent-sdk');
      return { query: fake };
    },
  } } });
  const c = await connect(runner);
  const first = await command(runner, c, { type: 'start', command_id: 's1', options: { cwd: '/w', claude: '/c' } });
  assert.equal(first.ok, false);
  assert.match(first.error, /couldn't load the claude harness: Cannot find package/);
  assert.equal(runner.state.started, false);
  const second = await command(runner, c, { type: 'start', command_id: 's2', options: { cwd: '/w', claude: '/c' } });
  assert.equal(second.ok, true, second.error);
  assert.equal(attempts, 2);
});

test('runner.mjs imports no harness SDK at the top: a start loads it', () => {
  const source = fs.readFileSync(new URL('./runner.mjs', import.meta.url), 'utf8');
  assert.doesNotMatch(source, /^import[^;]*from '@anthropic-ai\/claude-agent-sdk'/m);
  assert.doesNotMatch(source, /^import[^;]*from 'zod'/m);
  assert.match(source, /import\('@anthropic-ai\/claude-agent-sdk'\)/);
  // Neither does anything it imports.
  for (const file of ['bridge.mjs', 'claude-process.mjs', 'components.mjs', 'runner-core.mjs', 'runner-journal.mjs',
    'runtime-events.mjs', 'runtime-history.mjs', 'question-brief.mjs', 'image-files.mjs',
    'codex-app-server.mjs', 'codex-bridge.mjs', 'codex-events.mjs', 'codex-requests.mjs',
    'opencode-server.mjs', 'opencode-bridge.mjs', 'opencode-events.mjs', 'opencode-requests.mjs',
    'opencode-relay.mjs', 'opencode-plugin.mjs']) {
    const text = fs.readFileSync(new URL('./' + file, import.meta.url), 'utf8');
    assert.doesNotMatch(text, /^import[^;]*from '(@anthropic-ai\/claude-agent-sdk|zod)'/m, file);
  }
});

// A review (crow#1635): crowd names the settings sources and the flag
// settings, and the query gets exactly those. Nothing from the clone loads.
test('a review start reaches the query with its settings sources and settings unchanged', async () => {
  const { runner, fake } = setup();
  const c = await connect(runner);
  const settings = {
    permissions: { allow: ['Bash(crow *)'] },
    hooks: { Stop: [{ hooks: [{ type: 'command', command: "'/bin/crow' hook-event --session S --event Stop", timeout: 5 }] }] },
  };
  const r = await command(runner, c, {
    type: 'start', command_id: 'c1',
    options: { cwd: '/r', claude: '/c', permission_mode: 'auto', setting_sources: ['user'], settings },
  });
  assert.equal(r.ok, true, r.error);
  // Reported back, so crowd can tell this runner applies them.
  assert.deepEqual(r.setting_sources, ['user']);
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'review it' });
  assert.deepEqual(fake.state.options.settingSources, ['user']);
  assert.deepEqual(fake.state.options.settings, settings);
  assert.equal(fake.state.options.permissionMode, 'auto');
});

// crow#1682: an SDK-spawned `claude` never turns Claude in Chrome on by
// itself, so the runner passes --chrome or --no-chrome.
test('query options carry --chrome or --no-chrome, and nothing when unsaid', () => {
  assert.deepEqual(runnerQueryOptions({ cwd: '/w', env: {}, chrome: true }).extraArgs, { chrome: null });
  assert.deepEqual(runnerQueryOptions({ cwd: '/w', env: {}, chrome: false }).extraArgs, { 'no-chrome': null });
  assert.equal('extraArgs' in runnerQueryOptions({ cwd: '/w', env: {} }), false);
});

test("a start follows the operator's Chrome default unless crowd says otherwise", async () => {
  const startWith = async (chromeDefault, extra) => {
    let asked = 0;
    const { runner, fake } = setup({ chromeDefault: () => { asked++; return chromeDefault; } });
    const c = await connect(runner);
    const r = await command(runner, c, {
      type: 'start', command_id: 'c1', options: { cwd: '/w', claude: '/c', ...extra },
    });
    assert.equal(r.ok, true, r.error);
    await command(runner, c, { type: 'message', command_id: uuid(1), text: 'hi' });
    return { extraArgs: fake.state.options.extraArgs, asked };
  };
  // Unsaid: the operator's "Enabled by default".
  assert.deepEqual(await startWith(true, {}), { extraArgs: { chrome: null }, asked: 1 });
  assert.deepEqual(await startWith(false, {}), { extraArgs: { 'no-chrome': null }, asked: 1 });
  // crowd's word wins (a review sends false), and the config isn't read.
  assert.deepEqual(await startWith(true, { chrome: false }), { extraArgs: { 'no-chrome': null }, asked: 0 });
  assert.deepEqual(await startWith(false, { chrome: true }), { extraArgs: { chrome: null }, asked: 0 });
});

test('a start with a bad chrome is refused before anything starts', async () => {
  const { runner, bridges } = setup();
  const c = await connect(runner);
  for (const [i, chrome] of ['true', 1, {}].entries()) {
    const r = await command(runner, c, {
      type: 'start', command_id: 'bad' + i, options: { cwd: '/w', claude: '/c', chrome },
    });
    assert.equal(r.ok, false, JSON.stringify(chrome));
    assert.match(r.error, /options\.chrome must be true or false/);
  }
  assert.equal(bridges.length, 0);
});

// crow#1734: Claude Code suggests the operator's next message after a turn
// unless crowd's setting turns it off. On when unsaid, so a runner started by
// an older crowd still suggests. `runnerQueryOptions` is the one place that
// default lives: `start` passes crowd's value through as sent, null included.
test('query options ask for prompt suggestions unless told not to', () => {
  assert.equal(runnerQueryOptions({ cwd: '/w', env: {} }).promptSuggestions, true);
  assert.equal(runnerQueryOptions({ cwd: '/w', env: {}, promptSuggestions: null }).promptSuggestions, true);
  assert.equal(runnerQueryOptions({ cwd: '/w', env: {}, promptSuggestions: true }).promptSuggestions, true);
  assert.equal(runnerQueryOptions({ cwd: '/w', env: {}, promptSuggestions: false }).promptSuggestions, false);
});

test("a start passes crowd's prompt_suggestions to the query, on when unsaid", async () => {
  const startWith = async (extra) => {
    const { runner, fake } = setup();
    const c = await connect(runner);
    const r = await command(runner, c, {
      type: 'start', command_id: 'c1', options: { cwd: '/w', claude: '/c', ...extra },
    });
    assert.equal(r.ok, true, r.error);
    await command(runner, c, { type: 'message', command_id: uuid(1), text: 'hi' });
    return fake.state.options.promptSuggestions;
  };
  assert.equal(await startWith({}), true);
  assert.equal(await startWith({ prompt_suggestions: null }), true);
  assert.equal(await startWith({ prompt_suggestions: true }), true);
  assert.equal(await startWith({ prompt_suggestions: false }), false);
});

test('a start with a bad prompt_suggestions is refused before anything starts', async () => {
  const { runner, bridges } = setup();
  const c = await connect(runner);
  for (const [i, value] of ['false', 0, {}].entries()) {
    const r = await command(runner, c, {
      type: 'start', command_id: 'bad' + i, options: { cwd: '/w', claude: '/c', prompt_suggestions: value },
    });
    assert.equal(r.ok, false, JSON.stringify(value));
    assert.match(r.error, /options\.prompt_suggestions must be true or false/);
  }
  assert.equal(bridges.length, 0);
});

test('a start with a bad setting_sources or settings is refused before anything starts', async () => {
  const { runner, bridges } = setup();
  const c = await connect(runner);
  for (const [i, extra] of [
    { setting_sources: 'user' }, { setting_sources: ['user', 'policy'] }, { settings: ['x'] }, { settings: 'path' },
  ].entries()) {
    const r = await command(runner, c, {
      type: 'start', command_id: 'bad' + i, options: { cwd: '/r', claude: '/c', ...extra },
    });
    assert.equal(r.ok, false, JSON.stringify(extra));
  }
  assert.equal(bridges.length, 0);
  // An empty list is crowd's to send: no filesystem settings at all.
  const r = await command(runner, c, {
    type: 'start', command_id: 'ok', options: { cwd: '/r', claude: '/c', setting_sources: [] },
  });
  assert.equal(r.ok, true, r.error);
});

test('a start\'s skills_plugin reaches the query, and one that isn\'t an absolute folder is refused (crow#1989)', async () => {
  const { runner, bridges, fake } = setup();
  const c = await connect(runner);
  for (const [i, bad] of ['session-plugin', ['/dev/p'], 7].entries()) {
    const r = await command(runner, c, {
      type: 'start', command_id: 'bad' + i, options: { cwd: '/r', claude: '/c', skills_plugin: bad },
    });
    assert.equal(r.ok, false, JSON.stringify(bad));
    assert.match(r.error, /skills_plugin must be an absolute folder/);
  }
  assert.equal(bridges.length, 0);
  const r = await command(runner, c, {
    type: 'start', command_id: 'ok', options: { cwd: '/r', claude: '/c', skills_plugin: '/dev/.claude/session-plugin' },
  });
  assert.equal(r.ok, true, r.error);
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
  assert.deepEqual(fake.state.options.plugins, [{ type: 'local', path: '/dev/.claude/session-plugin' }]);
});

test('an extra Manager\'s development root reaches the query as its only additional directory', async () => {
  // crow#1634: what `--add-dir=<devRoot>` is for a terminal Manager.
  assert.equal('additionalDirectories' in runnerQueryOptions({ cwd: '/w', env: {} }), false);
  assert.equal('additionalDirectories' in runnerQueryOptions({ cwd: '/w', env: {}, additionalDirectories: [] }), false);
  const { runner, fake } = setup();
  const c = await connect(runner);
  const r = await command(runner, c, {
    type: 'start', command_id: 'c1',
    options: { cwd: '/dev/.crow/managers/m', claude: '/c', permission_mode: 'auto', additional_directories: ['/dev'] },
  });
  assert.equal(r.ok, true, r.error);
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
  assert.deepEqual(fake.state.options.additionalDirectories, ['/dev']);
  assert.equal(fake.state.options.permissionMode, 'auto');

  const { runner: other } = setup();
  const c2 = await connect(other);
  for (const bad of ['/dev', [''], [7]]) {
    const refused = await command(other, c2, {
      type: 'start', command_id: 'c-' + JSON.stringify(bad), options: { cwd: '/w', claude: '/c', additional_directories: bad },
    });
    assert.equal(refused.ok, false);
    assert.match(refused.error, /additional_directories must be a list of folders/);
  }
});

test('a message\'s content blocks reach Claude Code as its user message; bad content and ids are refused', async () => {
  const { runner, fake } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const img = { type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'AAAA' } };
  const r = await command(runner, c, { type: 'message', command_id: uuid(1), content: [{ type: 'text', text: 'look' }, img] });
  assert.equal(r.ok, true, r.error);
  assert.deepEqual(fake.state.prompts[0].message.content, [{ type: 'text', text: 'look' }, img]);
  assert.equal(fake.state.prompts[0].uuid, uuid(1), 'the command id is the SDK message uuid');
  for (const [id, frame, error] of [
    [uuid(2), { content: [] }, /content required/],
    [uuid(3), { content: [{ type: 'video' }] }, /unsupported content block/],
    [uuid(4), { text: 'x', mode: 'fly' }, /mode must be/],
    ['m-5', { text: 'x' }, /command_id must be a UUID/],
  ]) {
    const bad = await command(runner, c, { type: 'message', command_id: id, ...frame });
    assert.equal(bad.ok, false);
    assert.match(bad.error, error);
  }
  assert.equal(fake.state.prompts.length, 1);
});

// --- Journal -------------------------------------------------------------------

test('the journal keeps events until acked and resends what is after the ack', () => {
  const j = createJournal({ path: null });
  for (let i = 1; i <= 4; i++) j.append({ runner_seq: i, event_id: `R:${i}`, event: { type: 'notice', payload: { text: String(i) } } });
  assert.equal(j.pending, 4);
  j.ack(2);
  assert.deepEqual(j.after(0).map((e) => e.runner_seq), [3, 4]);
  assert.deepEqual(j.after(3).map((e) => e.runner_seq), [4]);
  j.ack(1); // an old ack changes nothing
  assert.equal(j.pending, 2);
  j.ack(4);
  assert.equal(j.pending, 0);
});

test('only the newest snapshot of a streaming item is kept', () => {
  const j = createJournal({ path: null });
  const up = (seq, item, text) => j.append({ runner_seq: seq, event_id: `R:${seq}`,
    event: { v: 1, type: 'item.upserted', payload: { item_id: item, text } } });
  const delta = (seq, item) => j.append({ runner_seq: seq, event_id: `R:${seq}`,
    event: { v: 1, type: 'item.delta', payload: { item_id: item, text: 'x' } } });
  up(1, 'item:claude:a#0', 'H');
  delta(2, 'item:claude:a#0');
  up(3, 'item:claude:b#0', 'other');
  delta(4, 'item:claude:a#0');
  up(5, 'item:claude:a#0', 'Hello');
  assert.deepEqual(j.after(0).map((e) => e.runner_seq), [3, 5]);
  assert.deepEqual(streamKey({ type: 'notice', payload: {} }), { tag: null, drops: null });
  // A task is a whole snapshot too, keyed apart from the item that launched it.
  const task = (seq, status) => j.append({ runner_seq: seq, event_id: `R:${seq}`,
    event: { v: 1, type: 'task.updated', payload: { task_id: 'b1', item_id: 'item:claude:a#0', status } } });
  task(6, 'running');
  task(7, 'completed');
  assert.deepEqual(j.after(0).map((e) => e.runner_seq), [3, 5, 7]);
});

test('the journal reports when unacked events reach the cap', () => {
  assert.equal(JOURNAL_CAP_BYTES, 64 * 1024 * 1024);
  const j = createJournal({ path: null, capBytes: 300 });
  assert.equal(j.append({ runner_seq: 1, event_id: 'R:1', event: { text: 'x'.repeat(100) } }).overCap, false);
  assert.equal(j.append({ runner_seq: 2, event_id: 'R:2', event: { text: 'x'.repeat(200) } }).overCap, true);
  j.ack(2);
  assert.equal(j.append({ runner_seq: 3, event_id: 'R:3', event: { text: 'y' } }).overCap, false);
});

test('the journal file reads back to what was never acked, and compacts', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'crow-journal-'));
  try {
    const file = path.join(dir, 'j');
    const j = createJournal({ path: file });
    j.append({ runner_seq: 1, event_id: 'R:1', event: { kind: 'notice', text: 'one' } });
    j.append({ runner_seq: 2, event_id: 'R:2', event: { kind: 'notice', text: 'two' } });
    j.ack(1);
    j.append({ runner_seq: 3, event_id: 'R:3', event: { kind: 'notice', text: 'three' } });
    assert.equal(fs.statSync(file).mode & 0o777, 0o600);
    let back = readJournal(fs.readFileSync(file, 'utf8') + '{"runner_seq":4,"eve'); // a torn last line
    assert.equal(back.acked, 1);
    assert.deepEqual(back.events.map((e) => e.event_id), ['R:2', 'R:3']);
    j.compact();
    back = readJournal(fs.readFileSync(file, 'utf8'));
    assert.deepEqual(back.events.map((e) => e.event_id), ['R:2', 'R:3']);
    assert.equal(fs.readFileSync(file, 'utf8').split('\n').filter(Boolean).length, 3);
    j.ack(3);
    j.remove();
    assert.equal(fs.existsSync(file), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// --- Protocol --------------------------------------------------------------------

test('hello gets a welcome with the runner\'s identity and state', async () => {
  const { runner } = setup();
  const c = await connect(runner);
  const [w] = c.of('welcome');
  assert.equal(w.runner_id, 'R1');
  assert.equal(w.session_id, SESSION_ID);
  assert.equal(w.protocol, RUNNER_PROTOCOL_VERSION);
  assert.equal(w.pid, 4242);
  assert.deepEqual(w.versions, { events: CONTRACT_VERSION, bundle: 'b1', node: 'v22', sdk: '0.3.332', claude: '2.1' });
  // The harnesses this build can start (crow#1868).
  assert.deepEqual(w.harnesses, ['claude']);
  assert.equal(w.refuses_hosted_model, true);
  assert.equal(w.turn_state, 'not_started');
  assert.equal(w.started, false);
  assert.deepEqual(w.pending_requests, []);
  assert.equal(w.last_seq, 0);
});

test('commands before hello are refused, and a newer connection replaces the old one', async () => {
  const { runner } = setup();
  const stranger = fakeConn();
  runner.handleFrame(stranger, START);
  await flush();
  assert.equal(stranger.result('c-start').ok, false);
  const a = await connect(runner);
  const b = await connect(runner);
  assert.equal(a.closed, true);
  assert.equal((await command(runner, b, START)).ok, true);
  runner.handleFrame(a, { type: 'interrupt', command_id: 'late' });
  await flush();
  assert.equal(a.result('late').ok, false);
});

test('events are numbered, journaled before they are sent, and resent after a reconnect', async () => {
  const env = setup();
  const { runner, fake, journal } = env;
  const a = await started(env);
  const first = a.events();
  const n = first.length;
  assert.ok(n >= 3, 'the session, the turn and the message');
  assert.deepEqual(first.map((e) => e.runner_seq), Array.from({ length: n }, (_, i) => i + 1));
  assert.deepEqual(first.map((e) => e.event_id), first.map((e) => `R1:${e.runner_seq}`));
  assert.ok(first.every((e) => e.event.runner_seq === e.runner_seq), 'the envelope carries the runner\'s seq');
  assert.equal(journal.pending, n);
  runner.handleFrame(a, { type: 'ack', through: 1 });
  assert.equal(journal.pending, n - 1);

  // crowd goes away; the turn goes on and ends.
  runner.detach(a);
  await fake.push(sdk.result());
  await flush();
  assert.ok(journal.pending > n - 1);
  const last = journal.after(0).at(-1).runner_seq;

  // crowd comes back having stored through 2.
  const b = await connect(runner, 2);
  const [w] = b.of('welcome');
  assert.equal(w.sdk_session_id, CONV);
  assert.equal(w.last_seq, last);
  assert.equal(w.turn_state, 'idle');
  assert.deepEqual(b.events().map((e) => e.runner_seq), Array.from({ length: last - 2 }, (_, i) => i + 3));
  assert.equal(b.frames[0].type, 'welcome');
  assert.ok(sent(b).some((e) => e.type === 'turn.completed'));
});

test('every event the runner sends is the runtime contract\'s envelope, its own notices and session end included', async () => {
  const { spawnClaude, exits: claudeExits } = fakeClaude();
  const env = setup({ spawnClaude, capBytes: 64 * 1024 });
  const { runner, fake, bridges, clock } = env;
  const c = await started(env);
  spawnFromSdk(fake);
  const answer = fake.state.options.canUseTool('Bash', { command: 'ls' }, { signal: signal(), toolUseID: 'toolu_1' });
  await flush();
  await command(runner, c, { type: 'respond', command_id: 'r', request_id: 'request:claude:toolu_1', decision: 'accept' });
  await answer;
  // The journal cap's notice, while crowd is away.
  runner.detach(c);
  // A notice's text is cut at 1000 characters: 80 of them pass the 64 KiB cap.
  for (let i = 0; i < 80; i++) bridges[0].translator.notice('info', 'filler', 'x'.repeat(1_000));
  const b = await connect(runner, 0);
  await command(runner, b, { type: 'force_stop', command_id: 'f' });
  await clock.advance(3_000);
  claudeExits[0](null, 'SIGKILL');
  await fake.fail(new Error('Claude Code process terminated by signal SIGKILL'));
  await flush();
  runner.handleFrame(b, { type: 'shutdown', command_id: 's', reason: 'stopped', when: 'now' });
  await clock.advance(10);
  const types = new Set(sent(b).map((e) => e.type));
  for (const t of ['session.started', 'turn.started', 'item.upserted', 'request.opened', 'request.resolved', 'turn.completed', 'notice', 'session.ended']) {
    assert.ok(types.has(t), t);
  }
  assert.ok(codes(b).includes('journal_full') && codes(b).includes('force_stopped'), JSON.stringify(codes(b).filter((x) => x !== 'filler')));
  assert.ok(sent(b).every((e) => e.v === CONTRACT_VERSION && e.session_id === SESSION_ID));
  assertContract(b);

  // A runner stopped before it was started says so in the same envelope.
  const other = setup();
  const o = await connect(other.runner);
  other.runner.handleFrame(o, { type: 'shutdown', command_id: 's', reason: 'flipped', when: 'now' });
  await other.clock.advance(10);
  assert.deepEqual(sent(o).map((e) => [e.type, e.payload.reason]), [['session.ended', 'flipped']]);
  assertContract(o);
});

test('a repeated command id is applied once and answered the same', async () => {
  const { runner, fake } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const msg = { type: 'message', command_id: uuid(1), content: [{ type: 'text', text: 'go' }], mode: 'start' };
  assert.equal((await command(runner, c, msg)).ok, true);
  runner.handleFrame(c, msg);
  await flush();
  assert.equal(fake.state.prompts.length, 1);
  assert.equal(c.frames.filter((f) => f.type === 'result' && f.command_id === uuid(1)).length, 2);
});

test('message modes: mid-turn, start and queue wait in Claude Code\'s queue and steer joins the turn', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await started(env);
  assert.equal(runner.state.turnState, 'running');
  assert.equal((await command(runner, c, { type: 'message', command_id: uuid(2), text: 'next', mode: 'start' })).ok, true);
  assert.equal((await command(runner, c, { type: 'message', command_id: uuid(3), text: 'steer', mode: 'steer' })).ok, true);
  assert.equal((await command(runner, c, { type: 'message', command_id: uuid(4), text: 'later', mode: 'queue' })).ok, true);
  assert.deepEqual(fake.state.prompts.map((m) => [m.uuid, m.priority]),
    [[uuid(1), undefined], [uuid(2), 'later'], [uuid(3), 'next'], [uuid(4), 'later']]);
  const deliveries = Object.fromEntries(ofType(c, 'item.upserted')
    .filter((e) => e.payload.kind === 'user_message').map((e) => [e.payload.item_id, e.payload.delivery]));
  assert.deepEqual(deliveries, {
    [`item:claude:${uuid(1)}`]: 'start', [`item:claude:${uuid(2)}`]: 'queue',
    [`item:claude:${uuid(3)}`]: 'steer', [`item:claude:${uuid(4)}`]: 'queue',
  });
  assert.equal(runner.state.waiting, 3);
});

test('a steer Claude runs after the turn\'s result keeps the turn running: an interrupt reaches the query, and shutdown when idle waits', async () => {
  const env = setup();
  const { runner, fake, exits } = env;
  const c = await started(env);
  assert.equal((await command(runner, c, { type: 'message', command_id: uuid(2), text: 'one more thing', mode: 'steer' })).ok, true);
  // Turn 1's result comes before Claude has taken the steer in.
  await fake.push(sdk.result({ user_message_uuid: uuid(1), user_message_uuids: [uuid(1)] }));
  await flush();
  assert.equal(runner.state.turnState, 'running', 'Claude still has the steer to run');
  assert.equal(c.of('welcome').length, 1);
  assert.equal((await command(runner, c, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' })).ok, true);
  // Claude runs the steer.
  await fake.push(sdk.start('m2', null, null, { user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  await flush();
  assert.equal(runner.state.turnState, 'running');
  const i = await command(runner, c, { type: 'interrupt', command_id: 'i' });
  assert.deepEqual([i.ok, i.idle], [true, undefined]);
  assert.equal(fake.state.interrupts, 1, 'the interrupt reached the query');
  assert.equal(runner.state.closing, false, 'shutdown {when: "idle"} waits for the steer\'s turn');
  assert.equal(exits.length, 0);
  await fake.push(sdk.result({ user_message_uuid: uuid(2), user_message_uuids: [uuid(2)] }));
  await flush();
  assert.equal(runner.state.closing, true, 'and stops once it ends');
  assert.equal(ofType(c, 'turn.completed').length, 1);
});

test('an interrupt with no turn running is answered idle and reaches nothing', async () => {
  const { runner, fake } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  const r = await command(runner, c, { type: 'interrupt', command_id: 'i' });
  assert.deepEqual([r.ok, r.idle], [true, true]);
  assert.equal(fake.state.interrupts, 0);
});

/** A background command (`b1`) Claude launched in the running turn. */
async function backgroundCommand(fake, id = 'b1', toolUseId = 'toolu_cmd') {
  await fake.push(sdk.assistant(`m-${id}`, [sdk.toolUse(toolUseId, 'Bash', { command: 'sleep 600', run_in_background: true })]));
  await fake.push(sdk.system('task_started', { task_id: id, tool_use_id: toolUseId, task_type: 'local_bash', description: 'Sleep', is_backgrounded: true }));
  await fake.push(sdk.toolResult(toolUseId, 'Command running in background', { tool_use_result: { backgroundTaskId: id } }));
}

test('stop_task stops one task and answers once it ended; the turn and Claude Code go on (crow#1697)', async () => {
  const env = setup();
  const { runner, fake, kills } = env;
  const c = await started(env);
  await backgroundCommand(fake);
  await backgroundCommand(fake, 'b2', 'toolu_cmd2');
  runner.handleFrame(c, { type: 'stop_task', command_id: 'st-1', task_id: 'b1' });
  await flush();
  assert.deepEqual(fake.state.stops, ['b1']);
  assert.equal(c.result('st-1'), undefined, 'it waits for the task to end');
  await fake.push(sdk.system('task_updated', { task_id: 'b1', patch: { status: 'killed' } }));
  await fake.push(sdk.system('task_notification', { task_id: 'b1', tool_use_id: 'toolu_cmd', status: 'stopped', summary: 'Sleep', output_file: '' }));
  await flush();
  const r = c.result('st-1');
  assert.deepEqual({ ...r, type: undefined, command_id: undefined }, {
    type: undefined, command_id: undefined, ok: true, task_id: 'b1', stopped: true, status: 'stopped',
  });
  assert.equal(ofType(c, 'task.updated').filter((e) => e.payload.task_id === 'b1').at(-1).payload.status, 'stopped');
  // Only that task: the turn still runs on the same Claude Code, and the other task with it.
  assert.equal(runner.state.turnState, 'running');
  assert.deepEqual([fake.state.calls, fake.state.interrupts, kills.length], [1, 0, 0]);
  assert.deepEqual(env.bridges[0].translator.liveTasks.map((t) => t.task_id), ['b2']);
  // A repeat of the command id is the first answer again, and stops nothing more.
  runner.handleFrame(c, { type: 'stop_task', command_id: 'st-1', task_id: 'b1' });
  await flush();
  assert.equal(c.of('result').filter((f) => f.command_id === 'st-1').length, 2);
  assert.deepEqual(fake.state.stops, ['b1']);
  assertContract(c);
});

test('stop_task: an unknown task, a stop that times out, and the frames it refuses (crow#1697)', async () => {
  const env = setup();
  const { runner, fake, clock } = env;
  const c = await connect(runner);
  // Before start there is nothing to stop.
  assert.match((await command(runner, c, { type: 'stop_task', command_id: 'early', task_id: 'b1' })).error, /not been started/);
  assert.equal((await command(runner, c, START)).ok, true);
  assert.equal((await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' })).ok, true);
  await fake.push(sdk.init());
  await backgroundCommand(fake);
  for (const [frame, error] of [
    [{}, /task_id or all/],
    [{ task_id: 'b1', all: true }, /task_id or all/],
    [{ all: false }, /task_id or all/],
    [{ task_id: 42 }, /task_id must be/],
    [{ all: 'yes' }, /all must be/],
  ]) {
    const r = await command(runner, c, { type: 'stop_task', command_id: `bad-${JSON.stringify(frame)}`, ...frame });
    assert.deepEqual([r.ok, error.test(r.error)], [false, true], JSON.stringify(frame));
  }
  // A task Claude Code never ran: answered without asking it.
  const unknown = await command(runner, c, { type: 'stop_task', command_id: 'st-x', task_id: 'bzzzzzzzz' });
  assert.deepEqual([unknown.ok, unknown.stopped, unknown.reason], [true, false, 'unknown_task']);
  assert.deepEqual(fake.state.stops, []);
  // Claude Code takes the stop, but the task never ends.
  runner.handleFrame(c, { type: 'stop_task', command_id: 'st-t', task_id: 'b1' });
  await flush();
  assert.equal(c.result('st-t'), undefined);
  await clock.advance(5_000);
  const timedOut = c.result('st-t');
  assert.deepEqual([timedOut.ok, timedOut.stopped, timedOut.reason], [true, false, 'timeout']);
  assert.deepEqual(fake.state.stops, ['b1']);
});

test('stop_task {all: true} stops every live task, and with none answers at once (crow#1697)', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await started(env);
  const none = await command(runner, c, { type: 'stop_task', command_id: 'all-0', all: true });
  assert.deepEqual([none.ok, none.all, none.stopped, none.tasks], [true, true, true, []]);
  await backgroundCommand(fake);
  await backgroundCommand(fake, 'b2', 'toolu_cmd2');
  runner.handleFrame(c, { type: 'stop_task', command_id: 'all-1', all: true });
  await flush();
  assert.deepEqual(fake.state.stops, ['b1', 'b2']);
  await fake.push(sdk.system('task_notification', { task_id: 'b1', tool_use_id: 'toolu_cmd', status: 'stopped', summary: 'Sleep', output_file: '' }));
  // b2 finished on its own first.
  await fake.push(sdk.system('task_notification', { task_id: 'b2', tool_use_id: 'toolu_cmd2', status: 'completed', summary: 'Sleep', output_file: '' }));
  await flush();
  const r = c.result('all-1');
  assert.deepEqual([r.ok, r.all, r.stopped], [true, true, false]);
  assert.deepEqual(r.tasks, [
    { task_id: 'b1', stopped: true, status: 'stopped' },
    { task_id: 'b2', stopped: false, reason: 'not_running', status: 'completed' },
  ]);
  assert.equal(runner.state.turnState, 'running');
});

test('approvals keep waiting while crowd is away and are reported on reconnect', async () => {
  const env = setup();
  const { runner, fake } = env;
  const a = await started(env);
  runner.detach(a);
  const answer = fake.state.options.canUseTool('Bash', { command: 'ls' }, { signal: signal(), toolUseID: 'toolu_1' });
  await flush();
  const b = await connect(runner, 0);
  const [w] = b.of('welcome');
  assert.deepEqual(w.pending_requests, ['request:claude:toolu_1']);
  assert.equal(w.turn_state, 'running');
  const legacy = await command(runner, b, { type: 'respond', command_id: 'r0', request_id: 'request:claude:toolu_1', behavior: 'allow' });
  assert.equal(legacy.ok, false, 'a decision is required');
  const r = await command(runner, b, { type: 'respond', command_id: 'r', request_id: 'request:claude:toolu_1', decision: 'accept' });
  assert.equal(r.ok, true, r.error);
  assert.equal((await answer).behavior, 'allow');
  assert.deepEqual(runner.state.pending, []);
  const [resolved] = ofType(b, 'request.resolved');
  assert.deepEqual([resolved.payload.status, resolved.payload.decision], ['resolved', 'accept']);
  assert.equal((await command(runner, b, { type: 'respond', command_id: 'r2', request_id: 'nope', decision: 'accept' })).ok, false);
});

test('a decline carries its feedback to Claude Code', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await started(env);
  const answer = fake.state.options.canUseTool('Bash', { command: 'rm -rf build' }, { signal: signal(), toolUseID: 'toolu_2' });
  await flush();
  const r = await command(runner, c, {
    type: 'respond', command_id: 'r', request_id: 'request:claude:toolu_2', decision: 'decline', feedback: 'use make clean',
  });
  assert.equal(r.ok, true, r.error);
  const result = await answer;
  assert.equal(result.behavior, 'deny');
  assert.match(result.message, /use make clean/);
});

/** A live query whose option calls are recorded in order. */
function recordOptionCalls(q, { modeAnswer } = {}) {
  const calls = [];
  q.setModel = async (m) => { calls.push(['setModel', m]); };
  q.applyFlagSettings = async (o) => { calls.push(['applyFlagSettings', o]); };
  q.setPermissionMode = async (m) => { calls.push(['setPermissionMode', m]); return modeAnswer ? { mode: modeAnswer(m) } : undefined; };
  return calls;
}

/** A runner with a live query and no turn running. */
async function idleRunner(env) {
  const c = await started(env);
  await env.fake.push(sdk.result());
  await flush();
  assert.equal(env.runner.state.turnState, 'idle');
  return c;
}

test('set_options on an idle session calls setModel, applyFlagSettings({effortLevel}) and setPermissionMode, in that order', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await idleRunner(env);
  const calls = recordOptionCalls(fake.state.queries[0]);
  const r = await command(runner, c, {
    type: 'set_options', command_id: 's', options: { permission_mode: 'auto', model: 'opus', effort: 'low' },
  });
  assert.equal(r.ok, true, r.error);
  assert.equal(r.applied, 'now');
  assert.equal(r.permission_mode, 'auto');
  assert.deepEqual(calls, [['setModel', 'opus'], ['applyFlagSettings', { effortLevel: 'low' }], ['setPermissionMode', 'auto']]);
  assert.deepEqual([runner.queryOptions.permissionMode, runner.queryOptions.model, runner.queryOptions.effort], ['auto', 'opus', 'low']);
  assert.equal((await command(runner, c, { type: 'set_options', command_id: 's2', options: { permission_mode: 'bypassPermissions' } })).ok, false);
  assert.match((await command(runner, c, { type: 'set_options', command_id: 's3', options: { effort: 'extreme' } })).error, /unknown effort/);
});

test('set_options with a null model or effort goes back to Claude Code\'s default, live and for the next query', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await idleRunner(env);
  const calls = recordOptionCalls(fake.state.queries[0]);
  await command(runner, c, { type: 'set_options', command_id: 's', options: { model: 'opus', effort: 'max' } });
  calls.length = 0;
  const r = await command(runner, c, { type: 'set_options', command_id: 's2', options: { model: null, effort: null } });
  assert.equal(r.ok, true, r.error);
  assert.equal(r.applied, 'now');
  assert.deepEqual(calls, [['setModel', undefined], ['applyFlagSettings', { effortLevel: null }]]);
  assert.equal('model' in runner.queryOptions, false, 'the next query starts on the default model');
  assert.equal('effort' in runner.queryOptions, false, 'and the model\'s default effort');
  // Absent is no change: only the one given resets.
  await command(runner, c, { type: 'set_options', command_id: 's3', options: { model: 'haiku' } });
  calls.length = 0;
  await command(runner, c, { type: 'set_options', command_id: 's4', options: { effort: null } });
  assert.deepEqual(calls, [['applyFlagSettings', { effortLevel: null }]]);
  assert.equal(runner.queryOptions.model, 'haiku');
});

test('ultracode is a live flag that an effort change keeps, reported as Claude Code says it is', async () => {
  const env = setup();
  const { runner, fake } = env;
  Object.assign(fake.state, { initResult: MODELS, applied: { model: 'claude-opus-5-6', effort: 'high' } });
  const c = await idleRunner(env);
  const calls = recordOptionCalls(fake.state.queries.at(-1));
  let n = 0;
  const set = (options) => command(runner, c, { type: 'set_options', command_id: 'u' + (++n), options });
  const read = async () => (await command(runner, c, { type: 'options', command_id: 'r' + (++n) })).ultracode;
  assert.equal(await read(), null, 'a Claude Code that does not report it');
  assert.equal((await set({ ultracode: true })).applied, 'now');
  assert.deepEqual(calls, [['applyFlagSettings', { ultracode: true }]]);
  assert.deepEqual(runner.queryOptions.settings, { ultracode: true }, 'the next query starts with it');
  fake.state.applied = { model: 'claude-opus-5-6', effort: 'high', ultracode: false };
  assert.equal(await read(), false, 'asked for, but not in effect');
  calls.length = 0;
  await set({ effort: 'low' });
  assert.deepEqual(calls, [['applyFlagSettings', { effortLevel: 'low', ultracode: true }]]);
  await set({ ultracode: false });
  assert.equal('settings' in runner.queryOptions, false);
  assert.match((await set({ ultracode: 'yes' })).error, /true or false/);
  // Mid-turn it waits, and shows as what the session will run with.
  await command(runner, c, { type: 'message', command_id: uuid(2), text: 'again' });
  await flush();
  calls.length = 0;
  assert.equal((await set({ ultracode: true })).applied, 'after_turn');
  assert.deepEqual(calls, []);
  assert.equal(await read(), true);
  await fake.push(sdk.result());
  await flush();
  assert.deepEqual(calls, [['applyFlagSettings', { ultracode: true }]]);
});

test('set_options during a turn waits for the turn to end, then applies; a mode Claude Code answers differently is reported', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await started(env);
  const calls = recordOptionCalls(fake.state.queries[0], { modeAnswer: () => 'default' });
  const r = await command(runner, c, { type: 'set_options', command_id: 's', options: { model: 'haiku', permission_mode: 'auto' } });
  assert.equal(r.ok, true, r.error);
  assert.equal(r.applied, 'after_turn');
  assert.deepEqual(calls, [], 'nothing changes mid-turn');
  // The next query would start with them already.
  assert.equal(runner.queryOptions.model, 'haiku');
  await fake.push(sdk.result());
  await flush();
  assert.deepEqual(calls, [['setModel', 'haiku'], ['setPermissionMode', 'auto']]);
  const n = ofType(c, 'notice').filter((e) => e.payload.code === 'permission_mode').at(-1);
  assert.deepEqual(n.payload.data, { permission_mode: 'default', previous: 'auto' });
  assert.match(n.payload.text, /Supervised/);
  assertContract(c);
});

test('a model change that drops auto mode: the mode Claude Code reports next is sent as a permission_mode notice', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await connect(runner);
  await command(runner, c, { ...START, options: { ...START.options, permission_mode: 'auto' } });
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
  await fake.push(sdk.init({ permissionMode: 'auto' }));
  await fake.push(sdk.result());
  await flush();
  assert.deepEqual(codes(c).filter((x) => x === 'permission_mode'), [], 'the mode it started in is not news');
  recordOptionCalls(fake.state.queries[0]);
  assert.equal((await command(runner, c, { type: 'set_options', command_id: 's', options: { model: 'haiku' } })).applied, 'now');
  await command(runner, c, { type: 'message', command_id: uuid(2), text: 'again' });
  await fake.push(sdk.system('status', { status: null, permissionMode: 'default' }));
  await flush();
  const notices = ofType(c, 'notice').filter((e) => e.payload.code === 'permission_mode');
  assert.equal(notices.length, 1);
  assert.deepEqual(notices[0].payload.data, { permission_mode: 'default', previous: 'auto' });
  // The same report again is not news.
  await fake.push(sdk.init({ permissionMode: 'default' }));
  await flush();
  assert.equal(ofType(c, 'notice').filter((e) => e.payload.code === 'permission_mode').length, 1);
  assertContract(c);
});

test('warm starts Claude Code with nothing sent, and the message after it goes to the same one', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await connect(runner);
  const early = await command(runner, c, { type: 'warm', command_id: 'w0' });
  assert.equal(early.ok, false);
  await command(runner, c, START);
  assert.equal(fake.state.calls, 0);
  assert.equal((await command(runner, c, { type: 'warm', command_id: 'w1' })).ok, true);
  await command(runner, c, { type: 'warm', command_id: 'w2' });
  await flush();
  assert.equal(fake.state.calls, 1);
  assert.equal(ofType(c, 'turn.started').length, 0, 'nothing went to the model');
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
  await flush();
  assert.equal(fake.state.calls, 1, 'the same Claude Code');
  assertContract(c);
});

test('a warm Claude Code that can\'t start says nothing; the message starts another, which does', async () => {
  const { spawnClaude, exits } = fakeClaude();
  const env = setup({ spawnClaude });
  const { runner, fake } = env;
  const c = await connect(runner);
  await command(runner, c, START);
  await command(runner, c, { type: 'warm', command_id: 'w1' });
  const failed = { type: 'result', subtype: 'error_during_execution', is_error: true, errors: ['No conversation found'], uuid: uuid(90), session_id: CONV };
  spawnFromSdk(fake);
  exits[0](1, null);
  await fake.push(failed);
  await fake.push(new Error('No conversation found'));
  await flush();
  assert.deepEqual(sent(c), [], 'typing leaves nothing in the view, and nothing crowd counts as a failure');
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
  assert.equal(fake.state.calls, 2, 'the message starts a new one');
  spawnFromSdk(fake);
  exits[1](1, null);
  await fake.push(failed);
  await fake.push(new Error('No conversation found'));
  await flush();
  assert.deepEqual(codes(c), ['claude_start_failed', 'query_error']);
  assert.equal(ofType(c, 'turn.completed')[0].payload.status, 'failed');
  assertContract(c);
});

test('a message given to a warm Claude Code that dies before it took the conversation up goes to a new one, once', async () => {
  const { spawnClaude, exits } = fakeClaude();
  const env = setup({ spawnClaude });
  const { runner, fake } = env;
  const c = await connect(runner);
  await command(runner, c, START);
  await command(runner, c, { type: 'warm', command_id: 'w1' });
  spawnFromSdk(fake);
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'first' });
  await command(runner, c, { type: 'message', command_id: uuid(2), text: 'second', mode: 'queue' });
  exits[0](null, 'SIGKILL');
  await fake.push(new Error('Claude Code process terminated by signal SIGKILL'));
  await flush();
  assert.equal(fake.state.calls, 2);
  const again = fake.state.prompts.slice(2);
  assert.deepEqual(again.map((m) => [m.uuid, m.priority]), [[uuid(1), undefined], [uuid(2), 'later']], 'both, in order');
  assert.deepEqual(codes(c), [], 'no failure to report');
  await fake.push(sdk.init());
  await flush();
  assert.equal(ofType(c, 'turn.started').length, 1, 'the turn the message opened goes on');
  assert.equal(ofType(c, 'turn.completed').length, 0);
  // The new one is a query like any other: its death ends the turn.
  await fake.push(new Error('boom'));
  await flush();
  assert.equal(fake.state.calls, 2, 'never a third');
  assert.equal(ofType(c, 'turn.completed')[0].payload.status, 'failed');
  assertContract(c);
});

test('a warm Claude Code that took the conversation up fails as any does, and a stopped message isn\'t sent again', async () => {
  for (const take of [
    async ({ fake }) => fake.push(sdk.init()),
    async ({ runner }, c) => command(runner, c, { type: 'interrupt', command_id: 'i1' }),
  ]) {
    const env = setup();
    const c = await connect(env.runner);
    await command(env.runner, c, START);
    await command(env.runner, c, { type: 'warm', command_id: 'w1' });
    await command(env.runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
    await take(env, c);
    await env.fake.push(new Error('boom'));
    await flush();
    assert.equal(env.fake.state.calls, 1);
    assert.equal(ofType(c, 'turn.completed').length, 1);
  }
});

test('a runner that is stopping refuses warm, and one stopped while warm ends cleanly', async () => {
  const env = setup();
  const c = await connect(env.runner);
  await command(env.runner, c, START);
  await command(env.runner, c, { type: 'warm', command_id: 'w1' });
  await command(env.runner, c, { type: 'shutdown', command_id: 'x', reason: 'stopped', when: 'now' });
  const late = await command(env.runner, c, { type: 'warm', command_id: 'w2' });
  assert.equal(late.ok, false);
  env.runner.handleFrame(c, { type: 'ack', through: c.events().at(-1).runner_seq });
  await env.clock.advance(10_000);
  assert.deepEqual(env.exits, [0]);
  assert.deepEqual(sent(c).map((e) => e.type), ['session.ended'], 'an unused start leaves only the end');
  assert.equal(env.fake.state.calls, 1);
});

test('options reports the models from initializationResult() while Claude Code runs, and never starts the session\'s', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await connect(runner);
  await command(runner, c, { ...START, options: { ...START.options, model: 'opus', effort: 'high' } });
  assert.equal(runner.queryOptions.effort, 'high');
  // Nothing runs and the isolated read fails: so does this, and the session's Claude Code isn't started for it.
  const idle = await command(runner, c, { type: 'options', command_id: 'o0' });
  assert.equal(idle.ok, false);
  assert.match(idle.error, /did not report its models: no Claude Code in this test/);
  assert.equal(fake.state.calls, 0, 'a read never starts Claude Code');
  fake.state.initResult = {
    models: [
      { value: 'opus', displayName: 'Opus', description: 'Most capable', supportsEffort: true,
        supportedEffortLevels: ['low', 'medium', 'high', 'max'], supportsAutoMode: true, resolvedModel: 'claude-opus-5-5' },
      { value: 'haiku', displayName: 'Haiku', description: 'Fast', supportsEffort: false },
      { displayName: 'no id' },
    ],
  };
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
  await flush();
  const r = await command(runner, c, { type: 'options', command_id: 'o' });
  assert.equal(r.ok, true, r.error);
  assert.equal(fake.state.calls, 1, 'the query the message started');
  assert.deepEqual(r.models, [
    { value: 'opus', display_name: 'Opus', description: 'Most capable', supported_effort_levels: ['low', 'medium', 'high', 'max'],
      supports_auto_mode: true, resolved_model: 'claude-opus-5-5' },
    { value: 'haiku', display_name: 'Haiku', description: 'Fast', supported_effort_levels: [], supports_auto_mode: false },
  ]);
  assert.deepEqual([r.model, r.effort, r.permission_mode], ['opus', 'high', 'plan']);
  // Read once per query.
  await command(runner, c, { type: 'options', command_id: 'o2' });
  assert.equal(fake.state.initReads, 1);
  assert.equal(fake.state.prompts.length, 1, 'only the message went to the model');
  assert.match((await command(runner, c, { ...START, command_id: 'c2', options: { ...START.options, effort: 'huge' } })).error || 'ok', /ok/);
});

const MODELS = { models: [
  { value: 'default', displayName: 'Default (recommended)', supportedEffortLevels: ['low', 'high'], resolvedModel: 'claude-opus-5-6' },
  { value: 'sonnet', displayName: 'Sonnet', supportedEffortLevels: ['low', 'high'], resolvedModel: 'claude-sonnet-5-6' },
] };

test('options names the model and effort in effect when none was chosen, and nothing else of the settings', async () => {
  const env = setup();
  const { runner, fake } = env;
  // The settings name Opus 5.5: not what the list's `default` row resolves to.
  Object.assign(fake.state, { initResult: MODELS, applied: { model: 'claude-opus-5-5', effort: 'high' } });
  const c = await idleRunner(env);
  recordOptionCalls(fake.state.queries.at(-1));
  const read = async (id) => command(runner, c, { type: 'options', command_id: id });
  const first = await read('o1');
  assert.deepEqual([first.model, first.effort, first.defaults], ['claude-opus-5-5', 'high', true]);
  assert.doesNotMatch(JSON.stringify(c.frames), /sk-citadel/);
  // Read each time, so a change of the settings shows.
  fake.state.applied = { model: 'claude-sonnet-5-6', effort: null };
  const second = await read('o2');
  assert.deepEqual([second.model, second.effort], ['claude-sonnet-5-6', null]);
  // What was chosen wins.
  await command(runner, c, { type: 'set_options', command_id: 's1', options: { model: 'sonnet', effort: 'low' } });
  const chosen = await read('o3');
  assert.deepEqual([chosen.model, chosen.effort], ['sonnet', 'low']);
});

test('options leaves the default unnamed while the change to it waits for the turn to end', async () => {
  const env = setup();
  const { runner, fake } = env;
  Object.assign(fake.state, { initResult: MODELS, applied: { model: 'claude-sonnet-5-6', effort: 'low' } });
  const c = await started(env);
  recordOptionCalls(fake.state.queries.at(-1));
  assert.equal((await command(runner, c, { type: 'set_options', command_id: 's1', options: { model: null } })).applied, 'after_turn');
  const waiting = await command(runner, c, { type: 'options', command_id: 'o1' });
  assert.deepEqual([waiting.model, waiting.effort], [null, null], 'the turn still runs on the old model');
  await fake.push(sdk.result());
  await flush();
  fake.state.applied = { model: 'claude-opus-5-6', effort: 'high' };
  const after = await command(runner, c, { type: 'options', command_id: 'o2' });
  assert.deepEqual([after.model, after.effort], ['claude-opus-5-6', 'high']);
});

test('without getSettings, options names the model Claude Code reported, and after a reset the one it reports next', async () => {
  for (const applied of [undefined, new Error('Unsupported control request subtype: get_settings')]) {
    const env = setup();
    const { runner, fake } = env;
    Object.assign(fake.state, { initResult: MODELS, applied });
    const c = await idleRunner(env);
    recordOptionCalls(fake.state.queries.at(-1));
    const model = env.bridges[0].translator.model;
    assert.ok(model);
    assert.equal((await command(runner, c, { type: 'options', command_id: 'o1' })).model, model);
    await command(runner, c, { type: 'set_options', command_id: 's1', options: { model: null } });
    assert.equal((await command(runner, c, { type: 'options', command_id: 'o2' })).model, null);
    // A turn on the default: Claude Code says which model that is.
    await command(runner, c, { type: 'message', command_id: uuid(2), text: 'again' });
    await fake.push(sdk.init({ model: 'claude-opus-5-6' }));
    await fake.push(sdk.result());
    await flush();
    assert.equal((await command(runner, c, { type: 'options', command_id: 'o3' })).model, 'claude-opus-5-6');
  }
});

test('before Claude Code runs, options reads an isolated one, once a minute for a model and effort', async () => {
  const reads = [];
  let failing = false;
  const env = setup({ readIdle: async ({ query, options }) => {
    if (failing) throw new Error('Claude Code timed out');
    reads.push({ query, model: options.model, effort: options.effort });
    return { init: MODELS, applied: { model: options.model || 'claude-opus-5-6', effort: 'high' } };
  } });
  const { runner, fake, clock } = env;
  const c = await connect(runner);
  await command(runner, c, START);
  const read = async (id) => command(runner, c, { type: 'options', command_id: id });
  const first = await read('o1');
  assert.deepEqual([first.ok, first.model, first.effort, first.permission_mode], [true, 'claude-opus-5-6', 'high', 'plan']);
  assert.deepEqual(first.models.map((m) => m.value), ['default', 'sonnet']);
  await read('o2');
  assert.equal(reads.length, 1);
  assert.equal(reads[0].query, fake);
  await command(runner, c, { type: 'set_options', command_id: 's1', options: { model: 'sonnet' } });
  assert.equal((await read('o3')).model, 'sonnet');
  assert.equal(reads.length, 2, 'another model has another default effort');
  await clock.advance(60_000);
  failing = true;
  assert.equal((await read('o4')).ok, false);
  failing = false;
  assert.equal((await read('o5')).ok, true, 'a failed read is tried again');
  assert.equal(reads.length, 3);
  assert.equal(fake.state.calls, 0, "the session's Claude Code never started");
});

test('the isolated read keeps the session\'s folder, settings, model and effort, and runs no hook, tool or MCP server', async () => {
  const options = runnerQueryOptions({
    cwd: '/w', claude: '/bin/claude', resume: CONV, permissionMode: 'plan', model: 'opus', effort: 'low', chrome: true,
    env: { PATH: '/bin', CLAUDECODE: '1' }, settingSources: ['user'], spawnClaudeCodeProcess: () => {},
    settings: { model: 'sonnet', hooks: { Stop: [] } },
  });
  const o = idleReadOptions(options, { hasManagedMcp: false });
  assert.equal(o.cwd, '/w');
  assert.equal(o.pathToClaudeCodeExecutable, '/bin/claude');
  assert.deepEqual(o.settingSources, ['user'], "a review's clone settings stay out");
  assert.deepEqual([o.model, o.effort], ['opus', 'low']);
  assert.equal(o.settings.model, 'sonnet');
  assert.equal(o.settings.disableAllHooks, true);
  assert.equal(options.settings.disableAllHooks, undefined, "the session's own settings are untouched");
  assert.deepEqual([o.mcpServers, o.allowedTools, o.strictMcpConfig, o.persistSession], [{}, [], true, false]);
  assert.deepEqual(o.extraArgs, { 'no-chrome': null });
  assert.equal('resume' in o || 'spawnClaudeCodeProcess' in o, false);
  assert.equal('strictMcpConfig' in idleReadOptions(options, { hasManagedMcp: true }), false);

  const fake = scriptedQuery();
  Object.assign(fake.state, { initResult: MODELS, applied: { model: 'claude-opus-5-6', effort: 'low', ultracode: false } });
  assert.deepEqual(await readIdleOptions({ query: fake, options, hasManagedMcp: false }),
    { init: MODELS, applied: { model: 'claude-opus-5-6', effort: 'low', ultracode: false } });
  assert.equal(fake.state.closed, true);
  assert.equal(fake.state.prompts.length, 0);
});

test('start refuses an unknown effort; a message carries its attachments to the bridge', async () => {
  const env = setup();
  const { runner, fake } = env;
  const c = await connect(runner);
  assert.match((await command(runner, c, { ...START, options: { ...START.options, effort: 'huge' } })).error, /unknown effort/);
  assert.equal((await command(runner, c, { ...START, command_id: 'c3' })).ok, true);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'crow-attach-'));
  try {
    const png = path.join(dir, 'shot.png');
    fs.writeFileSync(png, Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4]));
    const r = await command(runner, c, { type: 'message', command_id: uuid(1), text: 'what is this?', attachments: [{ path: png, name: 'shot.png' }] });
    assert.equal(r.ok, true, r.error);
    await flush();
    const sent = fake.state.prompts.at(-1).message.content;
    assert.deepEqual(sent.map((b) => b.type), ['text', 'image']);
    assert.equal(sent[0].text, `what is this?\n\nAttached files:\n- ${png}`);
    assert.equal(sent[1].source.media_type, 'image/png');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// --- Earlier turns (crow#1686) ---------------------------------------------------

const TRANSCRIPT = fs.readFileSync(new URL('imported-history.jsonl', TRANSCRIPT_FIXTURES), 'utf8');
const IMPORT_START = { ...START, options: { ...START.options, resume: CONV, import_history: true } };

/** A loader over the fixture transcript that records what it was asked. */
function fixtureLoader(calls) {
  return (args) => {
    calls.push(args);
    return translateHistory({ sessionId: args.sessionId, text: TRANSCRIPT, turns: groupTurns(readChain(TRANSCRIPT)) });
  };
}

test('start with import_history sends the earlier turns before its result, then the live session follows them', async () => {
  const calls = [];
  const env = setup({ loadHistory: fixtureLoader(calls) });
  const c = await connect(env.runner);
  assert.equal((await command(env.runner, c, IMPORT_START)).ok, true);
  assert.equal(calls.length, 1);
  assert.deepEqual({ ...calls[0], env: undefined }, { sessionId: SESSION_ID, conversationId: CONV, cwd: '/w', env: undefined });
  assert.equal(calls[0].env.PATH, '/bin');

  const golden = readContractFixture('imported-history.json');
  assert.deepEqual(sent(c), golden);
  assert.deepEqual(c.events().map((f) => f.event_id), golden.map((e) => `R1:${e.runner_seq}`));
  const lastEvent = c.frames.findLastIndex((f) => f.type === 'event');
  assert.ok(lastEvent < c.frames.findIndex((f) => f.type === 'result'), 'the events go before the result');
  // Journaled (where only an item's newest snapshot is kept), so a crowd that missed them gets them again.
  assert.equal(env.journal.after(0).at(-1).runner_seq, golden.length);
  // Nothing runs: Claude Code isn't started and the runner's turn state is untouched.
  assert.equal(env.fake.state.calls, 0);
  assert.equal((await connect(env.runner, golden.length)).of('welcome')[0].turn_state, 'idle');

  const live = await connect(env.runner, golden.length);
  assert.equal((await command(env.runner, live, { type: 'message', command_id: uuid(1), text: 'and now?' })).ok, true);
  await env.fake.push(sdk.init());
  await flush();
  assert.equal(env.fake.state.options.resume, CONV);
  const [session] = ofType(live, 'session.started');
  assert.equal(session.runner_seq, golden.length + 1);
  assertContract(live);
});

test('no import without resume, without import_history, or on a second start', async () => {
  const calls = [];
  for (const options of [{ ...START.options, import_history: true }, { ...START.options, resume: CONV }]) {
    const env = setup({ loadHistory: fixtureLoader(calls) });
    const c = await connect(env.runner);
    assert.equal((await command(env.runner, c, { ...START, options })).ok, true);
    assert.deepEqual(sent(c), []);
  }
  assert.equal(calls.length, 0);

  const env = setup({ loadHistory: fixtureLoader(calls) });
  const c = await connect(env.runner);
  assert.equal((await command(env.runner, c, IMPORT_START)).ok, true);
  // crowd retrying the start, and a start after a reconnect.
  assert.equal((await command(env.runner, c, IMPORT_START)).ok, true);
  const again = await connect(env.runner, 1000);
  assert.equal((await command(env.runner, again, { ...IMPORT_START, command_id: 'c-start-2' })).already_started, true);
  assert.equal(calls.length, 1);
});

test('an import that fails leaves a notice, and the session starts anyway', async () => {
  const env = setup({ loadHistory: () => { throw new Error('no transcript of conversation x under /h/.claude/projects'); } });
  const c = await connect(env.runner);
  assert.equal((await command(env.runner, c, IMPORT_START)).ok, true);
  const [notice] = ofType(c, 'notice');
  assert.equal(notice.payload.level, 'warning');
  assert.equal(notice.payload.code, 'history_unavailable');
  assert.deepEqual(notice.payload.data, { error: 'no transcript of conversation x under /h/.claude/projects' });
  assertContract(c);
  assert.equal((await command(env.runner, c, { type: 'message', command_id: uuid(1), text: 'go' })).ok, true);
  await env.fake.push(sdk.init());
  await flush();
  assert.equal(ofType(c, 'session.started').length, 1);
});

test('a transcript in a format the import no longer reads leaves its own notice', async () => {
  const why = "/h/t.jsonl holds 4 of Claude's messages but none read as a turn: Claude Code's transcript format may have changed";
  const env = setup({ loadHistory: () => { throw Object.assign(new Error(why), { code: 'transcript_format' }); } });
  const c = await connect(env.runner);
  assert.equal((await command(env.runner, c, IMPORT_START)).ok, true);
  const [notice] = ofType(c, 'notice');
  assert.equal(notice.payload.level, 'warning');
  assert.equal(notice.payload.code, 'transcript_format');
  assert.match(notice.payload.text, /format Crow doesn't read/);
  assert.deepEqual(notice.payload.data, { error: why });
  assertContract(c);
});

test('start refuses an import_history that is not true or false', async () => {
  const env = setup();
  const c = await connect(env.runner);
  const r = await command(env.runner, c, { ...START, options: { ...START.options, resume: CONV, import_history: 'yes' } });
  assert.match(r.error, /import_history must be true or false/);
});

// --- Interrupt and force stop ---------------------------------------------------

test('an interrupt the turn ignores escalates to closing the query, then reports Claude unresponsive', async () => {
  const env = setup();
  const { runner, fake, clock } = env;
  const c = await started(env);
  fake.state.hangOnClose = true;
  assert.equal((await command(runner, c, { type: 'interrupt', command_id: 'i' })).ok, true);
  assert.equal(fake.state.interrupts, 1);
  await clock.advance(INTERRUPT_TIMEOUT_MS - 1);
  assert.equal(fake.state.closed, false);
  await clock.advance(1);
  assert.equal(fake.state.closed, true, 'closed after 10 s');
  await clock.advance(INTERRUPT_TIMEOUT_MS);
  assert.ok(codes(c).includes('interrupt_unresponsive'));
});

test('an interrupt that ends the turn does not escalate', async () => {
  const env = setup();
  const { runner, fake, clock } = env;
  const c = await started(env);
  await command(runner, c, { type: 'interrupt', command_id: 'i' });
  await fake.push(sdk.result({ subtype: 'error_during_execution', is_error: true }));
  await clock.advance(30_000);
  assert.equal(fake.state.closed, false);
  assert.equal(runner.state.turnState, 'interrupted');
  assert.deepEqual(ofType(c, 'turn.completed').map((e) => e.payload.status), ['interrupted']);
});

test('the runner log names the claude executable it started (crow#1797)', async () => {
  const { spawnClaude } = fakeClaude();
  const lines = [];
  const env = setup({ spawnClaude, deps: { log: (l) => lines.push(l) } });
  await started(env);
  env.fake.state.options.spawnClaudeCodeProcess({
    command: '/Users/op/.local/share/claude/versions/2.1.353', args: [], cwd: '/w', env: {},
  });
  assert.ok(lines.includes('claude started (pid 777, /Users/op/.local/share/claude/versions/2.1.353)'), lines.join('\n'));
});

test('force stop kills claude\'s group (TERM, then KILL after 3 s), interrupts the turn and cancels its requests', async () => {
  const { spawnClaude, exits } = fakeClaude();
  const env = setup({ spawnClaude });
  const { runner, fake, clock, kills } = env;
  const c = await started(env);
  spawnFromSdk(fake);
  const answer = fake.state.options.canUseTool('Bash', { command: 'ls' }, { signal: signal(), toolUseID: 'toolu_1' });
  await flush();
  await command(runner, c, { type: 'message', command_id: uuid(2), text: 'later', mode: 'queue' });

  const r = await command(runner, c, { type: 'force_stop', command_id: 'f' });
  assert.deepEqual([r.ok, r.killed], [true, true]);
  assert.deepEqual(kills, [[777, 'SIGTERM']]);
  await clock.advance(3_000);
  assert.deepEqual(kills, [[777, 'SIGTERM'], [777, 'SIGKILL']]);
  // The query ends with its claude.
  exits[0](null, 'SIGKILL');
  await fake.fail(new Error('Claude Code process terminated by signal SIGKILL'));
  await flush();
  assert.equal(runner.state.turnState, 'interrupted');
  assert.deepEqual(ofType(c, 'turn.completed').map((e) => e.payload.status), ['interrupted']);
  assert.equal((await answer).behavior, 'deny');
  assert.deepEqual(ofType(c, 'request.resolved').map((e) => e.payload.status), ['cancelled']);
  assert.deepEqual(runner.state.pending, []);
  assert.equal(runner.state.waiting, 0, 'the queued message went with the query');
  assert.ok(codes(c).includes('force_stopped'));
  assert.ok(!codes(c).includes('claude_start_failed'), 'a killed claude is not a start failure');
  // The runner stays for the next message, which resumes the conversation in a new query.
  assert.equal((await command(runner, c, { type: 'message', command_id: uuid(3), text: 'again' })).ok, true);
  assert.equal(fake.state.calls, 2);
  assert.equal(fake.state.options.resume, CONV);
  assert.equal(runner.state.turnState, 'running');
});

test('a message sent after force stop, before the old query ends, waits for it and goes to a new query', async () => {
  const { spawnClaude, exits } = fakeClaude(778);
  const env = setup({ spawnClaude });
  const { runner, fake, clock } = env;
  const c = await started(env);
  spawnFromSdk(fake);
  await command(runner, c, { type: 'force_stop', command_id: 'f' });
  // claude hasn't died yet, so the old query is still running.
  assert.equal((await command(runner, c, { type: 'message', command_id: uuid(2), text: 'next' })).ok, true);
  assert.equal(fake.state.prompts.length, 1, 'not sent into the dying query');
  assert.equal(fake.state.calls, 1);
  assert.equal(runner.state.waiting, 1);

  await clock.advance(3_000);
  exits[0](null, 'SIGKILL');
  await fake.fail(new Error('Claude Code process terminated by signal SIGKILL'));
  await flush();
  assert.equal(fake.state.calls, 2, 'a new query took it');
  assert.equal(fake.state.options.resume, CONV);
  assert.equal(fake.state.prompts.at(-1).uuid, uuid(2));
  assert.equal(runner.state.turnState, 'running');
  const message = ofType(c, 'item.upserted').filter((e) => e.payload.item_id === `item:claude:${uuid(2)}`).at(-1);
  assert.equal(message.payload.status, 'completed', 'not cancelled with the old query');
});

test('a message sent while an escalated interrupt is closing the query waits for it to end', async () => {
  const env = setup();
  const { runner, fake, clock } = env;
  const c = await started(env);
  fake.state.hangOnClose = true;
  await command(runner, c, { type: 'interrupt', command_id: 'i' });
  await clock.advance(INTERRUPT_TIMEOUT_MS);
  assert.equal(fake.state.closed, true, 'the interrupt escalated to closing the query');
  assert.equal((await command(runner, c, { type: 'message', command_id: uuid(2), text: 'next', mode: 'start' })).ok, true);
  assert.equal(fake.state.prompts.length, 1);
  await fake.end();
  await flush();
  assert.equal(fake.state.calls, 2);
  assert.equal(fake.state.prompts.at(-1).uuid, uuid(2));
  assert.equal(runner.state.turnState, 'running');
});

test('claude exiting before the conversation starts is reported as a start failure', async () => {
  let onExit;
  const spawnClaude = (opts, hooks) => {
    onExit = hooks.onExit;
    hooks.onStderr('Error: not logged in\n');
    return { child: { pid: 778 }, marker: 'm' };
  };
  const { runner, fake } = setup({ spawnClaude });
  const c = await connect(runner);
  await command(runner, c, START);
  await command(runner, c, { type: 'message', command_id: uuid(1), text: 'go' });
  spawnFromSdk(fake);
  onExit(1, null);
  await flush();
  const [e] = ofType(c, 'notice');
  assert.equal(e.payload.code, 'claude_start_failed');
  assert.match(e.payload.text, /status 1/);
  assert.match(e.payload.text, /not logged in/);
});

test('the journal cap interrupts the turn and says why', async () => {
  const env = setup({ capBytes: 2_000 });
  const { runner, fake, bridges } = env;
  const c = await started(env);
  runner.detach(c);
  for (let i = 0; i < 20; i++) bridges[0].translator.notice('info', 'filler', 'x'.repeat(200));
  await flush();
  assert.equal(fake.state.interrupts, 1);
  assert.deepEqual(fake.state.stops, [], 'nothing runs in the background');
  const b = await connect(runner);
  assert.equal(codes(b).filter((code) => code === 'journal_full').length, 1);
});

// crow#1698: the interrupt spares background subagents (perTaskStopAffordance),
// so the cap stops them itself; a background command it leaves running, as
// the interrupt always did.
test('the journal cap also stops background subagents, not background commands', async () => {
  const env = setup({ capBytes: 4_000 });
  const { runner, fake, bridges } = env;
  const c = await started(env);
  await backgroundCommand(fake);
  await fake.push(sdk.assistant('m-a1', [sdk.toolUse('toolu_agent', 'Agent', { description: 'sleeper', prompt: 'p', run_in_background: true })]));
  await fake.push(sdk.system('task_started', { task_id: 'a1', tool_use_id: 'toolu_agent', task_type: 'local_agent', description: 'sleeper', is_backgrounded: true }));
  await fake.push(sdk.toolResult('toolu_agent', 'launched', { tool_use_result: { status: 'async_launched', agentId: 'a1' } }));
  await flush();
  assert.deepEqual(bridges[0].translator.liveTasks.map((t) => [t.task_id, t.kind]), [['b1', 'shell'], ['a1', 'subagent']]);
  runner.detach(c);
  for (let i = 0; i < 40; i++) bridges[0].translator.notice('info', 'filler', 'x'.repeat(200));
  await flush();
  assert.equal(fake.state.interrupts, 1);
  assert.deepEqual(fake.state.stops, ['a1']);
});

// --- Shutdown and orphans -----------------------------------------------------

test('shutdown {when: "idle"} waits for the turn and open requests, then exits once acked', async () => {
  const env = setup();
  const { runner, fake, exits, cleaned, journal } = env;
  const c = await started(env);
  const answer = fake.state.options.canUseTool('Bash', { command: 'ls' }, { signal: signal(), toolUseID: 'toolu_1' });
  await flush();
  assert.equal((await command(runner, c, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' })).ok, true);
  await flush();
  assert.equal(runner.state.exitWhenIdle, 'upgrade');
  assert.equal(c.of('welcome').length, 1);
  assert.equal((await command(runner, c, { type: 'message', command_id: uuid(2), text: 'x', mode: 'steer' })).ok, false);
  await command(runner, c, { type: 'respond', command_id: 'r', request_id: 'request:claude:toolu_1', decision: 'accept' });
  await answer;
  assert.equal(exits.length, 0, 'still waiting on the turn');
  assert.equal(runner.state.closing, false);
  await fake.push(sdk.result());
  await flush();
  assert.equal(runner.state.closing, true);
  // It closed the query and sent session.ended; it waits for crowd's ack.
  assert.equal(fake.state.closed, true);
  const last = c.events().at(-1);
  assert.equal(last.event.type, 'session.ended');
  assert.equal(last.event.payload.reason, 'stopped');
  assert.equal(exits.length, 0);
  runner.handleFrame(c, { type: 'ack', through: last.runner_seq });
  await flush();
  assert.deepEqual(exits, [0]);
  assert.deepEqual(cleaned, [{ keepJournal: false }]);
  assert.equal(journal.pending, 0);
});

/** In the open turn, Claude runs a command in the background (task `taskId`), then the turn ends. */
async function backgroundCommandThenTurnEnds(env, { taskId = 'b1', toolUseId = 'toolu_bg', extra = {} } = {}) {
  await env.fake.push(sdk.assistant(`m_${toolUseId}`, [sdk.toolUse(toolUseId, 'Bash', {
    command: 'make parity', run_in_background: true, description: 'Run the parity gates',
  })]));
  await env.fake.push(sdk.system('task_started', {
    task_id: taskId, tool_use_id: toolUseId, task_type: 'local_bash', description: 'Run the parity gates',
    is_backgrounded: true, ...extra,
  }));
  await env.fake.push(sdk.toolResult(toolUseId, `Command running in background with ID: ${taskId}.`, {
    tool_use_result: { stdout: '', stderr: '', interrupted: false, backgroundTaskId: taskId },
  }));
  await env.fake.push(sdk.result());
  await flush();
}

const taskEnds = (taskId, status = 'completed') =>
  sdk.system('task_notification', { task_id: taskId, status, summary: 'exit code 0', output_file: '' });

test('shutdown {when: "idle"} waits for a background task its turn left running, and for the turn that reads its end', async () => {
  const env = setup();
  const { runner, fake, clock } = env;
  await started(env);
  await backgroundCommandThenTurnEnds(env);
  assert.equal(runner.state.turnState, 'idle');
  assert.deepEqual(runner.state.liveTasks, ['b1']);
  // crowd reconnecting learns of it from the welcome.
  const d = await connect(runner);
  assert.deepEqual(d.of('welcome')[0].live_tasks, ['b1']);
  assert.equal((await command(runner, d, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' })).ok, true);
  await clock.advance(60_000);
  assert.equal(runner.state.exitWhenIdle, 'upgrade');
  assert.equal(runner.state.closing, false, 'the command still runs');
  assert.equal(fake.state.closed, false);

  // It ends: Claude Code wakes the agent to read it, and the runner waits for that turn.
  await fake.push(taskEnds('b1'));
  await flush();
  assert.deepEqual(runner.state.liveTasks, []);
  assert.equal(runner.state.closing, false, 'the wake is due');
  await clock.advance(1_000);
  await fake.push(sdk.init());
  await fake.push(sdk.start('w1'));
  await fake.push(sdk.assistant('w1', [{ type: 'text', text: 'The gates passed.' }]));
  await flush();
  assert.equal(runner.state.turnState, 'running');
  await clock.advance(10_000);
  assert.equal(runner.state.closing, false, 'the wake turn runs');
  await fake.push(sdk.result());
  await flush();
  assert.equal(runner.state.closing, true);
  const ended = sent(d).filter((e) => e.type === 'task.updated' && e.payload.task_id === 'b1').at(-1);
  assert.equal(ended.payload.status, 'completed', 'it ended on its own, never interrupted');
  assert.equal(sent(d).at(-1).type, 'session.ended');
});

test('a wake that never comes holds an idle shutdown only a moment', async () => {
  const env = setup();
  const { runner, fake, clock } = env;
  const c = await started(env);
  await backgroundCommandThenTurnEnds(env);
  await command(runner, c, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' });
  await fake.push(taskEnds('b1'));
  await clock.advance(4_900);
  assert.equal(runner.state.closing, false);
  await clock.advance(200);
  assert.equal(runner.state.closing, true);
});

test('an ambient task holds no shutdown, and a forced one records the live task as interrupted', async () => {
  const ambient = setup();
  const a = await started(ambient);
  await ambient.fake.push(sdk.system('task_started', {
    task_id: 'w0', task_type: 'monitor_ws', description: 'Live session updates', skip_transcript: true,
  }));
  await ambient.fake.push(sdk.result());
  await flush();
  assert.deepEqual(ambient.runner.state.liveTasks, []);
  await command(ambient.runner, a, { type: 'shutdown', command_id: 'sd', reason: 'upgrade', when: 'idle' });
  assert.equal(ambient.runner.state.closing, true);

  // The operator's stop (an archive, a runtime switch) ends it now, and says how it ended.
  const env = setup();
  const c = await started(env);
  await backgroundCommandThenTurnEnds(env);
  env.runner.handleFrame(c, { type: 'shutdown', reason: 'stopped', when: 'now' });
  await flush();
  assert.equal(env.runner.state.closing, true);
  const events = sent(c);
  const task = events.filter((e) => e.type === 'task.updated' && e.payload.task_id === 'b1').at(-1);
  assert.equal(task.payload.status, 'interrupted');
  const call = events.filter((e) => e.type === 'item.upserted' && e.payload.item_id === 'item:claude:toolu_bg').at(-1);
  assert.equal(call.payload.status, 'interrupted');
  assert.ok(events.indexOf(task) < events.findIndex((e) => e.type === 'session.ended'));
  assertContract(c);
});

test('with no crowd, a background task keeps the runner past 24 hours', async () => {
  const env = setup();
  const { runner, fake, exits, clock } = env;
  const c = await started(env);
  await backgroundCommandThenTurnEnds(env);
  runner.detach(c);
  await clock.advance(25 * 3600 * 1000);
  assert.equal(exits.length, 0, 'the command still runs');
  await fake.push(taskEnds('b1'));
  await clock.advance(11 * 60 * 1000);
  assert.deepEqual(exits, [0]);
});

test('a shutdown crowd never acks keeps the journal and record for crowd to read', async () => {
  const { runner, exits, cleaned, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  await command(runner, c, { type: 'force_stop', command_id: 'f' });
  runner.handleFrame(c, { type: 'shutdown', reason: 'stopped', when: 'now' });
  await clock.advance(10);
  await clock.advance(6_000);
  assert.deepEqual(exits, [0]);
  assert.deepEqual(cleaned, [{ keepJournal: true }]);
});

/** A started runner with a working `claude` whose query won't end on close,
 *  which ignores SIGTERM, and whose events crowd never acks. */
async function stuckShutdownSetup() {
  const { spawnClaude } = fakeClaude(900);
  const env = setup({ spawnClaude });
  const c = await started(env);
  env.fake.state.hangOnClose = true;
  spawnFromSdk(env.fake);
  return { ...env, c };
}

test('a shutdown that waits out every step still ends inside crowd\'s 8 s stop window', async () => {
  const { runner, c, exits, kills, cleaned, clock } = await stuckShutdownSetup();
  runner.handleFrame(c, { type: 'shutdown', reason: 'stopped', when: 'now' });
  // 5 s for the query, 1 s after SIGTERM to claude, 1 s for the last acks.
  await clock.advance(6_990);
  assert.equal(exits.length, 0);
  assert.deepEqual(kills, [[900, 'SIGTERM'], [900, 'SIGKILL']]);
  await clock.advance(20);
  assert.deepEqual(exits, [0]);
  assert.deepEqual(cleaned, [{ keepJournal: true }], 'unacked events stay for crowd');
});

test('SIGTERM during a shutdown cuts it short: claude gets SIGKILL and the runner exits', async () => {
  const { runner, c, exits, kills, cleaned, clock } = await stuckShutdownSetup();
  runner.handleFrame(c, { type: 'shutdown', reason: 'stopped', when: 'now' });
  await clock.advance(100);
  assert.equal(exits.length, 0, 'still waiting for the query');
  runner.terminate();
  await flush();
  assert.deepEqual(exits, [0]);
  assert.deepEqual(kills, [[900, 'SIGTERM'], [900, 'SIGKILL']]);
  assert.deepEqual(cleaned, [{ keepJournal: true }]);
  assert.equal(c.events().at(-1).event.type, 'session.ended');
});

test('SIGTERM with no shutdown running starts one', async () => {
  const { runner, exits, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  runner.terminate();
  await flush();
  assert.equal(runner.state.closing, true);
  const last = c.events().at(-1);
  assert.equal(last.event.type, 'session.ended');
  runner.handleFrame(c, { type: 'ack', through: last.runner_seq });
  await clock.advance(10);
  assert.deepEqual(exits, [0]);
});

test('with no crowd for 24 hours and nothing running, the runner exits', async () => {
  const env = setup();
  const { runner, fake, exits, clock } = env;
  const c = await started(env);
  runner.detach(c);
  await clock.advance(25 * 3600 * 1000);
  assert.equal(exits.length, 0, 'a running turn keeps it');
  // Idle now, and away for over 24 h: it goes at the next check.
  await fake.push(sdk.result());
  await clock.advance(11 * 60 * 1000);
  assert.deepEqual(exits, [0]);
});

test('a runner idle for under 24 hours without crowd stays', async () => {
  const { runner, exits, clock } = setup();
  const c = await connect(runner);
  await command(runner, c, START);
  runner.detach(c);
  await clock.advance(23 * 3600 * 1000);
  assert.equal(exits.length, 0);
  // crowd looks in, then leaves again: the clock starts over.
  const b = await connect(runner);
  runner.detach(b);
  await clock.advance(23 * 3600 * 1000);
  assert.equal(exits.length, 0);
  await clock.advance(1 * 3600 * 1000 + 11 * 60 * 1000);
  assert.deepEqual(exits, [0]);
});

// --- claude's process group ------------------------------------------------------

test('ps rows parse, and descendants are found through the tree', () => {
  const rows = parseProcessTable([
    '  100     1   100 Tue Dec  8 19:20:01 2026',
    '  200   100   200 Tue Dec  8 19:20:02 2026',
    '  300   200   200 Tue Dec  8 19:20:03 2026',
    '  400     1   400 Tue Dec  8 19:20:04 2026',
    'garbage',
  ].join('\n'));
  assert.equal(rows.length, 4);
  assert.equal(rows[0].start, Math.floor(Date.UTC(2026, 11, 8, 19, 20, 1) / 1000));
  assert.deepEqual(descendantsOf(rows, [100]).map((r) => r.pid).sort(), [200, 300]);
});

test('the tracker kills what claude left, but not a reused pid', async () => {
  const start = 1_800_000_000;
  let table = [
    { pid: 50, ppid: 1, pgid: 50, start: start - 10 },  // the runner
    { pid: 60, ppid: 50, pgid: 60, start },              // claude
    { pid: 61, ppid: 60, pgid: 60, start: start + 1 },   // an MCP server
    { pid: 62, ppid: 61, pgid: 62, start: start + 2 },   // a setsid daemon
  ];
  const killed = [];
  const tracker = createDescendantTracker(60, 'mk', {
    readTable: async () => table, readMarked: async (pids) => pids.filter((p) => p === 70),
    kill: (row) => killed.push(row.pid), selfPid: 50,
  });
  await tracker.poll();
  // claude exits; 62 survives (reparented), 61 died and its pid was reused; 70 slipped out between polls.
  table = [
    { pid: 50, ppid: 1, pgid: 50, start: start - 10 },
    { pid: 61, ppid: 1, pgid: 61, start: start + 99 },
    { pid: 62, ppid: 1, pgid: 62, start: start + 2 },
    { pid: 70, ppid: 1, pgid: 70, start: start + 5 },
    { pid: 80, ppid: 1, pgid: 80, start: start - 100 },
  ];
  const pids = await tracker.cleanup();
  assert.deepEqual(pids.sort(), [62, 70]);
  assert.deepEqual(killed.sort(), [62, 70]);
});

test('the watcher script holds fd 3 and execs the command without it', () => {
  assert.match(GROUP_WATCH_SCRIPT, /read -r _ <&3; kill -TERM 0; sleep 5; kill -KILL 0/);
  assert.match(GROUP_WATCH_SCRIPT, /exec "\$@" 3<&-/);
});

function alive(pid) {
  try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; }
}

async function until(pred, ms = 8000) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (pred()) return true;
    await new Promise((r) => setTimeout(r, 50));
  }
  return pred();
}

test('claude never outlives its runner: the group is ended when the runner dies', { timeout: 20000 }, async () => {
  // A stand-in runner: starts `sleep` through spawnClaudeGroup, prints its pid, then dies.
  const helper = `
    import { spawnClaudeGroup } from ${JSON.stringify(new URL('./claude-process.mjs', import.meta.url).href)};
    const { child } = spawnClaudeGroup({ command: '/bin/sleep', args: ['60'], cwd: '/', env: process.env });
    child.on('spawn', () => { process.stdout.write(child.pid + '\\n'); setTimeout(() => process.kill(process.pid, 'SIGKILL'), 300); });
  `;
  const runner = spawn(process.execPath, ['--input-type=module', '-e', helper], { stdio: ['ignore', 'pipe', 'inherit'] });
  let out = '';
  runner.stdout.on('data', (d) => { out += d; });
  await new Promise((r) => runner.on('exit', r));
  const pid = Number(out.trim());
  assert.ok(pid > 1, 'the helper printed the CLI pid');
  // The watcher saw EOF on fd 3 and sent the group SIGTERM.
  assert.equal(await until(() => !alive(pid)), true, `pid ${pid} outlived its runner`);
});

test('claude\'s exit takes the rest of its group with it', { timeout: 20000 }, async () => {
  const sh = '/bin/sleep 60 & echo $!; exit 0';
  let out = '';
  await new Promise((resolve) => {
    const { child } = spawnClaudeGroup({ command: '/bin/sh', args: ['-c', sh], cwd: '/', env: process.env }, {
      onExit: resolve,
    });
    child.stdout.on('data', (d) => { out += d; });
  });
  const pid = Number(out.trim());
  assert.ok(pid > 1);
  assert.equal(await until(() => !alive(pid)), true, `pid ${pid} outlived claude`);
});

test('the SDK aborting its spawn signal stops claude and its group (Agent SDK 0.3.349)', { timeout: 20000 }, async () => {
  const abort = new AbortController();
  let out = '';
  let child;
  const exited = new Promise((resolve) => {
    ({ child } = spawnClaudeGroup({
      command: '/bin/sh', args: ['-c', '/bin/sleep 60 & echo $!; wait'], cwd: '/', env: process.env, signal: abort.signal,
    }, { onExit: resolve }));
    child.stdout.on('data', (d) => { out += d; });
  });
  assert.equal(await until(() => out.endsWith('\n')), true, 'claude started');
  abort.abort();
  await exited;
  const pid = Number(out.trim());
  assert.ok(pid > 1);
  assert.equal(await until(() => !alive(pid)), true, `pid ${pid} outlived the refused session`);
  assert.equal(await until(() => !alive(child.pid)), true);
});

// --- The real runner.mjs over its socket -----------------------------------------

test('runner.mjs serves the socket, then stops and removes its files', { timeout: 20000 }, async () => {
  // Short: sun_path is 104 bytes on macOS.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'crt-'));
  const sock = path.join(dir, 's.sock');
  const rec = path.join(dir, 's.json');
  fs.writeFileSync(rec, JSON.stringify({ session_id: 's', runner_id: 'run-1', bundle_version: 'b', claude_version: '2.1' }));
  const child = spawn(process.execPath, [new URL('./runner.mjs', import.meta.url).pathname,
    '--session', 's', '--socket', sock, '--record', rec], { stdio: ['ignore', 'ignore', 'pipe'] });
  let stderr = '';
  child.stderr.on('data', (d) => { stderr += d; });
  const exited = new Promise((r) => child.on('exit', (code) => r(code)));
  try {
    assert.equal(await until(() => fs.existsSync(sock)), true, 'socket appeared: ' + stderr);
    assert.equal(fs.statSync(sock).mode & 0o777, 0o600);
    const s = net.connect(sock);
    s.setEncoding('utf8');
    const lines = [];
    let buf = '';
    s.on('data', (d) => {
      buf += d;
      let i;
      while ((i = buf.indexOf('\n')) >= 0) { lines.push(JSON.parse(buf.slice(0, i))); buf = buf.slice(i + 1); }
    });
    s.write(JSON.stringify({ type: 'hello', protocol: RUNNER_PROTOCOL_VERSION, crowd_version: 't', ack_through: 0 }) + '\n');
    assert.equal(await until(() => lines.length >= 1), true);
    assert.equal(lines[0].type, 'welcome');
    assert.equal(lines[0].runner_id, 'run-1');
    assert.equal(lines[0].pid, child.pid);
    assert.deepEqual(lines[0].harnesses, ['claude', 'codex', 'opencode', 'grok', 'antigravity']);
    s.write(JSON.stringify({ type: 'shutdown', command_id: 'x', reason: 'stopped', when: 'now' }) + '\n');
    assert.equal(await until(() => lines.some((l) => l.type === 'event')), true);
    const ended = lines.find((l) => l.type === 'event');
    assert.equal(ended.event.type, 'session.ended');
    s.write(JSON.stringify({ type: 'ack', through: ended.runner_seq }) + '\n');
    assert.equal(await exited, 0);
    assert.equal(fs.existsSync(sock), false);
    assert.equal(fs.existsSync(rec), false);
    assert.equal(fs.existsSync(path.join(dir, 's.journal')), false);
    assert.match(fs.readFileSync(path.join(dir, 's.log'), 'utf8'), /listening/);
  } finally {
    child.kill('SIGKILL');
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('runner.mjs reads its secrets from stdin, and `ps -E` on it doesn\'t show them', { timeout: 20000 }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'crt-'));
  const rec = path.join(dir, 's.json');
  const run = (input) => {
    fs.writeFileSync(rec, JSON.stringify({ session_id: 's', runner_id: 'run-1' }));
    const child = spawn(process.execPath, [new URL('./runner.mjs', import.meta.url).pathname, '--session', 's', '--socket', path.join(dir, 's.sock'), '--record', rec],
      { stdio: ['pipe', 'ignore', 'pipe'], env: { PATH: process.env.PATH, STARTED_WITH: 'sk-citadel-VISIBLE', CROW_RUNNER_SECRETS: 'stdin' } });
    child.said = '';
    child.stderr.on('data', (d) => { child.said += d; });
    child.exited = new Promise((r) => child.on('exit', (code) => r(code)));
    child.stdin.end(input);
    return child;
  };
  const child = run(JSON.stringify({ CROW_CORVEIL_GATEWAY_KEY: 'sk-citadel-TESTTESTTEST' }));
  try {
    assert.equal(await until(() => fs.existsSync(path.join(dir, 's.sock'))), true, 'socket appeared: ' + child.said);
    const seen = process.platform === 'linux' ? fs.readFileSync(`/proc/${child.pid}/environ`, 'utf8')
      : execFileSync('/bin/ps', ['-Ewwo', 'command=', '-p', String(child.pid)], { encoding: 'utf8' });
    assert.match(seen, /VISIBLE/, 'what it was started with shows');
    assert.doesNotMatch(seen, /TESTTESTTEST/);
    child.kill('SIGKILL');
    await child.exited;
    // Without them it would start a session that can't reach its gateway.
    for (const input of ['', '{']) {
      const bare = run(input);
      assert.equal(await bare.exited, 2);
      assert.match(bare.said, /no secrets on stdin/);
    }
  } finally {
    child.kill('SIGKILL');
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('runner.mjs --check says hello and exits', async () => {
  const child = spawn(process.execPath, [new URL('./runner.mjs', import.meta.url).pathname, '--check'],
    { stdio: ['ignore', 'pipe', 'inherit'] });
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  const code = await new Promise((r) => child.on('exit', r));
  assert.equal(code, 0);
  const hello = JSON.parse(out.split('\n')[0]);
  assert.equal(hello.type, 'hello');
  assert.equal(hello.role, 'runner');
  assert.equal(hello.protocol, PROTOCOL_VERSION);
  assert.equal(hello.runner_protocol, RUNNER_PROTOCOL_VERSION);
  // The harnesses it starts, which the build writes into versions.json (crow#1872).
  assert.deepEqual(hello.harnesses, ['claude', 'codex', 'opencode', 'grok', 'antigravity']);
});
