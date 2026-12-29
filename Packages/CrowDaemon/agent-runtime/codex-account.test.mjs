// Codex's sign-in and usage probe (crow#1875): codex-account.mjs against a
// fake app-server, frames hand-written from the vendored rust-v0.171.0 schema
// (GetAccountResponse, GetAccountRateLimitsResponse). The signed-out answer is
// the one a scratch, signed-out Codex 0.171.0 gave; no signed-in Codex was
// recorded (Crow never signs one in), so those answers are written by hand.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { ACCOUNT_PROBE_TIMEOUT_MS, CLOSE_GRACE_MS, accountRateLimits, accountState, probeCodexAccount } from './codex-account.mjs';
import { KILL_GRACE_MS } from './codex-app-server.mjs';

function fakeAppServer(answers = {}, { initialize = () => ({ codexVersion: '0.171.0' }) } = {}) {
  const sent = [];
  const c = {
    opts: null,
    closed: false,
    async initialize(params) { sent.push(['initialize', params]); return initialize(params); },
    async request(method, params) {
      sent.push([method, params]);
      const answer = answers[method];
      if (!answer) throw new Error(`no answer for ${method}`);
      return answer(params);
    },
    async close() { c.closed = true; },
    methods: () => sent.map(([m]) => m),
    params: (method) => sent.filter(([m]) => m === method).map(([, p]) => p),
  };
  return { c, spawn: (opts) => { c.opts = opts; return c; } };
}

const SIGNED_OUT = { account: null, userId: null, requiresOpenaiAuth: true, workspaceRouting: null };
const CHATGPT = { account: { type: 'chatgpt', email: 'dev@example.test', planType: 'plus' }, requiresOpenaiAuth: true };
const LIMITS = {
  rateLimits: {
    limitId: 'codex', primary: { usedPercent: 42, windowDurationMins: 300, resetsAt: 1798200000 },
    secondary: { usedPercent: 10, windowDurationMins: 10080, resetsAt: 1798700000 },
  },
  rateLimitsByLimitId: null,
};

test('signed out: account null and requiresOpenaiAuth, no usage asked, the app-server closed', async () => {
  const { c, spawn } = fakeAppServer({ 'account/read': () => SIGNED_OUT });
  const out = await probeCodexAccount({ codexPath: '/opt/codex/bin/codex', spawnAppServer: spawn, env: { HOME: '/h' }, cwd: '/h' });
  assert.deepEqual(out, {
    type: 'codex_account', ok: true, codex_version: '0.171.0', state: 'signed_out', method: null, plan_type: null,
    requires_openai_auth: true, usage: null, problem: null,
  });
  assert.deepEqual(c.methods(), ['initialize', 'account/read']);
  assert.deepEqual(c.params('account/read')[0], { refreshToken: false }, 'never refreshes a token');
  assert.equal(c.opts.codexPath, '/opt/codex/bin/codex');
  assert.equal(c.opts.cwd, '/h');
  assert.equal(c.closed, true);
});

test('signed in with ChatGPT: the plan, and the 5-hour and weekly windows; never the email', async () => {
  const { c, spawn } = fakeAppServer({ 'account/read': () => CHATGPT, 'account/rateLimits/read': () => LIMITS });
  const out = await probeCodexAccount({ codexPath: '/c', spawnAppServer: spawn });
  assert.equal(out.ok, true);
  assert.equal(out.state, 'signed_in');
  assert.equal(out.method, 'chatgpt');
  assert.equal(out.plan_type, 'plus');
  assert.deepEqual(out.usage, {
    rate_limits_available: true,
    rate_limits: [
      { window: 'five_hour', status: 'allowed', used_percent: 42, resets_at: new Date(1798200000 * 1000).toISOString() },
      { window: 'seven_day', status: 'allowed', used_percent: 10, resets_at: new Date(1798700000 * 1000).toISOString() },
    ],
  });
  assert.equal(JSON.stringify(out).includes('dev@example.test'), false);
  assert.deepEqual(c.methods(), ['initialize', 'account/read', 'account/rateLimits/read']);
  assert.equal(c.closed, true);
});

test('an API key or a provider of its own needs no usage read; a failed usage read keeps the sign-in', async () => {
  const apiKey = fakeAppServer({ 'account/read': () => ({ account: { type: 'apiKey' }, requiresOpenaiAuth: true }) });
  const key = await probeCodexAccount({ codexPath: '/c', spawnAppServer: apiKey.spawn });
  assert.equal(key.state, 'signed_in');
  assert.equal(key.method, 'apiKey');
  assert.equal(key.usage, null);
  assert.deepEqual(apiKey.c.methods(), ['initialize', 'account/read']);

  const own = fakeAppServer({ 'account/read': () => ({ account: null, requiresOpenaiAuth: false }) });
  assert.equal((await probeCodexAccount({ codexPath: '/c', spawnAppServer: own.spawn })).state, 'not_required');

  const failing = fakeAppServer({ 'account/read': () => CHATGPT, 'account/rateLimits/read': () => { throw new Error('backend 503'); } });
  const out = await probeCodexAccount({ codexPath: '/c', spawnAppServer: failing.spawn });
  assert.equal(out.ok, true);
  assert.equal(out.state, 'signed_in');
  assert.deepEqual(out.usage, { rate_limits: [], rate_limits_available: false });
});

test('a Codex that refuses, fails or never answers is ok: false with why, and is closed', async () => {
  const old = fakeAppServer({}, { initialize: () => { throw new Error('Codex 0.170.0 is older than 0.171.0, the oldest Crow runs on the SDK runtime'); } });
  const refused = await probeCodexAccount({ codexPath: '/c', spawnAppServer: old.spawn });
  assert.equal(refused.ok, false);
  assert.match(refused.problem, /older than 0.171.0/);
  assert.equal(old.c.closed, true);

  const hung = fakeAppServer({ 'account/read': () => new Promise(() => {}) });
  const slow = await probeCodexAccount({ codexPath: '/c', spawnAppServer: hung.spawn, timeoutMs: 30 });
  assert.equal(slow.ok, false);
  assert.match(slow.problem, /didn't answer account\/read/);
  assert.equal(hung.c.closed, true);

  const broken = await probeCodexAccount({ codexPath: '/c', spawnAppServer: () => { throw new Error('spawn ENOENT'); } });
  assert.equal(broken.ok, false);
  assert.match(broken.problem, /ENOENT/);
  // Even a Codex that ignores SIGTERM ends inside crowd's wait, so its reason is the one shown.
  assert.ok(ACCOUNT_PROBE_TIMEOUT_MS + CLOSE_GRACE_MS + KILL_GRACE_MS < 15_000, 'codexAccountTimeout');
});

test('the account\'s state and windows from the raw answers', () => {
  assert.deepEqual(accountState(SIGNED_OUT), { state: 'signed_out', method: null, plan_type: null, requires_openai_auth: true });
  assert.deepEqual(accountState(null), { state: 'not_required', method: null, plan_type: null, requires_openai_auth: false });
  // Codex's own limit first, then another, each window once.
  const multi = accountRateLimits({
    rateLimits: { primary: { usedPercent: 1, windowDurationMins: 300 } },
    rateLimitsByLimitId: {
      other: { primary: { usedPercent: 5, windowDurationMins: 300 } },
      codex: { primary: { usedPercent: 100, windowDurationMins: 300 }, secondary: { usedPercent: 20, windowDurationMins: 10080 } },
    },
  });
  assert.deepEqual(multi.map((l) => [l.window, l.status, l.used_percent]), [
    ['five_hour', 'rejected', 100], ['seven_day', 'allowed', 20], ['other:five_hour', 'allowed', 5],
  ]);
  assert.deepEqual(accountRateLimits({ rateLimits: { primary: null, secondary: null } }), []);
  assert.deepEqual(accountRateLimits(undefined), []);
});
