// Runs the OpenCode bridge against a real `opencode` (crow#2036) for the
// recorder and the live tests: an empty home, a throwaway database, a mock
// model and fake keys, so nothing of the user's is read or changed.

import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { createOpencodeBridge } from '../../opencode-bridge.mjs';
import { SESSION_ID } from '../harness.mjs';
import { mockModel } from './mock-model.mjs';

/** The user's own provider, as their config would have it: the mock. */
export function userConfig(url) {
  const model = (name) => ({ name, limit: { context: 200000, output: 8000 }, capabilities: { tools: true } });
  return {
    model: 'mock/m1',
    providers: { mock: { name: 'Mock', package: '@opencode/ai/providers/openai-compatible', settings: { baseURL: url, apiKey: 'sk-citadel-TESTTESTTEST' }, models: { m1: model('M1'), m2: model('M2'), 'gpt-5-mock': model('GPT-5 mock') } } },
  };
}

/** A home, a git project in it with a few files, and a mock model configured. */
export async function liveWorld({ respond, config = {}, home = null, files = {} }) {
  const model = await mockModel(respond);
  const root = home || realpathSync(mkdtempSync(join(tmpdir(), 'crow-opencode-')));
  const cwd = join(root, 'project');
  if (!home) {
    mkdirSync(cwd);
    for (const [name, text] of Object.entries({ 'a.txt': 'one\n', '.env': 'S=1\n', ...files })) {
      mkdirSync(dirname(join(cwd, name)), { recursive: true });
      writeFileSync(join(cwd, name), text);
    }
    writeFileSync(join(root, 'outside.txt'), 'Outside the project.\n');
    const git = (...args) => execFileSync('git', args, { cwd, stdio: 'pipe', env: { PATH: process.env.PATH, HOME: root } });
    git('init', '-q');
    git('add', '.');
    git('-c', 'user.name=t', '-c', 'user.email=t@example.invalid', 'commit', '-qm', 'x');
  }
  mkdirSync(join(root, '.config', 'opencode'), { recursive: true });
  writeFileSync(join(root, '.config', 'opencode', 'opencode.json'), JSON.stringify({ ...userConfig(model.url), ...config }));
  const env = { PATH: process.env.PATH, HOME: root, TMPDIR: process.env.TMPDIR || tmpdir(), OPENCODE_DISABLE_MODELS_FETCH: '1' };
  return { model, root, cwd, env, close({ keep = false } = {}) { model.close(); if (!keep) rmSync(root, { recursive: true, force: true, maxRetries: 5 }); } };
}

let n = 0;
/** The next command id: fixed, so a recording's ids don't change from run to run. */
export function commandId() { n += 1; return `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`; }
export function resetCommandIds() { n = 0; }

/** A bridge on the real binary, with its events and a wait for one. */
export function liveBridge({ binary, world, options = {}, deps = {}, env = {} }) {
  const events = [];
  const waiters = new Set();
  const logs = [];
  const fatal = [];
  const bridge = createOpencodeBridge({
    sessionId: SESSION_ID, crowVersion: '0.0.0', env: { ...world.env, ...env }, log: (l) => logs.push(l), onFatal: (w) => fatal.push(w),
    options: { cwd: world.cwd, binary, ...options },
    ...deps,
    emit: (event) => { events.push(event); if (deps.emit) deps.emit(event); for (const w of Array.from(waiters)) w(event); },
  });
  return {
    bridge, events, logs, fatal,
    /** The first event from here on (or already here, `since`) that `match` takes. */
    until(match, { ms = 20_000, since = events.length } = {}) {
      const f = typeof match === 'string' ? (e) => e.type === match : match;
      const found = events.slice(since).find(f);
      if (found) return Promise.resolve(found);
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => { waiters.delete(check); reject(new Error(`no such event in ${ms} ms: ${f}\n${events.slice(-5).map((e) => JSON.stringify(e)).join('\n')}\n${logs.slice(-5).join('\n')}`)); }, ms);
        // The server keeps the process alive while there is something to wait for.
        timer.unref();
        const check = (e) => { if (f(e)) { clearTimeout(timer); waiters.delete(check); resolve(e); } };
        waiters.add(check);
      });
    },
    send(text, extra = {}) {
      const command_id = commandId();
      const problem = bridge.handle({ op: 'message', command_id, text, ...extra });
      if (problem) throw new Error(problem);
      return command_id;
    },
    respond(request, decision, extra = {}) {
      const problem = bridge.handle({ op: 'respond', request_id: request.payload.request_id, decision, ...extra });
      if (problem) throw new Error(problem);
    },
  };
}
