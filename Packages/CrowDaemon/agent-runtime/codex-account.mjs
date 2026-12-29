// Codex's sign-in and usage, asked of Codex itself (crow#1875, ADR 0042
// decision 8): crowd's host check runs `node agent-runner.mjs --codex-account
// <codex>` and reads the one JSON line it prints.
//
// It starts a `codex app-server` of its own over stdio, outside any session,
// and asks `account/read` (no token refresh). A ChatGPT sign-in is then asked
// `account/rateLimits/read`, whose 5-hour and weekly windows are mapped the
// way a session's `account/rateLimits/updated` is (codex-events.mjs
// `codexRateLimits`). Then the app-server is closed. Nothing else is read:
// never `$CODEX_HOME/auth.json` or any other credential file, and nothing is
// written. The answer names the sign-in method and plan, never the email.
//
// Signed out is `account: null` with `requiresOpenaiAuth: true` (probed on
// 0.179.0, ADR 0042). `account: null` without it is a provider that needs no
// OpenAI sign-in (an API key in its own config): `not_required`.

import { codexRateLimits } from './codex-events.mjs';
import { oneLine } from './runtime-events.mjs';

/**
 * How long Codex gets to answer. With the close after it (CLOSE_GRACE_MS, then
 * `KILL_GRACE_MS` for one that ignores SIGTERM) the probe still ends inside
 * crowd's own wait for it (15 s, `codexAccountTimeout`), so its reason reaches
 * the operator.
 */
export const ACCOUNT_PROBE_TIMEOUT_MS = 10_000;
/** How long the usage read may take before the probe answers without it. */
export const USAGE_READ_TIMEOUT_MS = 5_000;
/** How long the probe's app-server gets to exit once stdin closes. */
export const CLOSE_GRACE_MS = 1_000;

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }

/**
 * `account/read`'s answer as the probe's sign-in fields: `state` is
 * `signed_in`, `signed_out` or `not_required`; `method` the account's type
 * (`chatgpt`, `apiKey`, …) and `plan_type` its plan, when Codex names them.
 */
export function accountState(answer) {
  const a = isRecord(answer) ? answer : {};
  const account = isRecord(a.account) ? a.account : null;
  const requires = a.requiresOpenaiAuth === true;
  if (!account) return { state: requires ? 'signed_out' : 'not_required', method: null, plan_type: null, requires_openai_auth: requires };
  return {
    state: 'signed_in',
    method: typeof account.type === 'string' && account.type ? account.type : null,
    plan_type: typeof account.planType === 'string' && account.planType ? account.planType : null,
    requires_openai_auth: requires,
  };
}

/**
 * `account/rateLimits/read`'s answer as the contract's rate limits: Codex's
 * own limit (`rateLimitsByLimitId.codex`, else the single-bucket
 * `rateLimits`) first, then any other limit, each window named by length.
 */
export function accountRateLimits(answer) {
  const a = isRecord(answer) ? answer : {};
  const byId = isRecord(a.rateLimitsByLimitId) ? a.rateLimitsByLimitId : null;
  const snapshots = [];
  if (byId) {
    if (isRecord(byId.codex)) snapshots.push({ limitId: 'codex', ...byId.codex });
    for (const [id, snapshot] of Object.entries(byId)) {
      if (id !== 'codex' && isRecord(snapshot)) snapshots.push({ limitId: id, ...snapshot });
    }
  }
  if (!snapshots.length && isRecord(a.rateLimits)) snapshots.push(a.rateLimits);
  const out = [];
  const seen = new Set();
  for (const snapshot of snapshots) {
    for (const limit of codexRateLimits(snapshot)) {
      if (seen.has(limit.window)) continue;
      seen.add(limit.window);
      out.push(limit);
    }
  }
  return out;
}

function within(promise, ms, clock, what) {
  let timer = null;
  const deadline = new Promise((_, reject) => {
    timer = clock.setTimeout(() => reject(new Error(`Codex didn't answer ${what} in ${Math.round(ms / 1000)} s`)), ms);
  });
  return Promise.race([promise, deadline]).finally(() => clock.clearTimeout(timer));
}

/**
 * Ask a `codex app-server` for its sign-in and usage. Always resolves, with
 * `{type: 'codex_account', ok, codex_version, state, method, plan_type,
 * requires_openai_auth, usage: {rate_limits, rate_limits_available} | null,
 * problem}`; `ok: false` names why in `problem` (a Codex below the floor,
 * one that didn't start or answer).
 *
 * @param {object}   deps
 * @param {string}   deps.codexPath
 * @param {Function} deps.spawnAppServer  codex-app-server.mjs `spawnCodexAppServer`.
 * @param {object}   [deps.env]
 * @param {string}   [deps.cwd]           Where the app-server runs: no project's config is wanted.
 * @param {string}   [deps.crowVersion]
 * @param {object}   [deps.clock]
 * @param {number}   [deps.timeoutMs]
 */
export async function probeCodexAccount(deps) {
  const {
    codexPath, spawnAppServer, env = process.env, cwd = '/', crowVersion = null,
    clock = { setTimeout, clearTimeout }, timeoutMs = ACCOUNT_PROBE_TIMEOUT_MS, usageTimeoutMs = USAGE_READ_TIMEOUT_MS,
  } = deps;
  const out = {
    type: 'codex_account', ok: false, codex_version: null, state: null, method: null, plan_type: null,
    requires_openai_auth: null, usage: null, problem: null,
  };
  let client = null;
  try {
    client = spawnAppServer({ codexPath, cwd, env, clock, log: () => {} });
    const started = Date.now();
    const left = () => Math.max(1, timeoutMs - (Date.now() - started));
    const init = await within(client.initialize({
      clientInfo: { name: 'crow', title: 'Crow', version: crowVersion || '0.0.0' },
    }), left(), clock, 'initialize');
    out.codex_version = (init && init.codexVersion) || null;
    const account = await within(client.request('account/read', { refreshToken: false }, { timeoutMs: left() }), left(), clock, 'account/read');
    Object.assign(out, accountState(account));
    out.ok = true;
    if (out.state === 'signed_in' && out.method === 'chatgpt') {
      try {
        const limits = await within(client.request('account/rateLimits/read', undefined, { timeoutMs: Math.min(usageTimeoutMs, left()) }),
          Math.min(usageTimeoutMs, left()), clock, 'account/rateLimits/read');
        const rateLimits = accountRateLimits(limits);
        out.usage = { rate_limits: rateLimits, rate_limits_available: rateLimits.length > 0 };
      } catch (e) {
        // Sign-in stands without usage: the next session's updates fill it in.
        out.usage = { rate_limits: [], rate_limits_available: false };
      }
    }
  } catch (e) {
    out.ok = false;
    out.problem = oneLine(String((e && e.message) || e), 300);
  } finally {
    if (client) {
      try { await client.close({ graceMs: CLOSE_GRACE_MS }); } catch (_) { /* gone already */ }
    }
  }
  return out;
}
