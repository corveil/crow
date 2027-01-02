// node --test — the OpenCode runner's contract (crow#2036): transcripts of a
// real OpenCode played back against the goldens the Swift tests read, then the
// bridge on a scripted server for what a recording can't hold: failures,
// races, restarts.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync } from 'node:fs';
import { GATEWAY_KEY_ENV } from './codex-bridge.mjs';
import {
  BRIEF_ENTRY, DENIED_ACTIONS, DELIVERY_CHECK_MS, DELIVERY_GRACE_MS, GATEWAY_PROVIDER, RETIRED_EXIT_WAIT_MS, REVIEW_CONFIG, createOpencodeBridge, gatewayProvider, modelRef, opencodeMode, opencodeRules,
  opencodeStartProblem,
} from './opencode-bridge.mjs';
import { backgroundResultText, classifyOpencodeError, createOpencodeTranslator, mcpToolOf, opencodeTool, stepTokens } from './opencode-events.mjs';
import { CROW_PLUGIN_ENV, CROW_PLUGIN_ID, CROW_PLUGIN_SOURCE } from './opencode-plugin.mjs';
import { DECLINE_MESSAGE, QUESTION_DECLINE_MESSAGE, describeForm, describePermission, sessionRules } from './opencode-requests.mjs';
import { OpencodeServerError } from './opencode-server.mjs';
import { OPENCODE_BRIEF } from './question-brief.mjs';
import { createRunner } from './runner-core.mjs';
import { createJournal } from './runner-journal.mjs';
import { CAPABILITIES } from './runtime-events.mjs';
import { CONTRACT_FIXTURES, SESSION_ID, fakeClock, readContractFixture, schemaErrors } from './fixtures/harness.mjs';
import { RUNNER_SCENARIOS, playTranscript, readTranscript } from './fixtures/opencode/replay.mjs';

// --- Goldens ---------------------------------------------------------------------

test('every transcript has an opencode-* golden, and every opencode-* golden a transcript', () => {
  const goldens = readdirSync(CONTRACT_FIXTURES).filter((f) => /^opencode-.*\.json$/.test(f)).map((f) => f.slice('opencode-'.length, -'.json'.length)).sort();
  assert.deepEqual(goldens, RUNNER_SCENARIOS);
  assert.ok(goldens.length >= 20);
});

for (const name of RUNNER_SCENARIOS) {
  test(`opencode golden: ${name}`, async () => {
    const { events, fatal, bridge, clock } = await playTranscript(name);
    assert.deepEqual(fatal, []);
    for (const event of events) assert.equal(schemaErrors(event), null, `${event.type} fails schema.json: ${JSON.stringify(schemaErrors(event))}`);
    assert.deepEqual(events, readContractFixture(`opencode-${name}.json`));
    // Nothing is left behind: no row, request, job or timer.
    const { children, ...held } = bridge.translator.held;
    assert.deepEqual(held, { items: 0, coalescing: 0, requests: 0, jobs: 0, results: 0, undelivered: 0, heldSessions: 0 });
    assert.equal(children, 0);
    assert.equal(clock.pendingTimers, 0);
  });
}

test('a transcript is the floor\'s, holds no real key and never answers `always`, which would outlive the session', () => {
  for (const name of RUNNER_SCENARIOS) {
    const { header, entries } = readTranscript(name);
    assert.equal(header.opencode, '2.6.7');
    const text = JSON.stringify([header, entries]);
    assert.deepEqual([...new Set(text.match(/sk-[A-Za-z0-9-]{8,}/g) || [])].filter((k) => k !== 'sk-citadel-TESTTESTTEST'), []);
    for (const e of entries.filter((x) => x.req)) {
      assert.notEqual(e.body && e.body.decision, 'always', name);
      assert.ok(!/credential/.test(e.path), name);
    }
  }
});

test('the resume transcript runs nothing on the second server until the operator writes', () => {
  const { entries } = readTranscript('resume');
  const second = entries.findIndex((e) => e.s === 2);
  const asked = entries.findIndex((e, i) => i > second && e.crowd && e.crowd.op === 'message');
  assert.ok(second > 0 && asked > second);
  assert.deepEqual(entries.slice(second, asked).filter((e) => e.event && /^session\.(execution|step|tool)/.test(e.event.type)), []);
});

// --- A scripted server -------------------------------------------------------------

const tick = () => new Promise((r) => { setImmediate(r); });
async function settle(n = 8) { for (let i = 0; i < n; i += 1) await tick(); }
const uuid = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
const ROOT = 'ses_1';

/**
 * The bridge on servers the test scripts. `on['METHOD /path']` answers a
 * request, else a default does: a value, an Error to throw, a function of the
 * request, or a promise.
 */
function rig({ options = {}, env = {}, on = {}, deps = {}, session = {} } = {}) {
  const clock = fakeClock();
  const events = [];
  const fatal = [];
  const logs = [];
  const asked = [];
  const servers = [];
  const spawns = [];
  const defaults = {
    'GET /api/plugin': { data: [{ id: CROW_PLUGIN_ID, state: { status: 'active' } }] },
    'GET /api/agent': { data: [{ id: 'build', mode: 'primary' }, { id: 'plan', mode: 'primary' }, { id: 'general', mode: 'subagent' }] },
    'GET /api/model': { data: [{ providerID: 'mock', id: 'm1', limit: { context: 1000 } }] },
    'GET /api/model/default': { data: { providerID: 'mock', id: 'm1' } },
    'GET /api/mcp': { data: [] },
  };
  const spawnServer = (o) => {
    spawns.push(o);
    let ended = null;
    let exit;
    const exited = new Promise((r) => { exit = r; });
    const listeners = new Set();
    const waiting = new Set();
    const end = (error) => { if (ended) return; ended = error; for (const f of waiting) f(error); for (const l of listeners) l(error); };
    const server = {
      ready: Promise.resolve(), exited, version: '2.6.7', retired: null, exitOnRetire: true,
      emit: (type, data = {}) => o.onEvent({ type, data: { sessionID: ROOT, ...data } }),
      crash: (why) => { end(new OpencodeServerError('exited', why)); exit({}); }, exit: () => exit({}),
      async request(method, path, opts = {}) {
        if (ended) throw ended;
        const req = { method, path, ...opts, server };
        asked.push(req);
        const key = `${method} ${path}`;
        let a = Object.hasOwn(on, key) ? on[key] : Object.hasOwn(defaults, key) ? defaults[key] : { data: method === 'GET' && path.startsWith('/api/session/ses_') && !/inbox/.test(path) ? { id: ROOT, agent: 'build', location: { directory: '/work' }, ...session } : method === 'POST' && path === '/api/session' ? { id: ROOT } : [] };
        if (typeof a === 'function') a = a(req);
        const answer = await Promise.race([a, new Promise((_, reject) => { waiting.add(reject); })]);
        if (answer instanceof Error) throw answer;
        return answer;
      },
      onTerminated(l) { if (ended) l(ended); else listeners.add(l); },
      retire(why) { server.retired = why; end(new OpencodeServerError('retired', why)); if (server.exitOnRetire) exit({}); },
      close() { end(new OpencodeServerError('closed', 'closed')); exit({}); return exited; },
      get terminationError() { return ended; },
    };
    servers.push(server);
    return server;
  };
  const bridge = createOpencodeBridge({
    sessionId: SESSION_ID, emit: (e) => { assert.equal(schemaErrors(e), null, JSON.stringify([e, schemaErrors(e)])); events.push(e); }, env: { HOME: '/home/jane', ...env }, clock,
    options: { cwd: '/work', binary: 'opencode', ...options }, onFatal: (w) => fatal.push(w), log: (l) => logs.push(l), spawnServer,
    readVersion: async () => '2.6.7', ensureFiles: () => '/plugin',
    startRelay: async () => ({ url: 'http://127.0.0.1:9/v1', token: 'tok', close() {} }), readModels: async () => [{ id: 'claude-x' }, { id: 'other' }],
    ...deps,
  });
  let n = 0;
  const r = {
    bridge, clock, events, fatal, logs, asked, servers, spawns, on,
    get server() { return servers.at(-1); },
    of: (type) => events.filter((e) => e.type === type).map((e) => e.payload),
    rows: () => { const all = new Map(); for (const p of r.of('item.upserted')) all.set(p.item_id, p); return [...all.values()]; },
    did: (method, re) => asked.filter((a) => a.method === method && re.test(a.path)),
    prompts: () => r.did('POST', /\/prompt$/).map((a) => a.body.text),
    async say(text, extra = {}) { n += 1; const problem = bridge.handle({ op: 'message', command_id: uuid(n), text, ...extra }); assert.equal(problem, null); await settle(); return uuid(n); },
    /** OpenCode takes the `i`th prompt (the last by default) from its inbox. */
    deliver(i = -1) { const p = r.did('POST', /\/prompt$/).at(i); r.server.emit('session.inbox.delivered', { inboxID: p.body.id }); },
    begin() { r.server.emit('session.execution.started'); r.deliver(); r.server.emit('session.step.started', { assistantMessageID: 'msg_a', model: { providerID: 'mock', id: 'm1' } }); },
    call(id, name, input, session = ROOT, message = 'msg_a') {
      r.server.emit('session.tool.input.started', { sessionID: session, assistantMessageID: message, id, name });
      r.server.emit('session.tool.called', { sessionID: session, assistantMessageID: message, id, input });
    },
    ask(id, action = 'shell', extra = {}) {
      r.server.emit('permission.asked', { id, action, resources: ['ls'], save: ['ls *'], source: { type: 'tool', messageID: 'msg_a', id: 'c1' }, ...extra });
      return `request:opencode:${id}`;
    },
    respond(request_id, decision, extra = {}) { return bridge.handle({ op: 'respond', request_id, decision, ...extra }); },
    async end(type = 'succeeded', extra = {}) { r.server.emit(`session.execution.${type}`, extra); await settle(); },
    async load() { await bridge.load(); await settle(); return r; },
  };
  return r;
}
/** A rig with a turn running. */
async function running(o) { const r = await rig(o).load(); await r.say('go'); r.begin(); return r; }

// --- Modes and rules -----------------------------------------------------------------

/** What OpenCode decides for `rules`: the last that matches, with its own wildcards (the plugin's copy of them). */
const { matches } = await import(`data:text/javascript,${encodeURIComponent(CROW_PLUGIN_SOURCE)}`);
const decide = (rules, action, resource = 'x') => rules.findLast((r) => matches(action, r.action) && matches(resource, r.resource)).effect;

test('ADR 0050\'s mode table', () => {
  const table = {
    plan: { edit: 'deny', shell: 'ask', external_directory: 'ask', linear_get_issue: 'ask', read: 'allow' },
    default: { edit: 'ask', shell: 'ask', external_directory: 'ask', linear_get_issue: 'ask', read: 'allow' },
    acceptEdits: { edit: 'allow', shell: 'ask', external_directory: 'ask', linear_get_issue: 'ask', read: 'allow' },
    dontAsk: { edit: 'deny', shell: 'deny', external_directory: 'deny', linear_get_issue: 'deny', read: 'allow' },
  };
  for (const [mode, row] of Object.entries(table)) {
    const rules = opencodeRules({ mode });
    for (const [action, effect] of Object.entries(row)) assert.equal(decide(rules, action), effect, `${mode}: ${action}`);
    assert.equal(decide(rules, 'read', '.env'), mode === 'dontAsk' ? 'deny' : 'ask', mode);
    assert.equal(decide(rules, 'read', 'a/.env.local'), mode === 'dontAsk' ? 'deny' : 'ask', mode);
    assert.equal(decide(rules, 'read', '.env.example'), 'allow');
    for (const never of ['execute', 'opencode_api', 'browser', 'opencode_session_create', 'opencode_session_prompt', 'opencode_worktree_create', 'automation_create', 'generate_video']) assert.equal(decide(rules, never), 'deny', `${mode}: ${never}`);
    assert.equal(decide(rules, 'some_new_tool'), mode === 'dontAsk' ? 'deny' : 'ask');
  }
});

test('the worktree tools that ask as an edit are taken away in every mode, resumed or not (crow#2085)', async () => {
  for (const options of [{}, { permissionMode: 'plan' }, { permissionMode: 'acceptEdits' }, { permissionMode: 'auto', runWithoutAsking: true }, { resume: ROOT }]) {
    const r = await rig({ options }).load();
    assert.deepEqual(JSON.parse(r.spawns[0].env[CROW_PLUGIN_ENV]).tools, ['opencode_worktree_create', 'opencode_worktree_remove'], JSON.stringify(options));
  }
  // Before 2.7.0 the first asks under its own name, and the rule for that stays.
  assert.ok(DENIED_ACTIONS.includes('opencode_worktree_create'));
});

test('a user\'s MCP server named like OpenCode\'s own tools asks as any other, and takes a grant', () => {
  for (const action of ['browser_navigate', 'automation_run_flow', 'opencode_session_export', 'opencode_worktree_diff', 'generate_report']) {
    for (const [mode, effect] of [['plan', 'ask'], ['default', 'ask'], ['acceptEdits', 'ask'], ['dontAsk', 'deny']]) assert.equal(decide(opencodeRules({ mode }), action), effect, `${mode}: ${action}`);
    assert.equal(decide(opencodeRules({ accepted: [{ action, resource: '*', effect: 'allow' }] }), action), 'allow', action);
  }
  // One tool each: a pattern would take in a server's tools, `<server>_<tool>`.
  assert.deepEqual(opencodeRules({ gateway: true }).filter((r) => r.action !== '*' && /[*?]/.test(r.action)), []);
});

test('auto runs as default without the operator\'s choice, and asks nothing with it', () => {
  assert.equal(opencodeMode('auto'), 'default');
  assert.equal(opencodeMode('auto', true), 'auto');
  assert.equal(opencodeMode('plan', true), 'plan');
  const rules = opencodeRules({ mode: 'auto', gateway: true });
  for (const [action, resource] of [['shell', 'rm -rf /'], ['edit', 'x'], ['external_directory', '/etc/*'], ['read', '.env'], ['linear_get_issue', '*']]) assert.equal(decide(rules, action, resource), 'allow', action);
  // What a Crow session never has, it doesn't have here either.
  for (const never of ['execute', 'opencode_api', 'browser', 'opencode_session_create', 'opencode_worktree_create', 'automation_create', 'generate_image']) assert.equal(decide(rules, never), 'deny', never);
  assert.equal(opencodeMode(undefined), 'default');
  assert.equal(opencodeMode('plan'), 'plan');
});

test('what the operator accepted never opens what is denied for good, nor an edit in plan', () => {
  const accepted = [{ action: 'edit', resource: '*', effect: 'allow' }, { action: 'execute', resource: '*', effect: 'allow' }, { action: 'shell', resource: 'ls *', effect: 'allow' }];
  const plan = opencodeRules({ mode: 'plan', accepted });
  assert.equal(decide(plan, 'edit'), 'deny');
  assert.equal(decide(plan, 'execute'), 'deny');
  assert.equal(decide(plan, 'shell', 'ls src'), 'allow');
  assert.equal(decide(opencodeRules({ accepted }), 'edit'), 'allow');
});

test('a writable root is inside the session, and its neighbour isn\'t; a gateway session makes no images', () => {
  const rules = opencodeRules({ writableRoots: ['/dev/root/'], gateway: true });
  assert.equal(decide(rules, 'external_directory', '/dev/root/a/*'), 'allow');
  assert.equal(decide(rules, 'external_directory', '/dev/rootkit/*'), 'ask');
  assert.equal(decide(rules, 'generate_image'), 'deny');
});

test('opencodeStartProblem checks its own options and refuses the others\'', () => {
  const env = { [GATEWAY_KEY_ENV]: 'sk-citadel-TESTTESTTEST' };
  const gateway = { base_url: 'https://corveil.example.test' };
  assert.equal(opencodeStartProblem({}, {}), null);
  assert.equal(opencodeStartProblem({ resume: 'ses_d417729c8ffeDwnQJ6jXCxzvL8' }, {}), null);
  assert.equal(opencodeStartProblem({ gateway, model: 'claude-x', effort: 'high', exclude_env: ['A'], writable_roots: ['/a'], review_isolation: true, run_without_asking: false, mcp_servers: { a: { command: 'x' }, b: { url: 'https://x.test', enabled: false } } }, env), null);
  for (const [o, says] of [
    [{ resume: '../credential' }, /session id/], [{ resume: 'ses_1/../../credential' }, /session id/], [{ resume: 5 }, /session id/],
    [{ effort: 'very high' }, /effort/], [{ model: '' }, /model/], [{ model: 'sonnet' }, /no provider/], [{ gateway: {} }, /base_url/], [{ gateway: { base_url: 'ftp://x' } }, /http/],
    [{ gateway: { ...gateway, provider: 'openai' } }, /provider/], [{ exclude_env: ['A B'] }, /exclude_env/], [{ mcp_servers: { 'a b': { command: 'x' } } }, /server name/], [{ mcp_servers: { a: {} } }, /command or a url/], [{ mcp_servers: { a: { url: 'https://x.test', bearer_token_env_var: 'T' } } }, /a.bearer_token_env_var/],
    [{ writable_roots: ['a'] }, /writable_roots/], [{ writable_roots: ['/'] }, /writable_roots/], [{ writable_roots: ['/a*'] }, /writable_roots/], [{ review_isolation: 'yes' }, /true or false/], [{ run_without_asking: 1 }, /true or false/], [{ review_isolation: true, run_without_asking: true }, /never runs without asking/],
    [{ skills_plugin: 'x' }, /skills_plugin/], [{ setting_sources: [] }, /Claude Code's/], [{ settings: {} }, /Claude Code's/],
  ]) assert.match(String(opencodeStartProblem(o, env)), says, JSON.stringify(o));
  assert.match(opencodeStartProblem({ gateway }, {}), /key isn't in the runner's environment/);
});

// --- The gateway -----------------------------------------------------------------------

test('behind a gateway OpenCode has one provider, the relay\'s, and never the key', async () => {
  const key = 'sk-citadel-TESTTESTTEST';
  let relayed;
  const r = await rig({
    options: { gateway: { base_url: 'https://corveil.example.test' }, model: 'claude-x' }, env: { [GATEWAY_KEY_ENV]: key, ANTHROPIC_CUSTOM_HEADERS: `x: ${key}`, ALL_PROXY: 'http://proxy.example.test', NO_PROXY: 'mine.test' },
    deps: { startRelay: async (o) => { relayed = o; return { url: 'http://127.0.0.1:9/v1', token: 'tok', close() {} }; } },
  }).load();
  assert.equal(relayed.key, key);
  const { env } = r.spawns[0];
  assert.ok(!JSON.stringify(env).includes(key));
  // The user's proxy stays, for the agent's commands, but not on the way to the relay.
  assert.deepEqual([env.ALL_PROXY, env.NO_PROXY, env.no_proxy], ['http://proxy.example.test', 'mine.test,127.0.0.1', 'mine.test,127.0.0.1']);
  assert.equal((await rig({ env: { NO_PROXY: 'mine.test' } }).load()).spawns[0].env.NO_PROXY, 'mine.test');
  const config = JSON.parse(env.OPENCODE_CONFIG_CONTENT);
  assert.deepEqual(Object.keys(config.providers), [GATEWAY_PROVIDER]);
  assert.deepEqual(config.providers[GATEWAY_PROVIDER].settings, { baseURL: 'http://127.0.0.1:9/v1', apiKey: 'tok' });
  assert.deepEqual(config.policies, [{ action: 'provider.use', resource: '*', effect: 'deny' }, { action: 'provider.use', resource: GATEWAY_PROVIDER, effect: 'allow' }]);
  assert.deepEqual(r.did('POST', /^\/api\/session$/)[0].body.model, { providerID: GATEWAY_PROVIDER, id: 'claude-x' });
  assert.equal(r.of('session.started')[0].model, `${GATEWAY_PROVIDER}/claude-x`);
});

test('a gateway session with no model chosen never falls to another provider\'s default', async () => {
  const gateway = { base_url: 'https://corveil.example.test' };
  await assert.rejects(rig({ options: { gateway }, env: { [GATEWAY_KEY_ENV]: 'k' } }).load(), /no model of the gateway's/);
  await assert.rejects(rig({ options: { gateway }, env: { [GATEWAY_KEY_ENV]: 'k' }, deps: { readModels: async () => { throw new Error('the gateway refused to list its models (HTTP 401)'); } } }).load(), /HTTP 401/);
});

test('with no default to go back to, the model stays, and Crow says so', async () => {
  const gateway = { base_url: 'https://corveil.example.test' };
  const r = await rig({ options: { gateway, model: 'claude-x' }, env: { [GATEWAY_KEY_ENV]: 'k' } }).load();
  r.bridge.setOptions({ model: null });
  await settle();
  assert.equal(r.bridge.model, 'crow-corveil/claude-x');
  assert.match(r.of('notice').at(-1).text, /no default model of the gateway's, so the session stays on crow-corveil\/claude-x/);
});

test('gatewayProvider: Claude models speak Messages, the rest Chat Completions; a model\'s id is the gateway\'s', () => {
  const p = gatewayProvider({ url: 'u', token: 't', models: [{ id: 'claude-x', context_length: 1000 }, { id: 'moonshotai/kimi' }] });
  assert.equal(p.models['claude-x'].package, '@opencode/ai/providers/anthropic');
  assert.equal(p.models['claude-x'].limit.context, 1000);
  assert.equal(p.models['moonshotai/kimi'].package, undefined);
  assert.equal(p.models['moonshotai/kimi'].limit, undefined);
  assert.deepEqual(modelRef('moonshotai/kimi', { gateway: true }), { providerID: GATEWAY_PROVIDER, id: 'moonshotai/kimi' });
  assert.deepEqual(modelRef(`${GATEWAY_PROVIDER}/claude-x`, { gateway: true, effort: 'high' }), { providerID: GATEWAY_PROVIDER, id: 'claude-x', variant: 'high' });
  assert.deepEqual(modelRef('openrouter/a/b'), { providerID: 'openrouter', id: 'a/b' });
});

// --- A review ------------------------------------------------------------------------------

/** What OpenCode answers when nothing is from the clone (/work). */
const CLEAN = {
  'GET /api/config': [{ type: 'document', path: '/home/jane/.config/opencode/opencode.json', info: { compaction: { keep: { tokens: 9 } } } }, { type: 'document', info: REVIEW_CONFIG }],
  'GET /api/plugin': { data: [{ id: CROW_PLUGIN_ID, source: { path: '/plugin' }, state: { status: 'active' } }, { id: 'openai' }] },
  'GET /api/skill': { data: [{ id: 'report', path: 'skill://report/SKILL.md' }, { id: 'mine', path: '/home/jane/.claude/skills/mine/SKILL.md' }] },
  [`GET /api/experimental/session/${ROOT}/context/raw`]: { data: { parts: [{ ref: { kind: 'instruction', name: BRIEF_ENTRY } }, { ref: { kind: 'instruction', name: '/workshop/AGENTS.md' } }] } },
};
const review = (on = {}, options = {}) => rig({ options: { reviewIsolation: true, ...options }, on: { ...CLEAN, ...on } });

test('a review checks what OpenCode loaded before its session exists, and its instructions before any message', async () => {
  const r = await review().load();
  const order = r.asked.map((a) => `${a.method} ${a.path}`);
  for (const path of ['config', 'skill']) assert.ok(order.indexOf(`GET /api/${path}`) < order.indexOf('POST /api/session'), path);
  assert.ok(order.at(-2).endsWith('/context/raw') || order.at(-1).endsWith('/context/raw'), order.join());
  assert.equal(r.of('session.started').length, 1);
  assert.equal(r.bridge.reviewIsolation, true);
  const config = JSON.parse(r.spawns[0].env.OPENCODE_CONFIG_CONTENT);
  assert.deepEqual([config.compaction, config.formatter], [{ keep: { tokens: 0 }, background: false }, false]);
  // Any other session asks none of it, and keeps the user's settings.
  const work = await rig().load();
  assert.equal(work.did('GET', /config|skill|raw/).length, 0);
  assert.equal(JSON.parse(work.spawns[0].env.OPENCODE_CONFIG_CONTENT).compaction, undefined);
});

test('a review is refused when anything is from the clone, or when OpenCode\'s answer can\'t show it', async () => {
  const raw = `GET /api/experimental/session/${ROOT}/context/raw`;
  const doc = (info) => [...CLEAN['GET /api/config'], { type: 'document', info }];
  for (const [on, says] of [
    [{ 'GET /api/config': [...CLEAN['GET /api/config'], { type: 'directory', path: '/work/.opencode' }] }, /loaded a config \(\/work\/.opencode\)/],
    [{ 'GET /api/plugin': { data: [...CLEAN['GET /api/plugin'].data, { source: { path: '/work/p' }, state: { status: 'failed' } }] } }, /a plugin \(\/work\/p\)/],
    [{ 'GET /api/skill': { data: [{ id: 's', path: '/work/skills/s/SKILL.md' }] } }, /a skill .*names a relative path/],
    [{ [raw]: { data: { parts: [...CLEAN[raw].data.parts, { ref: { kind: 'instruction', name: '/work/AGENTS.md' } }] } } }, /instructions from the pull request's own files: \/work\/AGENTS.md/],
    // It doesn't answer, or answers something else.
    [{ 'GET /api/config': new OpencodeServerError('http', 'gone', { status: 404 }) }, /didn't say which config it loaded \(gone\)/],
    [{ 'GET /api/config': { data: null } }, /can't read which config/], [{ 'GET /api/skill': { data: ['s'] } }, /can't read which skills/],
    [{ [raw]: new OpencodeServerError('http', 'gone', { status: 404 }) }, /didn't say which instruction files/],
    [{ [raw]: { data: {} } }, /can't read which instruction files/], [{ [raw]: { data: { parts: [{ title: 'x' }] } } }, /can't read which instruction files/],
    // Managed settings that would keep the nested instructions, or run the project's formatter.
    [{ 'GET /api/config': doc({ compaction: { keep: { tokens: 5000 } } }) }, /settings Crow gives a review/], [{ 'GET /api/config': doc({ formatter: true }) }, /settings Crow gives a review/],
    [{ 'GET /api/config': doc({ compaction: { background: true } }) }, /settings Crow gives a review/], [{ 'GET /api/config': [] }, /settings Crow gives a review/],
  ]) {
    const r = review(on);
    await assert.rejects(r.load(), (e) => /^Error: Crow won't run this review: /.test(String(e)) && says.test(e.message), String(says));
    assert.equal(r.server.retired, 'failed');
    assert.equal(r.of('session.started').length, 0);
    assert.equal(r.prompts().length, 0);
  }
});

test('a review checks again each time it loads: after a force stop, one that lets the clone in runs nothing', async () => {
  const r = await review().load();
  await r.say('review it');
  r.begin();
  r.bridge.forceStop();
  await settle();
  r.on['GET /api/skill'] = { data: [{ id: 's', path: '/work/s/SKILL.md' }] };
  await r.say('go on');
  await settle(30);
  assert.equal(r.servers.length, 2);
  assert.equal(r.prompts().length, 1, 'only the first message was ever sent');
  assert.match(r.of('turn.completed').at(-1).error?.message || JSON.stringify(r.of('turn.completed').at(-1)), /won't run this review/);
});

test('the choice to run without asking reaches a running session, its subagents, and comes back off', async () => {
  const r = await rig({ options: { permissionMode: 'auto' } }).load();
  assert.equal(r.bridge.permissionMode, 'default');
  r.bridge.setOptions({ run_without_asking: true });
  assert.equal(r.bridge.permissionMode, 'default', 'the choice alone changes no mode');
  r.bridge.setOptions({ permission_mode: 'auto' });
  await settle();
  assert.deepEqual(r.did('PATCH', /./).at(-1).body.permissions, opencodeRules({ mode: 'auto' }));
  r.bridge.setOptions({ run_without_asking: false });
  await settle();
  assert.equal(r.bridge.permissionMode, 'default');
  assert.deepEqual(r.did('PATCH', /./).at(-1).body.permissions, opencodeRules({ mode: 'default' }));
});

// --- A model OpenCode hosts, which nobody chose -----------------------------------------

const HOSTED = { providerID: 'opencode', id: 'big-pickle' };
const CLAUDE = { providerID: 'anthropic', id: 'claude-x' };
const CONNECTED = [{ type: 'credential' }];
/** A config that names a model, as OpenCode 2.6.7 answers it: taken apart, with `model` for the id, never the file's own text. */
const naming = (providerID, model, variant) => ({ model: { providerID, model, ...(variant ? { variant } : {}) } });
/** What a signed-out OpenCode answers: its hosted model is the default, whatever the user's config names. */
const signedOut = ({ connections = [], config = naming('anthropic', 'claude-x') } = {}) => ({
  'GET /api/model/default': { data: HOSTED },
  'GET /api/integration': { data: [{ id: 'anthropic', connections: [] }, { id: 'opencode', connections }] },
  'GET /api/config': [{ type: 'document', path: '/home/jane/.config/opencode/opencode.json', info: config }, { type: 'document', info: {} }],
});
const said = (r) => r.of('notice').filter((n) => n.code === 'hosted_model');
/** Every model Crow gave OpenCode for the session. */
const givenModels = (r) => [...r.did('POST', /^\/api\/session$/).map((a) => a.body.model), ...r.did('POST', /\/model$/).map((a) => a.body.model)].filter(Boolean);
/** `text` was refused: nothing went out, its turn failed with the reason, and the session lives. */
async function refusedMessage(r, text = 'fix the bug') {
  const sent = r.prompts().length;
  await r.say(text);
  assert.equal(r.prompts().length, sent, 'it was sent');
  assert.deepEqual(r.fatal, []);
  const turn = r.of('turn.completed').at(-1);
  assert.equal(turn.status, 'failed');
  assert.equal(turn.failure.code, 'hosted_model');
  assert.equal(turn.failure.class, 'permission_error');
  // What was typed stays, on the turn that failed.
  const row = r.rows().find((i) => i.kind === 'user_message' && i.turn_id === turn.turn_id);
  assert.equal(row.text, text);
  return turn.failure.message;
}

test('nothing is sent to a model OpenCode hosts that nobody chose, however the session came to it', async () => {
  const stored = (model) => ({ options: { resume: ROOT }, session: { model } });
  for (const [what, o] of Object.entries({
    'a new session': {},
    'a job or Manager that asks nothing': { options: { permissionMode: 'auto', runWithoutAsking: true } },
    'a resume of one that ran there before': stored(HOSTED),
    'a resume of one that ran on the user\'s provider': stored(CLAUDE),
  })) {
    const r = await rig({ on: signedOut(), ...o }).load();
    // Said before anything is typed, once.
    assert.equal(said(r).length, 1, what);
    assert.equal(said(r)[0].level, 'error');
    assert.deepEqual(said(r)[0].data, { model: 'opencode/big-pickle' });
    const reason = await refusedMessage(r);
    assert.equal(reason, said(r)[0].text);
    assert.match(reason, /No model was chosen for this session, so OpenCode would run it on opencode\/big-pickle, a model it hosts\..*Crow sends nothing/);
    // Both ways out, as commands to run.
    assert.ok(reason.includes('OPENCODE_DB="$HOME/.local/share/crow/opencode/crow.db" XDG_DATA_HOME="$HOME/.local/share/crow/opencode/data" '), reason);
    assert.match(reason, /auth login --standalone` in a terminal on the machine running crowd \(Settings → Integrations → OpenCode/);
    assert.ok(reason.includes(`crow set-agent-options --session ${SESSION_ID} --model provider/model`), reason);
    assert.deepEqual(givenModels(r), [], `${what}: OpenCode was given the hosted model`);
    await refusedMessage(r, 'and again');
    assert.equal(said(r).length, 1, what);
  }
});

test('a review is refused the same way', async () => {
  const clean = CLEAN['GET /api/config'];
  const r = await review({ ...signedOut(), 'GET /api/config': clean }).load();
  await refusedMessage(r, 'review it');
});

test('signing in is a way out: the next message asks a new server, and runs on the provider signed in to', async () => {
  for (const options of [{}, { resume: ROOT }]) {
    const r = await rig({ on: signedOut(), options, session: { model: HOSTED } }).load();
    await refusedMessage(r);
    // The server that didn't know the sign-in is gone.
    assert.equal(r.servers.length, 1);
    assert.equal(r.server.retired, 'refused');
    Object.assign(r.on, { 'GET /api/model/default': { data: CLAUDE }, 'GET /api/integration': { data: [{ id: 'anthropic', connections: CONNECTED }] } });
    await r.say('fix the bug');
    assert.equal(r.servers.length, 2);
    assert.deepEqual(r.prompts(), ['fix the bug']);
    assert.deepEqual(givenModels(r).at(-1), CLAUDE);
    r.begin();
    await r.end();
    assert.equal(r.of('turn.completed').at(-1).status, 'completed');
  }
  // To OpenCode itself: then its models are the user's own.
  const r = await rig({ on: signedOut() }).load();
  await refusedMessage(r);
  Object.assign(r.on, signedOut({ connections: CONNECTED }));
  await r.say('fix the bug');
  assert.deepEqual(r.prompts(), ['fix the bug']);
  assert.deepEqual(givenModels(r), [HOSTED]);
});

test('choosing a model is a way out, a hosted one too; taking the choice back refuses again', async () => {
  for (const model of ['anthropic/claude-x', 'opencode/big-pickle']) {
    const r = await rig({ on: signedOut() }).load();
    await refusedMessage(r);
    r.bridge.setOptions({ model });
    await r.say('fix the bug');
    assert.deepEqual(r.prompts(), ['fix the bug'], model);
    const [providerID, id] = model.split('/');
    assert.deepEqual(givenModels(r), [{ providerID, id }]);
    r.begin();
    await r.end();
    r.bridge.setOptions({ model: null });
    await settle();
    await refusedMessage(r, 'more');
    assert.deepEqual(givenModels(r), [{ providerID, id }], 'the hosted default was given to OpenCode');
  }
});

test('a hosted model somebody chose, and any other default, runs signed out', async () => {
  const key = 'sk-citadel-TESTTESTTEST';
  for (const [what, o] of Object.entries({
    'the user\'s OpenCode account': { on: signedOut({ connections: CONNECTED }) },
    'an OpenCode key in the environment': { on: signedOut({ connections: [{ type: 'env', name: 'OPENCODE_API_KEY' }] }) },
    'an OpenCode key in their config': { on: signedOut({ config: { providers: { opencode: { settings: { apiKey: key } } } } }) },
    'the model in their config': { on: signedOut({ config: naming('opencode', 'big-pickle') }) },
    'a variant of it in their config': { on: signedOut({ config: naming('opencode', 'big-pickle', 'high') }) },
    'the model in Crow': { on: signedOut(), options: { model: 'opencode/big-pickle' } },
    // What the host check calls signed out: it can't see a key in the user's config.
    'another provider\'s default': { on: { 'GET /api/integration': { data: [{ id: 'mock', connections: [] }] } } },
  })) {
    const r = await rig(o).load();
    await r.say('go');
    assert.deepEqual(r.prompts(), ['go'], what);
    assert.equal(said(r).length, 0, what);
    assert.ok(!r.logs.join('\n').includes(key));
  }
  // Neither of the last two needs asking, nor does a gateway.
  const gateway = await rig({ on: signedOut(), options: { gateway: { base_url: 'https://corveil.example.test' }, model: 'claude-x' }, env: { [GATEWAY_KEY_ENV]: 'sk-citadel-TESTTESTTEST' } }).load();
  const own = await rig().load();
  for (const r of [gateway, own]) {
    await r.say('go');
    assert.deepEqual(r.prompts(), ['go']);
    assert.equal(r.did('GET', /integration|config/).length, 0);
  }
});

test('a config that names another hosted model, and a sign-in that must be renewed, choose nothing', async () => {
  for (const on of [
    signedOut({ config: naming('opencode', 'other') }),
    signedOut({ connections: [{ type: 'credential', status: { status: 'needs_auth' } }] }),
    // A later entry replaces the choice.
    { ...signedOut(), 'GET /api/config': [{ info: naming('opencode', 'big-pickle') }, { info: naming('anthropic', 'claude-x') }] },
  ]) await refusedMessage(await rig({ on }).load());
});

test('a key or sign-in of OpenCode\'s own that must be renewed is named in the reason, and the model isn\'t called free', async () => {
  const status = { status: 'needs_auth' };
  for (const [connection, says] of [
    [{ type: 'env', name: 'OPENCODE_API_KEY', status }, /OpenCode has a key for its own provider \(OPENCODE_API_KEY\), but says it must be renewed/],
    [{ type: 'credential', status }, /OpenCode has a sign-in to its own provider, but says it must be renewed/],
  ]) {
    // With such a key its default can be a paid model.
    const on = { ...signedOut({ connections: [connection] }), 'GET /api/model/default': { data: { providerID: 'opencode', id: 'claude-x' } } };
    const reason = await refusedMessage(await rig({ on }).load());
    assert.match(reason, says);
    assert.match(reason, /would run it on opencode\/claude-x, a model it hosts\./);
    assert.doesNotMatch(reason, /free/);
  }
  assert.doesNotMatch(await refusedMessage(await rig({ on: signedOut() }).load()), /renewed/);
});

test('when OpenCode can\'t say whether somebody chose it, the message is refused too, and the next one asks again', async () => {
  for (const [broken, says] of [
    [{ 'GET /api/integration': new Error('it is starting') }, /couldn't tell whether anybody chose that \(it is starting\)/],
    [{ 'GET /api/config': new Error('no such call') }, /couldn't tell whether anybody chose that \(no such call\)/],
    [{ 'GET /api/integration': { odd: true } }, /couldn't tell .*in a shape Crow doesn't know/],
  ]) {
    const r = await rig({ on: { ...signedOut(), ...broken } }).load();
    const reason = await refusedMessage(r);
    assert.match(reason, says);
    assert.match(reason, /Sending your message again asks OpenCode again/);
    Object.assign(r.on, signedOut({ connections: CONNECTED }));
    await r.say('fix the bug');
    assert.deepEqual(r.prompts(), ['fix the bug']);
  }
  // One that shows it is enough.
  const r = await rig({ on: { ...signedOut({ config: naming('opencode', 'big-pickle') }), 'GET /api/integration': new Error('no') } }).load();
  await r.say('go');
  assert.deepEqual(r.prompts(), ['go']);
});

test('with no default named, a session stays on its own model or is refused', async () => {
  const none = { ...signedOut(), 'GET /api/model/default': { data: null } };
  assert.match(await refusedMessage(await rig({ on: none }).load()), /named no model this session would run on/);
  await refusedMessage(await rig({ on: none, options: { resume: ROOT }, session: { model: HOSTED } }).load());
  const own = await rig({ on: none, options: { resume: ROOT }, session: { model: CLAUDE } }).load();
  await own.say('go');
  assert.deepEqual(own.prompts(), ['go']);
});

test('messages waiting behind a refused one are refused with it, on one server', async () => {
  const answers = [];
  const r = rig({ on: { ...signedOut(), 'GET /api/integration': () => new Promise((resolve) => { answers.push(resolve); }) } });
  await r.load();
  await r.say('one');
  await r.say('two');
  assert.equal(r.of('turn.completed').length, 0);
  for (const answer of answers) answer(signedOut()['GET /api/integration']);
  await settle(20);
  assert.deepEqual(r.of('turn.completed').map((t) => [t.status, t.failure.code]), [['failed', 'hosted_model'], ['failed', 'hosted_model']]);
  assert.deepEqual(r.rows().filter((i) => i.kind === 'user_message').map((i) => i.text).sort(), ['one', 'two']);
  assert.equal(r.servers.length, 1);
  assert.deepEqual(r.prompts(), []);
  assert.equal(r.bridge.waitingMessages, 0);
});

test('a choice made while Crow asks counts, and a force stop meanwhile is no refusal', async () => {
  const held = async () => {
    const answers = [];
    const r = rig({ on: { ...signedOut(), 'GET /api/integration': () => new Promise((resolve) => { answers.push(resolve); }) } });
    await r.load();
    await r.say('one');
    return { r, answer: () => { for (const a of answers.splice(0)) a(signedOut({ connections: CONNECTED })['GET /api/integration']); } };
  };
  const chose = await held();
  chose.r.bridge.setOptions({ model: 'anthropic/claude-x' });
  chose.answer();
  await settle(20);
  assert.deepEqual(chose.r.prompts(), ['one']);
  assert.deepEqual(givenModels(chose.r), [CLAUDE]);

  const stopped = await held();
  await stopped.r.say('two');
  stopped.r.bridge.forceStop();
  Object.assign(stopped.r.on, signedOut({ connections: CONNECTED }));
  await settle(20);
  assert.match(stopped.r.of('turn.completed')[0].failure.message, /force stopped/);
  assert.deepEqual(stopped.r.prompts(), ['two'], 'what waited runs on the next server');
});

test('a refusal doesn\'t end the server while work of an earlier turn runs on it', async () => {
  const r = await running({ on: signedOut(), options: { model: 'anthropic/claude-x' } });
  r.call('c1', 'shell', { command: 'sleep 9', background: true });
  r.server.emit('session.tool.success', { assistantMessageID: 'msg_a', id: 'c1', content: [], metadata: { status: 'running', shellID: 'sh_1' } });
  await r.end();
  assert.equal(r.bridge.translator.liveTasks.length, 1);
  r.bridge.setOptions({ model: null });
  await settle();
  await refusedMessage(r, 'more');
  assert.equal(r.server.retired, null);
  assert.deepEqual(givenModels(r), [CLAUDE], 'a turn the work wakes would run on the hosted model');
});

// --- Loading and resuming -----------------------------------------------------------------

test('a new session has the mode\'s rules and agent, and the brief before any message', async () => {
  const r = await rig({ options: { permissionMode: 'plan', excludeEnv: ['MINE'], skillsPlugin: '/skills', mcpServers: { a: { command: 'x', args: ['1'], env: { K: 'v' } } } } }).load();
  const { body } = r.did('POST', /^\/api\/session$/)[0];
  assert.equal(body.agent, 'plan');
  assert.deepEqual(body.permissions, opencodeRules({ mode: 'plan' }));
  assert.deepEqual(r.did('PUT', /instructions/).map((a) => [a.path, a.body]), [[`/api/experimental/session/${ROOT}/instructions/entries/${BRIEF_ENTRY}`, { value: OPENCODE_BRIEF }]]);
  const config = JSON.parse(r.spawns[0].env.OPENCODE_CONFIG_CONTENT);
  assert.deepEqual(config.plugins, ['/plugin']);
  assert.deepEqual(config.skills, ['/skills/skills']);
  assert.deepEqual(config.mcp, { servers: { a: { type: 'local', command: ['x', '1'], environment: { K: 'v' } } } });
  assert.equal(config.autoupdate, false);
  assert.deepEqual(r.of('session.started')[0].capabilities, CAPABILITIES.opencode);
  assert.equal(r.of('session.started')[0].permission_mode, 'plan');
});

test('a resume takes the session up by id, empties its inbox, and sends nothing', async () => {
  const r = await rig({ options: { resume: ROOT }, on: { [`GET /api/session/${ROOT}/inbox`]: { data: [{ id: 'msg_old' }, { id: 'msg_older' }] } } }).load();
  assert.equal(r.did('POST', /^\/api\/session$/).length, 0);
  assert.deepEqual(r.did('DELETE', /inbox/).map((a) => a.path.split('/').pop()), ['msg_old', 'msg_older']);
  assert.deepEqual(r.did('PATCH', /./)[0].body.permissions, opencodeRules());
  assert.equal(r.prompts().length, 0);
  assert.equal(r.bridge.conversationId, ROOT);
});

test('a resume that can\'t find the conversation, or finds another folder\'s, fails: it never starts a new one', async () => {
  const missing = rig({ options: { resume: 'ses_x' }, on: { 'GET /api/session/ses_x': new OpencodeServerError('http', 'nope', { status: 404 }) } });
  await assert.rejects(missing.load(), /couldn't resume conversation ses_x: it isn't in Crow's OpenCode database/);
  assert.equal(missing.server.retired, 'failed');
  const other = rig({ options: { resume: ROOT }, session: { location: { directory: '/elsewhere' } } });
  await assert.rejects(other.load(), /belongs to \/elsewhere, not \/work/);
  for (const r of [missing, other]) assert.equal(r.did('POST', /^\/api\/session$/).length, 0);
});

test('a load that hangs gives up, and the next one waits for the old server to exit', async () => {
  const on = { 'GET /api/agent': new Promise(() => {}) };
  const r = rig({ on });
  const first = r.bridge.load();
  first.catch(() => {});
  await settle();
  r.server.exitOnRetire = false;
  r.clock.advance(60_000);
  await assert.rejects(first, /didn't load the conversation/);
  delete on['GET /api/agent'];
  const second = r.bridge.load();
  await settle();
  assert.equal(r.servers.length, 1);
  r.servers[0].exit();
  await second;
  assert.equal(r.servers.length, 2);
});

test('a server that won\'t exit holds the next load for a bounded time', async () => {
  const r = await running();
  r.server.exitOnRetire = false;
  r.bridge.forceStop();
  await r.say('again');
  assert.equal(r.servers.length, 1);
  r.clock.advance(RETIRED_EXIT_WAIT_MS);
  await settle(20);
  assert.equal(r.servers.length, 2);
  assert.deepEqual(r.prompts(), ['go', 'again']);
});

// --- Turns -----------------------------------------------------------------------------------

test('a bad message is refused, and one sent twice runs once', async () => {
  const r = await rig().load();
  assert.match(r.bridge.handle({ op: 'message', command_id: 'x', text: 'a' }), /UUID/);
  assert.match(r.bridge.handle({ op: 'message', command_id: uuid(1), text: 'a', mode: 'later' }), /mode/);
  assert.ok(r.bridge.handle({ op: 'message', command_id: uuid(2), text: '' }));
  await r.say('once');
  assert.equal(r.bridge.handle({ op: 'message', command_id: uuid(1), text: 'once' }), null);
  await settle();
  assert.deepEqual(r.prompts(), ['once']);
  assert.match(r.bridge.handle({ op: 'nope' }), /unknown op/);
});

test('messages sent while a turn runs wait their turn, in order, and an image goes as a file', async () => {
  const r = await running();
  await r.say('second', { mode: 'queue' });
  await r.say('third');
  assert.equal(r.bridge.waitingMessages, 2);
  await r.end();
  assert.deepEqual(r.prompts(), ['go', 'second']);
  r.begin();
  await r.end();
  assert.deepEqual(r.prompts(), ['go', 'second', 'third']);
  r.begin();
  await r.end();
  r.bridge.handle({ op: 'message', command_id: uuid(9), content: [{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'AAAA' } }] });
  await settle();
  assert.deepEqual(r.did('POST', /\/prompt$/).at(-1).body.files, [{ uri: 'data:image/png;base64,AAAA', name: 'image-1.png' }]);
});

test('a prompt OpenCode refuses fails its own turn, and the next message runs', async () => {
  const on = { [`POST /api/session/${ROOT}/prompt`]: new OpencodeServerError('http', 'too large', { status: 413 }) };
  const r = await rig({ on }).load();
  await r.say('a');
  assert.equal(r.of('turn.completed')[0].failure.message, 'too large');
  delete on[`POST /api/session/${ROOT}/prompt`];
  await r.say('b');
  r.begin();
  await r.end();
  assert.equal(r.of('turn.completed')[1].status, 'completed');
});

test('a prompt OpenCode took and lost is noticed; one still in its inbox is waited for', async () => {
  let inbox = [];
  const r = await rig({ on: { [`GET /api/session/${ROOT}/inbox`]: () => ({ data: inbox }) } }).load();
  await r.say('a');
  inbox = [{ id: r.did('POST', /\/prompt$/)[0].body.id }];
  r.clock.advance(DELIVERY_CHECK_MS);
  await settle();
  assert.equal(r.of('turn.completed').length, 0);
  inbox = [];
  r.clock.advance(DELIVERY_CHECK_MS);
  await settle();
  assert.match(r.of('turn.completed')[0].failure.message, /didn't run it/);
  assert.equal(r.clock.pendingTimers, 0);
});

test('a steer the turn ended without is taken back and runs as the next turn, before what was queued after it', async () => {
  const r = await running();
  await r.say('steer', { mode: 'steer' });
  await r.say('later', { mode: 'queue' });
  const native = r.did('POST', /\/prompt$/)[1].body.id;
  await r.end();
  assert.deepEqual(r.did('DELETE', /inbox/).map((a) => a.path), [`/api/session/${ROOT}/inbox/${native}`]);
  assert.deepEqual(r.prompts(), ['go', 'steer', 'steer']);
  assert.notEqual(r.did('POST', /\/prompt$/)[2].body.id, native, 'a name OpenCode has seen would run nothing');
  r.begin();
  assert.equal(r.of('turn.started').at(-1).turn_id, `turn:opencode:${uuid(2)}`);
  await r.end();
  assert.equal(r.prompts().at(-1), 'later');
});

test('a steer OpenCode took just as the turn ended runs once, there', async () => {
  const r = await running({ on: {} });
  await r.say('steer', { mode: 'steer' });
  const native = r.did('POST', /\/prompt$/)[1].body.id;
  r.on[`DELETE /api/session/${ROOT}/inbox/${native}`] = new OpencodeServerError('http', 'gone', { status: 404 });
  await r.end();
  assert.deepEqual(r.prompts(), ['go', 'steer']);
  r.begin();
  await r.end();
  assert.deepEqual(r.of('turn.completed').map((t) => t.status), ['completed', 'completed']);
  assert.deepEqual(r.prompts(), ['go', 'steer']);
});

test('a steer OpenCode refuses runs as the next turn; one sent while the turn is being stopped waits', async () => {
  const r = await running();
  const at = `POST /api/session/${ROOT}/prompt`;
  r.on[at] = new OpencodeServerError('http', 'busy', { status: 409 });
  await r.say('steer', { mode: 'steer' });
  delete r.on[at];
  r.bridge.handle({ op: 'interrupt' });
  await r.say('after', { mode: 'steer' });
  assert.equal(r.prompts().length, 2);
  await r.end('interrupted', { reason: 'user' });
  assert.equal(r.prompts().at(-1), 'steer');
  r.begin();
  await r.end();
  assert.equal(r.prompts().at(-1), 'after');
});

test('a steer that fails after its turn ended runs as the next turn, not lost', async () => {
  const r = await running();
  const at = `POST /api/session/${ROOT}/prompt`;
  let refuse;
  r.on[at] = new Promise((resolve) => { refuse = () => resolve(new OpencodeServerError('http', 'busy', { status: 409 })); });
  await r.say('steer', { mode: 'steer' });
  const { id } = r.did('POST', /\/prompt$/)[1].body;
  r.on[`DELETE /api/session/${ROOT}/inbox/${id}`] = new OpencodeServerError('http', 'gone', { status: 404 });
  await r.end();
  delete r.on[at];
  refuse();
  await settle(20);
  assert.deepEqual(r.prompts(), ['go', 'steer', 'steer']);
  r.begin();
  await r.end();
  assert.equal(r.clock.pendingTimers, 0);
});

test('a message whose answer never came is taken back before it runs again, and one OpenCode read is never sent twice', async () => {
  const timeout = new OpencodeServerError('timeout', 'no answer');
  const at = `POST /api/session/${ROOT}/prompt`;
  // OpenCode still holds the steer: taken back, then the next turn.
  let r = await running({ on: {} });
  r.on[at] = timeout;
  await r.say('steer', { mode: 'steer' });
  delete r.on[at];
  assert.equal(r.did('DELETE', /inbox/).length, 1);
  await r.end();
  assert.deepEqual(r.prompts(), ['go', 'steer', 'steer']);

  // It read the steer, and the event crossed the answer that failed.
  r = await running({ on: { [`DELETE /api/session/${ROOT}/inbox/x`]: null } });
  const gone = () => { const { id } = r.did('POST', /\/prompt$/).at(-1).body; r.on[`DELETE /api/session/${ROOT}/inbox/${id}`] = new OpencodeServerError('http', 'gone', { status: 404 }); return timeout; };
  r.on[at] = gone;
  await r.say('steer', { mode: 'steer' });
  r.deliver();
  r.clock.advance(DELIVERY_GRACE_MS);
  await settle();
  await r.end();
  assert.deepEqual(r.prompts(), ['go', 'steer']);

  // The same for a turn's first message: it isn't said to have failed and then run.
  r = await rig({ on: {} }).load();
  r.on[at] = gone;
  await r.say('go');
  r.begin();
  r.clock.advance(DELIVERY_GRACE_MS);
  await settle();
  await r.end();
  assert.deepEqual(r.of('turn.completed').map((t) => t.status), ['completed']);
  // One that never got there fails once.
  await r.say('lost');
  r.clock.advance(DELIVERY_GRACE_MS);
  await settle();
  assert.equal(r.of('turn.completed').at(-1).status, 'failed');

  // OpenCode answers nothing at all: the message waits, and its delivery opens the turn.
  r = await rig({ on: {} }).load();
  r.on[at] = () => { const { id } = r.did('POST', /\/prompt$/).at(-1).body; r.on[`DELETE /api/session/${ROOT}/inbox/${id}`] = timeout; return timeout; };
  await r.say('go');
  assert.equal(r.of('turn.completed').length, 0);
  r.begin();
  await r.end();
  assert.deepEqual(r.of('turn.completed').map((t) => t.status), ['completed']);
  assert.deepEqual(r.prompts(), ['go']);
  assert.equal(r.clock.pendingTimers, 0);
});

test('an interrupt ends the turn; before the turn exists it waits for it; one with no end offers Force stop', async () => {
  const r = await rig().load();
  await r.say('go');
  r.bridge.handle({ op: 'interrupt' });
  assert.equal(r.did('POST', /\/interrupt$/).length, 0);
  r.begin();
  assert.equal(r.did('POST', /\/interrupt$/).length, 1);
  r.clock.advance(10_000);
  assert.match(r.of('notice').at(-1).text, /Force stop/);
  await r.end('interrupted', { reason: 'user' });
  assert.equal(r.of('turn.completed')[0].status, 'interrupted');
  assert.equal(r.clock.pendingTimers, 0);
});

test('a change of mode, model and effort waits for the turn to end, and is in place before the next message', async () => {
  const r = await running();
  r.bridge.setOptions({ permission_mode: 'acceptEdits', model: 'mock/m2', effort: 'high' });
  await settle();
  assert.equal(r.did('PATCH', /./).length, 0);
  await r.end();
  assert.deepEqual(r.did('PATCH', /./)[0].body.permissions, opencodeRules({ mode: 'acceptEdits' }));
  assert.deepEqual(r.did('POST', /\/model$/)[0].body, { model: { providerID: 'mock', id: 'm2', variant: 'high' } });
  r.bridge.setOptions({ permission_mode: 'plan', model: null, effort: null });
  await r.say('next');
  assert.equal(r.did('POST', /\/agent$/)[0].body.agent, 'plan');
  assert.deepEqual(r.did('POST', /\/model$/)[1].body, { model: { providerID: 'mock', id: 'm1' } });
  assert.ok(r.asked.findIndex((a) => a.path.endsWith('/agent')) < r.asked.findLastIndex((a) => a.path.endsWith('/prompt')));
  assert.deepEqual(await r.bridge.optionsInEffect(), { model: 'mock/m1', effort: null });
});

test('a turn never starts with older rules: when OpenCode refuses the new ones, the message fails', async () => {
  const r = await rig().load();
  r.on[`PATCH /api/session/${ROOT}`] = new OpencodeServerError('http', 'locked', { status: 500 });
  r.bridge.setOptions({ permission_mode: 'dontAsk' });
  await settle();
  assert.equal(r.of('notice')[0].code, 'options_failed');
  await r.say('a');
  assert.equal(r.of('turn.completed')[0].status, 'failed');
  assert.equal(r.prompts().length, 0);
  delete r.on[`PATCH /api/session/${ROOT}`];
  await r.say('b');
  assert.deepEqual(r.prompts(), ['b']);
});

// --- The server going ------------------------------------------------------------------------

test('a server that dies mid-turn: the turn is interrupted, what waits is cancelled, and the session ends saying why', async () => {
  const r = await running();
  r.call('c1', 'shell', { command: 'ls' });
  r.ask('per_1');
  await r.say('waiting', { mode: 'queue' });
  await r.say('steering', { mode: 'steer' });
  r.server.crash('OpenCode\'s server exited with code 1: out of memory');
  await settle();
  assert.equal(r.of('turn.completed')[0].status, 'interrupted');
  assert.deepEqual(r.fatal, ['OpenCode\'s server exited with code 1: out of memory']);
  assert.match(r.of('notice').at(-1).text, /out of memory/);
  assert.equal(r.of('request.resolved')[0].status, 'cancelled');
  const rows = r.rows();
  assert.equal(rows.find((x) => x.tool_kind === 'command').status, 'interrupted');
  assert.deepEqual(rows.filter((x) => x.kind === 'user_message').map((x) => x.status), ['completed', 'cancelled', 'cancelled']);
  assert.match(r.bridge.handle({ op: 'message', command_id: uuid(8), text: 'x' }), /stopped unexpectedly/);
  await r.bridge.close();
  assert.equal(r.clock.pendingTimers, 0);
});

test('a force stop interrupts the turn; the next message resumes the session on a new server', async () => {
  const r = await running();
  await r.say('waiting', { mode: 'queue' });
  assert.equal(r.bridge.forceStop(), true);
  await settle(20);
  assert.equal(r.of('turn.completed')[0].status, 'interrupted');
  assert.deepEqual(r.fatal, []);
  assert.equal(r.servers.length, 2);
  assert.equal(r.did('POST', /^\/api\/session$/).length, 1, 'the same session, not a new one');
  assert.deepEqual(r.prompts(), ['go', 'waiting']);
  assert.equal(r.did('POST', /\/prompt$/)[1].server, r.servers[1]);
  assert.equal(r.of('session.started').length, 1);
});

test('closing twice is one close, and it cancels what waits', async () => {
  const r = await running();
  await r.say('waiting', { mode: 'queue' });
  assert.equal(r.bridge.close(), r.bridge.close());
  await r.bridge.close();
  assert.equal(r.of('turn.completed')[0].status, 'interrupted');
  assert.equal(r.rows().at(-1).status, 'cancelled');
  assert.match(r.bridge.handle({ op: 'interrupt' }), /stopping/);
  assert.equal(r.clock.pendingTimers, 0);
});

// --- Requests ---------------------------------------------------------------------------------

test('accepting for the session adds the rule before it answers once, for the subagents too', async () => {
  const r = await running();
  r.call('c1', 'shell', { command: 'ls src' });
  r.server.emit('session.created', { sessionID: 'ses_kid', parentID: ROOT });
  r.call('t1', 'subagent', { agent: 'general', description: 'd', prompt: 'p' });
  r.server.emit('session.tool.progress', { assistantMessageID: 'msg_a', id: 't1', metadata: { sessionID: 'ses_kid' } });
  await settle();
  const before = r.asked.length;
  assert.equal(r.respond(r.ask('per_1'), 'accept_always'), null);
  assert.match(r.respond('request:opencode:per_1', 'accept'), /already being answered/);
  await settle();
  const sent = r.asked.slice(before).map((a) => `${a.method} ${a.path}`);
  assert.deepEqual(sent, [`PATCH /api/session/${ROOT}`, 'PATCH /api/session/ses_kid', `POST /api/session/${ROOT}/permission/per_1/reply`]);
  const rules = r.asked[before].body.permissions;
  assert.equal(decide(rules, 'shell', 'ls src'), 'allow');
  assert.deepEqual(r.asked.at(-1).body, { decision: 'once' });
  assert.equal(r.of('request.resolved')[0].decision, 'accept_for_session');
  assert.match(r.respond('request:opencode:per_1', 'accept'), /no pending request/);
});

/** The session's rules wait at OpenCode until the test lets them through. */
function slowRules(r, path = `/api/session/${ROOT}`) {
  const held = [];
  r.on[`PATCH ${path}`] = () => new Promise((resolve) => { held.push(() => resolve({ data: [] })); });
  return { held, async open() { delete r.on[`PATCH ${path}`]; for (const go of held.splice(0)) go(); await settle(20); } };
}
const heldRules = (r, session = ROOT) => r.did('PATCH', new RegExp(`${session}$`)).at(-1).body.permissions;
const GIT_LOG = { resources: ['git log'], save: ['git log *'] };
/** The running turn starts a subagent, `ses_kid`. */
async function startKid(r) {
  r.server.emit('session.created', { sessionID: 'ses_kid', parentID: ROOT });
  r.call('t1', 'subagent', { agent: 'general', description: 'd', prompt: 'p' });
  r.server.emit('session.tool.progress', { assistantMessageID: 'msg_a', id: 't1', metadata: { sessionID: 'ses_kid' } });
  await settle();
}
/** `ses_kid` starts a subagent of its own, `ses_nested`. */
async function startNested(r) {
  r.server.emit('session.created', { sessionID: 'ses_nested', parentID: 'ses_kid' });
  r.call('t2', 'subagent', { agent: 'general', description: 'd', prompt: 'p' }, 'ses_kid', 'msg_k');
  r.server.emit('session.tool.progress', { sessionID: 'ses_kid', assistantMessageID: 'msg_k', id: 't2', metadata: { sessionID: 'ses_nested' } });
  await settle();
}

test('two grants given together both hold, in the session and its subagents', async () => {
  const r = await running();
  await startKid(r);
  const one = r.ask('per_1');
  const two = r.ask('per_2', 'shell', GIT_LOG);
  const slow = slowRules(r);
  assert.equal(r.respond(one, 'accept_for_session'), null);
  assert.equal(r.respond(two, 'accept_for_session'), null);
  await settle();
  // One change at a time: the second waits for the first's answer.
  assert.equal(slow.held.length, 1);
  await slow.open();
  assert.deepEqual(r.of('request.resolved').map((p) => p.decision), ['accept_for_session', 'accept_for_session']);
  for (const session of [ROOT, 'ses_kid']) for (const command of ['ls src', 'git log -1']) assert.equal(decide(heldRules(r, session), 'shell', command), 'allow', `${session}: ${command}`);
});

test('of two grants, one OpenCode didn\'t take leaves the other', async () => {
  const r = await running();
  const one = r.ask('per_1');
  const two = r.ask('per_2', 'shell', GIT_LOG);
  r.on[`POST /api/session/${ROOT}/permission/per_1/reply`] = new OpencodeServerError('timeout', 'no answer');
  r.respond(one, 'accept_for_session');
  r.respond(two, 'accept_for_session');
  await settle(20);
  assert.equal(decide(heldRules(r), 'shell', 'git log -1'), 'allow');
  assert.equal(decide(heldRules(r), 'shell', 'ls src'), 'ask');
  assert.deepEqual(r.of('request.resolved').map((p) => p.request_id), [two]);
});

test('a grant and a new mode don\'t cross: the rules left hold both', async () => {
  const r = await running();
  await startKid(r);
  await r.end();
  const slow = slowRules(r);
  r.bridge.setOptions({ permission_mode: 'acceptEdits' });
  await settle();
  // A background subagent asks after the turn.
  assert.equal(r.respond(r.ask('per_1', 'shell', { sessionID: 'ses_kid', ...GIT_LOG }), 'accept_for_session'), null);
  await settle();
  assert.equal(slow.held.length, 1);
  await slow.open();
  assert.equal(decide(heldRules(r), 'shell', 'git log -1'), 'allow');
  assert.equal(decide(heldRules(r), 'edit'), 'allow');
});

test('a subagent that starts while a grant is on its way gets the grant', async () => {
  const r = await running();
  const id = r.ask('per_1');
  const slow = slowRules(r);
  r.respond(id, 'accept_for_session');
  await settle();
  await startKid(r);
  await slow.open();
  assert.equal(decide(heldRules(r, 'ses_kid'), 'shell', 'ls src'), 'allow');
});

test('a nested subagent that becomes known while the mode tightens gets the new mode', async () => {
  const r = await running({ options: { permissionMode: 'acceptEdits' } });
  await startKid(r);
  await r.end();
  const slow = slowRules(r, '/api/session/ses_kid');
  r.bridge.setOptions({ permission_mode: 'plan' });
  await settle();
  assert.equal(slow.held.length, 1);
  await startNested(r);
  await slow.open();
  for (const session of [ROOT, 'ses_kid', 'ses_nested']) assert.equal(decide(heldRules(r, session), 'edit'), 'deny', session);
});

/** The mode tightens to plan while a background subagent runs, and the rules for the one that starts meanwhile meet `error`. */
async function nestedMissed(error) {
  const r = await running({ options: { permissionMode: 'acceptEdits' } });
  await startKid(r);
  await r.end();
  const slow = slowRules(r, '/api/session/ses_kid');
  r.bridge.setOptions({ permission_mode: 'plan' });
  await settle();
  r.on['PATCH /api/session/ses_nested'] = error;
  await startNested(r);
  await slow.open();
  return r;
}
const optionsFailed = (r) => r.of('notice').filter((n) => n.code === 'options_failed').length;

test('a new subagent whose rules didn\'t arrive gets them before the next turn, or no turn starts', async () => {
  const lost = new OpencodeServerError('timeout', 'no answer');
  const r = await nestedMissed(lost);
  assert.equal(optionsFailed(r), 1);
  // Still no answer: the message fails, and nothing runs on the older rules.
  const before = r.prompts().length;
  await r.say('next');
  assert.equal(r.prompts().length, before);
  delete r.on['PATCH /api/session/ses_nested'];
  const sent = r.asked.length;
  await r.say('and again');
  const asked = r.asked.slice(sent).map((q) => `${q.method} ${q.path}`);
  assert.ok(asked.indexOf('PATCH /api/session/ses_nested') !== -1 && asked.indexOf('PATCH /api/session/ses_nested') < asked.indexOf(`POST /api/session/${ROOT}/prompt`), asked.join('\n'));
  assert.equal(decide(heldRules(r, 'ses_nested'), 'edit'), 'deny');

  // Choosing the mode again sends them too.
  const s = await nestedMissed(lost);
  delete s.on['PATCH /api/session/ses_nested'];
  const had = s.did('PATCH', /ses_nested$/).length;
  s.bridge.setOptions({ permission_mode: 'plan' });
  await settle();
  assert.equal(s.did('PATCH', /ses_nested$/).length, had + 1);
});

test('a new subagent that is already gone is no failure', async () => {
  const r = await nestedMissed(new OpencodeServerError('http', 'gone', { status: 404 }));
  assert.equal(optionsFailed(r), 0);
  const had = r.did('PATCH', new RegExp(`${ROOT}$`)).length;
  await r.say('next');
  assert.equal(r.did('PATCH', new RegExp(`${ROOT}$`)).length, had);
  assert.equal(r.prompts().at(-1), 'next');
});

test('a subagent that starts while a message waits for its rules has them before the turn', async () => {
  const r = await running({ options: { permissionMode: 'acceptEdits' } });
  await startKid(r);
  await r.end();
  const slow = slowRules(r, '/api/session/ses_kid');
  r.bridge.setOptions({ permission_mode: 'dontAsk' });
  await r.say('next');
  let misses = 0;
  r.on['PATCH /api/session/ses_nested'] = () => { misses += 1; return misses === 1 ? new OpencodeServerError('timeout', 'no answer') : { data: [] }; };
  const before = r.prompts().length;
  await startNested(r);
  await slow.open();
  assert.equal(misses, 2);
  assert.equal(r.prompts().length, before + 1);
  const order = r.asked.map((q) => `${q.method} ${q.path}`);
  assert.ok(order.lastIndexOf('PATCH /api/session/ses_nested') < order.lastIndexOf(`POST /api/session/${ROOT}/prompt`));
  assert.equal(decide(heldRules(r, 'ses_nested'), 'shell'), 'deny');
});

test('one subagent that doesn\'t take a tighter mode doesn\'t keep it from the others', async () => {
  const r = await running({ options: { permissionMode: 'acceptEdits' } });
  await startKid(r);
  await startNested(r);
  await r.end();
  r.on['PATCH /api/session/ses_kid'] = new OpencodeServerError('timeout', 'no answer');
  r.bridge.setOptions({ permission_mode: 'plan' });
  await settle();
  assert.equal(optionsFailed(r), 1);
  assert.equal(decide(heldRules(r, 'ses_nested'), 'edit'), 'deny');
});

test('a grant after a mode change that failed doesn\'t bring the older mode back', async () => {
  const r = await running({ options: { permissionMode: 'acceptEdits' } });
  await startKid(r);
  await r.end();
  r.on['PATCH /api/session/ses_kid'] = new OpencodeServerError('timeout', 'no answer');
  r.bridge.setOptions({ permission_mode: 'plan' });
  await settle();
  delete r.on['PATCH /api/session/ses_kid'];
  assert.equal(r.respond(r.ask('per_1', 'shell', { sessionID: 'ses_kid', ...GIT_LOG }), 'accept_for_session'), null);
  await settle();
  for (const session of [ROOT, 'ses_kid']) {
    assert.equal(decide(heldRules(r, session), 'edit'), 'deny', session);
    assert.equal(decide(heldRules(r, session), 'shell', 'git log -1'), 'allow', session);
  }
});

test('a mode change whose answer never came is undone when the operator goes back', async () => {
  const r = await rig({ options: { permissionMode: 'plan' } }).load();
  // OpenCode may have taken either: the rules, or the rules and the agent.
  for (const lost of [`PATCH /api/session/${ROOT}`, `POST /api/session/${ROOT}/agent`]) {
    r.on[lost] = new OpencodeServerError('timeout', 'no answer');
    r.bridge.setOptions({ permission_mode: 'acceptEdits' });
    await settle();
    delete r.on[lost];
    const before = r.asked.length;
    r.bridge.setOptions({ permission_mode: 'plan' });
    await settle();
    assert.equal(decide(heldRules(r), 'edit'), 'deny', lost);
    assert.ok(r.asked.slice(before).some((q) => `${q.method} ${q.path}` === lost), lost);
    if (lost.endsWith('/agent')) assert.equal(r.did('POST', /\/agent$/).at(-1).body.agent, 'plan');
  }
});

test('a request that ends before its grant is sent grants nothing', async () => {
  const r = await running();
  const one = r.ask('per_1');
  const two = r.ask('per_2', 'shell', GIT_LOG);
  const slow = slowRules(r);
  r.respond(one, 'accept_for_session');
  r.respond(two, 'accept_for_session');
  await settle();
  // OpenCode turned it down with another of the same message.
  r.server.emit('permission.replied', { requestID: 'per_2', reply: 'reject' });
  await slow.open();
  assert.deepEqual(r.of('request.resolved').map((p) => [p.request_id, p.status]), [[two, 'cancelled'], [one, 'resolved']]);
  assert.equal(r.did('POST', /per_2\/reply$/).length, 0);
  assert.equal(decide(heldRules(r), 'shell', 'git log -1'), 'ask');
  assert.equal(decide(heldRules(r), 'shell', 'ls src'), 'allow');
});

test('a grant OpenCode didn\'t take is taken back: declining after it leaves nothing allowed', async () => {
  const r = await running();
  r.call('c1', 'shell', { command: 'ls src' });
  const id = r.ask('per_1');
  const rulesNow = () => r.did('PATCH', new RegExp(`${ROOT}$`)).at(-1).body.permissions;
  r.on[`POST /api/session/${ROOT}/permission/per_1/reply`] = new OpencodeServerError('timeout', 'no answer');
  r.respond(id, 'accept_for_session');
  await settle();
  assert.equal(r.did('PATCH', new RegExp(`${ROOT}$`)).length, 2);
  assert.equal(decide(rulesNow(), 'shell', 'ls src'), 'ask');
  delete r.on[`POST /api/session/${ROOT}/permission/per_1/reply`];
  r.respond(id, 'decline');
  await settle();
  await r.end();
  r.bridge.setOptions({ permission_mode: 'acceptEdits' });
  await settle();
  assert.equal(decide(rulesNow(), 'shell', 'ls src'), 'ask');

  // The rules it couldn't take back at once go before the next message.
  const s = await running();
  s.call('c1', 'shell', { command: 'ls src' });
  let calls = 0;
  s.on[`PATCH /api/session/${ROOT}`] = () => { calls += 1; return calls === 2 ? new OpencodeServerError('timeout', 'no answer') : { data: [] }; };
  s.on[`POST /api/session/${ROOT}/permission/per_1/reply`] = new OpencodeServerError('http', 'gone', { status: 404 });
  s.respond(s.ask('per_1'), 'accept_for_session');
  await settle();
  await s.end();
  await s.say('next');
  assert.equal(decide(s.did('PATCH', new RegExp(`${ROOT}$`)).at(-1).body.permissions, 'shell', 'ls src'), 'ask');
});

test('a decline of a question too long for a URL is refused, and can be given again shorter', async () => {
  const r = await running();
  r.server.emit('form.created', { form: { id: 'frm_1', sessionID: ROOT, mode: 'form', title: 'Q', fields: [{ key: 'a', type: 'string', title: 'Which?' }], metadata: { kind: 'question' } } });
  const [id] = r.bridge.pendingRequestIds;
  const refused = r.respond(id, 'decline', { feedback: 'é'.repeat(3000) });
  assert.match(String(refused), /too long/);
  assert.equal(r.respond(id, 'decline'), null);
});

test('a decline carries the operator\'s words, else Crow\'s; cancel says nothing, and ends the turn', async () => {
  const r = await running();
  r.call('c1', 'shell', { command: 'rm x' });
  r.respond(r.ask('per_1'), 'decline', { feedback: '  use the trash  ' });
  r.respond(r.ask('per_2'), 'decline');
  await settle();
  r.respond(r.ask('per_3'), 'cancel');
  await settle();
  assert.deepEqual(r.did('POST', /reply$/).map((a) => a.body), [{ decision: 'reject', message: 'use the trash' }, { decision: 'reject', message: DECLINE_MESSAGE }, { decision: 'reject' }]);
  assert.equal(r.of('request.resolved')[0].feedback, 'use the trash');
  r.clock.advance(10_000);
  assert.match(r.of('notice').at(-1).text, /Force stop/);
});

test('an answer OpenCode didn\'t take can be given again; a request it no longer has is cancelled', async () => {
  const r = await running();
  r.call('c1', 'shell', { command: 'ls' });
  const id = r.ask('per_1');
  const at = `POST /api/session/${ROOT}/permission/per_1/reply`;
  r.on[at] = new OpencodeServerError('timeout', 'no answer');
  r.respond(id, 'accept');
  await settle();
  assert.equal(r.of('notice').at(-1).code, 'respond_failed');
  assert.equal(r.bridge.pendingCount, 1);
  r.on[at] = new OpencodeServerError('http', 'gone', { status: 404 });
  assert.equal(r.respond(id, 'accept'), null);
  await settle();
  assert.equal(r.of('request.resolved')[0].status, 'cancelled');
  assert.equal(r.bridge.pendingCount, 0);
});

test('a request ends unanswered when OpenCode settles it or its turn ends, and an unknown decision is refused', async () => {
  const r = await running();
  r.call('c1', 'shell', { command: 'ls' });
  const one = r.ask('per_1');
  assert.match(r.respond(one, 'yes'), /decision must be one of/);
  r.server.emit('permission.replied', { requestID: 'per_1' });
  r.ask('per_2', 'shell', { save: [] });
  assert.match(r.respond('request:opencode:per_2', 'accept_for_session'), /not offered/);
  await r.end();
  assert.deepEqual(r.of('request.resolved').map((q) => q.status), ['cancelled', 'cancelled']);
});

test('a question needs every answer; a decline is what the agent reads', () => {
  const field = (key, extra = {}) => ({ key, type: 'string', title: 'H', description: `${key}?`, custom: true, options: [{ value: 'A', label: 'A', description: 'first' }, { value: 'B', label: 'B' }], ...extra });
  const form = { id: 'frm_1', sessionID: ROOT, metadata: { kind: 'question', tool: { messageID: 'm', id: 'c' } }, fields: [field('q0'), field('q1', { type: 'multiselect' })] };
  const d = describeForm(form);
  assert.deepEqual(d.questions.map((q) => [q.id, q.question, q.multi_select, q.options[0]]), [['q0', 'q0?', false, { label: 'A', description: 'first' }], ['q1', 'q1?', true, { label: 'A', description: 'first' }]]);
  assert.match(d.answer('accept', { answers: { q0: 'A' } }).error, /unanswered: q1\?/);
  assert.match(d.answer('accept', {}).error, /must be an object/);
  assert.deepEqual(d.answer('accept', { answers: { 'q0?': 'my own words', q1: ['A', 'mine'] } }).answer, { q0: 'my own words', q1: ['A', 'mine'] });
  assert.deepEqual(d.answer('decline', {}).cancel, { message: QUESTION_DECLINE_MESSAGE });
  assert.deepEqual(d.answer('cancel', {}).cancel, {});
});

test('an MCP form fills its defaults, and a page to open can only be turned down', () => {
  const form = (fields) => describeForm({ id: 'frm', sessionID: 'global', metadata: { kind: 'mcp-elicitation', server: 'linear', message: 'Pick' }, fields });
  const one = form([{ key: 'n', type: 'integer', title: 'N', default: 3, required: true }]);
  assert.deepEqual(one.offered, ['accept', 'decline', 'cancel']);
  assert.deepEqual(one.answer('accept', {}).answer, { n: 3 });
  assert.deepEqual(one.answer('accept', { answers: { n: '7' } }).answer, { n: 7 });
  assert.ok(one.answer('accept', { answers: { n: 'seven' } }).error);
  assert.deepEqual(form([{ key: 'n', type: 'string', title: 'N', required: true }]).offered, ['decline', 'cancel']);
  const page = form([{ key: 'u', type: 'external', url: 'https://example.test/login' }]);
  assert.deepEqual(page.offered, ['decline', 'cancel']);
  assert.match(page.reason, /example\.test\/login/);
});

test('what a permission asks is shown whole, and what "for the session" would allow', () => {
  const p = (o, call) => describePermission({ id: 'p', sessionID: ROOT, resources: [], ...o }, call);
  const shell = p({ action: 'shell', resources: ['cd x', 'rm y'], save: ['cd *', 'rm *'] }, { tool: 'shell', name: 'shell', input: { command: 'cd x && rm y', workdir: '/w' } });
  assert.equal(shell.command, 'cd x && rm y');
  assert.match(shell.reason, /For the session, it would allow commands like cd \*, rm \*\./);
  assert.equal(p({ action: 'external_directory', resources: ['/etc/*'], save: ['/etc/*'] }, { tool: 'write', name: 'write', input: {} }).kind, 'file_change');
  assert.equal(p({ action: 'external_directory', resources: ['/etc/*'] }).blockedPath, '/etc');
  // The view reads `blocked_path` as outside the project, so a file in it isn't one.
  assert.equal(p({ action: 'edit', resources: ['src/a.ts'], save: ['*'] }).blockedPath, undefined);
  assert.equal(p({ action: 'read', resources: ['.env'], save: ['*'] }).blockedPath, undefined);
  assert.match(p({ action: 'edit', resources: ['a', 'b'], save: ['*'] }).reason, /Files: a, b/);
  // OpenCode would remember a read as every file: only the one asked about is allowed.
  assert.deepEqual(sessionRules({ action: 'read', resources: ['.env'], save: ['*'] }), [{ action: 'read', resource: '.env', effect: 'allow' }]);
});

// --- The brief ----------------------------------------------------------------------------------

test('the brief is checked after a compaction, and sent again only when it is lost', async () => {
  const at = `GET /api/experimental/session/${ROOT}/instructions/entries`;
  let entries = [{ key: BRIEF_ENTRY, value: OPENCODE_BRIEF }];
  const r = await rig({ on: { [at]: () => ({ data: entries }) } }).load();
  const puts = () => r.did('PUT', /instructions/).length;
  assert.equal(puts(), 1);
  r.server.emit('session.compaction.ended', { reason: 'auto' });
  await settle();
  assert.equal(puts(), 1);
  for (const lost of [[], [{ key: BRIEF_ENTRY, value: 'half of it' }]]) {
    entries = lost;
    r.server.emit('session.compaction.ended', { reason: 'auto' });
    await settle();
  }
  assert.equal(puts(), 3);
  r.server.emit('session.compaction.failed', { error: { message: 'x' } });
  await settle();
  assert.equal(r.did('GET', /instructions/).length, 3, 'a failed compaction lost nothing');
  r.on[at] = new OpencodeServerError('http', 'down', { status: 500 });
  r.server.emit('session.compaction.ended', { reason: 'auto' });
  await settle();
  assert.equal(r.of('notice').at(-1).code, 'brief_failed');
});

// --- Tasks ----------------------------------------------------------------------------------------

test('stop_task cancels the job and waits for its end; an unknown task, a refusal and a hang say so', async () => {
  const r = await running();
  r.call('c1', 'shell', { command: 'sleep 9', background: true });
  r.server.emit('session.tool.success', { assistantMessageID: 'msg_a', id: 'c1', content: [], metadata: { status: 'running', shellID: 'sh_1' } });
  await r.end();
  const [task] = r.bridge.translator.liveTasks;
  assert.equal((await r.bridge.stopTask('nope')).reason, 'unknown_task');
  const at = 'POST /api/experimental/job/sh_1/cancel';
  r.on[at] = new OpencodeServerError('http', 'no', { status: 500 });
  assert.equal((await r.bridge.stopTask(task.task_id)).reason, 'failed');
  delete r.on[at];
  const hang = r.bridge.stopTask(task.task_id, { timeoutMs: 100 });
  for (let i = 0; i < 4; i += 1) { await settle(); r.clock.advance(50); }
  assert.equal((await hang).reason, 'timeout');
  const all = r.bridge.stopAllTasks();
  await settle();
  r.server.emit('experimental.job.updated', { info: { kind: 'shell', id: 'sh_1', sessionID: ROOT, status: 'cancelled' } });
  r.clock.advance(50);
  assert.deepEqual(await all, [{ task_id: task.task_id, stopped: true, status: 'stopped' }]);
  assert.equal(r.of('task.updated').at(-1).status, 'stopped');
});

test('an MCP server that didn\'t start is said once, and again only after it had come up', async () => {
  let data = [{ name: 'linear', status: { status: 'failed', error: 'ENOENT' } }];
  const r = await rig({ on: { 'GET /api/mcp': () => ({ data }) } }).load();
  const failed = () => r.of('notice').filter((n) => n.code === 'mcp_server_failed').length;
  assert.equal(failed(), 1);
  r.server.emit('mcp.status.changed', { server: 'linear' });
  await settle();
  assert.equal(failed(), 1);
  data = [{ name: 'linear', status: { status: 'connected' } }];
  r.server.emit('mcp.status.changed', { server: 'linear' });
  await settle();
  data = [{ name: 'linear', status: { status: 'needs_auth' } }];
  r.server.emit('mcp.status.changed', { server: 'linear' });
  await settle();
  assert.equal(failed(), 2);
});

test('an MCP server whose tools could have the names of OpenCode\'s own is said once', async () => {
  const data = ['browser', 'automation', 'opencode.session', 'opencode', 'linear'].map((name) => ({ name, status: { status: 'connected' } }));
  const r = await rig({ on: { 'GET /api/mcp': () => ({ data }) } }).load();
  r.server.emit('mcp.status.changed', { server: 'automation' });
  await settle();
  const said = r.of('notice').filter((n) => n.code === 'mcp_server_name');
  assert.deepEqual(said.map((n) => n.data.server), ['automation', 'opencode.session', 'opencode']);
  assert.match(said[0].text, /automation.*create, update.*rename/i);
  assert.equal(said[2].text.match(/worktree_create/g).length, 1);
});

// --- The translator --------------------------------------------------------------------------------

function translator(extra = {}) {
  const clock = fakeClock();
  const events = [];
  const t = createOpencodeTranslator({ sessionId: SESSION_ID, clock, emit: (e) => { assert.equal(schemaErrors(e), null, JSON.stringify(e)); events.push(e); }, ...extra });
  t.sessionStarted({ conversationId: ROOT, cwd: '/work' });
  const emit = (type, data = {}) => t.event({ type, data: { sessionID: ROOT, assistantMessageID: 'msg_a', ...data } });
  return { t, clock, emit, of: (type) => events.filter((e) => e.type === type).map((e) => e.payload) };
}

test('events of a session that isn\'t this one\'s, and of a kind Crow doesn\'t know, change nothing', () => {
  const { t, emit, of } = translator();
  emit('session.step.started', { sessionID: 'ses_other' });
  emit('session.tool.called', { sessionID: 'ses_other', id: 'x', input: {} });
  emit('session.something.new');
  t.event({ type: 'session.text.delta' });
  t.event({ type: 'experimental.job.updated', data: { info: null } });
  assert.equal(of('turn.started').length, 0);
  assert.equal(of('item.upserted').length, 0);
});

test('damaged events don\'t break the turn', () => {
  const { emit, of } = translator();
  emit('session.step.started', {});
  emit('session.tool.input.started', { id: 'c', name: 'edit' });
  emit('session.tool.called', { id: 'c', input: 'nonsense' });
  emit('session.tool.success', { id: 'c', content: null, metadata: { files: [null, { file: 'a', patch: 'not a patch' }] } });
  emit('session.tool.failed', { id: 'never-called' });
  emit('session.step.ended', { tokens: { input: 'x', cache: null } });
  emit('session.execution.succeeded');
  assert.equal(of('turn.completed')[0].status, 'completed');
});

test('a subagent\'s events that come before its call is known are held, then land under it', () => {
  const { t, emit, of } = translator();
  emit('session.step.started', {});
  emit('session.created', { sessionID: 'ses_kid', parentID: ROOT });
  emit('session.text.ended', { sessionID: 'ses_kid', assistantMessageID: 'msg_k', ordinal: 0, text: 'from the child' });
  assert.equal(of('item.upserted').length, 0);
  emit('session.tool.input.started', { id: 't', name: 'subagent' });
  emit('session.tool.called', { id: 't', input: { agent: 'general', description: 'look', prompt: 'p' } });
  emit('session.tool.success', { id: 't', content: [], metadata: { sessionID: 'ses_kid', status: 'running' } });
  const said = of('item.upserted').find((i) => i.text === 'from the child');
  assert.equal(said.parent_item_id, of('item.upserted').find((i) => i.tool_kind === 'task').item_id);
  // An interrupted main turn leaves the subagent at work, as a task.
  t.interruptRequested();
  emit('session.execution.interrupted', { reason: 'user' });
  assert.equal(of('task.updated').at(-1).status, 'running');
  t.serverGone();
  assert.equal(of('task.updated').at(-1).status, 'interrupted');
  assert.deepEqual(t.liveTasks, []);
});

test('a step tried again starts its text over, and says it is retrying', () => {
  const { emit, of, clock } = translator();
  emit('session.step.started', {});
  emit('session.text.started', { ordinal: 0 });
  emit('session.text.delta', { ordinal: 0, delta: 'half' });
  clock.advance(1000);
  emit('session.retry.scheduled', { error: { type: 'provider.transport', message: 'reset' } });
  emit('session.text.started', { ordinal: 0 });
  emit('session.text.delta', { ordinal: 0, delta: 'whole' });
  emit('session.text.ended', { ordinal: 0, text: 'whole' });
  assert.equal(of('item.upserted').at(-1).text, 'whole');
  assert.equal(of('notice')[0].code, 'api_retry');
});

test('classifyOpencodeError, stepTokens and the tool names', () => {
  const cls = (e) => classifyOpencodeError(e, 0).class;
  assert.equal(cls({ type: 'provider.quota', message: 'x' }), 'usage_limit');
  assert.equal(classifyOpencodeError({ type: 'provider.rate-limit', retryAfterMs: 1000 }, 0).reset_at, '1970-01-01T00:00:01.000Z');
  assert.equal(cls({ type: 'provider.auth' }), 'permission_error');
  assert.equal(cls({ type: 'provider.transport' }), 'transport_error');
  assert.equal(cls({ type: 'provider.no-route' }), 'validation_error');
  assert.equal(cls({ status: 503 }), 'provider_error');
  assert.equal(cls(null), 'unknown');
  assert.deepEqual(stepTokens({ input: 10, output: 2, reasoning: 3, cache: { read: 5, write: 1 } }), { input: 16, read: 5, write: 1, output: 5, reasoning: 3 });
  assert.deepEqual(mcpToolOf('my_srv_do_it', ['my', 'my_srv']), { server: 'my_srv', tool: 'do_it' });
  assert.equal(opencodeTool('linear_x', {}, ['linear']).name, 'mcp__linear__x');
  assert.equal(opencodeTool('brand_new', {}).kind, 'other');
  assert.equal(backgroundResultText('<background-result kind="shell">\nhi\n</background-result>'), 'hi');
  assert.equal(backgroundResultText('plain'), 'plain');
});

test('warm asks nothing of OpenCode: its start already loaded the session', async () => {
  let r;
  const frames = [];
  const clock = fakeClock();
  const runner = createRunner({
    sessionId: SESSION_ID, runnerId: 'R1', versions: {}, journal: createJournal({ path: null }),
    harnesses: { opencode: async () => ({ createBridge: (deps) => { r = rig({ options: deps.options, deps: { emit: deps.emit } }); return r.bridge; } }) },
    spawnClaude: () => { throw new Error('no claude in this test'); }, killGroup: () => true,
    now: clock.now, setTimer: clock.setTimeout, clearTimer: clock.clearTimeout, cleanupFiles: () => {}, closeServer: () => {}, exit: () => {},
    env: {}, pid: 1, chromeDefault: () => false, loadHistory: () => { throw new Error('no transcript in this test'); },
  });
  const conn = { send: (f) => frames.push(f), close() {} };
  const send = async (type, more) => {
    runner.handleFrame(conn, { type, command_id: type, ...more });
    await settle(40);
    return frames.find((f) => f.command_id === type);
  };
  runner.handleFrame(conn, { type: 'hello', protocol: 1, ack_through: 0 });
  const started = await send('start', { options: { cwd: '/work', harness: 'opencode', binary: 'opencode', resume: ROOT } });
  assert.equal(started.ok, true, started.error);
  const count = () => [r.spawns.length, r.asked.length, frames.filter((f) => f.type === 'event').length];
  const before = count();
  assert.equal((await send('warm')).ok, true);
  assert.deepEqual(count(), before);
});
