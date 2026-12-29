// Antigravity's version and whether it is signed in, asked of `agy` itself
// (crow#2044, ADR 0050): crowd's host check runs `node agent-runner.mjs
// --antigravity-account <agy>` and reads the one JSON line it prints.
//
// It runs `agy --version`, then `agy login --status`, whose exit code is the
// answer: 0 signed in, 1 signed out. What that command prints can name the
// account, so it goes nowhere: not into the answer, a problem or the log. No
// token and no file of `agy`'s is read.
//
// `signed_out` is a warning, never a reason not to start: an API key of the
// operator's own needs no sign-in, and this command doesn't look for one.

import { tmpdir } from 'node:os';
import { acpChildEnv } from './acp-bridge.mjs';
import { acpVersionProblem } from './acp-profile.mjs';
import { antigravityEnv, antigravityProfile } from './antigravity-profile.mjs';
import { spawnProcessGroup, killGroup } from './claude-process.mjs';
import { oneLine } from './runtime-events.mjs';

/** For both commands together. crowd waits longer than this (`antigravityAccountTimeout`), so the reason reaches the operator. */
export const ANTIGRAVITY_PROBE_TIMEOUT_MS = 20_000;
export const ANTIGRAVITY_SIGN_IN_COMMAND = 'agy login';
const VERSION_RE = /\b(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)\b/;

/** Run it to its end: `{code, signal, stdout}`. Rejects when it can't start, or takes too long. */
function run({ binary, args, env, cwd, timeoutMs, spawnGroup }) {
  return new Promise((resolve, reject) => {
    let stdout = '';
    let timer = null;
    const { child } = spawnGroup({ command: binary, args, cwd, env }, { label: 'crow-antigravity' });
    child.once('error', (e) => { clearTimeout(timer); reject(e); });
    // Not `exit`: what it printed can still be on its way then.
    child.once('close', (code, signal) => {
      clearTimeout(timer);
      if (code === 126 || code === 127) reject(new Error(`${binary} couldn't be run`)); else resolve({ code, signal, stdout });
    });
    child.stdout.setEncoding('utf8').on('data', (text) => { if (stdout.length < 65_536) stdout += text; });
    // It asks nothing: a prompt that waited for an answer would end here.
    child.stdin.on('error', () => {});
    child.stdin.end();
    timer = setTimeout(() => {
      killGroup(child.pid, 'SIGKILL');
      reject(new Error(`\`agy ${args.join(' ')}\` didn't answer in ${Math.round(timeoutMs / 1000)} s`));
    }, timeoutMs);
  });
}

/**
 * Always resolves, with `{type: 'antigravity_account', ok, antigravity_version,
 * state, sign_in_command, problem}`. `ok: false` names why in `problem`.
 *
 * @param {object}   deps
 * @param {string}   deps.binary
 * @param {object}   [deps.env]
 * @param {number}   [deps.timeoutMs]
 * @param {Function} [deps.spawnGroup]  claude-process.mjs `spawnProcessGroup`.
 */
export async function probeAntigravityAccount({ binary, env = process.env, cwd = tmpdir(), timeoutMs = ANTIGRAVITY_PROBE_TIMEOUT_MS, spawnGroup = spawnProcessGroup }) {
  const out = { type: 'antigravity_account', ok: false, antigravity_version: null, state: null, sign_in_command: ANTIGRAVITY_SIGN_IN_COMMAND, problem: null };
  const until = Date.now() + timeoutMs;
  const ask = (args) => run({ binary, args, env: antigravityEnv(acpChildEnv(env)), cwd, timeoutMs: Math.max(1, until - Date.now()), spawnGroup });
  try {
    const version = await ask(['--version']);
    const found = VERSION_RE.exec(version.stdout);
    out.antigravity_version = found ? found[1] : null;
    if (!found) throw new Error('`agy --version` gave no version');
    const old = acpVersionProblem(antigravityProfile, out.antigravity_version);
    if (old) throw new Error(old);
    const status = await ask(['login', '--status']);
    if (status.code !== 0 && status.code !== 1) throw new Error(`\`agy login --status\` ended with ${status.signal || `code ${status.code}`}`);
    out.state = status.code === 0 ? 'signed_in' : 'signed_out';
    out.ok = true;
  } catch (e) {
    out.problem = oneLine(String((e && e.message) || e), 300);
  }
  return out;
}
