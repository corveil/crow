// Test support for the OpenCode runner (crow#2036): plays a transcript in
// fixtures/opencode/runner/ through opencode-bridge.mjs, as the runner would,
// and returns the contract events it emitted. Not a test file itself.
//
// A transcript is NDJSON. Its first line is the header: `format`, `opencode`
// (the version recorded), `scenario`, and `start` (`at`, the bridge's
// `options`, its `env` with fake keys only, and a gateway's models). Each other
// line is one thing that happened, in order, `t` ms after the start:
//
//   {t, s, req, method, path, query?, body?}   the bridge asked server `s`
//   {t, s, res, data | error}                  its answer
//   {t, s, event}                              one of OpenCode's events
//   {t, crowd: {op, ...}}                      crowd did something
//
// A request is compared with what the bridge asks now, whole: its path, its
// query and its body, rules included (a changed rule is recorded anew; the
// brief is BRIEF_MARK, so new words need no OpenCode). One the transcript doesn't
// have, or one it has that never comes, fails the replay. The clock is fake and
// follows `t`, so the coalescing timers fire as they did live.

import { readFileSync, readdirSync } from 'node:fs';
import { isDeepStrictEqual } from 'node:util';
import { createOpencodeBridge } from '../../opencode-bridge.mjs';
import { OpencodeServerError } from '../../opencode-server.mjs';
import { OPENCODE_BRIEF } from '../../question-brief.mjs';
import { SESSION_ID, fakeClock } from '../harness.mjs';

export const TRANSCRIPT_FORMAT = 'crow.opencode-runner.v1';
/** Stands for Crow's brief in a transcript. */
export const BRIEF_MARK = '<the brief>';
export const RUNNER_TRANSCRIPTS = new URL('./runner/', import.meta.url);

/** Every scenario: `<name>` for `runner/<name>.ndjson`, paired with the golden `opencode-<name>.json`. */
export const RUNNER_SCENARIOS = readdirSync(RUNNER_TRANSCRIPTS)
  .filter((f) => f.endsWith('.ndjson')).map((f) => f.replace(/\.ndjson$/, '')).sort();

export function readTranscript(name) {
  const [header, ...entries] = readFileSync(new URL(`${name}.ndjson`, RUNNER_TRANSCRIPTS), 'utf8').trim().split('\n')
    .map((l) => JSON.parse(l, (_key, v) => (v === BRIEF_MARK ? OPENCODE_BRIEF : v)));
  if (header.format !== TRANSCRIPT_FORMAT) throw new Error(`${name}: unknown format ${header.format}`);
  return { header, entries };
}

const tick = () => new Promise((resolve) => { setImmediate(resolve); });
/** Let everything the bridge does by itself happen. */
async function settle() { for (let i = 0; i < 6; i += 1) await tick(); }

/** Play transcript `name`. Resolves `{events, bridge, fatal, clock, transcript}`; throws where the bridge does something else. */
export async function playTranscript(name, { transcript = readTranscript(name), limits } = {}) {
  const { start } = transcript.header;
  const clock = fakeClock(Date.parse(start.at));
  const began = clock.now();
  const events = [];
  const fatal = [];
  const servers = [];
  /** What the bridge asked that no entry has matched yet. */
  const asked = [];
  const answers = new Map();

  const spawnServer = ({ onEvent }) => {
    const s = servers.length + 1;
    let ended = null;
    let exit;
    const exited = new Promise((resolve) => { exit = resolve; });
    const listeners = new Set();
    const waiting = new Set();
    const end = (kind) => {
      if (ended) return;
      ended = new OpencodeServerError(kind, `OpenCode's server was ${kind}`);
      for (const reject of waiting) reject(ended);
      for (const l of listeners) l(ended);
      exit({ code: 0, signal: null });
    };
    const server = {
      onEvent, ready: Promise.resolve(), exited, version: transcript.header.opencode,
      request(method, path, { query, body } = {}) {
        if (ended) return Promise.reject(ended);
        return new Promise((resolve, reject) => {
          waiting.add(reject);
          // As JSON carries them: what is undefined isn't sent.
          asked.push({ s, method, path, query, body: body === undefined ? undefined : JSON.parse(JSON.stringify(body)), resolve, reject });
        });
      },
      onTerminated(l) { if (ended) l(ended); else listeners.add(l); },
      retire() { end('retired'); },
      close() { end('closed'); return exited; },
      get terminationError() { return ended; },
    };
    servers.push(server);
    return server;
  };

  const bridge = createOpencodeBridge({
    sessionId: SESSION_ID, crowVersion: '0.0.0', env: start.env, options: start.options, clock, limits,
    emit: (event) => events.push(event), onFatal: (why) => fatal.push(why), spawnServer,
    ensureFiles: () => '/crow/opencode/plugin', readVersion: async () => transcript.header.opencode,
    startRelay: async () => ({ url: 'http://127.0.0.1:1/v1', token: 'relay-token', close() {} }), readModels: async () => start.gateway_models,
  });
  const loading = bridge.load();
  loading.catch(() => {});

  const fail = (n, what) => { throw new Error(`${name}, entry ${n + 1}: ${what}`); };
  for (const [n, e] of transcript.entries.entries()) {
    await settle();
    if (began + e.t > clock.now()) clock.advance(began + e.t - clock.now());
    await settle();
    if (e.req) {
      const i = asked.findIndex((a) => a.s === e.s && a.method === e.method && a.path === e.path && isDeepStrictEqual(a.query, e.query) && isDeepStrictEqual(a.body, e.body));
      if (i === -1) {
        const near = asked.find((a) => a.path === e.path);
        fail(n, `the bridge didn't ask ${e.method} ${e.path} ${JSON.stringify(e.body)}${near ? `; it asked with ${JSON.stringify(near.body)}` : ''}`);
      }
      answers.set(e.res || e.req, asked.splice(i, 1)[0]);
    } else if (e.res) {
      const a = answers.get(e.res);
      if (e.error) a.reject(new OpencodeServerError(e.error.kind, e.error.message, { status: e.error.status, tag: e.error.tag }));
      else a.resolve(e.data);
    } else if (e.event) servers[e.s - 1].onEvent(e.event);
    else if (e.crowd) {
      const { op, options } = e.crowd;
      if (op === 'load') { if (n > 0) bridge.load().catch(() => {}); }
      else if (op === 'set_options') bridge.setOptions(options);
      else if (op === 'force_stop') bridge.forceStop();
      else {
        const problem = bridge.handle(e.crowd);
        if (problem) fail(n, `the bridge refused ${op}: ${problem}`);
      }
    }
  }
  await settle();
  await loading;
  if (asked.length) throw new Error(`${name}: the bridge also asked ${asked.map((a) => `${a.method} ${a.path}`).join(', ')}`);
  await bridge.close();
  return { events, bridge, fatal, clock, transcript };
}
