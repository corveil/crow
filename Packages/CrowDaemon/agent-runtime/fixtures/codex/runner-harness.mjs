// Test support for the Codex runner (crow#1870): plays a runner transcript in
// fixtures/codex/runner/ through codex-bridge.mjs over the replay peer, the
// way the runner would, and returns the contract events it emitted. Not a
// test file itself: node --test runs only *.test.mjs here.
//
// A runner transcript is a replay transcript (replay.mjs) whose header's
// `metadata.start` holds the start options it was recorded with (`cwd`,
// `resume`, `permission_mode`, `gateway`, and the `env` the runner had, a
// fake key only) and `at`, the time the runner started. Its `turn/start`
// frames say what crowd sent: each one's `clientUserMessageId` is the
// message's command id and its `input` the message.
//
// A transcript where crowd did more than send messages (crow#1871: steer,
// answer a request, interrupt, change the options) lists what it did, in
// order, as the header's `metadata.crowd`: each entry is the bridge command
// (`{op, ...}`) and `at`, how many frames had passed when crowd sent it. The
// harness sends each one once the replay has played that far, so it reaches
// the bridge where it did live; the `turn/start` frames are then only
// compared, never read.
//
// A header whose `metadata.start` has `import_history` reads the thread's
// earlier turns back after the load, as the runner does (crow#1874): their
// events go first, before what the bridge sent while it loaded, and every
// event is numbered again in order, as the runner's `publish` numbers what
// it sends.
//
// The clock is fake and moves to each notification's `emittedAtMs` before the
// bridge reads it, so the coalescing timers fire as they would have live,
// whatever way the stream happens to be chunked.

import { readdirSync } from 'node:fs';
import { createCodexAppServerClient } from '../../codex-app-server.mjs';
import { createCodexBridge } from '../../codex-bridge.mjs';
import { SESSION_ID, fakeClock } from '../harness.mjs';
import { createReplayPeer, readTranscript } from './replay.mjs';

export const RUNNER_TRANSCRIPTS = new URL('./runner/', import.meta.url);

/** Every runner scenario: `<name>` for `runner/<name>.ndjson`, paired with the golden `codex-<name>.json`. */
export const RUNNER_SCENARIOS = readdirSync(RUNNER_TRANSCRIPTS)
  .filter((f) => f.endsWith('.ndjson')).map((f) => f.replace(/\.ndjson$/, '')).sort();

export function readRunnerTranscript(name) {
  return readTranscript(new URL(`${name}.ndjson`, RUNNER_TRANSCRIPTS));
}

const tick = () => new Promise((resolve) => setImmediate(resolve));

async function until(pred, rounds = 5000) {
  for (let i = 0; i < rounds; i += 1) {
    if (pred()) return true;
    await tick();
  }
  return pred();
}

/** A `turn/start`'s input as crowd's message content: text blocks, and image blocks from data URLs. */
export function messageContent(input) {
  return input.map((part) => {
    if (part.type === 'text') return { type: 'text', text: part.text };
    const m = /^data:([^;]+);base64,(.*)$/s.exec(part.url || '');
    if (part.type === 'image' && m) return { type: 'image', source: { type: 'base64', media_type: m[1], data: m[2] } };
    throw new Error(`a runner transcript's turn/start holds input the harness can't send: ${part.type}`);
  });
}

/**
 * Play runner transcript `name`. Resolves `{events, bridge, player, fatal,
 * transcript}` once every entry has played and no turn runs.
 */
export async function playRunnerTranscript(name, { limits, transcript = readRunnerTranscript(name) } = {}) {
  const start = transcript.header.metadata && transcript.header.metadata.start;
  if (!start) throw new Error(`${name}: the header has no metadata.start`);
  const clock = fakeClock(Date.parse(start.at));
  const events = [];
  const fatal = [];
  const peer = createReplayPeer(transcript);
  const { player } = peer;
  let spawned = 0;
  const follow = (direction, frame) => {
    if (direction !== 'inbound' || typeof frame.emittedAtMs !== 'number') return;
    if (frame.emittedAtMs > clock.now()) clock.advance(frame.emittedAtMs - clock.now());
  };
  const bridge = createCodexBridge({
    sessionId: SESSION_ID,
    emit: (event) => events.push(event),
    options: {
      cwd: start.cwd, binary: '/usr/local/bin/codex', resume: start.resume || null,
      permissionMode: start.permission_mode || 'default', model: start.model || null, effort: start.effort || null,
      gateway: start.gateway || null,
    },
    spawnAppServer: ({ log }) => {
      spawned += 1;
      if (spawned > 1) throw new Error(`${name}: the transcript holds one app-server`);
      return createCodexAppServerClient({ ...peer, clock, log, tap: follow });
    },
    env: start.env || {},
    clock,
    limits,
    crowVersion: '0.0.0',
    onFatal: (why) => fatal.push(why),
  });
  await bridge.load();
  if (start.import_history) {
    const history = await bridge.importHistory();
    events.splice(0, 0, ...history.events);
  }
  const { entries } = transcript;
  const crowd = transcript.header.metadata.crowd;
  if (Array.isArray(crowd)) {
    for (const { at, ...cmd } of crowd) {
      await until(() => player.cursor >= at || player.finished);
      if (player.finished) break;
      // What Codex sent before crowd acted reaches the bridge first.
      for (let i = 0; i < 20; i += 1) await tick();
      const problem = cmd.op === 'set_options' ? bridge.setOptions(cmd.options) : bridge.handle(cmd);
      if (problem) throw new Error(`${name}: the bridge refused ${cmd.op}: ${problem}`);
    }
  }
  const starts = Array.isArray(crowd) ? []
    : entries.map((e, i) => [e, i]).filter(([e]) => e.type === 'expect_outbound' && e.frame.method === 'turn/start');
  for (const [entry, index] of starts) {
    // Sent when Codex is waiting for it, as crowd sends a message once the last turn ended.
    await until(() => player.cursor >= index || player.finished);
    if (player.finished) break;
    const { clientUserMessageId, input } = entry.frame.params;
    const problem = bridge.handle({ op: 'message', command_id: clientUserMessageId, content: messageContent(input) });
    if (problem) throw new Error(`${name}: the message was refused: ${problem}`);
  }
  await until(() => player.finished || (player.done && !bridge.translator.openTurnId && !bridge.waitingMessages));
  if (player.failure) throw player.failure;
  await bridge.close();
  if (start.import_history) events.forEach((e, i) => { e.runner_seq = i + 1; });
  return { events, bridge, player, fatal, transcript, clock };
}
