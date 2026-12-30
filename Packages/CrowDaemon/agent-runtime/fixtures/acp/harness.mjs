// Test support for the ACP bridge (crow#2041): a bridge over an agent in this
// process, on a fake clock, and a recording played back as one. Not a test
// file itself.

import { readFileSync, readdirSync } from 'node:fs';
import { setImmediate as tick } from 'node:timers/promises';
import { createAcpClient } from '../../acp-client.mjs';
import { createAcpBridge } from '../../acp-bridge.mjs';
import { SELF_TURN_QUIET_MS } from '../../acp-events.mjs';
import { SESSION_ID, fakeClock, schemaErrors } from '../harness.mjs';
import { mockSpawn } from './mock-agent.mjs';
import { mockProfile } from './profiles.mjs';

export const RECORDINGS = new URL('../grok/recordings/', import.meta.url);
export const ANTIGRAVITY_RECORDINGS = new URL('../antigravity/recordings/', import.meta.url);

/** A UUID the tests name by a number. */
export const uuid = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;

/** Wait for `ready()`, giving the streams their turns. Fails after many of them. */
export async function until(ready, what = 'the condition') {
  for (let i = 0; i < 2000; i += 1) {
    const v = ready();
    if (v) return v;
    await tick();
  }
  throw new Error(`gave up waiting for ${what}`);
}

/** Let everything already on its way arrive. */
export async function quiet(n = 40) { for (let i = 0; i < n; i += 1) await tick(); }

/** The contract's errors for an event. The mock isn't in its list of harnesses, so that field is swapped. */
export function contractErrors(event) {
  const e = event.type === 'session.started' && event.payload.harness === 'mock' ? { ...event, payload: { ...event.payload, harness: 'opencode' } } : event;
  const errors = schemaErrors(e);
  return errors ? `${event.type}: ${JSON.stringify(errors)}\n${JSON.stringify(event)}` : null;
}

/**
 * A bridge over the mock. `config` is the mock's, or a list with one for
 * each start.
 */
export function startBridge({ profile = mockProfile(), config = {}, options = {}, make, ...deps } = {}) {
  const events = [];
  const logs = [];
  const fatal = [];
  const modes = [];
  const clock = fakeClock();
  const mock = mockSpawn(createAcpClient, config, make ? { make } : {});
  const bridge = createAcpBridge({
    profile, sessionId: SESSION_ID, clock, emit: (e) => events.push(e), log: (l) => logs.push(l), onFatal: (w) => fatal.push(w),
    onPermissionMode: (m) => modes.push(m), env: { PATH: '/bin' }, spawnAgent: mock.spawnAgent, ...deps,
    options: { cwd: '/work', binary: '/bin/mock', ...options },
  });
  let n = 0;
  const t = {
    bridge, events, logs, fatal, modes, clock, mock,
    get agent() { return mock.last.agent; },
    ofType: (type) => events.filter((e) => e.type === type).map((e) => e.payload),
    notices: (code) => events.filter((e) => e.type === 'notice' && (!code || e.payload.code === code)).map((e) => e.payload),
    /** Each row as it is now, in the order they appeared. */
    get rows() {
      const rows = new Map();
      for (const e of events) if (e.type === 'item.upserted') rows.set(e.payload.item_id, e.payload);
      return Array.from(rows.values());
    },
    row: (kind) => t.rows.filter((r) => r.kind === kind).at(-1),
    /** Send a message; returns its number, for `uuid`. */
    send(text, more = {}) {
      n += 1;
      const problem = bridge.handle({ op: 'message', command_id: uuid(n), text, ...more });
      if (problem) throw new Error(problem);
      return n;
    },
    ended: (count) => until(() => t.ofType('turn.completed').length >= count, `${count} ended turns (${JSON.stringify(events.slice(-3))})`),
    request: (count = 1) => until(() => t.ofType('request.opened')[count - 1], `request ${count}`),
    respond: (request, answer) => bridge.handle({ op: 'respond', request_id: request.request_id, ...answer }),
    /** Send a message and wait for its turn to end. */
    async turn(text, more) { const before = t.ofType('turn.completed').length; t.send(text, more); await t.ended(before + 1); return t.ofType('turn.completed').at(-1); },
  };
  return t;
}

// --- Recordings ----------------------------------------------------------------------

export function recordings(from = RECORDINGS) {
  return readdirSync(from).flatMap((version) => readdirSync(new URL(`${version}/`, from))
    .filter((f) => f.endsWith('.ndjson')).map((f) => ({ version, scenario: f.replace('.ndjson', ''), file: `${version}/${f}` })));
}

export function readRecording(file, from = RECORDINGS) {
  return readFileSync(new URL(file, from), 'utf8').trim().split('\n').map((l) => JSON.parse(l));
}

/**
 * An agent that says what a recording says. What the client sends moves it on
 * to the same message in the recording; a request that isn't in it is
 * answered `{}`. `next()` is what the recording's client sent next.
 */
export function replayAgent(lines, { twice = false } = {}) {
  return ({ write, exit }) => {
    const received = [];
    const ids = new Map(); // the recording's request id → the client's
    let at = 1;
    const send = (frame) => write(`${JSON.stringify(frame)}\n`);
    const play = () => {
      while (at < lines.length && lines[at].type !== 'expect_outbound') {
        const { type, frame, code, signal } = lines[at];
        at += 1;
        if (type === 'runtime_exit') { exit(code, '', signal); return; }
        if (frame.method) { send(frame); if (twice && frame.id === undefined) send(frame); } else if (ids.has(frame.id)) send({ ...frame, id: ids.get(frame.id) });
      }
    };
    const seek = (matches) => {
      const i = lines.findIndex((l, n) => n >= at && l.type === 'expect_outbound' && matches(l.frame));
      if (i === -1) return null;
      at = i + 1;
      return lines[i].frame;
    };
    return {
      received,
      got: (method) => received.filter((m) => m.method === method).map((m) => m.params),
      next: () => (lines[at] && lines[at].frame) || null,
      /** The recording's next one is something a bridge doesn't send. */
      skip() { ids.delete(lines[at].frame.id); at += 1; play(); },
      line(text) {
        const m = JSON.parse(text);
        received.push(m);
        const found = seek((f) => (m.method ? f.method === m.method : !f.method && f.id === m.id));
        if (!found) { if (m.method && m.id !== undefined) send({ jsonrpc: '2.0', id: m.id, result: {} }); return; }
        if (m.id !== undefined && m.method) ids.set(found.id, m.id);
        play();
      },
    };
  };
}

/** The decision that sends what the recording's client answered. */
function answerLike(recorded, request) {
  const outcome = recorded.result && recorded.result.outcome;
  if (outcome === 'accepted') return { answers: Object.fromEntries(request.questions.map((q) => [q.id, [recorded.result.answers[q.question]].flat()])) };
  const { action, content } = recorded.result || {};
  if (action === 'accept') {
    // ACP's own form. The recorded values number the choices, and `<field>_other` has the operator's own words.
    const given = (q) => [content[q.id] || []].flat().map((n) => q.options[Number(n) - 1].label);
    return { answers: Object.fromEntries(request.questions.map((q) => [q.id, [...given(q), ...[content[`${q.id}_other`] || []].flat()]])) };
  }
  const option = outcome && outcome.optionId;
  if (/reject|^deny$/.test(option || '')) return { decision: 'decline' };
  if (/session/.test(option || '')) return { decision: 'accept_for_session' };
  return { decision: option ? 'accept' : 'decline' };
}

/** Run a recording through a bridge, doing what its client did. */
export async function playRecording(file, { profile, from = RECORDINGS, twice = false, options = {} }) {
  const lines = readRecording(file, from);
  const opens = lines.find((l) => l.type === 'expect_outbound' && /^session\/(new|load|resume)$/.test(l.frame.method));
  const resume = opens.frame.params.sessionId || null;
  const t = startBridge({ profile, make: replayAgent(lines, { twice }), options: { cwd: opens.frame.params.cwd, resume, importHistory: opens.frame.method === 'session/load', ...options } });
  try { await t.bridge.load(); } catch (e) { t.loadError = e; return t; }
  const answered = new Set();
  while (t.bridge.running) {
    const f = t.agent.next();
    if (!f) break;
    if (f.method === 'session/prompt') {
      // The recording's client waited after a turn the agent started by itself. So does the operator here.
      if (t.bridge.translator.selfTurnOpen) { t.clock.advance(SELF_TURN_QUIET_MS); await quiet(); }
      const text = f.params.prompt.filter((b) => b.type === 'text').map((b) => b.text).join('\n');
      const images = f.params.prompt.filter((b) => b.type === 'image').map((b) => ({ type: 'image', source: { type: 'base64', media_type: b.mimeType, data: b.data } }));
      const steers = profile.promptsJoin && t.bridge.translator.openTurnId;
      t.send(undefined, { content: [{ type: 'text', text }, ...images], ...(steers ? { mode: 'steer' } : {}) });
    } else if (f.method === 'session/cancel') {
      await until(() => t.bridge.translator.openTurnId, 'a turn to cancel');
      t.bridge.handle({ op: 'interrupt' });
    } else if (f.method === '_x.ai/interject') t.send(f.params.text, { mode: 'steer' });
    else if (f.method || !(await waitForRequest(t, answered))) t.agent.skip();
    else {
      const request = t.ofType('request.opened').find((r) => !answered.has(r.request_id));
      answered.add(request.request_id);
      const problem = t.respond(request, answerLike(f, request));
      if (problem) throw new Error(problem);
    }
    await until(() => t.agent.next() !== f, `the recording to go on from ${f.method || 'an answer'}`);
    await quiet();
  }
  await quiet();
  t.clock.advance(1000);
  return t;
}

async function waitForRequest(t, answered) {
  await quiet();
  return t.ofType('request.opened').some((r) => !answered.has(r.request_id));
}

/** The recordings whose events are goldens too (`grok-*.json`), by the golden's name: Swift and the web UI read those. */
export const GROK_GOLDENS = Object.freeze({
  'grok-1x-subagent': '1.0.122/subagent.ndjson', 'grok-1x-turn': '1.0.122/turn.ndjson', 'grok-2x-edits': '2.0.31/edits-for-session.ndjson',
  'grok-2x-rejection': '2.0.31/rejection.ndjson', 'grok-2x-subagent': '2.0.31/subagent.ndjson', 'grok-2x-turn': '2.0.31/turn.ndjson',
});

/** Antigravity's (`antigravity-*.json`), the same way. */
export const ANTIGRAVITY_GOLDENS = Object.freeze({
  'antigravity-failed-turn': '1.6.5/failed-requests.ndjson', 'antigravity-rejection': '1.6.5/rejection.ndjson', 'antigravity-self-started': '1.6.5/self-started.ndjson',
  'antigravity-subagent': '1.6.5/subagent-tools.ndjson', 'antigravity-turn': '1.6.5/turn.ndjson',
});
