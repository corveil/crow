// Grok Build's version and whether it is signed in, asked of Grok itself
// (crow#2042, ADR 0050): crowd's host check runs `node agent-runner.mjs
// --grok-account <grok>` and reads the one JSON line it prints.
//
// It starts a `grok agent stdio` of its own, sends ACP's `initialize`, reads
// the ways to sign in that its answer lists, and ends it. No session is made
// and nothing is sent to a model. The list has names only: `cached_token` is a
// stored sign-in and `xai.api_key` a key in the environment or the config.
// Grok's two requests that return a secret (`x.ai/auth/getBearerToken`,
// `x.ai/getApiKey`) are never sent, and `auth.json` isn't read.
//
// `signed_out` is a warning, never a reason not to start: a workspace's
// gateway, or a model of the user's own, needs no sign-in.

import { tmpdir } from 'node:os';
import { spawnAcpAgent } from './acp-client.mjs';
import { acpChildEnv } from './acp-bridge.mjs';
import { acpVersionProblem } from './acp-profile.mjs';
import { grokProfile } from './grok-profile.mjs';
import { oneLine } from './runtime-events.mjs';

/** With the close after it, the probe ends inside crowd's own wait for it (35 s, `grokAccountTimeout`), so its reason reaches the operator. 2.x can take longer on a busy Mac, and the check then says so. */
export const GROK_PROBE_TIMEOUT_MS = 28_000;
export const GROK_PROBE_CLOSE_GRACE_MS = 1_000;
export const GROK_SIGN_IN_COMMAND = 'grok login';

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }

/** `signed_in`, `environment` (no stored sign-in, but a key) or `signed_out`, from `initialize`'s answer. Null: it lists nothing. */
export function signInState(answer) {
  if (!isRecord(answer) || !Array.isArray(answer.authMethods)) return null;
  const ids = answer.authMethods.filter(isRecord).map((m) => m.id);
  return ids.includes('cached_token') ? 'signed_in' : ids.includes('xai.api_key') ? 'environment' : 'signed_out';
}

/**
 * Always resolves, with `{type: 'grok_account', ok, grok_version, state,
 * sign_in_command, problem}`. `ok: false` names why in `problem`.
 *
 * @param {object}   deps
 * @param {string}   deps.binary
 * @param {object}   [deps.env]
 * @param {number}   [deps.timeoutMs]
 * @param {Function} [deps.spawnAgent]  acp-client.mjs `spawnAcpAgent`, for a test to replace.
 */
export async function probeGrokAccount({ binary, env = process.env, cwd = tmpdir(), timeoutMs = GROK_PROBE_TIMEOUT_MS, spawnAgent = spawnAcpAgent }) {
  const out = { type: 'grok_account', ok: false, grok_version: null, state: null, sign_in_command: GROK_SIGN_IN_COMMAND, problem: null };
  let client = null;
  try {
    // Outside any project, so it reads none of one's settings.
    client = spawnAgent({ name: grokProfile.name, command: binary, args: ['agent', '--no-leader', 'stdio'], cwd, env: acpChildEnv(env) });
    const answer = await client.initialize({ clientInfo: { name: 'crow', title: 'Crow', version: '0' }, clientCapabilities: {}, timeoutMs });
    out.grok_version = grokProfile.versionOf(answer);
    const old = acpVersionProblem(grokProfile, out.grok_version);
    if (old) throw new Error(old);
    out.state = signInState(answer);
    if (!out.state) throw new Error('Grok Build didn\'t say how it is signed in');
    out.ok = true;
  } catch (e) {
    out.problem = e && e.kind === 'timeout' ? `Grok Build didn't answer in ${Math.round(timeoutMs / 1000)} s` : oneLine(String((e && e.message) || e), 300);
  } finally {
    if (client) {
      try { await client.close({ graceMs: GROK_PROBE_CLOSE_GRACE_MS }); } catch (_) { /* gone already */ }
    }
  }
  return out;
}
