// Grok Build's own profile (crow#2042): its start, its gateway, what it asks
// and says its own way, and its sign-in probe. Its recorded sessions run
// through the same profile in acp-recordings.test.mjs. The agent here is the
// mock (fixtures/acp/mock-agent.mjs) or a stand-in executable.

import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createAcpClient } from './acp-client.mjs';
import { acpStartProblem } from './acp-bridge.mjs';
import { acpMode, acpVersionProblem } from './acp-profile.mjs';
import { answerFor, describeAcpRequest } from './acp-requests.mjs';
import { GATEWAY_KEY_ENV, GATEWAY_SESSION_ENV } from './codex-bridge.mjs';
import { probeGrokAccount, signInState } from './grok-account.mjs';
import {
  GATEWAY_MODEL_PREFIX, GROK_LOAD_TIMEOUT_MS, createGrokProfile, gatewayModelFor, grokConfigFiles, grokHome, grokProfile, ownRouteProblem,
} from './grok-profile.mjs';
import { startGatewayRelay } from './opencode-relay.mjs';
import { ACP_BRIEF } from './question-brief.mjs';
import { GROK_GOLDENS, contractErrors, playRecording, readRecording, recordings, startBridge, until, uuid } from './fixtures/acp/harness.mjs';
import { mockSpawn } from './fixtures/acp/mock-agent.mjs';
import { CONTRACT_FIXTURES, readContractFixture } from './fixtures/harness.mjs';

const FAKE_KEY = 'sk-citadel-TESTTESTTEST';
const noFiles = () => { throw Object.assign(new Error('no such file'), { code: 'ENOENT' }); };

// --- Goldens ---------------------------------------------------------------------

test('every grok-* golden is what its recording gives', async () => {
  const files = readdirSync(CONTRACT_FIXTURES).filter((f) => /^grok-.*\.json$/.test(f)).map((f) => f.replace('.json', '')).sort();
  assert.deepEqual(files, Object.keys(GROK_GOLDENS).sort());
  for (const [name, file] of Object.entries(GROK_GOLDENS)) {
    const { events } = await playRecording(file, { profile: grokProfile });
    assert.deepEqual(events, readContractFixture(`${name}.json`), name);
  }
});

// --- Starting ----------------------------------------------------------------------

test('a start: its own process, no leader, and a question timeout that outlasts the operator\'s night', async () => {
  const env = { PATH: '/bin', XAI_API_KEY: 'mine' };
  const launched = await grokProfile.launch({ env, runnerEnv: env, options: {} });
  assert.deepEqual(launched.args, ['agent', '--no-leader', 'stdio']);
  assert.equal(launched.env.XAI_API_KEY, 'mine', 'without a gateway the operator\'s own key is Grok\'s to use');
  assert.ok(Number(launched.env.GROK_ASK_USER_QUESTION_TIMEOUT_SECS) > 86_400);
  assert.equal(launched.modelFor, undefined);
  assert.equal(grokProfile.loadTimeoutMs, GROK_LOAD_TIMEOUT_MS);
  assert.ok(GROK_LOAD_TIMEOUT_MS > 60_000);
});

test('the versions the probe ran and newer ones start; older ones don\'t, with the floor named', () => {
  for (const v of ['1.0.122', '1.0.123', '1.1.0', '2.0.31', '2.1.0', '3.0.0']) assert.equal(acpVersionProblem(grokProfile, v), null, v);
  assert.match(acpVersionProblem(grokProfile, '1.0.121'), /^Grok Build 1\.0\.121 is older than 1\.0\.122/);
  assert.match(acpVersionProblem(grokProfile, '2.0.30'), /older than 2\.0\.31/);
  assert.match(acpVersionProblem(grokProfile, '0.9.9'), /older than 1\.0\.122/);
});

test('it runs in default or plan, and never without asking', () => {
  assert.equal(acpMode(grokProfile, 'plan'), 'plan');
  for (const m of ['default', 'acceptEdits', 'auto', 'dontAsk']) assert.equal(acpMode(grokProfile, m, true), 'default', m);
  assert.match(acpStartProblem(grokProfile, { review_isolation: true }, {}), /doesn't run reviews on Grok Build/);
});

test('the brief and the two switches go on a new session and on each resume', async () => {
  for (const resume of [null, 's9']) {
    const t = startBridge({ profile: grokProfile, config: { version: '2.0.31' }, options: { resume } });
    await t.bridge.load();
    const [params] = t.agent.got(resume ? 'session/resume' : 'session/new');
    assert.deepEqual(params._meta, { rules: ACP_BRIEF, yoloMode: false, autoMode: false });
    await t.turn('say hi');
    assert.doesNotMatch(JSON.stringify(t.agent.got('session/prompt')), /Crow's Inbox/);
    assert.deepEqual(t.events.map(contractErrors).filter(Boolean), []);
  }
});

// --- The secrets --------------------------------------------------------------------

test('Crow asks Grok only for these, in the recordings and by the source: never for a token or a key', async () => {
  const allowed = new Set(['initialize', 'session/new', 'session/load', 'session/resume', 'session/prompt', 'session/cancel', 'session/set_mode', 'session/set_config_option', '_x.ai/interject']);
  const sent = new Set();
  for (const { file } of recordings()) {
    const t = await playRecording(file, { profile: grokProfile });
    for (const m of t.agent.received) if (m.method) sent.add(m.method);
  }
  assert.deepEqual([...sent].filter((m) => !allowed.has(m)), []);
  assert.ok(sent.has('_x.ai/interject'));
  const here = fileURLToPath(new URL('.', import.meta.url));
  for (const f of readdirSync(here).filter((n) => /^(acp|grok|runner)[a-z-]*\.mjs$/.test(n))) {
    const code = readFileSync(join(here, f), 'utf8').split('\n').filter((l) => !/^\s*(\/\/|\*|\/\*)/.test(l)).join('\n');
    assert.doesNotMatch(code, /getBearerToken|getApiKey|auth\.json/, f);
  }
});

// --- A gateway --------------------------------------------------------------------

test('a config that names an address of its own is refused; one that doesn\'t passes', () => {
  const env = { HOME: '/h' };
  const from = (text, path = '/h/.grok/config.toml') => ownRouteProblem(env, (p) => (p === path ? text : noFiles()));
  assert.equal(ownRouteProblem(env, noFiles), null);
  assert.equal(from('[models]\ndefault = "grok-4.6"\n[mcp_servers.x]\nurl = "https://x"\n# base_url = "off"\n   # models_base_url="off"\n'), null);
  assert.equal(from('[mcp_servers.x.env]\nMY_base_url_x = "1"\nold-base_url = "1"\n'), null);
  for (const [text, key] of [
    ['[model.mine]\nbase_url = "https://x/v1"', 'base_url'], ['[model_providers.p]\n  base_url="https://x"', 'base_url'], ['model.mine.base_url = "x"', 'base_url'],
    ['[endpoints]\ncli_chat_proxy_base_url = "x"', 'cli_chat_proxy_base_url'], ['[endpoints]\nxai_api_base_url = "x"', 'xai_api_base_url'],
    ['endpoints = { models_base_url = "x" }', 'models_base_url'], ['[endpoints]\nmodels_list_url = "x"', 'models_list_url'], ['[endpoints]\n"models_endpoint" = "x"', 'models_endpoint'],
    // A model's address when it is asked with an API key, as behind the gateway.
    ['[model.a]\napi_base_url = "x"', 'api_base_url'], ['[model_providers.p]\napi_base_url = "x"', 'api_base_url'],
    ['# base_url off\n[model.a]\nbase_url = "x"', 'base_url'],
  ]) assert.match(from(text), new RegExp(`config\\.toml sets ${key}, which can send Grok Build's model requests around`), text);
  assert.match(from(`[model."${GATEWAY_MODEL_PREFIX}a"]\nmodel = "a"`), /Crow's own name/);
  // Every file Grok merges is read, and one that can't be is no proof.
  for (const path of grokConfigFiles(env)) assert.match(from('[model.a]\nbase_url = "x"', path), /around the workspace's gateway/, path);
  assert.match(ownRouteProblem(env, () => { throw Object.assign(new Error('permission denied'), { code: 'EACCES' }); }), /can't read .*permission denied/);
  assert.equal(grokHome({ HOME: '/h', GROK_HOME: '/elsewhere' }), '/elsewhere');
  assert.equal(grokHome({ HOME: '/h', GROK_HOME: ' ' }), '/h/.grok');
});

test('the model behind a gateway: the operator\'s, else a Grok one, else they have to choose', () => {
  const models = ['claude-opus-5-6', 'grok-imagine-video', 'x-ai/grok-4.7', 'grok-4.6'].map((id) => ({ id }));
  assert.equal(gatewayModelFor(models, null), 'crow-corveil/x-ai/grok-4.7');
  assert.equal(gatewayModelFor(models, 'claude-opus-5-6'), 'crow-corveil/claude-opus-5-6');
  assert.equal(gatewayModelFor(models, 'crow-corveil/grok-4.6'), 'crow-corveil/grok-4.6');
  assert.throws(() => gatewayModelFor(models, 'gpt'), /gateway has no model gpt\. It has: claude-opus-5-6/);
  assert.throws(() => gatewayModelFor([{ id: 'claude' }], null), /offers no Grok model, so choose the model/);
});

async function gateway(t, answer) {
  const seen = [];
  const server = createServer((req, res) => {
    const one = { url: req.url, authorization: req.headers.authorization, session: req.headers['x-crow-session'] };
    seen.push(one);
    if (req.method === 'POST') {
      let body = '';
      req.on('data', (c) => { body += c; });
      req.on('end', () => { one.body = body; res.end('{}'); });
      return;
    }
    req.resume();
    (answer || ((_q, r) => { r.writeHead(200, { 'content-type': 'application/json' }); r.end(JSON.stringify({ data: [{ id: 'claude-opus-5-6', context_length: 1000 }, { id: 'grok-4.7', display_name: 'Grok 4.7' }] })); }))(req, res);
  });
  await new Promise((r) => { server.listen(0, '127.0.0.1', r); });
  t.after(() => { server.close(); server.closeAllConnections(); });
  return { url: `http://127.0.0.1:${server.address().port}`, seen };
}

/** An agent that offers the relay's models, as Grok does once it has read them. It starts on the first, one of the user's own. */
const offering = (ids) => ({ version: '2.0.31', models: ['mine', ...ids], efforts: [] });
const IDS = ['crow-corveil/claude-opus-5-6', 'crow-corveil/grok-4.7'];

test('through a gateway: Grok gets a loopback token and the relay\'s model, never the key', async (t0) => {
  const up = await gateway(t0);
  const env = {
    PATH: '/bin', HOME: '/nowhere', [GATEWAY_KEY_ENV]: `Bearer ${FAKE_KEY}`, [GATEWAY_SESSION_ENV]: 'CROW-1', XAI_API_KEY: 'mine', GROK_CODE_XAI_API_KEY: 'mine', GROK_DEPLOYMENT_KEY: 'mine',
    GROK_MODELS_BASE_URL: 'https://elsewhere', GROK_MODELS_LIST_URL: 'https://elsewhere', GROK_XAI_API_BASE_URL: 'https://elsewhere', ANTHROPIC_CUSTOM_HEADERS: `x: ${FAKE_KEY}`,
    HTTP_PROXY: 'http://proxy.example.test', ALL_PROXY: 'http://proxy.example.test', no_proxy: 'mine.test',
  };
  const profile = createGrokProfile({ readFile: noFiles });
  const t = startBridge({ profile, env, config: offering(IDS), options: { gateway: { base_url: up.url } } });
  await t.bridge.load();
  const { args, env: given } = t.mock.last;
  assert.doesNotMatch(JSON.stringify([args, given]), new RegExp(FAKE_KEY));
  assert.doesNotMatch(JSON.stringify([args, given]), /elsewhere|"mine"/);
  const url = args[args.indexOf('--xai-api-base-url') + 1];
  assert.deepEqual(args, ['agent', '--no-leader', '--xai-api-base-url', url, 'stdio']);
  assert.match(url, /^http:\/\/127\.0\.0\.1:\d+\/v1$/);
  // Some of Grok reads the address here and not from the flag: 1.0.122 asked api.x.ai without it.
  assert.equal(given.GROK_XAI_API_BASE_URL, url);
  // The user's proxy stays, for the agent's commands, but not on the way to the relay.
  assert.equal(given.HTTP_PROXY, 'http://proxy.example.test');
  assert.deepEqual([given.NO_PROXY, given.no_proxy], ['mine.test,127.0.0.1', 'mine.test,127.0.0.1']);
  // The arguments are readable by every user of the machine, so no secret is in them.
  const closed = given.GROK_CLI_CHAT_PROXY_BASE_URL;
  assert.ok(!args.join(' ').includes(given.XAI_API_KEY) && !args.join(' ').includes(new URL(closed).pathname.split('/')[1]));
  // The model is set before anything is asked of one, and nothing else is.
  assert.deepEqual(t.agent.got('session/set_config_option').map((p) => p.value), ['crow-corveil/grok-4.7']);
  assert.equal(t.ofType('session.started')[0].model, 'crow-corveil/grok-4.7');
  // The relay lists the gateway's models with its own address, token and API.
  const list = await (await fetch(`${url}/models`, { headers: { authorization: `Bearer ${given.XAI_API_KEY}` } })).json();
  const open = list.data[0].baseUrl;
  assert.match(open, /^http:\/\/127\.0\.0\.1:\d+\/[\w-]{43}\/v1$/);
  assert.ok(!args.join(' ').includes(new URL(open).pathname.split('/')[1]) && open !== closed);
  assert.deepEqual(list.data, [
    { id: IDS[0], object: 'model', model: 'claude-opus-5-6', name: 'claude-opus-5-6', apiBackend: 'chat_completions', baseUrl: open, apiKey: given.XAI_API_KEY, contextWindow: 1000 },
    { id: IDS[1], object: 'model', model: 'grok-4.7', name: 'Grok 4.7', apiBackend: 'chat_completions', baseUrl: open, apiKey: given.XAI_API_KEY },
  ]);
  assert.deepEqual((await (await fetch(`${closed}/models`, { headers: { authorization: 'Bearer the-operators-sign-in' } })).json()).data, list.data);
  // Its vendor's proxy, for a signed-in Grok: nothing goes on, least of all the sign-in.
  for (const path of ['/chat/completions', '/responses', '/settings', '/../admin']) {
    const res = await fetch(`${closed}${path}`, { method: 'POST', body: '{}', headers: { authorization: 'Bearer the-operators-sign-in' } });
    assert.ok([401, 404].includes(res.status), path);
  }
  assert.deepEqual(up.seen, [{ url: '/v1/models', authorization: `Bearer ${FAKE_KEY}`, session: 'CROW-1' }]);
  // A model's own address takes the request whatever it is signed with: a signed-in 1.0.122 sends its sign-in there. The
  // gateway gets its key and its own name for the model, which 2.x asks for by the relay's id.
  const said = [{ role: 'user', content: `"model":"${IDS[1]}"` }];
  const ask = async (base, body, headers = {}) => {
    const res = await fetch(`${base}/chat/completions`, { method: 'POST', body, headers: { 'content-type': 'application/json', authorization: 'Bearer the-operators-sign-in', ...headers } });
    return res.status === 200 ? up.seen.at(-1) : res.status;
  };
  const got = await ask(open, JSON.stringify({ model: IDS[1], messages: said, stream: true }));
  assert.deepEqual([got.url, got.authorization, got.session], ['/v1/chat/completions', `Bearer ${FAKE_KEY}`, 'CROW-1']);
  assert.deepEqual(JSON.parse(got.body), { model: 'grok-4.7', messages: said, stream: true });
  // Any other body goes on as it came.
  for (const body of [JSON.stringify({ model: 'grok-4.7', seed: 1 }), '{"model": 3}', '["crow-corveil/grok-4.7"]', '{broken', '']) assert.equal((await ask(open, body)).body, body);
  assert.equal(await ask(url, '{}'), 401, 'the plain address still wants the token');
  assert.equal(await ask(open.replace(/.\/v1$/, '/v1'), '{}'), 401);
  assert.equal((await fetch(`${open.replace(/v1$/, 'v1/%2e%2e/admin')}`, { method: 'POST', body: '{}' })).status, 404);
  assert.ok(up.seen.every((r) => !/operators/.test(JSON.stringify(r))));
  // The relay ends with Grok.
  await t.bridge.close();
  await until(async () => fetch(`${url}/models`).then(() => false, () => true), 'the relay to close');
});

test('through a gateway: the operator\'s own choice, a change to it, and back to the default', async (t0) => {
  const up = await gateway(t0);
  const t = startBridge({ profile: createGrokProfile({ readFile: noFiles }), env: { [GATEWAY_KEY_ENV]: FAKE_KEY }, config: offering(IDS), options: { gateway: { base_url: up.url }, model: 'claude-opus-5-6' } });
  await t.bridge.load();
  assert.equal(t.bridge.model, IDS[0]);
  t.bridge.setOptions({ model: null });
  await until(() => t.agent.got('session/set_config_option').length === 2);
  assert.equal(t.agent.got('session/set_config_option')[1].value, IDS[1]);
  assert.equal(t.bridge.model, IDS[1]);
  // One the gateway doesn't have starts no turn.
  t.bridge.setOptions({ model: 'gpt' });
  assert.match((await t.turn('say hi').catch((e) => e)).failure.message, /gateway has no model gpt/);
  assert.equal(t.agent.got('session/prompt').length, 0);
});

test('through a gateway: what can\'t be proven doesn\'t start, and leaves no relay or agent', async (t0) => {
  const up = await gateway(t0);
  const start = async (deps, more = {}) => {
    const relays = [];
    const profile = createGrokProfile({ readFile: noFiles, startRelay: async (o) => { const r = await startGatewayRelay(o); const e = { r, closed: false }; relays.push(e); return { ...r, close() { e.closed = true; r.close(); } }; }, ...deps });
    const t = startBridge({ profile, env: { [GATEWAY_KEY_ENV]: FAKE_KEY }, config: offering(IDS), options: { gateway: { base_url: up.url } }, ...more });
    const error = await t.bridge.load().then(() => null, (e) => e);
    return { t, error, relays };
  };
  const own = await start({ readFile: () => '[model.a]\nbase_url = "https://x"' });
  assert.match(own.error.message, /around the workspace's gateway/);
  assert.equal(own.relays.length, 0);
  assert.equal(own.t.mock.spawns.length, 0);
  // Grok read its models from somewhere else: an administrator's policy, say.
  const elsewhere = await start({}, { config: offering(['grok-4.7', 'other']) });
  assert.match(elsewhere.error.message, /Grok Build has no model crow-corveil\/grok-4\.7/);
  await until(() => elsewhere.t.mock.last.ended && elsewhere.relays[0].closed, 'the agent and its relay to end');
  const noModel = await start({}, { options: { gateway: { base_url: up.url }, model: 'gpt' } });
  assert.match(noModel.error.message, /gateway has no model gpt/);
  assert.equal(noModel.t.mock.spawns.length, 0);
  assert.ok(noModel.relays[0].closed);
  const refusing = await gateway(t0, (_q, res) => { res.writeHead(403); res.end(JSON.stringify({ error: { message: 'no such key' } })); });
  const denied = await start({}, { options: { gateway: { base_url: refusing.url } } });
  assert.match(denied.error.message, /refused to list its models \(HTTP 403\): no such key/);
  assert.ok(denied.relays[0].closed);
  const empty = await gateway(t0, (_q, res) => { res.writeHead(200); res.end('{"data":[]}'); });
  assert.match((await start({}, { options: { gateway: { base_url: empty.url } } })).error.message, /so Grok Build has none to run on/);
  const down = await start({}, { options: { gateway: { base_url: 'http://127.0.0.1:1' } } });
  assert.match(down.error.message, /couldn't reach the gateway/);
});

test('a resumed session behind a gateway goes to the relay\'s model before its first turn, whatever it ran on', async (t0) => {
  const up = await gateway(t0);
  const t = startBridge({ profile: createGrokProfile({ readFile: noFiles }), env: { [GATEWAY_KEY_ENV]: FAKE_KEY }, config: offering(IDS), options: { gateway: { base_url: up.url }, resume: 's9' } });
  await t.turn('say hi');
  const order = t.agent.received.map((m) => m.method).filter((m) => /prompt|config_option/.test(m));
  assert.deepEqual(order, ['session/set_config_option', 'session/prompt']);
});

test('behind a gateway, a model Grok doesn\'t take starts no session', async (t0) => {
  const up = await gateway(t0);
  const stuck = { configOptions: [{ id: 'the-model', name: 'Model', category: 'model', type: 'select', currentValue: 'mine', options: ['mine', ...IDS].map((value) => ({ value, name: value })) }] };
  const t = startBridge({ profile: createGrokProfile({ readFile: noFiles }), env: { [GATEWAY_KEY_ENV]: FAKE_KEY }, config: { ...offering(IDS), answers: { 'session/set_config_option': stuck } }, options: { gateway: { base_url: up.url } } });
  await assert.rejects(t.bridge.load(), /Grok Build stayed on the model mine/);
});

// --- What it asks ----------------------------------------------------------------------

const describe = (method, params) => describeAcpRequest(grokProfile, method, { sessionId: 's1', toolCallId: 'c1', ...params });

test('finishing a plan: approve it, send it back with words, or stop', () => {
  const plan = describe('_x.ai/exit_plan_mode', { planContent: '# Fix it\n1. do' });
  assert.deepEqual([plan.kind, plan.toolName, plan.reason, plan.callId], ['permission', 'exit_plan_mode', '# Fix it\n1. do', 'c1']);
  assert.deepEqual(answerFor(plan, { decision: 'accept' }), { result: { outcome: 'approved' }, decision: 'accept' });
  assert.deepEqual(answerFor(plan, { decision: 'decline', feedback: 'smaller' }), { feedback: 'smaller', result: { outcome: 'cancelled', feedback: 'smaller' }, decision: 'decline' });
  assert.deepEqual(answerFor(plan, { decision: 'cancel' }), { result: { outcome: 'cancelled' }, decision: 'cancel', interrupt: true });
  // 2.x's comes with a header of its own.
  assert.equal(describe('_x.ai/exit_plan_mode', { planContent: '---\nname: P\ntodos:\n  []\n---\n\n# Fix it\n\n---\n\nrest' }).reason, '# Fix it\n\n---\n\nrest');
  assert.equal(describe('_x.ai/exit_plan_mode', { planContent: '---\nname: P\n---' }).reason, '---\nname: P\n---', 'nothing else in it');
  const none = describe('_x.ai/exit_plan_mode', { planContent: null });
  assert.match(none.reason, /wrote no plan/);
  // Grok drops words sent with no plan written.
  assert.match(answerFor(none, { decision: 'decline', feedback: 'why?' }).error, /takes no reason/);
});

test('a plan through the bridge: approving it leaves plan mode, and Crow follows', async () => {
  const modes = [];
  const t = startBridge({ profile: grokProfile, config: { version: '1.0.122', modes: null }, options: { permissionMode: 'plan' }, onPermissionMode: (m) => modes.push(m) });
  await t.bridge.load();
  assert.deepEqual(t.agent.got('session/set_mode').map((p) => p.modeId), ['plan']);
  t.send('wait');
  await until(() => t.bridge.translator.openTurnId);
  const answered = t.agent.request('_x.ai/exit_plan_mode', { sessionId: 's1', toolCallId: 'c1', planContent: 'do it' });
  const asked = await t.request();
  assert.equal(t.respond(asked, { decision: 'accept' }), null);
  assert.deepEqual((await answered).result, { outcome: 'approved' });
  t.agent.update('s1', { sessionUpdate: 'current_mode_update', currentModeId: 'default' });
  await until(() => modes.length);
  assert.deepEqual(modes, ['default']);
  assert.equal(t.bridge.permissionMode, 'default');
});

test('questions: a choice, several, the operator\'s own words, and what an earlier session recorded', () => {
  const q = describe('_x.ai/ask_user_question', { questions: [
    { question: 'Which color?', options: [{ label: 'Red', description: 'warm' }, { label: 'Blue', description: '' }], multiSelect: null },
    { question: 'Which sizes?', options: [{ label: 'S' }, { label: 'M' }], multiSelect: true }] });
  assert.deepEqual(q.questions, [
    { id: 'q0', question: 'Which color?', multi_select: false, options: [{ label: 'Red', description: 'warm' }, { label: 'Blue' }] },
    { id: 'q1', question: 'Which sizes?', multi_select: true, options: [{ label: 'S' }, { label: 'M' }] }]);
  assert.deepEqual(answerFor(q, { answers: { q0: 'Red', q1: ['S', 'M'] } }), {
    result: { outcome: 'accepted', answers: { 'Which color?': ['Red'], 'Which sizes?': ['S', 'M'] } }, answers: { q0: ['Red'], q1: ['S', 'M'] } });
  assert.deepEqual(answerFor(q, { answers: { 'Which color?': 'teal', q1: ['S', 'and a hat'] } }).result, {
    outcome: 'accepted', answers: { 'Which color?': ['Other'], 'Which sizes?': ['S', 'Other'] }, annotations: { 'Which color?': { notes: 'teal' }, 'Which sizes?': { notes: 'and a hat' } } });
  assert.match(answerFor(q, { answers: { q0: 'Red' } }).error, /unanswered: Which sizes\?/);
  assert.deepEqual(answerFor(q, { decision: 'decline' }).result, { outcome: 'cancelled' });
  assert.equal(describe('_x.ai/ask_user_question', { questions: [] }), null);
  // Both versions took the operator's words in this shape: it is what the recordings' client sent.
  for (const v of ['1.0.122', '2.0.31']) {
    const lines = readRecording(`${v}/question-free-text.ndjson`);
    const sent = lines.find((l) => l.type === 'expect_outbound' && l.frame.result && l.frame.result.annotations).frame.result;
    const [text, { notes }] = Object.entries(sent.annotations)[0];
    const asked = lines.find((l) => l.frame && l.frame.method === '_x.ai/ask_user_question').frame.params;
    assert.deepEqual(answerFor(describe('_x.ai/ask_user_question', asked), { answers: { [text]: notes } }).result, sent, v);
  }
});

test('an MCP server\'s form is answered in Grok\'s words, and a page to open is refused', () => {
  const form = { mode: 'form', serverName: 'jira', message: 'Which project?', requestedSchema: { type: 'object', required: ['p'], properties: { p: { type: 'string' } } } };
  const desc = describe('_x.ai/mcp/elicit', form);
  assert.deepEqual(answerFor(desc, { answers: { p: 'CROW' } }).result, { outcome: 'accept', content: { p: 'CROW' } });
  assert.deepEqual(answerFor(desc, { decision: 'decline' }).result, { outcome: 'decline' });
  assert.deepEqual(answerFor(desc, { decision: 'cancel' }).result, { outcome: 'cancel' });
  assert.match(describe('_x.ai/mcp/elicit', { ...form, requestedSchema: { type: 'object', properties: {} } }).reason, /^The MCP server jira asks: Which project\?/);
  assert.equal(describe('_x.ai/mcp/elicit', { mode: 'url', url: 'https://x' }), null);
});

// --- When a method is missing or changed -------------------------------------------------

test('a Grok without the steer request: steering turns off, the message runs next, and the session goes on', async () => {
  const t = startBridge({ profile: grokProfile, config: { version: '2.9.0' } });
  await t.bridge.load();
  assert.equal(t.ofType('session.started')[0].capabilities.turns.supports_active_steering, true);
  t.send('run');
  const r = await t.request();
  t.send('say mine', { mode: 'steer' });
  await until(() => t.row('user_message').delivery === 'queue');
  assert.deepEqual(t.ofType('session.started').map((p) => p.capabilities.turns.supports_active_steering), [true, false]);
  assert.match(t.notices('steering_unavailable')[0].text, /^Grok Build 2\.9\.0 doesn't take a message into a running turn/);
  // The next one isn't tried.
  t.send('say another', { mode: 'steer' });
  t.respond(r, { decision: 'accept' });
  await t.ended(3);
  assert.equal(t.agent.got('_x.ai/interject').length, 1);
  assert.equal(t.notices('steering_unavailable').length, 1);
  assert.deepEqual(t.ofType('turn.completed').map((p) => p.status), ['completed', 'completed', 'completed']);
  // Nor by its next process.
  t.bridge.forceStop();
  await t.turn('say back');
  assert.equal(t.ofType('session.started').at(-1).capabilities.turns.supports_active_steering, false);
  assert.deepEqual(t.events.map(contractErrors).filter(Boolean), []);
});

test('a steer Grok refuses for another reason leaves steering on', async () => {
  const t = startBridge({ profile: grokProfile, config: { version: '2.0.31', errors: { '_x.ai/interject': { code: -32603, message: 'no turn' } } } });
  await t.bridge.load();
  t.send('run');
  const r = await t.request();
  t.send('say mine', { mode: 'steer' });
  await until(() => t.row('user_message').delivery === 'queue');
  assert.equal(t.ofType('session.started').length, 1);
  t.respond(r, { decision: 'accept' });
  await t.ended(2);
});

test('a request Crow doesn\'t know is refused and said once; a question it can\'t read costs only itself', async () => {
  const t = startBridge({ profile: grokProfile, config: { version: '2.0.31' } });
  await t.bridge.load();
  t.send('wait');
  await until(() => t.bridge.translator.openTurnId);
  for (let i = 0; i < 2; i += 1) assert.equal((await t.agent.request('cursor/ask_question', { sessionId: 's1' })).error.code, -32601);
  assert.equal((await t.agent.request('_x.ai/ask_user_question', { sessionId: 's1', questions: 'which?' })).error.code, -32601);
  assert.deepEqual(t.notices('request_unsupported').map((n) => n.data.method), ['cursor/ask_question', '_x.ai/ask_user_question']);
  t.bridge.handle({ op: 'interrupt' });
  await t.ended(1);
  assert.equal((await t.turn('say on')).status, 'completed');
});

// --- What it says --------------------------------------------------------------------------

test('retries, dropped images, a changed model and a failed compaction are said', () => {
  const say = (update) => grokProfile.read('_x.ai/session_notification', { sessionId: 's1', update });
  assert.deepEqual(say({ sessionUpdate: 'retry_state', type: 'retrying', attempt: 2, max_retries: 15, reason: 'API error (429)' }),
    [{ type: 'notice', level: 'warning', code: 'api_retry', text: 'Grok Build is retrying the model request: API error (429)', data: { attempt: 2, max_retries: 15 } }]);
  assert.deepEqual(say({ sessionUpdate: 'retry_state', type: 'failed', message: 'x' }), []);
  assert.match(say({ sessionUpdate: 'image_dropped', notes: ['Image 1 was dropped.'] })[0].text, /^Image 1 was dropped\.$/);
  assert.match(say({ sessionUpdate: 'model_auto_switched', previous_model_id: 'a', new_model_id: 'b', reason: 'Gone.' })[0].text, /from a to b: Gone\./);
  assert.match(say({ sessionUpdate: 'auto_compact_failed', error: 'too short' })[0].text, /couldn't compact the conversation: too short/);
  for (const update of [undefined, null, 7, { sessionUpdate: 'telepathy' }]) assert.deepEqual(say(update), []);
});

test('a rate limit that outlasts the retries is a usage limit; a refusal keeps its status', () => {
  assert.equal(grokProfile.failure({ kind: 'rpc', code: -32003, rpcText: 'slow down' }).class, 'usage_limit');
  assert.equal(grokProfile.failure({ kind: 'rpc', code: -32603, data: { http_status: 403 }, rpcText: 'blocked' }).class, 'permission_error');
  assert.equal(grokProfile.failure({ kind: 'rpc', code: -32603, rpcText: 'x' }), null);
});

test('an image goes with a steer', () => {
  const image = { type: 'image', mimeType: 'image/png', data: 'AA' };
  assert.deepEqual(grokProfile.steer({ sessionId: 's', commandId: uuid(1), prompt: [{ type: 'text', text: 'look' }, image] })[1],
    { sessionId: 's', text: 'look', interjectionId: uuid(1), content: [{ type: 'text', text: 'look' }, image] });
  assert.equal(grokProfile.steer({ sessionId: 's', commandId: uuid(1), prompt: [{ type: 'text', text: 'look' }] })[1].content, undefined);
});

// --- The sign-in probe --------------------------------------------------------------------

const initialized = (ids, version = '2.0.31') => ({ version, answers: { initialize: { protocolVersion: 1, agentCapabilities: {}, _meta: { agentVersion: version }, authMethods: ids && ids.map((id) => ({ id, name: id })) } } });

test('signed in, by a key, signed out: from the names Grok lists, and nothing else is asked', async () => {
  assert.equal(signInState({ authMethods: [{ id: 'cached_token' }, { id: 'xai.api_key' }] }), 'signed_in');
  for (const [ids, state] of [[['cached_token', 'grok.com'], 'signed_in'], [['xai.api_key', 'grok.com'], 'environment'], [['grok.com'], 'signed_out'], [[], 'signed_out']]) {
    const mock = mockSpawn(createAcpClient, initialized(ids));
    const out = await probeGrokAccount({ binary: '/bin/grok', env: { PATH: '/bin', [GATEWAY_KEY_ENV]: FAKE_KEY }, spawnAgent: mock.spawnAgent });
    assert.deepEqual(out, { type: 'grok_account', ok: true, grok_version: '2.0.31', state, sign_in_command: 'grok login', problem: null });
    assert.deepEqual(mock.last.agent.received.map((m) => m.method), ['initialize']);
    assert.deepEqual(mock.last.args, ['agent', '--no-leader', 'stdio']);
    assert.equal(mock.last.env[GATEWAY_KEY_ENV], undefined);
    assert.ok(mock.last.ended);
  }
});

test('a probe that can\'t say names why, and never hangs', async (t) => {
  // As a real Grok's process does: the client's timers don't hold the loop open.
  const running = setInterval(() => {}, 1000);
  t.after(() => clearInterval(running));
  const probe = (config, more) => { const mock = mockSpawn(createAcpClient, config); return probeGrokAccount({ binary: '/bin/grok', env: {}, spawnAgent: mock.spawnAgent, ...more }); };
  assert.match((await probe(initialized(['grok.com'], '2.0.5'))).problem, /Grok Build 2\.0\.5 is older than 2\.0\.31/);
  assert.match((await probe(initialized(null))).problem, /didn't say how it is signed in/);
  assert.match((await probe({ ignore: ['initialize'] }, { timeoutMs: 50 })).problem, /didn't answer in/);
  assert.match((await probe({ errors: { initialize: { code: -32603, message: 'broken' } } })).problem, /broken/);
});

test('runner.mjs --grok-account asks a real process', async (t) => {
  const { execFile } = await import('node:child_process');
  const { promisify } = await import('node:util');
  const dir = mkdtempSync(join(tmpdir(), 'crow-grok-test-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(join(dir, 'home'));
  const mock = fileURLToPath(new URL('fixtures/acp/mock-agent.mjs', import.meta.url));
  const binary = join(dir, 'grok');
  writeFileSync(binary, `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(mock)} '${JSON.stringify(initialized(['grok.com'], '1.0.122'))}'\n`);
  chmodSync(binary, 0o755);
  const runner = fileURLToPath(new URL('runner.mjs', import.meta.url));
  const { stdout } = await promisify(execFile)(process.execPath, [runner, '--grok-account', binary], { env: { PATH: process.env.PATH, HOME: join(dir, 'home') } });
  const [line] = stdout.trim().split('\n').map((l) => JSON.parse(l));
  assert.deepEqual([line.type, line.ok, line.grok_version, line.state], ['grok_account', true, '1.0.122', 'signed_out']);
});
