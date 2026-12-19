// node --test — the bridge's helpers, options, hello and probe mode, against a
// fake `query()`; no network, no CLI.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import {
  createInputQueue, validateAnswers, contentText,
  sidecarOptions, INHERITED_SESSION_VARS, HOST_TERMINAL_VAR_PREFIXES, stripInheritedSession,
  PROTOCOL_VERSION, helloEvent,
  chromeEnabledByDefault, chromeExtraArgs, claudeGlobalConfigPath,
  runProbe, probeOptions, probeEnv, planUsage, managedMcpConfigPath, USAGE_METHOD, createCanonicalBridge,
  SETTINGS_DELIVERY, CLAUDE_CODE_MIN,
} from './bridge.mjs';
import { runnerQueryOptions } from './runner-core.mjs';

test('helpers: content text, question answers and the input queue', async () => {
  assert.equal(contentText([{ type: 'text', text: 'a' }, { type: 'image' }]), 'a\n[image]');
  const questions = [{ question: 'Which color?' }];
  assert.equal(validateAnswers(questions, { 'Which color?': 'Red, Blue' }), null);
  assert.match(validateAnswers(questions, { 'Which color?': ' ' }), /^unanswered: Which color\?$/);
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
  // The stdio session always asks for a suggested next message (crow#1734).
  assert.equal(bare.promptSuggestions, true);
});

// crow#1797: crowd started from a cmux terminal hands cmux's variables to every
// runner. With them, cmux's `claude` wrapper adds `--settings`, which Claude
// Code refuses next to a review's `--initialize-fields=settings`.
test('host-terminal variables never reach the child claude', () => {
  assert.deepEqual(HOST_TERMINAL_VAR_PREFIXES, ['CMUX_']);
  const env = {
    PATH: '/Applications/cmux.app/Contents/Resources/bin:/Users/op/.local/bin:/bin',
    CMUX_SURFACE_ID: 'surface-1', CMUX_SOCKET_PATH: '/tmp/cmux.sock', CMUX_WORKSPACE_ID: 'w',
    CMUX_CUSTOM_CLAUDE_PATH: '/x', CLAUDECODE: '1', HOME: '/Users/op', XCMUX_KEEP: 'kept',
  };
  const stripped = stripInheritedSession(env);
  assert.deepEqual(Object.keys(stripped).filter((k) => k.startsWith('CMUX_')), []);
  assert.equal(stripped.CLAUDECODE, undefined);
  // Only the prefix counts, and nothing else is touched.
  assert.equal(stripped.XCMUX_KEEP, 'kept');
  assert.equal(stripped.HOME, '/Users/op');
  assert.equal(stripped.PATH, env.PATH);
  assert.equal(env.CMUX_SURFACE_ID, 'surface-1'); // the parent env is not mutated
  // Every child env goes through it: the stdio session, the runner (a review
  // passes settings) and the account probe.
  const review = runnerQueryOptions({ cwd: '/r', env, settingSources: ['user'], settings: { hooks: {} } });
  for (const o of [sidecarOptions({ cwd: '/w', env }), review]) {
    assert.deepEqual(Object.keys(o.env).filter((k) => k.startsWith('CMUX_')), []);
  }
  assert.deepEqual(Object.keys(probeEnv(env)).filter((k) => k.startsWith('CMUX_')), []);
});

// crow#1682: a `claude` the SDK spawns has no Claude in Chrome tools unless it
// is given --chrome, whatever the operator's "Enabled by default" says.
test('Claude in Chrome: --chrome when on, --no-chrome when off, thinking-display kept', () => {
  const on = sidecarOptions({ cwd: '/w', env: {}, thinkingDisplay: 'summarized', chrome: true });
  assert.deepEqual(on.extraArgs, { 'thinking-display': 'summarized', chrome: null });
  const off = sidecarOptions({ cwd: '/w', env: {}, thinkingDisplay: 'summarized', chrome: false });
  assert.deepEqual(off.extraArgs, { 'thinking-display': 'summarized', 'no-chrome': null });
  assert.deepEqual(sidecarOptions({ cwd: '/w', env: {}, chrome: true }).extraArgs, { chrome: null });
  // Unsaid: no flag at all (an older caller's options are unchanged).
  assert.deepEqual(sidecarOptions({ cwd: '/w', env: {}, thinkingDisplay: 'omitted' }).extraArgs,
    { 'thinking-display': 'omitted' });
  assert.equal('extraArgs' in sidecarOptions({ cwd: '/w', env: {} }), false);
  assert.deepEqual(chromeExtraArgs(undefined), {});
  assert.deepEqual(chromeExtraArgs('yes'), {});
});

test("Claude in Chrome's default is the operator's global config, read where the spawned claude reads it", () => {
  assert.equal(claudeGlobalConfigPath({}, '/Users/op'), '/Users/op/.claude.json');
  assert.equal(claudeGlobalConfigPath({ CLAUDE_CONFIG_DIR: ' /Users/op/.claude-work ' }, '/Users/op'),
    '/Users/op/.claude-work/.claude.json');
  assert.equal(claudeGlobalConfigPath({ CLAUDE_CONFIG_DIR: '' }, '/Users/op'), '/Users/op/.claude.json');

  const files = {
    '/h/.claude.json': JSON.stringify({ claudeInChromeDefaultEnabled: true }),
    '/acct/.claude.json': JSON.stringify({ claudeInChromeDefaultEnabled: false }),
    '/unset/.claude.json': JSON.stringify({ cachedChromeExtensionInstalled: true }),
    '/truthy/.claude.json': JSON.stringify({ claudeInChromeDefaultEnabled: 'true' }),
    '/bad/.claude.json': '{not json',
    '/null/.claude.json': 'null',
  };
  const readFile = (p) => {
    if (!(p in files)) throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' });
    return files[p];
  };
  const on = (env) => chromeEnabledByDefault(env, { readFile, home: '/h' });
  assert.equal(on({}), true);
  // An account's own config folder decides for that account.
  assert.equal(on({ CLAUDE_CONFIG_DIR: '/acct' }), false);
  for (const dir of ['/unset', '/truthy', '/bad', '/null', '/missing']) {
    assert.equal(on({ CLAUDE_CONFIG_DIR: dir }), false, dir);
  }
});

// The first stdout line names the protocol and SDK versions, so a reader (and
// scripts/build-agent-runtime.sh's start check) can tell what it runs. Runs the
// real sidecar.mjs; it makes no API call until a `message`, and stdin EOF ends
// it.
test('the first stdout line is hello', async () => {
  const child = spawn(process.execPath, ['sidecar.mjs', '--cwd', process.cwd(), '--claude', '/nonexistent/claude',
    '--session-id', '5E1C0A55-1613-4A7E-9C2B-0D5A6E1F3B21'], {
    cwd: new URL('.', import.meta.url),
    // A config folder that doesn't exist: the sidecar reads Claude in
    // Chrome's default from it, never from the operator's ~/.claude.json.
    env: { ...process.env, CLAUDE_CONFIG_DIR: '/nonexistent/crow-test-claude-config' },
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
    settingsDelivery: 'initialize',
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

// A review runner (crow#1635) loads only the operator's own settings and
// gets Crow's hooks and allowlist as flag settings: the option builder passes
// both through as crowd sent them, and adds nothing from the clone.
test('the review option builder passes settingSources and settings through unchanged', () => {
  const settings = {
    permissions: { allow: ['Bash(crow *)', 'Bash(gh api repos:*)'] },
    sandbox: { enabled: true },
    hooks: { SessionStart: [{ hooks: [{ type: 'command', command: "'/bin/crow' hook-event --session S --event SessionStart", timeout: 5 }] }] },
  };
  const before = JSON.stringify(settings);
  const o = runnerQueryOptions({
    cwd: '/dev/crow-reviews/widgets-pr-7', claude: '/c', permissionMode: 'auto', env: {},
    settingSources: ['user'], settings,
  });
  assert.deepEqual(o.settingSources, ['user']);
  assert.equal(o.settings, settings);
  assert.equal(JSON.stringify(o.settings), before, 'not copied, merged or rewritten');
  assert.equal(o.permissionMode, 'auto');
  assert.equal('continue' in o, false);

  // A work session's runner sends neither: Claude Code's sources, no flag settings.
  const work = runnerQueryOptions({ cwd: '/w', claude: '/c', env: {} });
  assert.deepEqual(work.settingSources, ['user', 'project', 'local']);
  assert.equal(work.settings, undefined);
});

// crow#1759: Agent SDK 0.3.345 deprecated leaving `settingsDelivery` unset.
// Every query sets it, so a review's flag settings (its hooks and allowlist)
// and the hook switch-off go to Claude Code over stdin, not on its command line.
test('every query sends its inline settings over stdin, not on the command line', () => {
  assert.equal(SETTINGS_DELIVERY, 'initialize');
  const review = runnerQueryOptions({ cwd: '/r', claude: '/c', env: {}, settingSources: ['user'], settings: { hooks: {} } });
  assert.equal(review.settingsDelivery, 'initialize');
  assert.equal(runnerQueryOptions({ cwd: '/w', claude: '/c', env: {} }).settingsDelivery, 'initialize');
  assert.equal(sidecarOptions({ cwd: '/w', env: {} }).settingsDelivery, 'initialize');
  assert.equal(sidecarOptions({ cwd: '/w', env: {}, disableSettingsHooks: false }).settingsDelivery, 'initialize');
  const probe = probeOptions({ claude: '/c', env: {}, hasManagedMcp: false });
  assert.deepEqual([probe.settings, probe.settingsDelivery], [{ disableAllHooks: true }, 'initialize']);
  // Nothing sets `mcpServersDelivery`: the SDK's default is already 'initialize'
  // (0.3.333), and the floor below covers the 2.1.326 it needs.
  assert.equal('mcpServersDelivery' in review, false);
});

// 'initialize' needs Claude Code 2.1.327; crowd's host check refuses an older
// one (`AgentRuntimeHost.claudeMinimum`). The two must name the same version.
test('the bundle\'s Claude Code floor is the one crowd checks', () => {
  assert.equal(CLAUDE_CODE_MIN, '2.1.327');
  const swift = readFileSync(new URL('../../CrowCore/Sources/CrowCore/Agent/AgentRuntimeHost.swift', import.meta.url), 'utf8');
  const m = swift.match(/static let claudeMinimum = AgentRuntimeVersion\(major: (\d+), minor: (\d+), patch: (\d+)\)/);
  assert.ok(m, 'AgentRuntimeHost.claudeMinimum not found');
  assert.equal(m.slice(1, 4).join('.'), CLAUDE_CODE_MIN);
});
